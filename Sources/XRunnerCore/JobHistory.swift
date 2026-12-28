import Foundation

public struct JobRecord: Codable, Equatable, Sendable, Identifiable {
    public var job: Snapshot.Job
    public var started: Int?
    public var finished: Int?
    public var result: String?

    public var id: String { job.id }

    public var duration: Duration? {
        guard let started, let finished, finished >= started else { return nil }
        return .seconds(finished - started)
    }
}

public struct JobHistory: Sendable {
    static let kept = 1000

    private let path: String
    private(set) var jobs: [JobRecord]
    private(set) var revision = 0

    init(in state: String) {
        path = Self.path(in: state)
        do { jobs = try Self.read(path) } catch {
            Log.warn("cannot read the job history: \(error)")
            jobs = []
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

    mutating func started(_ job: Snapshot.Job, at time: Int?) {
        update(job) { $0.started = $0.started ?? time ?? unixNow() }
    }

    mutating func completed(_ job: Snapshot.Job, _ result: String, from: Int?, to: Int?) {
        update(job) {
            $0.started = from ?? $0.started
            $0.finished = to ?? unixNow()
            $0.result = result
        }
    }

    private mutating func update(_ job: Snapshot.Job, _ change: (inout JobRecord) -> Void) {
        let index = jobs.firstIndex { $0.id == job.id }
        var record = index.map { jobs[$0] } ?? JobRecord(job: job)
        // GitHub can deliver a message again.
        guard record.result == nil else { return }
        change(&record)
        if let index {
            if jobs[index] == record { return }
            jobs[index] = record
        } else {
            jobs.insert(record, at: 0)
        }
        revision += 1
        jobs = Array(jobs.prefix(Self.kept))
        do {
            let text = String(decoding: try JSONEncoder().encode(jobs), as: UTF8.self)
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
