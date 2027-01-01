import Foundation

public enum Action: String, Sendable {
    case check, bake, verify, run, unregister, save
}

private struct Listener: Sendable {
    let github: GitHub
    let connection: Int
    let scaler: Scaler
    let source: Int
}

public struct Engine: Sendable {
    private static let ephemeral = [vmPrefix, bakePrefix, verifyPrefix]
    private static let shutdownLimit = Duration.seconds(150)

    let config: Config
    let monitor: Monitor
    let stop: Latch
    let path: String?
    let store: any SecretStore
    let connect: @Sendable (Config) throws -> [GitHub]

    public init(_ config: Config, path: String, monitor: Monitor, stop: Latch) {
        let store = Keychain(configPath: path)
        self.init(config, path: path, monitor: monitor, stop: stop, store: store) {
            try GitHub.all($0, store)
        }
    }

    init(
        _ config: Config, path: String? = nil, monitor: Monitor, stop: Latch,
        store: any SecretStore,
        connect: @escaping @Sendable (Config) throws -> [GitHub]
    ) {
        self.config = config
        self.monitor = monitor
        self.stop = stop
        self.path = path
        self.store = store
        self.connect = connect
    }

    /// `ready` runs before the first VM can exist. After it, a signal must fire `stop`.
    public func execute(_ action: Action, ready: () -> Void) async throws {
        if action == .unregister {
            return try await each(logIn()) { try await $0.unregister() }
        }
        try await Doctor.check(config)
        try await prepared(action, ready: ready)
    }

    func prepared(_ action: Action, ready: () -> Void = {}) async throws {
        let state = config.stateRoot
        let (home, cache, logs) = ("\(state)/tart", "\(state)/cache", JobLog.directory(in: state))
        for directory in [state, home, cache, logs] { try SecureFile.privateDirectory(directory) }
        if action == .check {
            try await each(logIn()) { try await $0.check() }
            return say("ok")
        }

        let lock = try lock(state)
        defer { unlock(lock) }
        ready()
        if action == .run, let path { removeUnusedSecrets(config, path, store) }
        let tart = try Tart(
            tools: config.tools, home: home, network: config.network,
            showWindow: config.vm.showWindow,
            login: { [config, store] in try config.registryLogin(for: $0, store.read) },
            onDownload: { [monitor] download in monitor.update { $0.download = download } })
        defer { tart.killAll() }
        try await tart.destroyLeftovers(Self.ephemeral)

        monitor.enter(.preparing)
        var failure: (any Error)?
        do {
            try await work(action, tart, cache)
            monitor.enter(.stopping)
        } catch {
            failure = error
            monitor.enter(.stopping, error: error)
        }
        do { try await tart.destroyLeftovers(Self.ephemeral) } catch { failure = failure ?? error }
        if let failure { throw failure }
    }

    private func logIn() async throws -> [GitHub] {
        try await onThread { [connect, config] in try connect(config) }
    }

    private func work(_ action: Action, _ tart: Tart, _ cache: String)
        async throws
    {
        let githubs = action == .run ? try await logIn() : []
        let specs = try config.pools.map { try ImageSpec(config, $0) }
        guard
            let images = try await untilStopped({ [config] in
                let images = try await ensureImages(tart, specs, cache: cache)
                if action == .verify {
                    for (pool, image) in zip(config.pools, images) {
                        say("\(pool.label):")
                        try await verify(
                            tart, image: image, rosetta: pool.rosetta,
                            boot: config.vm.bootTimeout,
                            reachesInternet: !config.network.blockInternet)
                    }
                }
                return images
            })
        else {
            if action == .run { return }
            throw Failure("interrupted")
        }
        if action == .run { return try await serve(tart, images, githubs) }
        for image in images { say("\(image) is ready") }
    }

    private func untilStopped<T: Sendable>(_ body: @escaping @Sendable () async throws -> T)
        async throws -> T?
    {
        do { return try await unless(stop, "stopped", body) } catch {
            if stop.isFired { return nil }
            throw error
        }
    }

    private func serve(_ tart: Tart, _ images: [String], _ githubs: [GitHub]) async throws {
        monitor.enter(.connecting)
        monitor.update {
            $0.repositories = githubs.map { Snapshot.Repository($0.title, $0.target, .connecting) }
        }
        guard
            try await untilStopped({
                try await each(githubs) { github in
                    let id = try await github.register()
                    Log.info(
                        "scale set is ready name=\(github.pool.label) id=\(id) "
                            + "github=\(github.target.name)")
                }
            }) != nil
        else { return }
        let history = JobHistory(in: config.stateRoot)
        var scalers: [Scaler] = []
        var listeners: [Listener] = []
        for (pool, image) in zip(config.pools, images) {
            let members = githubs.enumerated().filter { $0.element.pool.guest == pool.guest }
            let settings = Scaler.Settings(
                guest: pool.guest, image: image, rosetta: pool.rosetta, max: pool.max,
                warm: pool.warm,
                bootTimeout: config.vm.bootTimeout, idleTimeout: config.vm.idleTimeout,
                jobTimeout: config.vm.jobTimeout,
                allowedRepositories: config.github.allowedRepositories,
                origin: githubs[0].target.origin, state: config.stateRoot)
            let scaler = Scaler(
                settings, vms: tart, githubs: members.map(\.element), monitor: monitor,
                history: history)
            scalers.append(scaler)
            for (source, member) in members.enumerated() {
                listeners.append(
                    Listener(
                        github: member.element, connection: member.offset, scaler: scaler,
                        source: source))
            }
        }
        await withTaskGroup { group in
            for listener in listeners { group.addTask { await keepListening(listener) } }
        }
        Log.info("shutting down")
        monitor.enter(.stopping)
        try await shutDown(scalers)
    }

    private func shutDown(_ scalers: [Scaler]) async throws {
        let problems = await withTaskGroup { group in
            for scaler in scalers {
                group.addTask { () -> String? in
                    do {
                        try await scaler.shutdown(limit: Self.shutdownLimit)
                        return nil
                    } catch { return "\(error)" }
                }
            }
            return await group.reduce(into: [String]()) { if let one = $1 { $0.append(one) } }
        }
        try require(problems.isEmpty, problems.joined(separator: "\n"))
    }

    private func keepListening(_ listener: Listener) async {
        let (github, connection) = (listener.github, listener.connection)
        let owner = hostName()
        let time = SystemTime()
        var failures = 0
        while !stop.isFired {
            let begin = time.now()
            do {
                guard
                    let session = try await untilStopped({
                        try await github.openSession(owner: owner)
                    })
                else { return }
                monitor.setConnection(connection, .connected)
                var problem: (any Error)?
                do {
                    _ = try await untilStopped { try await listen(session, listener) }
                } catch { problem = error }
                do { try await withLimit(.seconds(10)) { try await session.close() } } catch {
                    Log.warn("cannot close the message session: \(error)")
                }
                if let problem { throw problem }
            } catch {
                failures = time.now() - begin > .seconds(300) ? 0 : failures + 1
                let wait = backoff(failures)
                await listener.scaler.disconnected(listener.source)
                monitor.setConnection(connection, .lost, "\(error)")
                Log.warn(
                    "lost the message session github=\(github.title.debugDescription) retry_in=\(wait): "
                        + "\(error)")
                _ = try? await untilStopped { try await time.sleep(for: wait) }
            }
        }
    }

    private func listen(_ session: Session, _ listener: Listener) async throws {
        let (scaler, source) = (listener.scaler, listener.source)
        let capacity = listener.github.pool.max
        let first = Message(statistics: await session.statistics)
        try await scaler.handle(session, first, from: source)
        Log.info("waiting for jobs")
        var last = 0
        while true {
            if let message = try await session.next(after: last, capacity: capacity) {
                last = message.id
                try await scaler.handle(session, message, from: source)
                try await session.acknowledge(last)
            } else {
                await scaler.polled(source)
            }
        }
    }
}

private func each(
    _ githubs: [GitHub], _ body: @escaping @Sendable (GitHub) async throws -> Void
) async throws {
    let problems = await withTaskGroup { group -> [(Int, String)] in
        for (index, github) in githubs.enumerated() {
            group.addTask { () -> (Int, String)? in
                do {
                    try await body(github)
                    return nil
                } catch { return (index, "\(github.title): \(error)") }
            }
        }
        var problems: [(Int, String)] = []
        for await case let problem? in group { problems.append(problem) }
        return problems
    }
    let text = problems.sorted { $0.0 < $1.0 }.map(\.1).joined(separator: "\n")
    try require(problems.isEmpty, text)
}

private func hostName() -> String {
    var buffer = [CChar](repeating: 0, count: 256)
    guard gethostname(&buffer, buffer.count - 1) == 0 else { return "xrunner" }
    let name = String(
        decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    return name.isEmpty ? "xrunner" : name
}

func lock(_ state: String) throws -> Int32 {
    let file = try SecureFile.createPrivate("\(state)/lock")
    guard flock(file, LOCK_EX | LOCK_NB) == 0 else {
        defer { close(file) }
        throw errno == EWOULDBLOCK
            ? Failure("another xrunner uses \(state)") : systemError("lock \(state)")
    }
    return file
}

/// A child process that starts at this moment has a copy of the file, and `close` alone would
/// leave the lock with it.
func unlock(_ lock: Int32) {
    flock(lock, LOCK_UN)
    close(lock)
}
