import Foundation
import Synchronization

/// The session keeps no cookies, cache or credentials. Plain HTTP exists for tests only.
final class HTTP: Sendable {
    struct Reply: Sendable {
        var status: Int
        var retryAfter: Duration?
        var challenge: String?
        var body: Data
    }

    private let session: URLSession
    private let httpsOnly: Bool

    init(httpsOnly: Bool = true) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.httpAdditionalHeaders = ["User-Agent": "xrunner/\(version)"]
        session = URLSession(configuration: configuration)
        self.httpsOnly = httpsOnly
    }

    deinit { session.invalidateAndCancel() }

    func send(_ request: URLRequest, timeout: Duration, maxBody: Int = 16 << 20) async throws
        -> Reply
    {
        let body = Shared(Mutex(Data()))
        var reply = try await stream(request, timeout: timeout, redirects: false) { chunk in
            try body.value.withLock {
                try require($0.count + chunk.count <= maxBody, "the answer is too large")
                $0.append(chunk)
            }
        }
        reply.body = body.value.withLock { $0 }
        return reply
    }

    func stream(
        _ request: URLRequest, timeout: Duration, redirects: Bool,
        _ consume: @escaping @Sendable (Data) throws -> Void
    ) async throws -> Reply {
        try require(isAllowed(request.url), "only https URLs are allowed")
        var request = request
        request.timeoutInterval = TimeInterval(timeout.components.seconds)
        let transfer = Transfer(consume: consume) { [self] in redirects && isAllowed($0) }
        let task = session.dataTask(with: request)
        task.delegate = transfer
        return try await withLimit(timeout) {
            try await withTaskCancellationHandler {
                try await transfer.run(task)
            } onCancel: {
                task.cancel()
            }
        }
    }

    private func isAllowed(_ url: URL?) -> Bool {
        url?.scheme == "https" || (!httpsOnly && url?.scheme == "http")
    }
}

final class Shared<Value: ~Copyable & Sendable>: Sendable {
    let value: Value
    init(_ value: consuming Value) { self.value = value }
}

private final class Transfer: NSObject, URLSessionDataDelegate {
    private struct State {
        var continuation: CheckedContinuation<HTTP.Reply, any Error>?
        var failure: (any Error)?
        var early: Result<HTTP.Reply, any Error>?
    }

    private let state = Mutex(State())
    private let consume: @Sendable (Data) throws -> Void
    private let follow: @Sendable (URL?) -> Bool

    init(
        consume: @escaping @Sendable (Data) throws -> Void,
        follow: @escaping @Sendable (URL?) -> Bool
    ) {
        self.consume = consume
        self.follow = follow
    }

    func run(_ task: URLSessionDataTask) async throws -> HTTP.Reply {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            let early = state.withLock { state in
                if state.early == nil { state.continuation = continuation }
                return state.early
            }
            if let early { continuation.resume(with: early) } else { task.resume() }
        }
    }

    func urlSession(
        _: URLSession, task _: URLSessionTask,
        willPerformHTTPRedirection _: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(follow(request.url) ? request : nil)
    }

    func urlSession(_: URLSession, dataTask task: URLSessionDataTask, didReceive data: Data) {
        do { try consume(data) } catch {
            state.withLock { $0.failure = $0.failure ?? error }
            task.cancel()
        }
    }

    func urlSession(
        _: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?
    ) {
        let done = state.withLock { state in
            let result = result(of: task, state.failure ?? error)
            if state.continuation == nil { state.early = result }
            defer { state.continuation = nil }
            return state.continuation.map { ($0, result) }
        }
        if let (waiting, result) = done { waiting.resume(with: result) }
    }

    private func result(of task: URLSessionTask, _ failure: (any Error)?)
        -> Result<HTTP.Reply, any Error>
    {
        if let failure { return .failure(failure) }
        guard let response = task.response as? HTTPURLResponse else {
            return .failure(Failure("no HTTP response"))
        }
        let seconds = response.value(forHTTPHeaderField: "Retry-After")
            .flatMap { Int($0) }.map { min(max($0, 0), 86400) }
        return .success(
            .init(
                status: response.statusCode, retryAfter: seconds.map { .seconds($0) },
                challenge: response.value(forHTTPHeaderField: "WWW-Authenticate"),
                body: Data()))
    }
}
