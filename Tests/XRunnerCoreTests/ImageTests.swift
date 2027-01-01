import CryptoKit
import Foundation
import Testing

@testable import XRunnerCore

let runnerHash = hex(SHA256.hash(data: Data("runner".utf8)))

private func setup() throws -> (TemporaryDirectory, ImageSpec) {
    let directory = try TemporaryDirectory()
    var spec = try ImageSpec(Config.parse(example))
    spec.runnerSHA256 = runnerHash
    try directory.write("\(runnerHash).tar.gz", "runner")
    return (directory, spec)
}

extension ImageSpec {
    fileprivate init(_ config: Config) throws { try self.init(config, config.pools[0]) }
}

private func ensureImage(
    _ vms: FakeVMs, _ spec: ImageSpec, _ directory: TemporaryDirectory
) async throws -> String {
    try await ensureImages(vms, [spec], cache: directory.path)[0]
}

@Suite struct ImageTests {
    @Test func bakesOnceAndReplacesOldImages() async throws {
        var (directory, spec) = try setup()
        let vms = FakeVMs()
        let first = try await ensureImage(vms, spec, directory)
        #expect(try await ensureImage(vms, spec, directory) == first)
        #expect(vms.called("clone") == 1)
        spec.scripts.append(.init(name: "a.sh", content: "true"))
        let second = try await ensureImage(vms, spec, directory)
        #expect(first != second)
        #expect(vms.names == [second])
    }

    @Test func keepsOnlyTheFilesOfTheCurrentImage() async throws {
        let (directory, spec) = try setup()
        let vms = FakeVMs()
        for _ in 0..<2 {
            try await vms.clone("base", to: "image-old")
            for name in ["old.tar.gz", "new.tar.gz.partial", "share"] {
                try directory.write(name, "x")
            }
            _ = try await ensureImage(vms, spec, directory)
            #expect(
                try FileManager.default.contentsOfDirectory(atPath: directory.path)
                    == ["\(runnerHash).tar.gz"])
        }
        #expect(vms.names.count == 1 && vms.called("destroy image-old") == 2)
        #expect(vms.called("removeDownloads except \(spec.base)") == 2)
    }

    @Test func buildsAndKeepsOneImageForEachGuest() async throws {
        let (directory, mac) = try setup()
        var config = try Config.parse(withLinux)
        config.linux?.runnerSHA256 = runnerHash
        try directory.write("a.sh", "own")
        config.linux?.bakeScripts = directory.path
        let linux = try ImageSpec(config, config.pools[1])
        #expect(
            linux.scripts.map(\.name)
                == ["Linux setup", "Rosetta setup", "a.sh", "machine ID reset"])
        #expect(linux.runnerURL.contains("actions-runner-linux-arm64-"))
        let vms = FakeVMs()
        let both = try await ensureImages(vms, [mac, linux], cache: directory.path)
        #expect(vms.names == both.sorted() && Set(both).count == 2)
        #expect(vms.calls.contains { $0.hasPrefix("resize") && $0.hasSuffix(" 4 4096 50") })
        #expect(vms.called("removeDownloads except \(mac.base) \(linux.base)") == 1)
        #expect(try await ensureImage(vms, mac, directory) == both[0])
        #expect(vms.names == [both[0]])
    }

    @Test func rosettaChangesTheImageAndTheBakeVM() async throws {
        let (directory, _) = try setup()
        var config = try Config.parse(withLinux)
        config.linux?.runnerSHA256 = runnerHash
        let spec = try ImageSpec(config, config.pools[1])
        config.linux?.rosetta = false
        let plain = try ImageSpec(config, config.pools[1])
        #expect(plain.scripts.map(\.name) == ["Linux setup", "machine ID reset"])
        #expect(try spec.id() != plain.id())
        let vms = FakeVMs()
        _ = try await ensureImage(vms, spec, directory)
        #expect(vms.calls.contains { $0.hasPrefix("start bake-") && $0.hasSuffix(" rosetta") })
    }

    @Test func rosettaMustBeInstalled() throws {
        try Doctor.checkRosetta(.installed)
        #expect(
            message { try Doctor.checkRosetta(.notInstalled) }.contains("--install-rosetta"))
        #expect(message { try Doctor.checkRosetta(.notSupported) }.contains("not support"))
    }

    @Test func copiesTheRunnerInSmallParts() async throws {
        var (directory, spec) = try setup()
        let archive = [UInt8](repeating: 7, count: 20 << 20)
        spec.runnerSHA256 = hex(SHA256.hash(data: archive))
        let path = directory.file("\(spec.runnerSHA256).tar.gz")
        try Data(archive).write(to: URL(filePath: path))
        let vms = FakeVMs()
        _ = try await ensureImage(vms, spec, directory)
        let parts = vms.state.withLock { $0.received }
        #expect(parts.map(\.count) == [8 << 20, 8 << 20, 4 << 20])
        #expect(Array(parts.joined()) == archive)
    }

    @Test func copiesXcodeAndBakesAgainAfterAnUpdate() async throws {
        let (directory, _) = try setup()
        var config = try Config.parse(example)
        config.runner.sha256 = runnerHash
        config.vm.xcode = directory.file("Xcode.app")
        #expect(message { try ImageSpec(config) }.contains("is not Xcode"))
        try SecureFile.privateDirectory(directory.file("Xcode.app/Contents"))
        func update(_ build: String) throws {
            let info = ["ProductBuildVersion": build] as NSDictionary
            try info.write(to: URL(filePath: directory.file("Xcode.app/Contents/version.plist")))
        }
        try update("27B52")
        let vms = FakeVMs()
        let first = try await ensureImage(vms, ImageSpec(config), directory)
        #expect(vms.called("exec") == 4)
        #expect(vms.calls.contains { $0.hasSuffix("sharing \(directory.path)/share") })
        #expect(!FileManager.default.fileExists(atPath: directory.file("share")))
        #expect(try await ensureImage(vms, ImageSpec(config), directory) == first)
        try update("27C1")
        #expect(try await ensureImage(vms, ImageSpec(config), directory) != first)
        config.vm.xcode = "Xcode.app"
        #expect(message { try config.validate() }.contains("vm.xcode"))
    }

    @Test func theImageIDIsStable() throws {
        let id = try ImageSpec(Config.parse(example)).id()
        #expect(id == "6583de16b76824bf")
    }

    @Test func failedBakeLeavesNoImage() async throws {
        let (directory, spec) = try setup()
        let vms = FakeVMs()
        vms.set { $0.failExecute = true }
        #expect(
            await failure { try await ensureImage(vms, spec, directory) }
                .contains("bake image: install runner: exit 1"))
        #expect(vms.names.isEmpty)
    }

    @Test func rejectsAChangedArchive() async throws {
        let (directory, spec) = try setup()
        try directory.write("\(runnerHash).tar.gz", "changed")
        let vms = FakeVMs()
        #expect(
            await failure { try await ensureImage(vms, spec, directory) }
                .contains("pinned"))
        #expect(vms.called("clone") == 0)
    }

    @Test func readsBakeScriptsInOrder() throws {
        let directory = try TemporaryDirectory()
        for name in ["b.sh", "a.sh", "notes.txt"] { try directory.write(name, name) }
        var config = try Config.parse(example)
        config.vm.bakeScripts = directory.path
        #expect(try ImageSpec(config).scripts.map(\.content) == ["a.sh", "b.sh"])
        try directory.write("a.sh", "x", mode: 0o666)
        #expect(throws: Failure.self) { try ImageSpec(config) }
    }

    @Test func verifiesDownloadsAndFollowsRedirects() async throws {
        let server = try WebServer()
        server.on("GET", "/start", .init(status: 302, headers: ["Location": "/file"]))
        server.on("GET", "/file", .init(body: Data("runner".utf8)))
        let directory = try TemporaryDirectory()
        let http = HTTP(httpsOnly: false)
        func fetch(_ path: String, _ hash: String) async throws -> String {
            try await fetchRunner(
                server.url + path, sha256: hash, cache: directory.path, http: http)
        }
        _ = try await fetch("/start", runnerHash)
        let zeros = String(repeating: "0", count: 64)
        #expect(await failure { try await fetch("/file", zeros) }.contains("pins"))
        #expect(await failure { try await fetch("/missing", zeros) }.contains("404"))
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: directory.path)
                == ["\(runnerHash).tar.gz"])
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["XRUNNER_DOWNLOAD"] != nil))
    func downloadsThePinnedRunners() async throws {
        let directory = try TemporaryDirectory()
        var config = try Config.parse(withLinux)
        for pool in config.pools {
            let spec = try ImageSpec(config, pool)
            _ = try await fetchRunner(
                spec.runnerURL, sha256: spec.runnerSHA256, cache: directory.path, http: HTTP())
        }
    }

    @Test func parsesVersions() {
        #expect(Doctor.parseVersion("2.43.0\n") == [2, 43, 0])
        #expect(Doctor.parseVersion("softnet 0.26.0-816f07a") == [0, 26, 0])
        #expect(Doctor.parseVersion("26.7") == [26, 7, 0])
        #expect(Doctor.parseVersion("softnet unknown-unknown") == nil)
        #expect(Doctor.parseVersion("1..2") == nil)
    }

    @Test func rejectsSoftnetWithoutSetuid() {
        #expect(message { try Doctor.checkSetuid("/bin/ls") }.contains("root rights"))
    }
}
