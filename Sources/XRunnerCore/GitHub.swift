// The wire format follows https://github.com/actions/scaleset v0.5.0 (MIT).

import Foundation

public let version = "0.3.0"

private let scaleSets = "_apis/runtime/runnerscalesets"
let runnersPath = "_apis/distributedtask/pools/0/agents"
private let apiVersion = "6.0-preview"
private let defaultGroupID = 1
private let maxRetries = 4
private let maxRetryWait = Duration.seconds(120)
private let requestTimeout = Duration.seconds(60)
private let pollTimeout = Duration.seconds(120)

struct APIError: Error, CustomStringConvertible {
    let status: Int
    let exception: String
    let message: String

    var description: String {
        (["GitHub answered \(status)"] + [exception, message].filter { !$0.isEmpty })
            .joined(separator: ": ")
    }
}

struct Statistics: Decodable, Sendable {
    var assignedJobs: Int

    init(assignedJobs: Int) {
        self.assignedJobs = max(0, assignedJobs)
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(assignedJobs: try c.decodeIfPresent(Int.self, forKey: .assignedJobs) ?? 0)
    }

    enum CodingKeys: String, CodingKey {
        case assignedJobs = "totalAssignedJobs"
    }
}

struct Job: Decodable, Sendable {
    var requestID = 0
    var owner = ""
    var repositoryName = ""
    var id = ""
    var name = ""
    var workflow = ""
    var runID = 0
    var event = ""
    var runner = ""
    var result = ""
    var assigned: Int?
    var finished: Int?

    var repository: String { "\(owner)/\(repositoryName)" }

    init() {}

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func text(_ key: CodingKeys) throws -> String {
            try c.decodeIfPresent(String.self, forKey: key) ?? ""
        }
        requestID = try c.decodeIfPresent(Int.self, forKey: .requestID) ?? 0
        runID = try c.decodeIfPresent(Int.self, forKey: .runID) ?? 0
        owner = try text(.owner)
        repositoryName = try text(.repositoryName)
        id = try text(.id)
        name = try text(.name)
        workflow = try text(.workflow)
        event = try text(.event)
        runner = try text(.runner)
        result = try text(.result)
        func time(_ key: CodingKeys) -> Int? {
            guard let text = try? c.decodeIfPresent(String.self, forKey: key),
                let date = try? Date(text.replacing(/\.\d+/, with: ""), strategy: .iso8601),
                date.timeIntervalSince1970 > 0
            else { return nil }
            return Int(date.timeIntervalSince1970)
        }
        assigned = time(.assigned)
        finished = time(.finished)
    }

    enum CodingKeys: String, CodingKey {
        case requestID = "runnerRequestId"
        case owner = "ownerName"
        case repositoryName
        case id = "jobId"
        case name = "jobDisplayName"
        case workflow = "jobWorkflowRef"
        case runID = "workflowRunId"
        case event = "eventName"
        case runner = "runnerName"
        case result
        case assigned = "runnerAssignTime"
        case finished = "finishTime"
    }
}

enum JobEvent: Decodable, Sendable {
    case available(Job)
    case started(Job)
    case completed(Job)
    case other

    init(from decoder: any Decoder) throws {
        enum Key: String, CodingKey { case messageType }
        let type = try decoder.container(keyedBy: Key.self).decode(
            String.self, forKey: .messageType)
        switch type {
        case "JobAvailable": self = .available(try Job(from: decoder))
        case "JobStarted": self = .started(try Job(from: decoder))
        case "JobCompleted": self = .completed(try Job(from: decoder))
        default: self = .other
        }
    }
}

struct Message: Sendable {
    var id = 0
    var statistics: Statistics?
    var events: [JobEvent] = []
}

extension Message {
    init(_ body: Data) throws {
        struct Envelope: Decodable {
            let messageId: Int
            let messageType: String
            let body: String?
            let statistics: Statistics?
        }
        let envelope: Envelope = try decode(body)
        try require(
            envelope.messageType == "RunnerScaleSetJobMessages",
            "unsupported message type \(envelope.messageType.debugDescription)")
        id = envelope.messageId
        statistics = envelope.statistics
        if let text = envelope.body, !text.isEmpty { events = try decode(Data(text.utf8)) }
    }
}

struct JITRunner: Sendable {
    let id: Int
    let config: Secret
}

enum Removal { case removed, busy }

protocol RunnerAPI: Sendable {
    func createRunner(_ name: String) async throws -> JITRunner
    func removeRunner(_ id: Int) async throws -> Removal
}

protocol JobQueue: Sendable {
    func acquire(_ requestIDs: [Int]) async throws
}

// The decoding error is dropped on purpose, it can quote a token from the body.
private func decode<T: Decodable>(_ body: Data) throws -> T {
    guard let value = try? JSONDecoder().decode(T.self, from: body) else {
        throw Failure("GitHub sent an unexpected response body")
    }
    return value
}

extension HTTP.Reply {
    fileprivate func expect(_ codes: ClosedRange<Int>) throws -> Self {
        if codes.contains(status) { return self }
        throw error
    }

    fileprivate func expect(_ code: Int) throws -> Self { try expect(code...code) }

    fileprivate var error: APIError {
        struct Exception: Decodable {
            let typeName: String?
            let message: String?
        }
        let text = body.starts(with: [0xEF, 0xBB, 0xBF]) ? body.dropFirst(3) : body
        let found =
            (200...299).contains(status)
            ? nil : try? JSONDecoder().decode(Exception.self, from: Data(text))
        func short(_ text: String?) -> String { printable(String((text ?? "").prefix(300))) }
        return APIError(
            status: status, exception: short(found?.typeName), message: short(found?.message))
    }
}

private struct ID: Decodable {
    let id: Int
}

private struct List: Decodable {
    let value: [ID]?
}

private struct Token: Decodable {
    let token: Secret
}

actor GitHub: RunnerAPI {
    private struct Admin {
        let url: String
        let token: Secret
        let expires: Int
    }

    private struct Login {
        let done: Latch
        let result: Task<Admin, any Error>
    }

    private let http: HTTP
    private let api: String
    nonisolated let target: Config.Target
    nonisolated let pool: Pool
    nonisolated let title: String
    private let group: String?
    private var name: String { pool.label }
    private let credentials: Credentials
    private let retryBase: Duration
    private var scaleSet: Int?
    private var admin: Admin?
    private var pendingLogin: Login?

    static func all(_ config: Config, _ store: any SecretStore) throws -> [GitHub] {
        var loaded: [Config.Auth: Credentials] = [:]
        let logins = try config.github.targets().map { target in
            let auth = try config.github.auth(for: target)
            let credentials =
                try loaded[auth]
                ?? context(target.name) { try Credentials.load(auth, store) }
            loaded[auth] = credentials
            return (target, credentials)
        }
        return config.pools.flatMap { pool in
            logins.map { target, credentials in
                GitHub(
                    config, target, pool, credentials: credentials, api: apiBase(target),
                    http: HTTP(), retryBase: .seconds(1))
            }
        }
    }

    init(
        _ config: Config, _ target: Config.Target, _ pool: Pool, credentials: Credentials,
        api: String, http: HTTP, retryBase: Duration
    ) {
        self.credentials = credentials
        self.api = api
        self.http = http
        self.retryBase = retryBase
        self.target = target
        group = config.github.usesDefaultGroup ? nil : config.github.runnerGroup
        self.pool = pool
        title = config.title(target, pool)
    }

    fileprivate func send(
        _ request: URLRequest, timeout: Duration = requestTimeout, retryAuth: Bool = false
    ) async throws -> HTTP.Reply {
        var attempt = 0
        while true {
            var result: Result<HTTP.Reply, any Error>
            var retry: Bool
            var hint: Duration?
            do {
                let reply = try await http.send(request, timeout: timeout)
                retry =
                    reply.status == 429 || (reply.status >= 500 && reply.status != 501)
                    || (retryAuth && (reply.status == 401 || reply.status == 403))
                hint = reply.retryAfter
                result = .success(reply)
            } catch {
                try Task.checkCancellation()
                retry = true
                let text = (error as? URLError)?.localizedDescription ?? "\(error)"
                result = .failure(Failure("request to GitHub: \(text)"))
            }
            let wait = hint ?? backoff(attempt, base: retryBase)
            if !retry || attempt == maxRetries || wait > maxRetryWait { return try result.get() }
            Log.debug("retrying GitHub request attempt=\(attempt) wait=\(wait)")
            try await Task.sleep(for: wait)
            attempt += 1
        }
    }

    private func post(_ path: String, _ scheme: String, _ token: Secret) throws -> URLRequest {
        authorized("POST", try makeURL(api + path), token, scheme: scheme)
    }

    private func login() async throws -> Secret {
        switch credentials {
        case .token(let token): return try await onThread { try token.read() }
        case .app(let clientID, let installationID, let key):
            let request = try post(
                "/app/installations/\(installationID)/access_tokens", "Bearer",
                key.signedToken(issuer: clientID))
            return try await context("log in as the GitHub App") {
                let token: Token = try decode(try await send(request).expect(201).body)
                return token.token
            }
        }
    }

    // Parallel callers share one login. A cancelled caller leaves it to the others.
    private func connection() async throws -> Admin {
        if let admin, admin.expires > unixNow() + 60 { return admin }
        let login = pendingLogin ?? startLogin()
        try await login.done.wait()
        return try await login.result.value
    }

    private func startLogin() -> Login {
        let done = Latch()
        let result = Task {
            defer {
                pendingLogin = nil
                done.fire()
            }
            let fresh = try await connect()
            admin = fresh
            return fresh
        }
        let login = Login(done: done, result: result)
        pendingLogin = login
        return login
    }

    private func connect() async throws -> Admin {
        let login = try await login()
        let scope =
            target.repository.map { "repos/\(target.owner)/\($0)" }
            ?? "orgs/\(target.owner)"
        let first = try post("/\(scope)/actions/runners/registration-token", "Bearer", login)
        let registration: Token = try await context("get a runner registration token") {
            try decode(try await send(first).expect(201).body)
        }

        struct Connection: Decodable {
            let url: String
            let token: Secret
        }
        var second = try post("/actions/runner-registration", "RemoteAuth", registration.token)
        second.setValue("application/json", forHTTPHeaderField: "Content-Type")
        second.httpBody = try JSONEncoder().encode([
            "url": target.url, "runner_event": "register",
        ])
        // A new registration token is not always valid immediately.
        let request = second
        let found: Connection = try await context("connect to the Actions service") {
            try decode(try await send(request, retryAuth: true).expect(200...299).body)
        }
        return Admin(
            url: found.url.hasSuffix("/") ? String(found.url.dropLast()) : found.url,
            token: found.token, expires: try expiry(of: found.token))
    }

    fileprivate func request(
        _ method: String, _ path: String, query: [(String, String)] = [],
        body: (any Encodable & Sendable)? = nil, token: Secret? = nil
    ) async throws -> HTTP.Reply {
        let admin = try await connection()
        let items = ([("api-version", apiVersion)] + query).map { "\($0)=\(escaped($1))" }
        var request = authorized(
            method, try makeURL("\(admin.url)/\(path)?\(items.joined(separator: "&"))"),
            token ?? admin.token)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let body { request.httpBody = try JSONEncoder().encode(body) }
        return try await send(request)
    }

    private func find() async throws -> (group: Int, id: Int?) {
        var groupID = defaultGroupID
        if let group {
            let reply = try await request(
                "GET", "_apis/runtime/runnergroups/", query: [("groupName", group)])
            let groups: List = try decode(reply.expect(200).body)
            guard let found = groups.value, found.count == 1 else {
                throw Failure("runner group \(group.debugDescription) does not exist")
            }
            groupID = found[0].id
        }
        let query = [("runnerGroupId", String(groupID)), ("name", name)]
        let sets: List = try decode(
            try await request("GET", scaleSets, query: query).expect(200).body)
        let found = sets.value ?? []
        try require(
            found.count <= 1, "several scale sets are named \(name.debugDescription)")
        return (groupID, found.first?.id)
    }

    func check() async throws {
        _ = try await find()
    }

    @discardableResult
    func register() async throws -> Int {
        struct Label: Encodable {
            let type = "System"
            let name: String
        }
        struct Setting: Encodable {
            let disableUpdate = true
        }
        struct ScaleSet: Encodable {
            let name: String
            let runnerGroupId: Int
            let labels: [Label]
            let setting = Setting()
            let createdOn = "0001-01-01T00:00:00Z"

            enum CodingKeys: String, CodingKey {
                case name, runnerGroupId, labels, createdOn
                case setting = "RunnerSetting"
            }
        }
        let (group, existing) = try await context("find the scale set") { try await find() }
        let body = ScaleSet(name: name, runnerGroupId: group, labels: [Label(name: name)])
        let set: ID = try await context("register the scale set") {
            let reply = try await request(
                existing == nil ? "POST" : "PATCH",
                existing.map { "\(scaleSets)/\($0)" } ?? scaleSets, body: body)
            return try decode(reply.expect(200).body)
        }
        scaleSet = set.id
        return set.id
    }

    func unregister() async throws {
        guard let id = try await find().id else {
            throw Failure("scale set \(name.debugDescription) does not exist")
        }
        _ = try await request("DELETE", "\(scaleSets)/\(id)").expect(204)
    }

    private func scaleSetPath() throws -> String {
        "\(scaleSets)/\(try scaleSet.orThrow("the scale set is not registered"))"
    }

    func openSession(owner: String) async throws -> Session {
        let base = try scaleSetPath()
        let body = ["sessionId": "00000000-0000-0000-0000-000000000000", "ownerName": owner]
        let state: Session.State = try await context("open a message session") {
            try decode(try await request("POST", "\(base)/sessions", body: body).expect(200).body)
        }
        return Session(github: self, base: base, state: state)
    }

    func createRunner(_ name: String) async throws -> JITRunner {
        struct JIT: Decodable {
            let runner: ID
            let encodedJITConfig: Secret
        }
        let path = "\(try scaleSetPath())/generatejitconfig"
        let jit: JIT = try await context("create a runner") {
            let reply = try await request("POST", path, body: ["name": name, "workFolder": ""])
            return try decode(reply.expect(200).body)
        }
        let config = jit.encodedJITConfig.reveal()
        try require(
            !config.isEmpty && !config.utf8.contains(0x0A),
            "GitHub sent an invalid runner configuration")
        return JITRunner(id: jit.runner.id, config: jit.encodedJITConfig)
    }

    func removeRunner(_ id: Int) async throws -> Removal {
        let reply = try await request("DELETE", "\(runnersPath)/\(id)")
        if reply.status == 204 || reply.status == 404 { return .removed }
        let error = reply.error
        if error.exception.contains("AgentNotFoundException") { return .removed }
        if error.exception.contains("JobStillRunningException") { return .busy }
        throw error
    }
}

actor Session: JobQueue {
    struct State: Decodable, Sendable {
        let sessionId: String
        let messageQueueUrl: String
        let messageQueueAccessToken: Secret
        let statistics: Statistics?
    }

    private let github: GitHub
    private let base: String
    private var state: State

    init(github: GitHub, base: String, state: State) {
        self.github = github
        self.base = base
        self.state = state
    }

    var statistics: Statistics? { state.statistics }

    private func withRefresh<T: Sendable>(_ call: (State) async throws -> T) async throws -> T {
        do { return try await call(state) } catch let error as APIError where error.status == 401 {}
        let path = "\(base)/sessions/\(escaped(state.sessionId))"
        state = try await context("refresh the session") {
            try decode(try await github.request("PATCH", path).expect(200).body)
        }
        return try await call(state)
    }

    private func queue(
        _ method: String, _ state: State, _ change: (inout URLComponents) -> Void
    ) throws -> URLRequest {
        var url = try URLComponents(string: state.messageQueueUrl)
            .orThrow("GitHub sent an invalid queue URL")
        change(&url)
        return authorized(
            method, try url.url.orThrow("GitHub sent an invalid queue URL"),
            state.messageQueueAccessToken)
    }

    func next(after last: Int, capacity: Int) async throws -> Message? {
        try await context("get the next message") {
            try await withRefresh { state in
                var request = try queue("GET", state) { url in
                    guard last > 0 else { return }
                    let old = url.percentEncodedQuery.map { $0.isEmpty ? "" : $0 + "&" } ?? ""
                    url.percentEncodedQuery = "\(old)lastMessageId=\(last)"
                }
                request.setValue(
                    "application/json; api-version=\(apiVersion)", forHTTPHeaderField: "Accept")
                request.setValue(String(capacity), forHTTPHeaderField: "X-ScaleSetMaxCapacity")
                let reply = try await github.send(request, timeout: pollTimeout)
                return reply.status == 202 ? nil : try Message(reply.expect(200).body)
            }
        }
    }

    func acknowledge(_ id: Int) async throws {
        try await context("acknowledge a message") {
            try await withRefresh { state in
                let request = try queue("DELETE", state) { $0.percentEncodedPath += "/\(id)" }
                _ = try await github.send(request).expect(204)
            }
        }
    }

    func acquire(_ requestIDs: [Int]) async throws {
        try await context("acquire jobs") {
            try await withRefresh { state in
                _ = try await github.request(
                    "POST", "\(base)/acquirejobs", body: requestIDs,
                    token: state.messageQueueAccessToken
                ).expect(200)
            }
        }
    }

    func close() async throws {
        _ = try await github.request("DELETE", "\(base)/sessions/\(escaped(state.sessionId))")
            .expect(204)
    }
}

private func authorized(
    _ method: String, _ url: URL, _ token: Secret, scheme: String = "Bearer"
) -> URLRequest {
    var request = URLRequest(url: url)
    request.httpMethod = method
    request.setValue("\(scheme) \(token.reveal())", forHTTPHeaderField: "Authorization")
    return request
}

private func escaped(_ text: String) -> String {
    text.utf8.map {
        isAlphanumeric($0) || "-._~".utf8.contains($0)
            ? String(UnicodeScalar($0)) : "%" + hex([$0])
    }.joined()
}

private func makeURL(_ text: String) throws -> URL {
    guard let url = URLComponents(string: text)?.url else {
        throw Failure("GitHub sent an invalid URL")
    }
    return url
}

func apiBase(_ target: Config.Target) -> String {
    let port = target.port.map { ":\($0)" } ?? ""
    if ["github.com", "www.github.com"].contains(target.host) { return "https://api.github.com" }
    if target.host.hasSuffix(".ghe.com") { return "https://api.\(target.host)\(port)" }
    return "\(target.origin)/api/v3"
}

// The token comes from GitHub over TLS. Only its lifetime matters here.
private func expiry(of token: Secret) throws -> Int {
    struct Claims: Decodable {
        let exp: Int
    }
    let parts = token.reveal().split(separator: ".")
    guard parts.count == 3, let payload = decodeBase64URL(parts[1]),
        let claims = try? JSONDecoder().decode(Claims.self, from: payload)
    else { throw Failure("GitHub sent an admin token without an expiry") }
    return claims.exp
}
