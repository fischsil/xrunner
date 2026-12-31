import Foundation
import Security
import Testing

@testable import XRunnerCore

let sets = "/tenant/_apis/runtime/runnerscalesets"

func jwt(expires: Int) -> String {
    "\(base64URL(Data("{}".utf8))).\(base64URL(Data("{\"exp\":\(expires)}".utf8))).sig"
}

func makePEM(_ arguments: [String]) async throws -> String {
    let child = try Child("/usr/bin/openssl", arguments, environment: [:])
    return String(decoding: try await collect(child), as: UTF8.self)
}

struct GitHubRig {
    let server: WebServer
    let github: GitHub
    let admin: String
    let directory: TemporaryDirectory

    init(credentials: Credentials? = nil, config text: String = example, pool: Int = 0) throws {
        server = try WebServer()
        directory = try TemporaryDirectory()
        let admin = jwt(expires: unixNow() + 3600)
        self.admin = admin
        let url = server.url
        let login = credentials == nil ? "github_pat_test" : "inst"
        server.on { request in
            switch (request.path, request.headers["authorization"]) {
            case ("/app/installations/12345678/access_tokens", _):
                .json(201, #"{"token":"inst"}"#)
            case ("/orgs/your-org/actions/runners/registration-token", "Bearer \(login)"):
                .json(201, #"{"token":"reg"}"#)
            case ("/actions/runner-registration", "RemoteAuth reg"):
                .json(200, #"{"url":"\#(url)/tenant/","token":"\#(admin)"}"#)
            case ("/tenant/_apis/runtime/runnergroups/", _)
            where request.query.contains("groupName=macos"):
                .json(200, #"{"count":1,"value":[{"id":5}]}"#)
            default: nil
            }
        }
        try directory.write("token", "github_pat_test\n")
        let config = try Config.parse(text)
        github = try GitHub(
            config, config.github.targets()[0], config.pools[pool],
            credentials: credentials
                ?? .token(SharedToken(.file(directory.file("token")), MemoryStore())),
            api: url, http: HTTP(httpsOnly: false), retryBase: .milliseconds(1))
    }

    func register() async throws {
        server.on("GET", sets, .json(200, #"{"count":0,"value":null}"#))
        server.on("POST", sets, .json(200, #"{"id":9}"#))
        #expect(try await github.register() == 9)
    }

    func open() async throws -> Session {
        try await register()
        server.on(
            "POST", "\(sets)/9/sessions",
            .json(
                200,
                """
                {"sessionId":"s1","messageQueueUrl":"\(server.url)/queue?sig=a%2Bb%2F%3D",
                 "messageQueueAccessToken":"q1","statistics":{"totalAssignedJobs":3}}
                """))
        return try await github.openSession(owner: "host")
    }

    func requests(_ method: String, _ path: String) -> [WebServer.Request] {
        server.requests.filter { $0.method == method && $0.path == path }
    }
}

@Suite struct GitHubTests {
    @Test func registersANewScaleSetWithOneLogin() async throws {
        let rig = try GitHubRig()
        try await rig.register()
        let service = rig.server.requests.filter { $0.path.hasPrefix("/tenant/") }
        #expect(service.count == 3)
        #expect(rig.server.requests.count == 5)
        for request in service {
            #expect(request.headers["authorization"] == "Bearer \(rig.admin)")
            #expect(request.query.contains("api-version=6.0-preview"))
        }
        let body = try #require(rig.requests("POST", sets).first?.json)
        #expect(
            body == [
                "name": "mac-vm", "runnerGroupId": 5,
                "labels": [["type": "System", "name": "mac-vm"]],
                "RunnerSetting": ["disableUpdate": true], "createdOn": "0001-01-01T00:00:00Z",
            ])
        let registration = try #require(
            rig.requests("POST", "/actions/runner-registration").first?.json)
        #expect(
            registration == ["url": "https://github.com/your-org", "runner_event": "register"])
    }

    @Test func parallelCallsShareOneLogin() async throws {
        let rig = try GitHubRig()
        rig.server.on("GET", sets, .json(200, #"{"value":[]}"#))
        async let first: Void = rig.github.check()
        async let second: Void = rig.github.check()
        _ = try await (first, second)
        #expect(rig.requests("POST", "/actions/runner-registration").count == 1)
    }

    @Test func updatesAnExistingScaleSet() async throws {
        let rig = try GitHubRig()
        rig.server.on("GET", sets, .json(200, #"{"count":1,"value":[{"id":4}]}"#))
        rig.server.on("PATCH", "\(sets)/4", .json(200, #"{"id":4}"#))
        #expect(try await rig.github.register() == 4)
        let query = try #require(rig.requests("GET", sets).first?.query)
        #expect(query.contains("runnerGroupId=5&name=mac-vm"))
    }

    @Test func readsMessagesAndAcknowledges() async throws {
        let rig = try GitHubRig()
        let session = try await rig.open()
        #expect(await session.statistics?.assignedJobs == 3)
        let events = """
            [{"messageType":"JobAvailable","runnerRequestId":11,"ownerName":"o","repositoryName":"r"},
            {"messageType":"JobAssigned","runnerRequestId":12},
            {"messageType":"JobStarted","runnerName":"xr-1","runnerId":2,"result":null},
            {"messageType":"JobCompleted","runnerName":"xr-1","result":"succeeded"},
            {"messageType":"SomethingNew"}]
            """
        let quoted = String(decoding: try JSONEncoder().encode(events), as: UTF8.self)
        rig.server.on(
            "GET", "/queue",
            .json(
                200,
                """
                {"messageId":8,"messageType":"RunnerScaleSetJobMessages","body":\(quoted),
                 "statistics":{"totalAssignedJobs":1}}
                """))
        let message = try #require(try await session.next(after: 7, capacity: 2))
        #expect(message.id == 8 && message.statistics?.assignedJobs == 1)
        guard message.events.count == 5, case .available(let available) = message.events[0],
            case .other = message.events[1], case .started(let started) = message.events[2],
            case .completed(let completed) = message.events[3], case .other = message.events[4]
        else {
            Issue.record("wrong events")
            return
        }
        #expect(available.requestID == 11 && available.repository == "o/r")
        #expect(started.runner == "xr-1" && completed.result == "succeeded")

        let poll = try #require(rig.requests("GET", "/queue").first)
        #expect(poll.query == "sig=a%2Bb%2F%3D&lastMessageId=7")
        #expect(poll.headers["authorization"] == "Bearer q1")
        #expect(poll.headers["x-scalesetmaxcapacity"] == "2")

        rig.server.on("DELETE", "/queue/8", .status(204))
        try await session.acknowledge(8)
        #expect(rig.requests("DELETE", "/queue/8").first?.query == "sig=a%2Bb%2F%3D")
    }

    @Test func refreshesAnExpiredSessionOnce() async throws {
        let rig = try GitHubRig()
        let session = try await rig.open()
        rig.server.on { request in
            guard request.path == "/queue" else { return nil }
            return .status(request.headers["authorization"] == "Bearer q2" ? 202 : 401)
        }
        rig.server.on(
            "PATCH", "\(sets)/9/sessions/s1",
            .json(
                200,
                """
                {"sessionId":"s1","messageQueueUrl":"\(rig.server.url)/queue",
                 "messageQueueAccessToken":"q2"}
                """))
        #expect(try await session.next(after: 0, capacity: 1) == nil)
        #expect(try await session.next(after: 0, capacity: 1) == nil)
        #expect(rig.requests("GET", "/queue").count == 3)
        #expect(rig.requests("PATCH", "\(sets)/9/sessions/s1").count == 1)
    }

    @Test func acquiresJobsWithTheQueueToken() async throws {
        let rig = try GitHubRig()
        let session = try await rig.open()
        rig.server.on("POST", "\(sets)/9/acquirejobs", .json(200, #"{"value":[11,12]}"#))
        try await session.acquire([11, 12])
        let request = try #require(rig.requests("POST", "\(sets)/9/acquirejobs").first)
        #expect(request.headers["authorization"] == "Bearer q1")
        #expect(String(decoding: request.body, as: UTF8.self) == "[11,12]")
    }

    @Test func createsAndRemovesRunners() async throws {
        let rig = try GitHubRig()
        try await rig.register()
        rig.server.on(
            "POST", "\(sets)/9/generatejitconfig",
            .json(200, #"{"runner":{"id":3},"encodedJITConfig":"abc"}"#))
        let runner = try await rig.github.createRunner("xr-1")
        #expect(runner.id == 3 && runner.config.reveal() == "abc")
        #expect(
            rig.requests("POST", "\(sets)/9/generatejitconfig").first?.json
                == ["name": "xr-1", "workFolder": ""])

        for (id, status, exception, want) in [
            (1, 204, "", Removal.removed), (2, 400, "AgentNotFoundException", .removed),
            (3, 400, "JobStillRunningException", .busy), (4, 403, "", nil), (5, 404, "", .removed),
        ] {
            rig.server.on(
                "DELETE", "/tenant/\(runnersPath)/\(id)",
                .json(status, #"{"typeName":"\#(exception)","message":"m"}"#))
            let removal = try? await rig.github.removeRunner(id)
            #expect(removal == want)
        }
    }

    @Test(arguments: [(503, 5), (429, 5), (403, 1), (501, 1)])
    func retriesOnlyTemporaryErrors(status: Int, calls: Int) async throws {
        let rig = try GitHubRig()
        rig.server.on("GET", sets, .status(status))
        #expect(await failure { try await rig.github.check() }.contains(String(status)))
        #expect(rig.requests("GET", sets).count == calls)
    }

    @Test func aLongRetryHintIsAnError() async throws {
        let rig = try GitHubRig()
        rig.server.on(
            "GET", sets, .init(status: 429, headers: ["Retry-After": "99999999999999999"]))
        #expect(await failure { try await rig.github.check() }.contains("429"))
        #expect(rig.requests("GET", sets).count == 1)
    }

    @Test func doesNotFollowRedirectsOrLeakTokens() async throws {
        let rig = try GitHubRig()
        try await rig.register()
        rig.server.on(
            "GET", sets, .init(status: 302, headers: ["Location": "\(rig.server.url)/stolen"]))
        let redirect = await failure { try await rig.github.check() }
        #expect(redirect.contains("302"))
        #expect(rig.server.requests.allSatisfy { $0.path != "/stolen" })

        rig.server.on(
            "POST", "\(sets)/9/generatejitconfig",
            .json(200, #"{"encodedJITConfig":"jit-secret","runner":"jit-secret"}"#))
        let invalid = await failure { try await rig.github.createRunner("xr-1") }
        #expect(invalid.contains("unexpected response body"))
        for text in [redirect, invalid] {
            #expect(!text.contains("jit-secret") && !text.contains(rig.admin))
        }
    }

    @Test func limitsTheBodyAndTheScheme() async throws {
        let server = try WebServer()
        server.on("GET", "/big", .init(body: Data(count: 100_000)))
        let request = URLRequest(url: try #require(URL(string: server.url + "/big")))
        let http = HTTP(httpsOnly: false)
        #expect(
            await failure { try await http.send(request, timeout: .seconds(9), maxBody: 1000) }
                .contains("too large"))
        #expect(
            await failure { try await HTTP().send(request, timeout: .seconds(9)) }
                .contains("https"))
        #expect(server.requests.count == 1)
    }

    @Test func aCancelledTaskNeverHangsInARequest() async throws {
        let server = try WebServer()
        let request = URLRequest(url: try #require(URL(string: server.url)))
        let http = HTTP(httpsOnly: false)
        let tasks = (0..<300).map { index in
            Task {
                if index % 2 == 0 { await Task.yield() }
                _ = try? await http.send(request, timeout: .seconds(60))
            }
        }
        for task in tasks { task.cancel() }
        let finished = Latch()
        Task {
            for task in tasks { await task.value }
            finished.fire()
        }
        try await eventually("all requests end") { finished.isFired }
    }

    @Test func cancelsAPendingRequest() async throws {
        let server = try WebServer()
        let release = DispatchSemaphore(value: 0)
        server.on { _ in
            release.wait()
            return .status(202)
        }
        let request = URLRequest(url: try #require(URL(string: server.url)))
        let task = Task { try await HTTP(httpsOnly: false).send(request, timeout: .seconds(60)) }
        try await eventually { !server.requests.isEmpty }
        task.cancel()
        #expect(await !failure { try await task.value }.isEmpty)
        release.signal()
    }

    @Test(arguments: [
        ["genrsa", "2048"], ["genpkey", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:2048"],
    ])
    func logsInAsAnApp(command: [String]) async throws {
        let key = try RSAKey(pem: try await makePEM(command))
        let rig = try GitHubRig(
            credentials: .app(clientID: "id", installationID: 12_345_678, key: key))
        try await rig.register()
        let login = try #require(rig.server.requests.first)
        let token = try #require(login.headers["authorization"]).dropFirst("Bearer ".count)
        let parts = token.split(separator: ".")
        let claims = try #require(decodeBase64URL(parts[1]))
        #expect(String(decoding: claims, as: UTF8.self).contains(#""iss":"id""#))
        let signature = try #require(decodeBase64URL(parts[2]))
        let publicKey = try #require(key.publicKey)
        #expect(
            SecKeyVerifySignature(
                publicKey, .rsaSignatureMessagePKCS1v15SHA256,
                Data("\(parts[0]).\(parts[1])".utf8) as CFData, signature as CFData, nil))
    }

    @Test func refusesOtherKeys() async throws {
        let elliptic = try await makePEM(["ecparam", "-name", "prime256v1", "-genkey", "-noout"])
        for bad in ["", "nokey", elliptic] {
            #expect(throws: Failure.self) { try RSAKey(pem: bad) }
        }
    }

    @Test func readsTheTokenAgainForEachLogin() async throws {
        let rig = try GitHubRig()
        try rig.directory.write("token", "github_pat_new\n")
        rig.server.on { request in
            request.path.hasSuffix("/registration-token")
                && request.headers["authorization"] == "Bearer github_pat_new"
                ? .json(201, #"{"token":"reg"}"#) : nil
        }
        try await rig.register()
        #expect(rig.server.requests.allSatisfy { !$0.path.hasPrefix("/app/") })
    }

    @Test func parallelLoginsShareOneRead() throws {
        let store = MemoryStore(["t": "github_pat_old"])
        let time = TestTime()
        let token = SharedToken(.keychain("t"), store, time: time)
        #expect(try token.read().reveal() == "github_pat_old")
        try store.write("t", "github_pat_new")
        #expect(try token.read().reveal() == "github_pat_old")
        time.advance(.seconds(30))
        #expect(try token.read().reveal() == "github_pat_new")
    }

    @Test func rejectsUnsafeTokensWithoutShowingThem() throws {
        let directory = try TemporaryDirectory()
        let file = directory.file("token")
        for bad in ["ghp_classic", "gho_cli", "github_pat_a\ngithub_pat_b", ""] {
            try directory.write("token", bad)
            let error = message { try SharedToken(.file(file), MemoryStore()).read() }
            #expect(error.contains("fine-grained") && (bad.isEmpty || !error.contains(bad)))
        }
        try directory.write("token", "github_pat_ok")
        #expect(try SharedToken(.file(file), MemoryStore()).read().reveal() == "github_pat_ok")
        try directory.write("token", "github_pat_ok", mode: 0o644)
        #expect(throws: Failure.self) { try SharedToken(.file(file), MemoryStore()).read() }
    }

    @Test(arguments: [
        ("https://github.com/o", "https://api.github.com"),
        ("https://acme.ghe.com/o", "https://api.acme.ghe.com"),
        ("https://git.example.com:8443/o", "https://git.example.com:8443/api/v3"),
    ])
    func findsTheAPIHost(url: String, want: String) throws {
        var github = Config.GitHub()
        github.urls = [url]
        #expect(apiBase(try github.targets()[0]) == want)
    }
}

@Test func readsTheTimesOfAJobAndIgnoresBadOnes() throws {
    func job(_ from: String, _ to: String) throws -> Job {
        let text = #"{"jobId":"j","runnerAssignTime":\#(from),"finishTime":\#(to)}"#
        return try JSONDecoder().decode(Job.self, from: Data(text.utf8))
    }
    let good = try job(#""1970-01-01T00:16:40.7260140Z""#, #""1970-01-01T00:16:45Z""#)
    #expect(good.assigned == 1000 && good.finished == 1005)
    for bad in [#""0001-01-01T00:00:00Z""#, #""soon""#, "7", "null"] {
        let job = try job(bad, bad)
        #expect(job.id == "j" && job.assigned == nil && job.finished == nil)
    }
}
