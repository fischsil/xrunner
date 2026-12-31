import Foundation

public struct Snapshot: Codable, Equatable, Sendable {
    public enum Stage: String, Codable, Sendable {
        case checking, preparing, connecting, waiting, reconnecting, stopping, stopped
    }

    public enum Phase: String, Codable, Sendable {
        case booting, idle, busy, stopping
    }

    public struct Job: Codable, Equatable, Sendable {
        public var id: String
        public var name: String
        public var repository: String
        public var url: String?
        public var log: String?
    }

    public struct VM: Codable, Equatable, Sendable, Identifiable {
        public var guest: Guest
        public var name: String
        public var phase: Phase
        public var since: Int
        public var job: Job?
        public var id: String { name }
    }

    public struct Repository: Codable, Equatable, Sendable, Identifiable {
        public enum State: String, Codable, Sendable {
            case disconnected, connecting, connected, lost
        }

        public var name: String
        public var url: String
        public var state: State
        public var problem: String?
        public var id: String { name }

        init(_ name: String, _ target: Config.Target, _ state: State) {
            (self.name, url, self.state) = (name, target.url, state)
        }
    }

    public struct Download: Codable, Equatable, Sendable {
        public var percent: Int
        public var gigabytes: String
    }

    public var stage = Stage.checking
    public var download: Download?
    public var error: String?
    public var vms: [VM] = []
    public var historyRevision = 0
    public var repositories: [Repository] = []

    public init() {}
}

/// Its own thread writes the lines, so a reader that hangs cannot stall the
/// code that destroys the VMs.
public final class Monitor: @unchecked Sendable {
    private let condition = NSCondition()
    private var current = Snapshot()
    private var changed = true
    private var writing = false

    public init() {}

    public var snapshot: Snapshot {
        condition.withLock { current }
    }

    func update(_ change: (inout Snapshot) -> Void) {
        condition.withLock {
            let before = current
            change(&current)
            if current != before {
                changed = true
                condition.broadcast()
            }
        }
    }

    public func enter(_ stage: Snapshot.Stage, error: (any Error)? = nil) {
        update {
            $0.stage = stage
            $0.error = error.map { "\($0)" }
        }
    }

    func setConnection(
        _ index: Int, _ state: Snapshot.Repository.State, _ problem: String? = nil
    ) {
        update {
            ($0.repositories[index].state, $0.repositories[index].problem) = (state, problem)
            let problems = $0.repositories.compactMap { one in
                one.problem.map { "\(one.name): \($0)" }
            }
            if !problems.isEmpty {
                ($0.stage, $0.error) = (.reconnecting, problems.joined(separator: "\n"))
            } else if !$0.repositories.contains(where: { $0.state == .connecting }) {
                ($0.stage, $0.error) = (.waiting, nil)
            }
        }
    }

    public func write(to file: Int32) {
        condition.withLock { writing = true }
        Thread.detachNewThread { [self] in
            while true {
                let next = condition.withLock {
                    while !changed { condition.wait() }
                    changed = false
                    return current
                }
                let line = (try? JSONEncoder().encode(next)).map { Array($0) + [0x0A] }
                let written = line.map { writeAll(file, $0) } ?? false
                if next.stage == .stopped || !written { break }
            }
            condition.withLock {
                writing = false
                condition.broadcast()
            }
        }
    }

    public func flush() {
        let deadline = Date(timeIntervalSinceNow: 2)
        condition.withLock {
            while writing, condition.wait(until: deadline) {}
        }
    }
}
