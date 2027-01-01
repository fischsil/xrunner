import Foundation
import Testing

@testable import XRunnerCore

private struct Rig {
    let vms = FakeVMs()
    let github = FakeGitHub()
    let second = FakeGitHub()
    let queue = FakeQueue()
    let monitor = Monitor()
    let time = TestTime()
    let scaler: Scaler
    let state: TemporaryDirectory

    init(_ max: Int, warm: Int = 0) throws {
        state = try TemporaryDirectory()
        try SecureFile.privateDirectory(state.file("logs"))
        let settings = Scaler.Settings(
            guest: .macOS, image: "image-1", rosetta: false, max: max, warm: warm,
            bootTimeout: .seconds(300),
            idleTimeout: .seconds(3600), jobTimeout: .seconds(7200),
            allowedRepositories: ["org/app"], origin: "https://github.com",
            state: state.path)
        scaler = Scaler(
            settings, vms: vms, githubs: [github, second], monitor: monitor,
            history: JobHistory(in: state.path), time: time)
    }

    var jobs: [JobRecord] { JobHistory(in: state.path).jobs }
    var phases: [Snapshot.Phase] { monitor.snapshot.vms.map(\.phase) }

    func send(_ assigned: Int, _ events: [JobEvent] = [], from source: Int = 0) async throws {
        let statistics = Statistics(assignedJobs: assigned)
        let message = Message(id: 1, statistics: statistics, events: events)
        try await scaler.handle(queue, message, from: source)
    }

    func startVM() async throws -> String {
        try await send(1)
        return try await idleVM()
    }

    func idleVM(after old: String? = nil) async throws -> String {
        try await eventually("a VM waits for a job") {
            guard let vm = monitor.snapshot.vms.first else { return false }
            return vm.name != old && vm.phase == .idle && vms.called("exec \(vm.name)") == 1
        }
        let names = vms.names
        #expect(names.count == 1)
        return try #require(names.first)
    }

    func gone() async throws {
        try await eventually("no VM") { vms.names.isEmpty && monitor.snapshot.vms.isEmpty }
    }

    func advance(_ seconds: Int) async throws {
        try await settle()
        time.advance(.seconds(seconds))
        try await settle()
    }
}

private func settle() async throws {
    try await Task.sleep(for: .milliseconds(50))
}

private func job(_ runner: String = "", _ repository: String = "app") -> Job {
    var job = Job()
    job.requestID = 7
    job.owner = "org"
    job.repositoryName = repository
    job.runner = runner
    job.id = "j1"
    job.name = "build"
    job.runID = 42
    job.result = "succeeded"
    return job
}

@Suite struct ScalerTests {
    @Test func oneVMPerJobAndNeverReused() async throws {
        let rig = try Rig(2)
        try await rig.send(1, [.available(job())])
        #expect(rig.queue.acquired.withLock { $0 } == [7])
        let first = try await rig.idleVM()
        #expect(rig.vms.secrets == ["jit-\(first)\n"])
        #expect(!rig.vms.calls.contains { $0.contains("jit-") })

        try await rig.send(1, [.started(job(first))])
        try await rig.send(1, [.started(job(first))])
        try await settle()
        #expect(rig.vms.names == [first])

        rig.vms.finishJob(first)
        try await rig.gone()
        try await settle()
        #expect(rig.vms.called("clone") == 1)
        try await rig.send(1, [.completed(job(first))])
        #expect(try await rig.idleVM() != first)
    }

    @Test func neverExceedsTheLimit() async throws {
        let rig = try Rig(2, warm: 1)
        for assigned in [50, Int.max, 50] { try await rig.send(assigned) }
        try await eventually { rig.vms.names.count == 2 }
        try await settle()
        #expect(rig.vms.called("clone") == 2)
    }

    @Test func destroysAVMThatOutlivesItsJob() async throws {
        let rig = try Rig(1)
        let vm = try await rig.startVM()
        try await rig.send(1, [.started(job(vm))])
        try await rig.send(0, [.completed(job(vm))])
        try await settle()
        #expect(rig.vms.names == [vm])
        try await rig.advance(30)
        try await rig.gone()
    }

    @Test func startsTheNextJobAfterTheSlotIsFree() async throws {
        let rig = try Rig(1)
        let vm = try await rig.startVM()
        try await rig.send(2, [.started(job(vm))])
        try await rig.send(1, [.completed(job(vm))])
        try await settle()
        #expect(rig.vms.names == [vm])
        rig.vms.finishJob(vm)
        #expect(try await rig.idleVM(after: vm) != vm)
    }

    @Test func refusesOtherRepositories() async throws {
        let rig = try Rig(1)
        try await rig.send(0, [.available(job("", "evil"))])
        #expect(rig.queue.acquired.withLock { $0 }.isEmpty)
        let vm = try await rig.startVM()
        try await rig.send(0, [.started(job(vm, "evil"))])
        try await rig.gone()
    }

    @Test func failedAcquireReportsAnErrorForRedelivery() async throws {
        let rig = try Rig(1)
        rig.queue.failures.withLock { $0 = 1 }
        await #expect(throws: Failure.self) { try await rig.send(0, [.available(job())]) }
        try await rig.send(0, [.available(job())])
        #expect(rig.queue.acquired.withLock { $0 } == [7])
    }

    @Test func enforcesTheJobTimeout() async throws {
        let rig = try Rig(1)
        let vm = try await rig.startVM()
        try await rig.send(0, [.started(job(vm))])
        try await rig.advance(7199)
        #expect(rig.vms.names == [vm])
        try await rig.advance(2)
        try await rig.gone()
    }

    @Test func idleVMExpiresUnlessGitHubSaysBusy() async throws {
        let rig = try Rig(1)
        rig.github.state.withLock { $0.busy = true }
        let vm = try await rig.startVM()
        try await rig.send(0)
        try await rig.advance(3601)
        try await eventually { rig.phases == [.busy] }
        #expect(rig.vms.names == [vm])
        rig.vms.finishJob(vm)
        try await rig.gone()

        rig.github.state.withLock { $0.busy = false }
        #expect(try await rig.startVM() != vm)
        try await rig.send(0)
        try await rig.advance(3601)
        try await rig.gone()
        #expect(rig.github.removed == [2])
    }

    @Test func failedDeleteKeepsTheSlot() async throws {
        let rig = try Rig(1)
        let vm = try await rig.startVM()
        rig.vms.set { $0.destroyFailures = 2 }
        rig.vms.crash(vm)
        try await eventually { rig.vms.called("destroy") == 1 }
        try await rig.send(5)
        try await settle()
        #expect(rig.vms.names == [vm])
        #expect(rig.vms.called("clone") == 1)

        try await rig.advance(5)
        try await eventually { rig.vms.called("destroy") == 2 }
        try await rig.advance(10)
        #expect(try await rig.idleVM(after: vm) != vm)
        #expect(rig.vms.called("destroy") == 3)
    }

    @Test func backsOffAfterFailedStarts() async throws {
        let rig = try Rig(1)
        rig.vms.set { $0.failClone = true }
        try await rig.send(1)
        try await rig.gone()
        for _ in 0..<10 { try await rig.send(1) }
        try await settle()
        #expect(rig.vms.called("clone") == 1)
        rig.vms.set { $0.failClone = false }
        try await rig.advance(5)
        _ = try await rig.startVM()
    }

    @Test func backsOffWhenTheRunnerExitsWithoutAJob() async throws {
        let rig = try Rig(1)
        rig.vms.set { $0.failExecute = true }
        try await rig.send(1)
        try await eventually { rig.github.removed == [1] }
        for _ in 0..<10 { try await rig.send(1) }
        try await settle()
        #expect(rig.vms.called("clone") == 1)
    }

    @Test func lateMessagesOfAShortJobClearTheBackoff() async throws {
        let rig = try Rig(1)
        let vm = try await rig.startVM()
        rig.vms.finishJob(vm)
        try await rig.gone()
        try await rig.send(1)
        try await settle()
        #expect(rig.vms.names.isEmpty)
        try await rig.send(1, [.started(job(vm))])
        #expect(try await rig.idleVM() != vm)
    }

    @Test func destroysAVMThatDoesNotBoot() async throws {
        let rig = try Rig(1)
        rig.vms.set { $0.neverReady = true }
        try await rig.send(1)
        try await eventually { rig.vms.names.count == 1 }
        try await rig.advance(301)
        try await rig.gone()
        #expect(rig.vms.secrets.isEmpty)
    }

    @Test func shutdownDestroysBootingAndRunningVMs() async throws {
        let rig = try Rig(2)
        _ = try await rig.startVM()
        rig.vms.set { $0.neverReady = true }
        try await rig.send(2)
        try await eventually { rig.vms.names.count == 2 }
        try await rig.scaler.shutdown(limit: .seconds(60))
        #expect(rig.vms.names.isEmpty)
        try await rig.send(2)
        try await settle()
        #expect(rig.vms.called("clone") == 2)
    }

    @Test func shutdownReportsVMsThatRemain() async throws {
        let rig = try Rig(1)
        _ = try await rig.startVM()
        rig.vms.set { $0.destroyFailures = 1000 }
        let shutdown = Task { try await rig.scaler.shutdown(limit: .seconds(60)) }
        for _ in 0..<5 { try await rig.advance(20) }
        #expect(await failure { try await shutdown.value }.contains("still exist"))
    }

    @Test func publishesEveryPhaseWithoutSecrets() async throws {
        let rig = try Rig(1)
        rig.vms.set { $0.neverReady = true }
        try await rig.send(1)
        #expect(rig.phases == [.booting])
        try await eventually { rig.vms.called("start") == 1 }
        rig.vms.set { $0.neverReady = false }
        rig.vms.crash(try #require(rig.monitor.snapshot.vms.first).name)
        try await rig.gone()
        try await rig.advance(5)

        let vm = try await rig.startVM()
        try await rig.send(1, [.started(job(vm))])
        let busy = rig.monitor.snapshot
        #expect(busy.vms.first?.phase == .busy)
        #expect(busy.vms.first?.job?.url == "https://github.com/org/app/actions/runs/42")
        let json = String(decoding: try JSONEncoder().encode(busy), as: UTF8.self)
        #expect(!json.contains("jit-"))

        try await rig.send(0, [.completed(job(vm))])
        try await rig.send(0, [.completed(job(vm))])
        #expect(rig.phases == [.stopping])
        rig.vms.finishJob(vm)
        try await rig.gone()
        #expect(rig.jobs.map(\.result) == ["succeeded"])
    }

    @Test func keepsTheHistoryOfAllJobs() async throws {
        let rig = try Rig(1)
        let vm = try await rig.startVM()
        var one = job(vm)
        (one.assigned, one.finished) = (1000, 1065)
        try await rig.send(1, [.started(one)])
        #expect(rig.jobs.map(\.result) == [nil])
        try await rig.send(0, [.completed(one)])
        one.finished = 2000
        try await rig.send(0, [.started(one), .completed(one)])

        var late = job("xr-gone")
        late.result = "failed"
        try await rig.send(0, [.completed(late)])
        let jobs = rig.jobs
        #expect(jobs.map(\.result) == ["failed", "succeeded"])
        #expect(jobs.map(\.duration) == [nil, .seconds(65)])
        #expect(jobs.map(\.vm) == ["xr-gone", vm])
        #expect(jobs.map(\.guest) == [.macOS, .macOS])
        #expect(rig.monitor.snapshot.historyRevision == 3)
    }

    @Test func theGuestsHaveTheirOwnLimits() async throws {
        let rig = try Rig(1)
        let history = JobHistory(in: rig.state.path)
        let settings = Scaler.Settings(
            guest: .linux, image: "image-2", rosetta: true, max: 2, warm: 0,
            bootTimeout: .seconds(300),
            idleTimeout: .seconds(3600), jobTimeout: .seconds(7200), allowedRepositories: [],
            origin: "https://github.com", state: rig.state.path)
        let linux = Scaler(
            settings, vms: rig.vms, githubs: [FakeGitHub()], monitor: rig.monitor,
            history: history, time: rig.time)
        let message = Message(id: 1, statistics: Statistics(assignedJobs: 5))
        try await linux.handle(rig.queue, message, from: 0)
        try await rig.send(5)
        try await eventually("all VMs wait for a job") {
            rig.monitor.snapshot.vms.map(\.phase) == [.idle, .idle, .idle]
        }
        #expect(rig.monitor.snapshot.vms.map(\.guest) == [.macOS, .linux, .linux])
        #expect(rig.vms.calls.count { $0.hasPrefix("start") && $0.hasSuffix(" rosetta") } == 2)
        #expect(rig.vms.called("clone image-1") == 1 && rig.vms.called("clone image-2") == 2)
        try await linux.shutdown(limit: .seconds(10))
        #expect(rig.monitor.snapshot.vms.map(\.guest) == [.macOS])
    }

    @Test func readsAHistoryWithoutTheGuest() throws {
        let state = try TemporaryDirectory()
        let old = #"[{"job":{"id":"xr-1","name":"build","repository":"org/app"}}]"#
        try SecureFile.replace(state.file("jobs.json"), old)
        let jobs = JobHistory(in: state.path).jobs
        #expect(jobs.map(\.vm) == ["xr-1"] && jobs.map(\.guest) == [nil])
    }

    @Test func aBrokenHistoryDoesNotStopJobs() async throws {
        let rig = try Rig(1)
        try FileManager.default.createDirectory(
            atPath: rig.state.file("jobs.json"), withIntermediateDirectories: false)
        let vm = try await rig.startVM()
        try await rig.send(0, [.started(job(vm)), .completed(job(vm))])
        #expect(rig.monitor.snapshot.historyRevision == 2)
        #expect(rig.jobs.isEmpty)
    }

    @Test func aBusyRepositoryDoesNotStarveAnother() async throws {
        let rig = try Rig(1)
        var vm = try await rig.startVM()
        try await rig.send(5, [.started(job(vm))])
        try await rig.send(5, from: 1)
        for (source, first, second) in [(1, 1, 1), (0, 2, 1), (1, 2, 2)] {
            rig.vms.finishJob(vm)
            try await eventually { !rig.monitor.snapshot.vms.contains { $0.name == vm } }
            await rig.scaler.polled(1 - source)
            vm = try await rig.idleVM(after: vm)
            #expect(rig.github.created == first && rig.second.created == second)
            try await rig.send(5, [.started(job(vm))], from: source)
        }
    }

    @Test func anIdleVMGivesWayToAnotherRepository() async throws {
        let rig = try Rig(1)
        let vm = try await rig.startVM()
        try await rig.send(1, from: 1)
        try await settle()
        #expect(rig.vms.names == [vm])
        try await rig.send(0)
        #expect(try await rig.idleVM(after: vm) != vm)
        #expect(rig.github.removed == [1] && rig.second.removed.isEmpty)
        #expect(rig.second.created == 1)
    }

    @Test func aBusyVMKeepsItsSlot() async throws {
        let rig = try Rig(1)
        rig.github.state.withLock { $0.busy = true }
        let vm = try await rig.startVM()
        try await rig.send(0)
        try await rig.send(1, from: 1)
        try await eventually { rig.phases == [.busy] }
        try await rig.send(1, from: 1)
        try await settle()
        #expect(rig.vms.names == [vm] && rig.second.created == 0)
    }

    @Test func aBrokenRepositoryDoesNotBlockAnother() async throws {
        let rig = try Rig(1)
        rig.vms.set { $0.failClone = true }
        try await rig.send(1)
        try await rig.gone()
        rig.vms.set { $0.failClone = false }
        try await rig.send(1, from: 1)
        _ = try await rig.idleVM()
        #expect(rig.github.created == 0 && rig.second.created == 1)
    }

    @Test func anOldJobCountStartsNoExtraVM() async throws {
        let rig = try Rig(2)
        let vm = try await rig.startVM()
        try await rig.send(1, [.started(job(vm))])
        rig.vms.finishJob(vm)
        try await rig.gone()
        try await rig.send(1, from: 1)
        _ = try await rig.idleVM()
        try await settle()
        #expect(rig.github.created == 1 && rig.second.created == 1)
        await rig.scaler.polled(0)
        try await eventually { rig.github.created == 2 }

        await rig.scaler.disconnected(0)
        for name in rig.vms.names { rig.vms.crash(name) }
        try await rig.gone()
        await rig.scaler.polled(1)
        try await settle()
        #expect(rig.vms.names.isEmpty)
    }

    @Test func recordsTheJobLog() async throws {
        let rig = try Rig(1)
        rig.vms.set { $0.output = "2026-12-28T22:31:56.7260140Z ##[group]Run make\nok\n" }
        let vm = try await rig.startVM()
        try await rig.send(1, [.started(job(vm))])
        let path = try #require(rig.monitor.snapshot.vms.first?.job?.log)
        try await eventually { await JobLogReader(path).next()?.lines.count == 2 }
        rig.vms.finishJob(vm)
        try await rig.send(0, [.completed(job(vm))])
        try await rig.gone()
        #expect(rig.jobs.first?.job.log == path)
        #expect(try rig.state.read("logs/\(vm).log") == "##[group]Run make\nok\n")
    }

    @Test func linksOnlyPlainRepositoryNames() async throws {
        let rig = try Rig(1)
        let name = "../../evil?x=\u{202e}"
        let odd = job("xr-gone/../x", name)
        try await rig.send(0, [.completed(odd), .completed(job("xr-gone", name))])
        let finished = try #require(rig.jobs.first)
        #expect(rig.jobs.count == 1 && finished.job.url == nil)
        #expect(!finished.job.repository.contains("\u{202e}"))
    }
}
