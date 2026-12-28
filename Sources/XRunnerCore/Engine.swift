import Foundation

public enum Action: String, CaseIterable, Sendable {
    case check, bake, verify, run, unregister
}

public struct Engine: Sendable {
    private static let ephemeral = [vmPrefix, bakePrefix, verifyPrefix]
    private static let shutdownLimit = Duration.seconds(150)

    let config: Config
    let monitor: Monitor
    let stop: Latch
    let connect: @Sendable (Config) throws -> GitHub

    public init(_ config: Config, monitor: Monitor, stop: Latch) {
        self.init(config, monitor: monitor, stop: stop) { try GitHub($0) }
    }

    init(
        _ config: Config, monitor: Monitor, stop: Latch,
        connect: @escaping @Sendable (Config) throws -> GitHub
    ) {
        self.config = config
        self.monitor = monitor
        self.stop = stop
        self.connect = connect
    }

    /// `ready` runs before the first VM can exist. After it, a signal must fire `stop`.
    public func execute(_ action: Action, ready: () -> Void) async throws {
        if action == .unregister { return try await connect(config).unregister() }
        try await Doctor.check(config)
        try await prepared(action, ready: ready)
    }

    func prepared(_ action: Action, ready: () -> Void = {}) async throws {
        let state = config.stateRoot
        let (home, cache) = ("\(state)/tart", "\(state)/cache")
        for directory in [state, home, cache] { try SecureFile.privateDirectory(directory) }
        if action == .check {
            try await connect(config).check()
            return say("ok")
        }

        let lock = try lock(state)
        defer { close(lock) }
        ready()
        let tart = try Tart(tools: config.tools, home: home, network: config.network)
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

    private func work(_ action: Action, _ tart: Tart, _ cache: String) async throws {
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
        let github = try connect(config)
        guard let id = try await untilStopped({ try await github.register() }) else { return }
        Log.info("scale set is ready name=\(config.runner.name) id=\(id)")
        let settings = Scaler.Settings(
            image: image, max: config.vm.max, warm: config.vm.warm,
            bootTimeout: config.vm.bootTimeout, idleTimeout: config.vm.idleTimeout,
            jobTimeout: config.vm.jobTimeout,
            allowedRepositories: config.github.allowedRepositories,
            origin: try config.github.target().origin)
        let scaler = Scaler(settings, vms: tart, github: github, monitor: monitor)
        await keepListening(github, scaler)
        Log.info("shutting down")
        monitor.enter(.stopping)
        try await scaler.shutdown(limit: Self.shutdownLimit)
    }

    private func keepListening(_ github: GitHub, _ scaler: Scaler) async {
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
                monitor.enter(.waiting)
                let result: Result<Void?, any Error>
                do {
                    result = .success(try await untilStopped { try await listen(session, scaler) })
                } catch { result = .failure(error) }
                do { try await withLimit(.seconds(10)) { try await session.close() } } catch {
                    Log.warn("cannot close the message session: \(error)")
                }
                _ = try result.get()
            } catch {
                failures = time.now() - begin > .seconds(300) ? 0 : failures + 1
                let wait = backoff(failures)
                monitor.enter(.reconnecting, error: error)
                Log.warn("lost the message session retry_in=\(wait): \(error)")
                _ = try? await untilStopped { try await time.sleep(for: wait) }
            }
        }
    }

    private func listen(_ session: Session, _ scaler: Scaler) async throws {
        try await scaler.handle(session, Message(statistics: await session.statistics))
        Log.info("waiting for jobs")
        var last = 0
        while true {
            if let message = try await session.next(after: last, capacity: config.vm.max) {
                last = message.id
                try await scaler.handle(session, message)
                try await session.acknowledge(last)
            } else {
                await scaler.converge()
            }
        }
    }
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
