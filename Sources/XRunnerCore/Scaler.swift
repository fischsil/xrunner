import Foundation

let vmPrefix = "xr-"

private let startRunner = #"""
    IFS= read -r ACTIONS_RUNNER_INPUT_JITCONFIG
    export ACTIONS_RUNNER_INPUT_JITCONFIG
    cd "$HOME/actions-runner" && exec ./run.sh < /dev/null
    """#

private let completedGrace = Duration.seconds(30)
private let apiLimit = Duration.seconds(30)
private let maxRecent = 20

actor Scaler {
    struct Settings: Sendable {
        var image: String
        var max: Int
        var warm: Int
        var bootTimeout: Duration
        var idleTimeout: Duration
        var jobTimeout: Duration
        var allowedRepositories: [String]
        var origin: String
    }

    private enum Event: Sendable {
        case jobEnded(String?)
        case stopped
        case vmExited
        case changed
        case deadline
    }

    private struct Runner {
        let created = unixNow()
        let stop = Latch()
        var inbox: AsyncStream<Event>.Continuation?
        var reason: String?
        var phase = Snapshot.Phase.booting
        var since = unixNow()
        var job: Snapshot.Job?
        var started: Duration?
        var completed: Duration?
        var finishing = false

        mutating func enter(_ next: Snapshot.Phase) {
            if phase != next { (phase, since) = (next, unixNow()) }
        }

        mutating func end(_ why: String) {
            reason = reason ?? why
            stop.fire()
        }
    }

    private enum Limit {
        case completed, job, idle
    }

    private let settings: Settings
    private let vms: any VMs
    private let github: any RunnerAPI
    private let monitor: Monitor
    private let time: any TimeSource

    private var closed = false
    private var runners: [String: Runner] = [:]
    private var tasks: [String: Task<Void, Never>] = [:]
    private var assigned = 0
    private var failures = 0
    private var notBefore: Duration?
    private var recent: [Snapshot.FinishedJob] = []

    init(
        _ settings: Settings, vms: any VMs, github: any RunnerAPI, monitor: Monitor,
        time: any TimeSource = SystemTime()
    ) {
        self.settings = settings
        self.vms = vms
        self.github = github
        self.monitor = monitor
        self.time = time
    }

    func handle(_ queue: some JobQueue, _ message: Message) async throws {
        var wanted: [Int] = []
        for case .available(let job) in message.events {
            if isAllowed(job) {
                wanted.append(job.requestID)
            } else {
                Log.warn(
                    "refusing job repository=\(job.repository.debugDescription) "
                        + "job=\(job.id.debugDescription)")
            }
        }
        if !wanted.isEmpty { try await queue.acquire(wanted) }
        for event in message.events {
            switch event {
            case .started(let job): jobStarted(job)
            case .completed(let job): jobCompleted(job)
            case .available, .other: break
            }
        }
        if let statistics = message.statistics { assigned = statistics.assignedJobs }
        converge()
    }

    private func publish() {
        let list = runners.sorted { ($0.value.created, $0.key) < ($1.value.created, $1.key) }
            .map { name, runner in
                Snapshot.VM(
                    name: name, phase: runner.phase, since: runner.since, job: runner.job)
            }
        monitor.update {
            $0.vms = list
            $0.recent = recent
        }
    }

    private func describe(_ job: Job) -> Snapshot.Job {
        let names = [job.owner, job.repositoryName]
        let plain = names.allSatisfy { name in
            !name.isEmpty && name.utf8.allSatisfy { isAlphanumeric($0) || "._-".utf8.contains($0) }
        }
        let url = "\(settings.origin)/\(job.repository)/actions/runs/\(job.runID)"
        return Snapshot.Job(
            id: job.id, name: printable(job.name), repository: printable(job.repository),
            url: plain && job.runID > 0 ? url : nil)
    }

    private func isAllowed(_ job: Job) -> Bool {
        let list = settings.allowedRepositories
        return list.isEmpty || list.contains { sameName($0, job.repository) }
    }

    private func jobStarted(_ job: Job) {
        guard runners[job.runner] != nil else { return clearBackoff(job) }
        guard isAllowed(job) else {
            Log.error(
                "job is not allowed vm=\(job.runner) "
                    + "repository=\(job.repository.debugDescription)")
            runners[job.runner]?.end("repository is not allowed")
            return
        }
        if runners[job.runner]?.started == nil {
            runners[job.runner]?.started = time.now()
            runners[job.runner]?.inbox?.yield(.changed)
        }
        runners[job.runner]?.job = describe(job)
        if let runner = runners[job.runner], !runner.finishing, runner.completed == nil {
            runners[job.runner]?.enter(.busy)
        }
        publish()
        Log.info(
            "job started vm=\(job.runner) repository=\(job.repository.debugDescription) "
                + "job=\(job.id.debugDescription) workflow=\(job.workflow.debugDescription) "
                + "event=\(job.event.debugDescription) run=\(job.runID)")
    }

    private func jobCompleted(_ job: Job) {
        if job.runner.hasPrefix(vmPrefix), !recent.contains(where: { $0.job.id == job.id }) {
            let finished = Snapshot.FinishedJob(
                job: describe(job), result: printable(job.result), finished: unixNow())
            recent = Array(([finished] + recent).prefix(maxRecent))
            publish()
        }
        guard let runner = runners[job.runner] else { return clearBackoff(job) }
        guard runner.completed == nil else { return }
        Log.info(
            "job completed vm=\(job.runner) job=\(job.id.debugDescription) "
                + "result=\(job.result.debugDescription)")
        runners[job.runner]?.completed = time.now()
        runners[job.runner]?.enter(.stopping)
        runner.inbox?.yield(.changed)
        publish()
    }

    // A short job can end before its messages arrive, and then its VM was
    // counted as a failed start.
    private func clearBackoff(_ late: Job) {
        guard late.runner.hasPrefix(vmPrefix) else { return }
        failures = 0
        notBefore = nil
    }

    func converge() {
        if closed { return }
        if let notBefore, time.now() < notBefore { return }
        let live = runners.values.count { !$0.finishing && $0.completed == nil }
        let wanted = min(settings.max, settings.warm + min(assigned, settings.max))
        let free = settings.max - runners.count
        for _ in 0..<max(0, min(wanted - live, free)) {
            let id = String(UInt64.random(in: .min ... .max), radix: 16)
            let name = vmPrefix + String(repeating: "0", count: 16 - id.count) + id
            let runner = Runner()
            runners[name] = runner
            tasks[name] = Task { await run(name, runner.stop) }
        }
        publish()
    }

    private func run(_ name: String, _ stop: Latch) async {
        defer { tasks[name] = nil }
        var id: Int?
        var removed = false
        do {
            let (runner, exited) = try await unless(stop, "stopped during start") {
                try await self.boot(name)
            }
            id = runner.id
            Log.info("VM is ready vm=\(name)")
            enter(name, .idle)
            removed = await supervise(name, runner, exited, stop)
        } catch {
            Log.warn("VM did not start vm=\(name): \(error)")
        }

        let runner = runners[name]
        let completed = runner?.completed != nil
        runners[name]?.finishing = true
        runners[name]?.enter(.stopping)
        Log.info("destroying VM vm=\(name) reason=\(runner?.reason ?? "finished")")
        if completed || runner?.started != nil || removed {
            failures = 0
        } else if runner?.reason == nil {
            let wait = backoff(failures)
            failures += 1
            notBefore = time.now() + wait
            Log.error("the VM ended without a job vm=\(name) retry_in=\(wait)")
        }
        publish()

        guard await destroy(name) else { return }
        if let id, !completed, !removed {
            do {
                _ = try await withLimit(apiLimit, time: time) { [github] in
                    try await github.removeRunner(id)
                }
            } catch {
                Log.warn("cannot remove the runner from GitHub vm=\(name): \(error)")
            }
        }

        // The cached job count can still include a job whose completion is not
        // reported yet. In that case the next message decides about a new VM.
        let last = runners.removeValue(forKey: name)
        publish()
        if last?.completed != nil || last?.started == nil { converge() }
    }

    private func enter(_ name: String, _ phase: Snapshot.Phase) {
        if runners[name]?.reason == nil { runners[name]?.enter(phase) }
        publish()
    }

    private nonisolated func boot(_ name: String) async throws -> (JITRunner, Latch) {
        try await vms.clone(settings.image, to: name)
        let exited = try vms.start(name)
        let runner = try await unless(exited, "the VM exited") {
            try await withLimit(self.settings.bootTimeout, "boot timeout", time: self.time) {
                try await self.vms.waitReady(name)
                return try await self.github.createRunner(name)
            }
        }
        return (runner, exited)
    }

    private func supervise(_ name: String, _ runner: JITRunner, _ exited: Latch, _ stop: Latch)
        async -> Bool
    {
        let (events, inbox) = AsyncStream<Event>.makeStream()
        runners[name]?.inbox = inbox
        let line = Secret(runner.config.reveal() + "\n")
        let job = Task { [vms] in
            do {
                _ = try await vms.execute(name, startRunner, [], .secret(line))
                inbox.yield(.jobEnded(nil))
            } catch {
                inbox.yield(.jobEnded("\(error)"))
            }
        }
        let watchers = [(stop, Event.stopped), (exited, .vmExited)].map { latch, event in
            Task {
                try await latch.wait()
                inbox.yield(event)
            }
        }
        var timer: Task<Void, any Error>?
        let removed = await follow(name, runner.id, events, inbox, &timer)
        timer?.cancel()
        for watcher in watchers { watcher.cancel() }
        runners[name]?.inbox = nil
        job.cancel()
        await job.value
        return removed
    }

    private func follow(
        _ name: String, _ id: Int, _ events: AsyncStream<Event>,
        _ inbox: AsyncStream<Event>.Continuation, _ timer: inout Task<Void, any Error>?
    ) async -> Bool {
        var idleUntil = time.now() + settings.idleTimeout
        var iterator = events.makeAsyncIterator()
        while true {
            timer?.cancel()
            let (at, _) = deadline(name, idleUntil)
            timer = Task { [time] in
                try await time.sleep(until: at)
                inbox.yield(.deadline)
            }
            switch await iterator.next(isolation: self) {
            case .jobEnded(let problem):
                if let problem { Log.warn("runner failed vm=\(name): \(problem)") }
                return false
            case .vmExited:
                Log.warn("the VM exited vm=\(name)")
                return false
            case .stopped, nil:
                return false
            case .changed:
                continue
            case .deadline:
                let (at, limit) = deadline(name, idleUntil)
                if time.now() < at { continue }
                switch limit {
                case .completed: return false
                case .job:
                    Log.error("job timeout vm=\(name)")
                    return false
                case .idle:
                    // GitHub refuses to remove a runner that has a job, so a
                    // job that starts at this moment survives.
                    do {
                        let removal = try await withLimit(apiLimit, time: time) { [github] in
                            try await github.removeRunner(id)
                        }
                        if removal == .removed { return true }
                        if runners[name]?.started == nil { runners[name]?.started = time.now() }
                        if runners[name]?.completed == nil { enter(name, .busy) }
                    } catch {
                        Log.warn("cannot remove the idle runner, will retry vm=\(name): \(error)")
                        idleUntil = time.now() + .seconds(60)
                    }
                }
            }
        }
    }

    private func deadline(_ name: String, _ idleUntil: Duration) -> (Duration, Limit) {
        let runner = runners[name]
        if let at = runner?.completed { return (at + completedGrace, .completed) }
        if let at = runner?.started { return (at + settings.jobTimeout, .job) }
        return (idleUntil, .idle)
    }

    private func destroy(_ name: String) async -> Bool {
        var attempt = 0
        while !Task.isCancelled {
            do {
                try await vms.destroy(name)
                return true
            } catch {
                Log.error("the slot stays in use vm=\(name): \(error)")
            }
            try? await time.sleep(for: backoff(attempt))
            attempt += 1
        }
        return false
    }

    func shutdown(limit: Duration) async throws {
        closed = true
        for name in runners.keys { runners[name]?.end("shutdown") }
        let running = Array(tasks.values)
        let alarm = Task { [time] in
            try await time.sleep(for: limit)
            for task in running { task.cancel() }
        }
        for task in running { await task.value }
        alarm.cancel()
        try require(
            runners.isEmpty, "\(runners.count) VMs still exist, the next start removes them")
    }
}

private func sameName(_ a: String, _ b: String) -> Bool {
    func lower(_ byte: UInt8) -> UInt8 { (0x41...0x5A).contains(byte) ? byte + 32 : byte }
    return a.utf8.count == b.utf8.count && zip(a.utf8, b.utf8).allSatisfy { lower($0) == lower($1) }
}
