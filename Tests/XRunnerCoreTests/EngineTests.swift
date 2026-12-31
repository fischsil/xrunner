import Foundation
import Synchronization
import Testing

@testable import XRunnerCore

@Suite struct EngineTests {
    @Test func runsOneJobFromMessageToCleanup() async throws {
        let tart = try TartRig()
        try await tart.tart.clone("base", to: "unused")
        let config = try tart.engineConfig()

        let github = try GitHubRig()
        _ = try await github.open()
        github.server.on(
            "POST", "\(sets)/9/generatejitconfig",
            .json(200, #"{"runner":{"id":3},"encodedJITConfig":"jit-secret"}"#))
        github.server.on("DELETE", "\(sets)/9/sessions/s1", .status(204))
        github.server.on("DELETE", "/queue/8", .status(204))
        let monitor = Monitor()
        github.server.on { request in
            guard request.method == "GET", request.path == "/queue" else { return nil }
            Thread.sleep(forTimeInterval: 0.02)
            let finished = monitor.snapshot.historyRevision > 0
            guard !finished, let vm = monitor.snapshot.vms.first, vm.phase != .booting else {
                return .status(202)
            }
            let body = [
                #"[{"messageType":"JobStarted","runnerName":"\#(vm.name)","ownerName":"your-org","#,
                #""repositoryName":"app","jobId":"j"},{"messageType":"JobCompleted","jobId":"j","#,
                #""runnerName":"\#(vm.name)","ownerName":"your-org","repositoryName":"app","#,
                #""result":"succeeded"}]"#,
            ].joined()
            guard let quoted = try? JSONEncoder().encode(body) else { return nil }
            return .json(
                200,
                """
                {"messageId":8,"messageType":"RunnerScaleSetJobMessages",
                 "body":\(String(decoding: quoted, as: UTF8.self)),
                 "statistics":{"totalAssignedJobs":0}}
                """)
        }

        let stop = Latch()
        let engine = Engine(config, monitor: monitor, stop: stop, store: MemoryStore()) { _ in
            [github.github]
        }
        let run = Task { try await engine.prepared(.run) }
        try await eventually("job done") {
            monitor.snapshot.historyRevision == 2 && monitor.snapshot.vms.isEmpty
        }
        #expect(monitor.snapshot.stage == .waiting)
        #expect(monitor.snapshot.repositories.map(\.state) == [.connected])
        #expect(await failure { try await engine.prepared(.run) }.contains("another xrunner"))
        stop.fire()
        try await run.value
        #expect(await JobHistory.load(config).map(\.result) == ["succeeded"])

        #expect(github.requests("DELETE", "\(sets)/9/sessions/s1").count == 1)
        #expect(github.requests("DELETE", "/queue/8").count == 1)
        #expect(try tart.directory.read("state/tart/stdin") == "jit-secret\n")
        #expect(try !tart.directory.read("state/tart/argv").contains("jit-secret"))
        let left = try FileManager.default.contentsOfDirectory(
            atPath: tart.directory.file("state/tart/vm"))
        #expect(left.count == 1 && left.allSatisfy { $0.hasPrefix("image-") })
    }

    @Test func aBrokenRepositoryIsNamedAndTheOtherWorks() async throws {
        let tart = try TartRig()
        try await tart.tart.clone("base", to: "unused")
        let good = try GitHubRig()
        _ = try await good.open()
        good.server.on("DELETE", "\(sets)/9/sessions/s1", .status(204))
        good.server.on("GET", "/queue", .status(202))
        good.server.on(
            "POST", "\(sets)/9/generatejitconfig",
            .json(200, #"{"runner":{"id":3},"encodedJITConfig":"jit"}"#))
        let text = example.replacingOccurrences(of: "your-org", with: "other")
        let bad = try GitHubRig(config: text)
        bad.server.on(
            "POST", "/orgs/other/actions/runners/registration-token",
            .json(201, #"{"token":"reg"}"#))
        try await bad.register()
        bad.server.on("POST", "\(sets)/9/sessions", .status(403))

        let monitor = Monitor()
        let stop = Latch()
        let engine = Engine(
            try tart.engineConfig(), monitor: monitor, stop: stop, store: MemoryStore()
        ) { _ in
            [good.github, bad.github]
        }
        let run = Task { try await engine.prepared(.run) }
        try await eventually("the good repository gets a VM") {
            good.requests("POST", "\(sets)/9/generatejitconfig").count > 0
                && monitor.snapshot.stage == .reconnecting
        }
        #expect(monitor.snapshot.error?.hasPrefix("other: ") == true)
        try await eventually {
            monitor.snapshot.repositories.map(\.state) == [.connected, .lost]
        }
        stop.fire()
        try await run.value
        #expect(good.requests("DELETE", "\(sets)/9/sessions/s1").count == 1)
    }

    @Test func runsMacAndLinuxVMsSideBySide() async throws {
        let tart = try TartRig()
        var config = try tart.engineConfig()
        config.linux = Config.Linux()
        config.linux?.runnerSHA256 = runnerHash
        let rigs = try (0..<2).map { try GitHubRig(config: withLinux, pool: $0) }
        for rig in rigs {
            _ = try await rig.open()
            rig.server.on("DELETE", "\(sets)/9/sessions/s1", .status(204))
            rig.server.on("GET", "/queue", .status(202))
            rig.server.on(
                "POST", "\(sets)/9/generatejitconfig",
                .json(200, #"{"runner":{"id":3},"encodedJITConfig":"jit"}"#))
        }
        let monitor = Monitor()
        let stop = Latch()
        let engine = Engine(config, monitor: monitor, stop: stop, store: MemoryStore()) { _ in
            rigs.map(\.github)
        }
        let run = Task { try await engine.prepared(.run) }
        try await eventually("each guest gets a VM") {
            rigs.allSatisfy { $0.requests("POST", "\(sets)/9/generatejitconfig").count > 0 }
        }
        #expect(
            monitor.snapshot.repositories.map(\.name) == [
                "your-org (mac-vm)", "your-org (linux-vm)",
            ])
        #expect(monitor.snapshot.repositories.map(\.state) == [.connected, .connected])
        stop.fire()
        try await run.value
        let left = try FileManager.default.contentsOfDirectory(
            atPath: tart.directory.file("state/tart/vm"))
        #expect(left.count == 2 && left.allSatisfy { $0.hasPrefix("image-") })
        let clones = try tart.directory.read("state/tart/argv").split(separator: "\n")
            .filter { $0.hasPrefix("clone image-") && $0.contains(" xr-") }
        #expect(Set(clones.compactMap { $0.split(separator: " ").dropFirst().first }).count == 2)
    }

    @Test func checkNamesEachRepositoryThatFails() async throws {
        let tart = try TartRig()
        let rigs = try [GitHubRig(), GitHubRig()]
        for rig in rigs { rig.server.on("GET", sets, .status(403)) }
        let engine = Engine(
            try tart.engineConfig(), monitor: Monitor(), stop: Latch(), store: MemoryStore()
        ) { _ in
            rigs.map(\.github)
        }
        let text = await failure { try await engine.prepared(.check) }
        #expect(text.split(separator: "\n").count { $0.hasPrefix("your-org: ") } == 2)
    }

    @Test func showsTheDownloadProgress() async throws {
        let tart = try TartRig()
        let config = try tart.engineConfig()
        try SecureFile.privateDirectory(tart.directory.file("state/tart"))
        try tart.directory.write("state/tart/slow", "")
        let monitor = Monitor()
        let engine = Engine(config, monitor: monitor, stop: Latch(), store: MemoryStore()) { _ in []
        }
        let run = Task { try await engine.prepared(.bake) }
        try await eventually { monitor.snapshot.download?.percent == 42 }
        #expect(monitor.snapshot.stage == .preparing)
        #expect(monitor.snapshot.download?.gigabytes == "25.3")
        try FileManager.default.removeItem(atPath: tart.directory.file("state/tart/slow"))
        try await run.value
        #expect(monitor.snapshot.download == nil)
    }

    @Test func aStopDuringTheBakeRemovesTheDraft() async throws {
        let tart = try TartRig()
        let config = try tart.engineConfig()
        try SecureFile.privateDirectory(tart.directory.file("state/tart"))
        try tart.directory.write("state/tart/hang", "")
        let stop = Latch()
        let engine = Engine(config, monitor: Monitor(), stop: stop, store: MemoryStore()) { _ in []
        }
        let run = Task { try await engine.prepared(.run) }
        try await eventually { (try? tart.directory.read("state/tart/hung")) != nil }
        stop.fire()
        try await run.value
        #expect(
            try FileManager.default.contentsOfDirectory(
                atPath: tart.directory.file("state/tart/vm")
            ).isEmpty)
    }

    @Test func writesStatusLinesUntilTheEnd() async throws {
        let child = try Child("/bin/cat", [], environment: [:], stdin: .pipe)
        let monitor = Monitor()
        monitor.write(to: try #require(child.stdin))
        monitor.enter(.waiting)
        try await Task.sleep(for: .milliseconds(50))
        monitor.enter(.stopped, error: Failure("why"))
        await onThread { monitor.flush() }
        close(try #require(child.stdin))
        let lines = try await collect(child).split(separator: 0x0A)
        let last = try JSONDecoder().decode(Snapshot.self, from: Data(try #require(lines.last)))
        #expect(last.stage == .stopped && last.error == "why")
        #expect(lines.count >= 2)
    }

    @Test func aClosedReaderDoesNotBlockTheEnd() async throws {
        var ends: [Int32] = [0, 0]
        #expect(pipe(&ends) == 0)
        close(ends[0])
        signal(SIGPIPE, SIG_IGN)
        let monitor = Monitor()
        monitor.write(to: ends[1])
        monitor.enter(.stopped)
        await onThread { monitor.flush() }
        close(ends[1])
    }
}
