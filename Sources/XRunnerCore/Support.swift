import Foundation
import Synchronization

public struct Failure: Error, CustomStringConvertible, LocalizedError {
    public let description: String
    public var errorDescription: String? { description }

    public init(_ description: String) {
        self.description = description
    }
}

func require(_ condition: Bool, _ message: @autoclosure () -> String) throws {
    if !condition { throw Failure(message()) }
}

extension Optional {
    func orThrow(_ message: @autoclosure () -> String) throws -> Wrapped {
        guard let self else { throw Failure(message()) }
        return self
    }
}

func context<T>(_ what: @autoclosure () -> String, _ body: () throws -> T) throws -> T {
    do { return try body() } catch { throw Failure("\(what()): \(error)") }
}

func context<T>(
    _ what: String,
    isolation: isolated (any Actor)? = #isolation,
    _ body: () async throws -> T
) async throws -> T {
    do { return try await body() } catch { throw Failure("\(what): \(error)") }
}

func systemError(_ what: String, _ code: Int32 = errno) -> Failure {
    Failure("\(what): \(String(cString: strerror(code)))")
}

func realPath(_ path: String, _ what: String) throws -> String {
    guard let real = realpath(path, nil) else { throw systemError(what) }
    defer { free(real) }
    return String(cString: real)
}

public func hostEnvironment() -> [String: String] {
    ProcessInfo.processInfo.environment.filter {
        ["HOME", "USER", "LOGNAME", "TMPDIR"].contains($0.key)
    }
}

struct Secret: Sendable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable, Decodable
{
    private let value: String

    init(_ value: String) {
        self.value = value
    }

    init(from decoder: any Decoder) throws {
        value = try decoder.singleValueContainer().decode(String.self)
    }

    func reveal() -> String { value }
    var description: String { "[secret]" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: []) }
}

public final class Latch: Sendable {
    private struct State {
        var fired = false
        var nextID = 0
        var waiters: [Int: CheckedContinuation<Void, Never>] = [:]
    }

    private let state = Mutex(State())

    public init() {}

    var isFired: Bool { state.withLock { $0.fired } }

    public func fire() {
        let waiters = state.withLock { state in
            state.fired = true
            defer { state.waiters = [:] }
            return state.waiters
        }
        for waiter in waiters.values { waiter.resume() }
    }

    func waitIgnoringCancellation() async {
        await withCheckedContinuation { _ = add($0) }
    }

    public func wait() async throws {
        let id = Mutex<Int?>(nil)
        await withTaskCancellationHandler {
            await withCheckedContinuation { waiter in
                id.withLock { $0 = add(waiter) }
                if Task.isCancelled { cancel(id) }
            }
        } onCancel: {
            cancel(id)
        }
        if !isFired { try Task.checkCancellation() }
    }

    private func add(_ waiter: CheckedContinuation<Void, Never>) -> Int? {
        let id: Int? = state.withLock { state in
            if state.fired { return nil }
            state.nextID += 1
            state.waiters[state.nextID] = waiter
            return state.nextID
        }
        if id == nil { waiter.resume() }
        return id
    }

    private func cancel(_ id: borrowing Mutex<Int?>) {
        guard let id = id.withLock({ $0 }) else { return }
        state.withLock { $0.waiters.removeValue(forKey: id) }?.resume()
    }
}

protocol TimeSource: Sendable {
    func now() -> Duration
    func sleep(until deadline: Duration) async throws
}

extension TimeSource {
    func sleep(for duration: Duration) async throws {
        try await sleep(until: now() + duration)
    }
}

struct SystemTime: TimeSource {
    private static let start = SuspendingClock.now

    func now() -> Duration {
        Self.start.duration(to: .now)
    }

    func sleep(until deadline: Duration) async throws {
        try await Task.sleep(until: Self.start.advanced(by: deadline), clock: .suspending)
    }
}

/// Every body must end soon after cancellation, because a task group waits for it.
func withLimit<T: Sendable>(
    _ limit: Duration,
    _ message: String = "timeout",
    time: any TimeSource = SystemTime(),
    _ body: @escaping @Sendable () async throws -> T
) async throws -> T {
    let deadline = time.now() + limit
    return try await race(body) {
        try await time.sleep(until: deadline)
        throw Failure(message)
    }
}

func unless<T: Sendable>(
    _ latch: Latch,
    _ message: String,
    _ body: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await race(body) {
        try await latch.wait()
        throw Failure(message)
    }
}

private func race<T: Sendable>(
    _ body: @escaping @Sendable () async throws -> T,
    _ alarm: @escaping @Sendable () async throws -> Never
) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask(operation: body)
        group.addTask { try await alarm() }
        defer { group.cancelAll() }
        return try await group.next().orThrow("no result")
    }
}

func unixNow() -> Int {
    Int(Date().timeIntervalSince1970)
}

func backoff(_ failures: Int, base: Duration = .seconds(5), max: Duration = .seconds(300))
    -> Duration
{
    min(base * (1 << min(failures, 6)), max)
}
