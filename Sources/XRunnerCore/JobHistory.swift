import Foundation
import Synchronization

public struct JobRecord: Codable, Equatable, Sendable, Identifiable {
    public var job: Snapshot.Job
    public var guest: Guest?
    public var started: Int?
    public var finished: Int?
    public var result: String?

    public var id: String { job.id }
    public var vm: String { job.id }

    public var duration: Duration? {
        guard let started, let finished, finished >= started else { return nil }
        return .seconds(finished - started)
    }
}

public final class JobHistory: Sendable {
    static let kept = 1000

    private struct State {
        var jobs: [JobRecord] = []
        var revision = 0
    }

    private let path: String
    private let state = Mutex(State())

    var jobs: [JobRecord] { state.withLock { $0.jobs } }
    var revision: Int { state.withLock { $0.revision } }

    init(in state: String) {
        path = Self.path(in: state)
        do {
            let jobs = try Self.read(path)
            self.state.withLock { $0.jobs = jobs }
        } catch {
            Log.warn("cannot read the job history: \(error)")
        }
    }

    public static func load(_ config: Config) async -> [JobRecord] {
        let state = config.stateRoot
        return await onThread {
            let directory = JobLog.directory(in: state)
            let names = (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
            let logs = Set(names.map { "\(directory)/\($0)" })
            return ((try? read(path(in: state))) ?? []).map { record in
                var record = record
                record.job.log = record.job.log.flatMap { logs.contains($0) ? $0 : nil }
                return record
            }
        }
    }

    private static func path(in state: String) -> String { "\(state)/jobs.json" }

    func started(_ job: Snapshot.Job, on guest: Guest, at time: Int?) {
        update(job, guest) { $0.started = $0.started ?? time ?? unixNow() }
    }

    func completed(
        _ job: Snapshot.Job, on guest: Guest, _ result: String, from: Int?, to: Int?
    ) {
        update(job, guest) {
            $0.started = from ?? $0.started
            $0.finished = to ?? unixNow()
            $0.result = result
        }
    }

    private func update(
        _ job: Snapshot.Job, _ guest: Guest, _ change: (inout JobRecord) -> Void
    ) {
        state.withLock { update(&$0, job, guest, change) }
    }

    private func update(
        _ state: inout State, _ job: Snapshot.Job, _ guest: Guest,
        _ change: (inout JobRecord) -> Void
    ) {
        let index = state.jobs.firstIndex { $0.id == job.id }
        var record = index.map { state.jobs[$0] } ?? JobRecord(job: job, guest: guest)
        // GitHub can deliver a message again.
        guard record.result == nil else { return }
        change(&record)
        if let index {
            if state.jobs[index] == record { return }
            state.jobs[index] = record
        } else {
            state.jobs.insert(record, at: 0)
        }
        state.revision += 1
        state.jobs = Array(state.jobs.prefix(Self.kept))
        do {
            let text = String(decoding: try JSONEncoder().encode(state.jobs), as: UTF8.self)
            try SecureFile.replace(path, text)
        } catch {
            Log.warn("cannot save the job history: \(error)")
        }
    }

    private static func read(_ path: String) throws -> [JobRecord] {
        guard FileManager.default.fileExists(atPath: path) else { return [] }
        let text = try SecureFile.read(path, .ownerOnly, limit: 16 << 20)
        return try JSONDecoder().decode([JobRecord].self, from: Data(text.utf8))
    }
}
