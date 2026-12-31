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
    var settingsPane = SettingsPane.github
    var draft = SettingsDraft(Config())
    var openLogs: Set<String> = []
    let configPath: String
    private let enginePath: String
    private(set) var config = Config()
    private(set) var isConfigured = false
    private(set) var isSaving = false
    private(set) var configProblem: String?
    private(set) var activity = Activity.none
    private(set) var snapshot = Snapshot()
    private var records: [JobRecord] = []
    private var startedConfig: Config?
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
    var jobs: [Snapshot.Job] { snapshot.vms.filter { $0.phase == .busy }.compactMap(\.job) }
    var isBusy: Bool { snapshot.vms.contains { $0.phase == .busy } }

    var repositories: [Snapshot.Repository] {
        let isOffline =
            snapshot.repositories.isEmpty || [.stopping, .stopped].contains(snapshot.stage)
        return isOffline ? config.repositories : snapshot.repositories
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
            revert()
            Task { await loadHistory() }
        } catch {
            configProblem = "\(error)"
        }
    }

    private func loadHistory() async { records = await JobHistory.load(config) }

    var hasChanges: Bool { draft != SettingsDraft(config) }
    var needsRestart: Bool { activity == .running && startedConfig != config }

    var hasSecretFiles: Bool { config.hasSecretFiles(for: configPath) }

    func revert() { draft = SettingsDraft(config) }

    func save() async throws {
        isSaving = true
        defer { isSaving = false }
        try await send(JSONEncoder().encode(draft.merged()))
        loadConfig()
    }

    private func send(_ request: Data) async throws {
        let child = try Child(
            enginePath, ["--config", configPath, Action.save.rawValue],
            environment: hostEnvironment(), stdin: .pipe)
        if let stdin = child.stdin {
            Task.detached {
                _ = writeAll(stdin, Array(request))
                close(stdin)
            }
        }
        if let stdout = child.stdout { close(stdout) }
        var problem: String?
        if let stderr = child.stderr {
            for await line in lines(of: stderr) {
                if line.hasPrefix(Log.errorPrefix) {
                    problem = String(line.dropFirst(Log.errorPrefix.count))
                } else {
                    problem = problem.map { "\($0)\n\(line)" }
                }
            }
        }
        if let exit = await child.wait() {
            throw Failure(problem ?? "cannot save the settings: \(exit)")
        }
    }

    func restart() {
        stop { self.start() }
    }

    func start() {
        guard activity == .none, !isSaving else { return }
        snapshot = Snapshot()
        startedConfig = config
        launch(.run, ["--events"], as: .running)
    }

    func check() {
        guard activity == .none else { return }
        launch(.check, as: .checking)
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

    private func launch(_ action: Action, _ options: [String] = [], as next: Activity) {
        lastError = nil
        problem = nil
        checkResult = nil
        do {
            let child = try Child(
                enginePath, ["--config", configPath, action.rawValue] + options,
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

    private func finish(_ kind: Activity, _ failure: Child.Exit?) {
        child = nil
        if let token { ProcessInfo.processInfo.endActivity(token) }
        token = nil
        let earlyStop = activity == .stopping && failure == .signal(SIGTERM)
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
        if line.hasPrefix(Log.errorPrefix) {
            lastError = String(line.dropFirst(Log.errorPrefix.count))
        } else if let start = lastError {
            lastError = "\(start)\n\(line)"
        }
        lastLogID += 1
        log.append(LogLine(id: lastLogID, text: line))
        if log.count > Self.maxLogLines { log.removeFirst(log.count - Self.maxLogLines) }
    }
}
