import CryptoKit
import Foundation
import Synchronization
import Testing

@testable import XRunnerCore

private let sets = "/tenant/_apis/runtime/runnerscalesets"

@Suite struct EngineTests {
    @Test func runsOneJobFromMessageToCleanup() async throws {
        let tart = try TartRig()
        try await tart.tart.clone("base", to: "unused")
        var config = try Config.parse(example)
        config.tools.tart = tart.directory.file("tart")
        config.tools.softnet = tart.directory.file("softnet")
        config.stateDirectory = tart.directory.file("state")
        config.runner.sha256 = hex(SHA256.hash(data: Data("runner".utf8)))
        try SecureFile.privateDirectory(tart.directory.file("state/cache"))
        try tart.directory.write("state/cache/\(config.runner.sha256).tar.gz", "runner")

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
            let finished = !monitor.snapshot.recent.isEmpty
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
        let engine = Engine(config, monitor: monitor, stop: stop) { _ in github.github }
        let run = Task { try await engine.prepared(.run) }
        try await eventually("job done") {
            monitor.snapshot.recent.map(\.result) == ["succeeded"] && monitor.snapshot.vms.isEmpty
        }
        #expect(monitor.snapshot.stage == .waiting)
        #expect(await failure { try await engine.prepared(.run) }.contains("another xrunner"))
        stop.fire()
        try await run.value

        #expect(github.requests("DELETE", "\(sets)/9/sessions/s1").count == 1)
        #expect(github.requests("DELETE", "/queue/8").count == 1)
        #expect(try tart.directory.read("state/tart/stdin") == "jit-secret\n")
        #expect(try !tart.directory.read("state/tart/argv").contains("jit-secret"))
        let left = try FileManager.default.contentsOfDirectory(
            atPath: tart.directory.file("state/tart/vm"))
        #expect(left.count == 1 && left.allSatisfy { $0.hasPrefix("image-") })
    }

    @Test func aStopDuringTheBakeRemovesTheDraft() async throws {
        let tart = try TartRig()
        var config = try Config.parse(example)
        config.tools.tart = tart.directory.file("tart")
        config.tools.softnet = tart.directory.file("softnet")
        config.stateDirectory = tart.directory.file("state")
        config.runner.sha256 = hex(SHA256.hash(data: Data("runner".utf8)))
        try SecureFile.privateDirectory(tart.directory.file("state/cache"))
        try SecureFile.privateDirectory(tart.directory.file("state/tart"))
        try tart.directory.write("state/cache/\(config.runner.sha256).tar.gz", "runner")
        try tart.directory.write("state/tart/hang", "")
        let stop = Latch()
        let engine = Engine(config, monitor: Monitor(), stop: stop)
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
