import Foundation

public enum Action: String, Sendable {
    case check, bake, verify, run, unregister
}

public struct Engine: Sendable {
    private static let ephemeral = [vmPrefix, bakePrefix, verifyPrefix]
    private static let shutdownLimit = Duration.seconds(150)

    let config: Config
    let monitor: Monitor
    let stop: Latch
    let connect: @Sendable (Config) throws -> [GitHub]

    public init(_ config: Config, monitor: Monitor, stop: Latch) {
        self.init(config, monitor: monitor, stop: stop) { try GitHub.all($0) }
    }

    init(
        _ config: Config, monitor: Monitor, stop: Latch,
        connect: @escaping @Sendable (Config) throws -> [GitHub]
    ) {
        self.config = config
        self.monitor = monitor
        self.stop = stop
        self.connect = connect
    }

    /// `ready` runs before the first VM can exist. After it, a signal must fire `stop`.
    public func execute(_ action: Action, ready: () -> Void) async throws {
        if action == .unregister {
            return try await each(connect(config)) { try await $0.unregister() }
        }
        try await Doctor.check(config)
        try await prepared(action, ready: ready)
    }

    func prepared(_ action: Action, ready: () -> Void = {}) async throws {
        let state = config.stateRoot
        let (home, cache, logs) = ("\(state)/tart", "\(state)/cache", JobLog.directory(in: state))
        for directory in [state, home, cache, logs] { try SecureFile.privateDirectory(directory) }
        if action == .check {
            try await each(connect(config)) { try await $0.check() }
            return say("ok")
        }

        let lock = try lock(state)
        defer { close(lock) }
        ready()
        let tart = try Tart(
            tools: config.tools, home: home, network: config.network,
            showWindow: config.vm.showWindow
        ) {
            [monitor] download in
            monitor.update { $0.download = download }
        }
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

    private func work(_ action: Action, _ tart: Tart, _ cache: String)
        async throws
    {
        let spec = try ImageSpec(config)
        guard
            let image = try await untilStopped({ [config] in
                let image = try await ensureImage(tart, spec, cache: cache)
                if action == .verify {
                    try await verify(
                        tart, image: image, boot: config.vm.bootTimeout,
                        reachesInternet: !config.network.blockInternet)
                }
                return image
            })
        else {
            if action == .run { return }
            throw Failure("interrupted")
        }
        if action == .run { try await serve(tart, image) } else { say("\(image) is ready") }
    }

    private func untilStopped<T: Sendable>(_ body: @escaping @Sendable () async throws -> T)
        async throws -> T?
    {
        do { return try await unless(stop, "stopped", body) } catch {
            if stop.isFired { return nil }
            throw error
        }
    }

    private func serve(_ tart: Tart, _ image: String) async throws {
        monitor.enter(.connecting)
        let githubs = try connect(config)
        monitor.update {
            $0.repositories = githubs.map { Snapshot.Repository($0.target, .connecting) }
        }
        guard
            try await untilStopped({ [config] in
                try await each(githubs) { github in
                    let id = try await github.register()
                    Log.info(
                        "scale set is ready name=\(config.runner.name) id=\(id) "
                            + "github=\(github.target.name)")
                }
            }) != nil
        else { return }
        let settings = Scaler.Settings(
            image: image, max: config.vm.max, warm: config.vm.warm,
            bootTimeout: config.vm.bootTimeout, idleTimeout: config.vm.idleTimeout,
            jobTimeout: config.vm.jobTimeout,
            allowedRepositories: config.github.allowedRepositories,
            origin: githubs[0].target.origin, state: config.stateRoot)
        let scaler = Scaler(settings, vms: tart, githubs: githubs, monitor: monitor)
        await withTaskGroup { group in
            for (source, github) in githubs.enumerated() {
                group.addTask { await keepListening(github, source, scaler) }
            }
        }
        Log.info("shutting down")
        monitor.enter(.stopping)
        try await scaler.shutdown(limit: Self.shutdownLimit)
    }

    private func keepListening(
        _ github: GitHub, _ source: Int, _ scaler: Scaler
    ) async {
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
                monitor.setConnection(source, .connected)
                var problem: (any Error)?
                do {
                    _ = try await untilStopped { try await listen(session, source, scaler) }
                } catch { problem = error }
                do { try await withLimit(.seconds(10)) { try await session.close() } } catch {
                    Log.warn("cannot close the message session: \(error)")
                }
                if let problem { throw problem }
            } catch {
                failures = time.now() - begin > .seconds(300) ? 0 : failures + 1
                let wait = backoff(failures)
                await scaler.disconnected(source)
                monitor.setConnection(source, .lost, "\(error)")
                Log.warn(
                    "lost the message session github=\(github.target.name) retry_in=\(wait): "
                        + "\(error)")
                _ = try? await untilStopped { try await time.sleep(for: wait) }
            }
        }
    }

    private func listen(_ session: Session, _ source: Int, _ scaler: Scaler) async throws {
        let first = Message(statistics: await session.statistics)
        try await scaler.handle(session, first, from: source)
        Log.info("waiting for jobs")
        var last = 0
        while true {
            if let message = try await session.next(after: last, capacity: config.vm.max) {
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
                } catch { return (index, "\(github.target.name): \(error)") }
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

private func lock(_ state: String) throws -> Int32 {
    let file = try SecureFile.createPrivate("\(state)/lock")
    guard flock(file, LOCK_EX | LOCK_NB) == 0 else {
        defer { close(file) }
        throw errno == EWOULDBLOCK
            ? Failure("another xrunner uses \(state)") : systemError("lock \(state)")
    }
    return file
}
