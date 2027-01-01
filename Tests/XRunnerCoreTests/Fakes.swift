import Foundation
import Synchronization

@testable import XRunnerCore

final class TestTime: TimeSource {
    private struct State {
        var now = Duration.zero
        var sleepers: [(until: Duration, latch: Latch)] = []
    }

    private let state = Mutex(State())

    func now() -> Duration { state.withLock { $0.now } }

    func sleep(until deadline: Duration) async throws {
        let latch = Latch()
        state.withLock {
            if $0.now >= deadline { latch.fire() } else { $0.sleepers.append((deadline, latch)) }
        }
        try await latch.wait()
    }

    func advance(_ duration: Duration) {
        let due = state.withLock { state in
            state.now += duration
            let due = state.sleepers.filter { $0.until <= state.now }
            state.sleepers.removeAll { $0.until <= state.now }
            return due
        }
        for sleeper in due { sleeper.latch.fire() }
    }
}

final class FakeVMs: VMs {
    struct State {
        var vms: [String: Latch] = [:]
        var jobs: [String: Latch] = [:]
        var calls: [String] = []
        var secrets: [String] = []
        var received: [[UInt8]] = []
        var output = ""
        var failClone = false
        var failExecute = false
        var neverReady = false
        var destroyFailures = 0
    }

    let state = Mutex(State())

    var names: [String] { state.withLock { $0.vms.keys.sorted() } }
    var secrets: [String] { state.withLock { $0.secrets } }
    var calls: [String] { state.withLock { $0.calls } }

    func called(_ prefix: String) -> Int { calls.count { $0.hasPrefix(prefix) } }
    func set(_ change: (inout State) -> Void) { state.withLock { change(&$0) } }
    func crash(_ name: String) { state.withLock { $0.vms[name] }?.fire() }
    func finishJob(_ name: String) { state.withLock { $0.jobs[name] }?.fire() }

    func list() async throws -> [String] { names }

    func clone(_ source: String, to name: String) async throws {
        try state.withLock {
            $0.calls.append("clone \(source) \(name)")
            try require(!$0.failClone, "no space")
            $0.vms[name] = Latch()
        }
    }

    func removeDownloads(except bases: [String]) async throws {
        set { $0.calls.append("removeDownloads except \(bases.joined(separator: " "))") }
    }

    func resize(_ name: String, cpus: Int, memoryMB: Int, diskGB: Int?) async throws {
        set { $0.calls.append("resize \(name) \(cpus) \(memoryMB) \(diskGB ?? 0)") }
    }

    func rename(_ name: String, to newName: String) async throws {
        set {
            $0.calls.append("rename \(name) \(newName)")
            $0.vms[newName] = $0.vms.removeValue(forKey: name)
        }
    }

    func start(_ name: String, sharing directory: String?, rosetta: Bool) throws -> Latch {
        try state.withLock {
            $0.calls.append(
                "start \(name)" + (directory.map { " sharing \($0)" } ?? "")
                    + (rosetta ? " rosetta" : ""))
            return try $0.vms[name].orThrow("missing")
        }
    }

    func waitReady(_ name: String) async throws {
        if state.withLock({ $0.neverReady }) { try await Latch().wait() }
    }

    func execute(_ name: String, _ script: String, _ arguments: [String], _ input: Input)
        async throws -> String
    {
        try state.withLock {
            $0.calls.append("exec \(name) \(script)")
            try require(!$0.failExecute, "exit 1")
        }
        if script.contains("shutdown") { crash(name) }
        if case .data(let bytes) = input { set { $0.received.append(bytes) } }
        if case .secret(let secret) = input {
            let done = Latch()
            set {
                $0.jobs[name] = done
                $0.secrets.append(secret.reveal())
            }
            try await done.wait()
        }
        return ""
    }

    func stream(_ name: String, _ script: String, to sink: @escaping @Sendable ([UInt8]) -> Void)
        async throws
    {
        sink(Array(state.withLock { $0.output }.utf8))
        try await Latch().wait()
    }

    func destroy(_ name: String) async throws {
        let vm = try state.withLock {
            $0.calls.append("destroy \(name)")
            if $0.destroyFailures > 0 {
                $0.destroyFailures -= 1
                throw Failure("disk busy")
            }
            return $0.vms.removeValue(forKey: name)
        }
        vm?.fire()
    }
}

final class FakeGitHub: RunnerAPI {
    struct State {
        var next = 0
        var removed: [Int] = []
        var busy = false
    }

    let state = Mutex(State())

    var removed: [Int] { state.withLock { $0.removed } }
    var created: Int { state.withLock { $0.next } }

    func createRunner(_ name: String) async throws -> JITRunner {
        state.withLock {
            $0.next += 1
            return JITRunner(id: $0.next, config: Secret("jit-\(name)"))
        }
    }

    func removeRunner(_ id: Int) async throws -> Removal {
        state.withLock {
            if $0.busy { return .busy }
            $0.removed.append(id)
            return .removed
        }
    }
}

final class FakeQueue: JobQueue {
    let acquired = Mutex<[Int]>([])
    let failures = Mutex(0)

    func acquire(_ requestIDs: [Int]) async throws {
        try failures.withLock {
            if $0 > 0 {
                $0 -= 1
                throw Failure("offline")
            }
        }
        acquired.withLock { $0 += requestIDs }
    }
}
