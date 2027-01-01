import Foundation

let vmPrefix = "xr-"

private let startRunner = #"""
    IFS= read -r ACTIONS_RUNNER_INPUT_JITCONFIG
    export ACTIONS_RUNNER_INPUT_JITCONFIG
    cd "$HOME/actions-runner" && exec ./run.sh < /dev/null
    """#

private let completedGrace = Duration.seconds(30)
private let apiLimit = Duration.seconds(30)

extension Job {
    fileprivate var isOurs: Bool { runner.hasPrefix(vmPrefix) && isName(runner) }
}

actor Scaler {
    struct Settings: Sendable {
        var guest: Guest
        var image: String
        var rosetta: Bool
        var max: Int
        var warm: Int
        var bootTimeout: Duration
        var idleTimeout: Duration
        var jobTimeout: Duration
        var allowedRepositories: [String]
        var origin: String
        var state: String
    }

    private enum Event: Sendable {
        case jobEnded(String?)
        case stopped
        case vmExited
        case changed
        case deadline
    }

    private struct Source {
        let github: any RunnerAPI
        var assigned = 0
        // The count can include a job whose completion is not reported yet.
        var isStale = false
        var failures = 0
        var notBefore: Duration?
        var lastStart = 0
    }

    private struct Runner {
        let source: Int
        let created = unixNow()
        let stop = Latch()
        var inbox: AsyncStream<Event>.Continuation?
        var reason: String?
        var phase = Snapshot.Phase.booting
        var since = unixNow()
        var job: Snapshot.Job?
        var started: Duration?
        var completed: Duration?
        var idleUntil: Duration?
        var givesUpSlot = false

        var isLive: Bool { phase != .stopping && completed == nil && !givesUpSlot }
        var canGiveUpSlot: Bool { isLive && phase == .idle && started == nil && reason == nil }

        mutating func startJob(at now: Duration) {
            started = started ?? now
            givesUpSlot = false
        }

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
    private let monitor: Monitor
    private let time: any TimeSource

    private var closed = false
    private var runners: [String: Runner] = [:]
    private var tasks: [String: Task<Void, Never>] = [:]
    private var sources: [Source]
    private var starts = 0
    private let history: JobHistory

    init(
        _ settings: Settings, vms: any VMs, githubs: [any RunnerAPI], monitor: Monitor,
        history: JobHistory, time: any TimeSource = SystemTime()
    ) {
        self.settings = settings
        self.vms = vms
        sources = githubs.map { Source(github: $0) }
        self.monitor = monitor
        self.time = time
        self.history = history
    }

    func handle(_ queue: some JobQueue, _ message: Message, from source: Int)
        async throws
    {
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
            case .started(let job) where job.isOurs: jobStarted(job, source)
            case .completed(let job) where job.isOurs: jobCompleted(job, source)
            default: break
            }
        }
        if let statistics = message.statistics {
            sources[source].assigned = statistics.assignedJobs
        }
        polled(source)
    }

    func polled(_ source: Int) {
        sources[source].isStale = false
        converge()
    }

    func disconnected(_ source: Int) {
        sources[source].isStale = true
    }

    private func publish() {
        let list = runners.sorted { ($0.value.created, $0.key) < ($1.value.created, $1.key) }
            .map { name, runner in
                Snapshot.VM(
                    guest: settings.guest, name: name, phase: runner.phase, since: runner.since,
                    job: runner.job)
            }
        monitor.update {
            let others = $0.vms.filter { $0.guest != settings.guest }
            $0.vms = settings.guest == .macOS ? list + others : others + list
            $0.historyRevision = history.revision
        }
    }

    private func describe(_ job: Job) -> Snapshot.Job {
        let plain = [job.owner, job.repositoryName].allSatisfy { isName($0) }
        let url = "\(settings.origin)/\(job.repository)/actions/runs/\(job.runID)"
        return Snapshot.Job(
            id: job.runner, name: printable(job.name), repository: printable(job.repository),
            url: plain && job.runID > 0 ? url : nil,
            log: logPath(job.runner))
    }

    private func logPath(_ vm: String) -> String {
        "\(JobLog.directory(in: settings.state))/\(vm).log"
    }

    private func isAllowed(_ job: Job) -> Bool {
        let list = settings.allowedRepositories
        return list.isEmpty || list.contains { sameName($0, job.repository) }
    }

    private func jobStarted(_ job: Job, _ source: Int) {
        if isAllowed(job) {
            history.started(describe(job), on: settings.guest, at: job.assigned)
        }
        guard var runner = runners[job.runner] else { return clearBackoff(source) }
        guard isAllowed(job) else {
            Log.error(
                "job is not allowed vm=\(job.runner) "
                    + "repository=\(job.repository.debugDescription)")
            runner.end("repository is not allowed")
            runners[job.runner] = runner
            return
        }
        if runner.started == nil {
            runner.startJob(at: time.now())
            runner.inbox?.yield(.changed)
        }
        runner.job = describe(job)
        if runner.isLive { runner.enter(.busy) }
        runners[job.runner] = runner
        Log.info(
            "job started vm=\(job.runner) repository=\(job.repository.debugDescription) "
                + "job=\(job.id.debugDescription) workflow=\(job.workflow.debugDescription) "
                + "event=\(job.event.debugDescription) run=\(job.runID)")
    }

    private func jobCompleted(_ job: Job, _ source: Int) {
        history.completed(
            describe(job), on: settings.guest, printable(job.result), from: job.assigned,
            to: job.finished)
        guard let runner = runners[job.runner] else { return clearBackoff(source) }
        guard runner.completed == nil else { return }
        Log.info(
            "job completed vm=\(job.runner) job=\(job.id.debugDescription) "
                + "result=\(job.result.debugDescription)")
        runners[job.runner]?.completed = time.now()
        runners[job.runner]?.enter(.stopping)
        runner.inbox?.yield(.changed)
    }

    // A short job can end before its messages arrive, and then its VM was
    // counted as a failed start.
    private func clearBackoff(_ source: Int) {
        sources[source].failures = 0
        sources[source].notBefore = nil
    }

    private func live(_ source: Int) -> Int {
        runners.values.count { $0.source == source && $0.isLive }
    }

    private func surplus(_ source: Int) -> Int {
        let assigned = min(sources[source].assigned, settings.max)
        return live(source) - min(settings.max, settings.warm + assigned)
    }

    private func missing(_ source: Int) -> Int {
        if sources[source].isStale { return 0 }
        if let notBefore = sources[source].notBefore, time.now() < notBefore { return 0 }
        return max(0, -surplus(source))
    }

    private func nextSource() -> Int? {
        sources.indices.filter { missing($0) > 0 }
            .min { (live($0), sources[$0].lastStart) < (live($1), sources[$1].lastStart) }
    }

    private func converge() {
        if !closed {
            while runners.count < settings.max, let source = nextSource() { start(source) }
            freeSlots()
        }
        publish()
    }

    private func freeSlots() {
        let leaving = runners.values.count { !$0.isLive || $0.reason != nil }
        var wanted = sources.indices.reduce(0) { $0 + missing($1) } - leaving
        for (name, runner) in runners.sorted(by: { $0.value.created < $1.value.created })
        where wanted > 0 && runner.canGiveUpSlot && surplus(runner.source) > 0 {
            Log.info("the idle VM gives up its slot for another repository vm=\(name)")
            runners[name]?.givesUpSlot = true
            runners[name]?.idleUntil = time.now()
            runner.inbox?.yield(.changed)
            wanted -= 1
        }
    }

    private func start(_ source: Int) {
        starts += 1
        sources[source].lastStart = starts
        let name = vmPrefix + hex((0..<8).map { _ in UInt8.random(in: .min ... .max) })
        let runner = Runner(source: source)
        runners[name] = runner
        tasks[name] = Task { await run(name, source, runner.stop) }
    }

    private func run(_ name: String, _ source: Int, _ stop: Latch) async {
        let github = sources[source].github
        defer { tasks[name] = nil }
        var id: Int?
        var removed = false
        do {
            let (runner, exited) = try await unless(stop, "stopped during start") {
                try await self.boot(name, github)
            }
            id = runner.id
            Log.info("VM is ready vm=\(name)")
            runners[name]?.idleUntil = time.now() + settings.idleTimeout
            enter(name, .idle)
            converge()
            removed = await supervise(name, runner, github, exited, stop)
        } catch {
            Log.warn("VM did not start vm=\(name): \(error)")
        }

        let runner = runners[name]
        let completed = runner?.completed != nil
        runners[name]?.enter(.stopping)
        Log.info("destroying VM vm=\(name) reason=\(runner?.reason ?? "finished")")
        if completed || runner?.started != nil || removed {
            sources[source].failures = 0
        } else if runner?.reason == nil {
            let wait = backoff(sources[source].failures)
            sources[source].failures += 1
            sources[source].notBefore = time.now() + wait
            Log.error("the VM ended without a job vm=\(name) retry_in=\(wait)")
        }
        publish()

        guard await destroy(name) else { return }
        if let id, !completed, !removed {
            do {
                _ = try await withLimit(apiLimit, time: time) {
                    try await github.removeRunner(id)
                }
            } catch {
                Log.warn("cannot remove the runner from GitHub vm=\(name): \(error)")
            }
        }

        let last = runners.removeValue(forKey: name)
        if last?.completed == nil, last?.started != nil { sources[source].isStale = true }
        converge()
    }

    private func enter(_ name: String, _ phase: Snapshot.Phase) {
        if runners[name]?.reason == nil { runners[name]?.enter(phase) }
        publish()
    }

    private nonisolated func boot(_ name: String, _ github: any RunnerAPI) async throws
        -> (JITRunner, Latch)
    {
        try await vms.clone(settings.image, to: name)
        let exited = try vms.start(name, rosetta: settings.rosetta)
        let runner = try await unless(exited, "the VM exited") {
            try await withLimit(self.settings.bootTimeout, "boot timeout", time: self.time) {
                try await self.vms.waitReady(name)
                return try await github.createRunner(name)
            }
        }
        return (runner, exited)
    }

    private func supervise(
        _ name: String, _ runner: JITRunner, _ github: any RunnerAPI, _ exited: Latch,
        _ stop: Latch
    ) async -> Bool {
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
        let log = JobLog(logPath(name))
        let recorder = Task { [vms] in
            do { try await vms.stream(name, followJobLog, to: log.write) } catch {
                if !Task.isCancelled { Log.debug("the job log ended vm=\(name): \(error)") }
            }
        }
        let watchers = [(stop, Event.stopped), (exited, .vmExited)].map { latch, event in
            Task {
                try await latch.wait()
                inbox.yield(event)
            }
        }
        let removed = await follow(name, runner.id, github, events, inbox)
        for watcher in watchers { watcher.cancel() }
        runners[name]?.inbox = nil
        job.cancel()
        recorder.cancel()
        await job.value
        await recorder.value
        return removed
    }

    private func follow(
        _ name: String, _ id: Int, _ github: any RunnerAPI, _ events: AsyncStream<Event>,
        _ inbox: AsyncStream<Event>.Continuation
    ) async -> Bool {
        var timer: Task<Void, any Error>?
        defer { timer?.cancel() }
        var iterator = events.makeAsyncIterator()
        while true {
            timer?.cancel()
            let (at, _) = deadline(name)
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
                let (at, limit) = deadline(name)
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
                        let removal = try await withLimit(apiLimit, time: time) {
                            try await github.removeRunner(id)
                        }
                        if removal == .removed { return true }
                        runners[name]?.startJob(at: time.now())
                        if runners[name]?.completed == nil { enter(name, .busy) }
                    } catch {
                        Log.warn("cannot remove the idle runner, will retry vm=\(name): \(error)")
                        runners[name]?.idleUntil = time.now() + .seconds(60)
                    }
                }
            }
        }
    }

    private func deadline(_ name: String) -> (Duration, Limit) {
        let runner = runners[name]
        if let at = runner?.completed { return (at + completedGrace, .completed) }
        if let at = runner?.started { return (at + settings.jobTimeout, .job) }
        return (runner?.idleUntil ?? time.now(), .idle)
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
