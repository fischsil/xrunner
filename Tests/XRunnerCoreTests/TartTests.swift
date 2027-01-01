import Foundation
import Testing

@testable import XRunnerCore

let fakeTart = #"""
    #!/bin/bash
    echo "$*" >> "$TART_HOME/argv"
    env > "$TART_HOME/env"
    case "$1" in
    --version) echo 2.43.0;;
    list) dir=vm; [ "$3" = oci ] && dir=oci; printf '['; sep=; for f in "$TART_HOME/$dir"/*; do [ -e "$f" ] && printf '%s{"Name":"%s"}' "$sep" "${f##*/}" && sep=,; done; echo ']';;
    clone) case "$2" in ghcr.io/*) printf 'pulling disk (25.3 GB compressed)...\n0%%\n42%%\n';; esac
      while [ -e "$TART_HOME/slow" ]; do sleep 0.05; done
      mkdir -p "$TART_HOME/vm"; touch "$TART_HOME/vm/$3";;
    rename) mv "$TART_HOME/vm/$2" "$TART_HOME/vm/$3";;
    run) echo $$ > "$TART_HOME/pid"; trap '' INT; while :; do sleep 0.1; done;;
    stop) [ -e "$TART_HOME/ignore-stop" ] || kill -9 "$(cat "$TART_HOME/pid")";;
    delete) [ -e "$TART_HOME/no-delete" ] && { echo busy >&2; exit 1; }; rm "$TART_HOME"/*/"$2";;
    exec) [ "$2" = -i ] && cat > "$TART_HOME/stdin"
      [ -e "$TART_HOME/hang" ] && { echo $$ > "$TART_HOME/hung"; sleep 1000; }
      case "$*" in *shutdown*) kill -9 "$(cat "$TART_HOME/pid")";; esac
      echo hello;;
    esac
    """#

struct TartRig {
    let directory: TemporaryDirectory
    let tart: Tart

    init(showWindow: Bool = false) throws {
        signal(SIGPIPE, SIG_IGN)
        directory = try TemporaryDirectory()
        for name in ["tart", "softnet"] { try directory.write(name, fakeTart, mode: 0o755) }
        var tools = Config.Tools()
        tools.tart = directory.file("tart")
        tools.softnet = directory.file("softnet")
        tart = try Tart(
            tools: tools, home: directory.path, network: .init(), showWindow: showWindow,
            login: {
                imageHost($0).map {
                    RegistryLogin(host: $0, username: "me", token: Secret("pw"))
                }
            })
    }

    func engineConfig() throws -> Config {
        var config = try Config.parse(example)
        config.tools.tart = directory.file("tart")
        config.tools.softnet = directory.file("softnet")
        config.stateDirectory = directory.file("state")
        config.runner.sha256 = runnerHash
        try SecureFile.privateDirectory(directory.file("state/cache"))
        try directory.write("state/cache/\(runnerHash).tar.gz", "runner")
        return config
    }
}

func eventually(
    _ what: String = "condition", sourceLocation: SourceLocation = #_sourceLocation,
    _ condition: () async throws -> Bool
) async throws {
    for _ in 0..<1000 {
        if try await condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    Issue.record("timeout: \(what)", sourceLocation: sourceLocation)
    throw Failure("timeout: \(what)")
}

func failure(_ body: () async throws -> some Any) async -> String {
    do {
        _ = try await body()
        return ""
    } catch { return "\(error)" }
}

@Suite struct TartTests {
    @Test func removesOnlyUnusedDownloads() async throws {
        let rig = try TartRig()
        for folder in ["vm", "oci"] { try SecureFile.privateDirectory(rig.directory.file(folder)) }
        for name in ["vm/image-1", "oci/old", "oci/base"] { try rig.directory.write(name, "") }
        try await rig.tart.removeDownloads(except: ["base"])
        let left = try FileManager.default.contentsOfDirectory(atPath: rig.directory.file("oci"))
        #expect(left == ["base"])
        #expect(try await rig.tart.list() == ["image-1"])
    }

    @Test func runsIsolatedAndDestroys() async throws {
        let rig = try TartRig()
        try await rig.tart.clone("base", to: "xr-1")
        let exited = try rig.tart.start("xr-1", rosetta: false)
        try await eventually { (try? rig.directory.read("pid")) != nil }
        try await rig.tart.destroy("xr-1")
        #expect(exited.isFired)
        #expect(try await rig.tart.list().isEmpty)

        let argv = try rig.directory.read("argv").split(separator: "\n")
        let run = try #require(argv.first { $0.hasPrefix("run ") })
        for flag in ["--no-graphics", "--no-audio", "--no-clipboard", "--no-usb-accessories"] {
            #expect(run.contains(flag))
        }
        #expect(run.contains("--net-softnet-block=in 0.0.0.0/0,out @host"))
        #expect(!run.contains("--dir") && !run.contains("--rosetta"))
    }

    @Test func givesTheRegistryLoginOnlyToTheDownload() async throws {
        let rig = try TartRig()
        try await rig.tart.clone("ghcr.io/me/vm", to: "a")
        let env = try rig.directory.read("env")
        #expect(env.contains("TART_REGISTRY_HOSTNAME=ghcr.io\n"))
        #expect(env.contains("TART_REGISTRY_USERNAME=me\n"))
        #expect(env.contains("TART_REGISTRY_PASSWORD=pw\n"))
        #expect(try !rig.directory.read("argv").contains("pw"))
        try await rig.tart.clone("a", to: "b")
        #expect(try !rig.directory.read("env").contains("TART_REGISTRY"))
        _ = try await rig.tart.execute("b", "true", [], .none)
        #expect(try !rig.directory.read("env").contains("TART_REGISTRY"))
    }

    @Test func changesTheDiskOnlyWhenItIsSet() async throws {
        let rig = try TartRig()
        try await rig.tart.resize("a", cpus: 2, memoryMB: 4096, diskGB: nil)
        try await rig.tart.resize("b", cpus: 2, memoryMB: 4096, diskGB: 50)
        #expect(
            try rig.directory.read("argv") == """
                set a --cpu 2 --memory 4096
                set b --cpu 2 --memory 4096 --disk-size 50

                """)
    }

    @Test func readsTheDownloadProgress() {
        var progress = DownloadProgress()
        func read(_ line: String) -> Snapshot.Download? {
            progress.read(line)
            return progress.current
        }
        #expect(read("7%") == nil)
        #expect(read("pulling disk (25.3 GB compressed)...")?.percent == 0)
        #expect(read("42%") == .init(percent: 42, gigabytes: "25.3"))
        #expect(read("999%")?.percent == 100)
        #expect(read("another line 5%")?.percent == 100)
        #expect(read("pulling NVRAM...") == nil)
    }

    @Test func showsTheWindowAndSharesOnlyOnRequest() async throws {
        let rig = try TartRig(showWindow: true)
        try await rig.tart.clone("base", to: "xr-1")
        _ = try rig.tart.start("xr-1", sharing: "/a b", rosetta: true)
        try await eventually { (try? rig.directory.read("pid")) != nil }
        try await rig.tart.destroy("xr-1")
        let argv = try rig.directory.read("argv")
        #expect(!argv.contains("--no-graphics") && argv.contains("--no-clipboard"))
        #expect(argv.contains("--dir=xrunner:/a b:ro --rosetta=rosetta "))
    }

    @Test func killsAVMThatIgnoresStop() async throws {
        let rig = try TartRig()
        try rig.directory.write("ignore-stop", "")
        try await rig.tart.clone("base", to: "xr-1")
        let exited = try rig.tart.start("xr-1", rosetta: false)
        try await rig.tart.destroy("xr-1")
        #expect(exited.isFired)
    }

    @Test func reportsAVMThatSurvivesDelete() async throws {
        let rig = try TartRig()
        try await rig.tart.clone("base", to: "xr-1")
        try rig.directory.write("no-delete", "")
        #expect(await failure { try await rig.tart.destroy("xr-1") }.contains("busy"))
    }

    @Test func sendsSecretsOnlyOnStdin() async throws {
        let rig = try TartRig()
        let secret = String(repeating: "s3cret", count: 20_000)
        let output = try await rig.tart.execute("xr-1", "script", [], .secret(Secret(secret)))
        #expect(output == "hello")
        #expect(try rig.directory.read("stdin") == secret)
        #expect(try !rig.directory.read("argv").contains("s3cret"))
        #expect(try !rig.directory.read("env").contains("s3cret"))
    }

    @Test func hidesTheHostEnvironment() async throws {
        setenv("XRUNNER_TEST_LEAK", "1", 1)
        let rig = try TartRig()
        _ = try await rig.tart.list()
        let env = try rig.directory.read("env")
        #expect(!env.contains("XRUNNER_TEST_LEAK"))
        #expect(env.contains("TART_NO_AUTO_PRUNE=1"))
    }

    @Test func removesOnlyLeftoversWithAKnownPrefix() async throws {
        let rig = try TartRig()
        for name in ["xr-1", "bake-1", "image-1"] {
            try await rig.tart.clone("base", to: name)
        }
        try await rig.tart.destroyLeftovers(["xr-", "bake-"])
        #expect(try await rig.tart.list() == ["image-1"])
    }

    @Test func cancellationKillsAHungCommand() async throws {
        let rig = try TartRig()
        try rig.directory.write("hang", "")
        let task = Task { try await rig.tart.execute("xr-1", "script", [], .none) }
        try await eventually { (try? rig.directory.read("hung"))?.hasSuffix("\n") == true }
        let text = try rig.directory.read("hung").trimmingCharacters(in: .newlines)
        let pid = try #require(pid_t(text))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(kill(pid, 0) != 0)
    }

    @Test func parallelChildrenDoNotShareDescriptors() async throws {
        let environment = ["PATH": "/bin:/usr/bin"]
        let first = try Child("/bin/cat", [], environment: environment, stdin: .pipe)
        let second = try Child("/bin/cat", [], environment: environment, stdin: .pipe)
        let input = try #require(first.stdin)
        #expect(writeAll(input, Array("hi".utf8)))
        close(input)
        #expect(try await collect(first) == Data("hi".utf8))
        second.killGroup()
        #expect(await second.wait() == .signal(SIGKILL))

        #expect(dup2(STDERR_FILENO, 200) == 200)
        defer { close(200) }
        let files = try Child("/bin/ls", ["/dev/fd"], environment: environment)
        let listed = String(decoding: try await collect(files), as: UTF8.self)
        #expect(listed.contains("2\n") && !listed.contains("200"))
    }

    @Test func aMissingProgramIsAnError() {
        #expect(
            message { try Child("/no/such/program", [], environment: [:]) }
                .contains("No such file"))
    }

    @Test func limitsGuestOutput() {
        var log = OutputLog("exec")
        log.push([UInt8](repeating: 0x78, count: 1 << 20))
        #expect(log.line.count == OutputLog.maxLine)
        #expect(log.tail.count == OutputLog.maxTail)
        for _ in 0..<2000 { log.push([UInt8](repeating: 0x79, count: 600) + [0x0A]) }
        #expect(log.logged <= OutputLog.maxLogged + OutputLog.maxLine)
    }
}
