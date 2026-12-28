import AppKit
import Observation
import XRunnerCore

struct LogLine: Identifiable {
    let id: Int
    let text: String
}

@MainActor @Observable
final class AppModel {
    enum Activity {
        case none, running, stopping, checking
    }

    private static let maxLogLines = 2000

    var page = Page.overview
    let configPath: String
    private let enginePath: String
    private(set) var config = Config()
    private(set) var isConfigured = false
    private(set) var configProblem: String?
    private(set) var activity = Activity.none
    private(set) var snapshot = Snapshot()
    private var records: [JobRecord] = []
    private(set) var checkResult: Result<Void, Failure>?
    private(set) var problem: String?
    private(set) var log: [LogLine] = []

    @ObservationIgnored private var child: Child?
    @ObservationIgnored private var lastLogID = 0
    @ObservationIgnored private var lastError: String?
    @ObservationIgnored private var token: (any NSObjectProtocol)?
    @ObservationIgnored private var exitHandlers: [() -> Void] = []

    init() {
        var configPath = Config.defaultPath
        var enginePath = Bundle.main.bundleURL.appending(path: "Contents/Helpers/xrunner").path
        #if DEBUG
            let environment = ProcessInfo.processInfo.environment
            configPath = environment["XRUNNER_CONFIG"] ?? configPath
            enginePath = environment["XRUNNER_ENGINE"] ?? enginePath
        #endif
        self.configPath = configPath
        self.enginePath = enginePath
        loadConfig()
    }

    var directory: String { (configPath as NSString).deletingLastPathComponent }
    var isBusy: Bool { snapshot.vms.contains { $0.phase == .busy } }

    var repositories: [Snapshot.Repository] {
        let isOffline =
            snapshot.repositories.isEmpty || [.stopping, .stopped].contains(snapshot.stage)
        return isOffline ? config.github.repositories : snapshot.repositories
    }

    var history: [JobRecord] {
        let live = Set(snapshot.vms.compactMap(\.job?.id))
        return records.filter { $0.result != nil || !live.contains($0.id) }
    }

    func loadConfig() {
        isConfigured = false
        configProblem = nil
        guard FileManager.default.fileExists(atPath: configPath) else { return }
        do {
            config = try Config.load(configPath)
            isConfigured = true
            Task { await loadHistory() }
        } catch {
            configProblem = "\(error)"
        }
    }

    private func loadHistory() async { records = await JobHistory.load(config) }

    func save(_ draft: Config, token: String, key: String?) throws {
        var draft = draft.normalized()
        if !token.isEmpty { draft.github.tokenFile = CredentialFile.tokenPath(in: directory) }
        if key != nil { draft.github.privateKeyFile = CredentialFile.keyPath(in: directory) }
        try draft.validate()
        if !token.isEmpty { try CredentialFile.saveToken(token, in: directory) }
        if let key { try CredentialFile.saveKey(key, in: directory) }
        try draft.save(configPath)
        loadConfig()
    }

    func start() {
        guard activity == .none else { return }
        snapshot = Snapshot()
        problem = nil
        checkResult = nil
        launch(["run", "--events"], as: .running)
    }

    func check() {
        guard activity == .none else { return }
        checkResult = nil
        problem = nil
        launch(["check"], as: .checking)
    }

    func stop() {
        guard let child, activity != .none else { return }
        child.signal(SIGTERM)
        if activity == .running { activity = .stopping }
    }

    func stop(then action: @escaping () -> Void) {
        guard child != nil else { return action() }
        exitHandlers.append(action)
        stop()
    }

    func clearLog() { log = [] }

    private func launch(_ arguments: [String], as next: Activity) {
        lastError = nil
        do {
            let child = try Child(
                enginePath, ["--config", configPath] + arguments,
                environment: hostEnvironment(),
                stdin: .pipe)
            self.child = child
            activity = next
            token = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep, reason: "xrunner is running")
            Task { await follow(child, next) }
        } catch {
            problem = "\(error)"
        }
    }

    private func follow(_ child: Child, _ kind: Activity) async {
        let errors = Task {
            guard let file = child.stderr else { return }
            for await line in lines(of: file) { append(line) }
        }
        if let file = child.stdout {
            for await line in lines(of: file) {
                if kind == .running {
                    if let next = try? JSONDecoder().decode(Snapshot.self, from: Data(line.utf8)) {
                        if next.historyRevision != snapshot.historyRevision { await loadHistory() }
                        snapshot = next
                    }
                } else {
                    append(line)
                }
            }
        }
        await errors.value
        let failure = await child.wait()
        if let stdin = child.stdin { close(stdin) }
        finish(kind, failure)
    }

    private func finish(_ kind: Activity, _ failure: String?) {
        child = nil
        if let token { ProcessInfo.processInfo.endActivity(token) }
        token = nil
        let earlyStop = activity == .stopping && failure == "signal \(SIGTERM)"
        activity = .none
        let engineError = kind == .running ? snapshot.error : nil
        let text =
            earlyStop
            ? nil : failure.map { engineError ?? lastError ?? "the engine ended: \($0)" }
        if kind == .checking {
            checkResult = text.map { .failure(Failure($0)) } ?? .success(())
        } else {
            problem = text
            snapshot.vms = []
            Task { await loadHistory() }
            snapshot.stage = .stopped
        }
        let handlers = exitHandlers
        exitHandlers = []
        for handler in handlers { handler() }
    }

    private func append(_ line: String) {
        if line.hasPrefix("error: ") {
            lastError = String(line.dropFirst(7))
        } else if let start = lastError {
            lastError = "\(start)\n\(line)"
        }
        lastLogID += 1
        log.append(LogLine(id: lastLogID, text: line))
        if log.count > Self.maxLogLines { log.removeFirst(log.count - Self.maxLogLines) }
    }
}
