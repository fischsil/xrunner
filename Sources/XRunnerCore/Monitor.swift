import Foundation

public struct Snapshot: Codable, Equatable, Sendable {
    public enum Stage: String, Codable, Sendable {
        case checking, preparing, connecting, waiting, reconnecting, stopping, stopped
    }

    public enum Phase: String, Codable, Sendable {
        case booting, idle, busy, stopping
    }

    public struct Job: Codable, Equatable, Hashable, Sendable {
        public var id: String
        public var name: String
        public var repository: String
        public var url: String?
    }

    public struct VM: Codable, Equatable, Sendable, Identifiable {
        public var name: String
        public var phase: Phase
        public var since: Int
        public var job: Job?
        public var id: String { name }
    }

    public struct FinishedJob: Codable, Equatable, Sendable, Identifiable {
        public var job: Job
        public var result: String
        public var finished: Int
        public var id: String { job.id }
    }

    public struct Download: Codable, Equatable, Sendable {
        public var percent: Int
        public var gigabytes: String
    }

    public var stage = Stage.checking
    public var download: Download?
    public var error: String?
    public var vms: [VM] = []
    public var recent: [FinishedJob] = []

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

    public func flush(limit: TimeInterval = 2) {
        let deadline = Date(timeIntervalSinceNow: limit)
        condition.withLock {
            while writing, condition.wait(until: deadline) {}
        }
    }
}
