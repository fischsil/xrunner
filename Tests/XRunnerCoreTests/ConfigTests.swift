import Foundation
import Testing

@testable import XRunnerCore

let example: String = {
    let root = URL(filePath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    return (try? String(contentsOf: root.appending(path: "config.example.json"), encoding: .utf8))
        ?? ""
}()

final class TemporaryDirectory: Sendable {
    let path: String

    init() throws {
        path = NSTemporaryDirectory() + "xrunner-test-" + UUID().uuidString
        try SecureFile.privateDirectory(path)
    }

    deinit { try? FileManager.default.removeItem(atPath: path) }

    func file(_ name: String) -> String { path + "/" + name }

    func read(_ name: String) throws -> String {
        try String(contentsOfFile: file(name), encoding: .utf8)
    }

    func write(_ name: String, _ text: String, mode: Int = 0o600) throws {
        try text.write(toFile: file(name), atomically: false, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: file(name))
    }
}

func message(_ body: () throws -> Any) -> String {
    do {
        _ = try body()
        return ""
    } catch { return "\(error)" }
}

@Test func exampleIsValidAndMatchesTheDefaults() throws {
    let config = try Config.parse(example)
    #expect(config.runner == Config.Runner())
    #expect(config.vm == Config.VM())
    #expect(try config.github.targets()[0].owner == "your-org")
}

let withLinux = example.replacingOccurrences(
    of: "\"network\":", with: "\"linux\": {}, \"network\":")

@Test func linuxIsOffUntilTheConfigHasIt() throws {
    #expect(try Config.parse(example).pools.map(\.guest) == [.macOS])
    let config = try Config.parse(withLinux)
    #expect(config.linux == Config.Linux())
    #expect(config.pools.map(\.label) == ["mac-vm", "linux-vm"])
    #expect(config.pools.map(\.max) == [1, 2])
    #expect(config.repositories.map(\.name) == ["your-org (mac-vm)", "your-org (linux-vm)"])
    #expect(try Config.parse(example).repositories.map(\.name) == ["your-org"])
}

@Test func rejectsAnInvalidLinuxSection() throws {
    func problem(_ change: (inout Config.Linux) -> Void) throws -> String {
        var linux = Config.Linux()
        change(&linux)
        var config = try Config.parse(example)
        config.linux = linux
        return message { try config.validate() }
    }
    #expect(try problem { _ in }.isEmpty)
    #expect(try problem { $0.name = "Mac-VM" }.contains("linux.name: must differ"))
    #expect(try problem { $0.name = "a b" }.contains("linux.name"))
    #expect(try problem { $0.baseImage = "ghcr.io/a:latest" }.contains("linux.base_image"))
    #expect(try problem { $0.runnerSHA256 = "x" }.contains("linux.runner_sha256"))
    #expect(try problem { $0.memoryMB = 1024 }.contains("linux.memory_mb"))
    #expect(try problem { $0.diskGB = 10 }.contains("linux.disk_gb"))
    #expect(try problem { $0.max = 17 }.contains("linux.max"))
    #expect(try problem { $0.warm = 3 }.contains("linux.warm"))
    let typo = withLinux.replacingOccurrences(of: "{}", with: #"{"cpu": 2}"#)
    #expect(message { try Config.parse(typo) }.contains("linux.cpu: unknown setting"))
}

@Test func onlyANewOrChangedImageIsBuilt() throws {
    let old = try Config.parse(example)
    var next = old
    next.linux = Config.Linux()
    #expect(next.needsNewImage(after: old))
    #expect(!old.needsNewImage(after: next))
    var other = next
    other.linux?.max = 4
    other.linux?.name = "ubuntu"
    #expect(!other.needsNewImage(after: next))
    other.linux?.diskGB = 80
    #expect(other.needsNewImage(after: next))
}

@Test func savesEverySetting() throws {
    var config = try Config.parse(example)
    config.debug = true
    config.stateDirectory = "/s"
    config.vm.max = 2
    config.vm.warm = 1
    config.vm.idleTimeoutMinutes = 7
    config.vm.bakeScripts = "/bake"
    var linux = Config.Linux()
    linux.name = "ubuntu"
    linux.runnerSHA256 = String(repeating: "a", count: 64)
    linux.bakeScripts = "/linux"
    linux.cpus = 2
    linux.memoryMB = 2048
    linux.diskGB = 80
    linux.max = 5
    linux.warm = 1
    config.linux = linux
    config.network = .init()
    config.network.allow = ["10.1.0.0/16"]
    config.network.blockInternet = true
    config.tools.tart = "/a/tart"
    let directory = try TemporaryDirectory()
    let path = directory.file("new/config.json")
    try config.save(path)
    #expect(try Config.load(path) == config)
    #expect(try SecureFile.read(path, .ownerOnly, limit: 1 << 20).contains("\"/a/tart\""))
}

@Test func anInvalidConfigIsNotSaved() throws {
    let directory = try TemporaryDirectory()
    #expect(throws: Failure.self) { try Config().save(directory.file("config.json")) }
    #expect(!FileManager.default.fileExists(atPath: directory.file("config.json")))
}

private func several(_ names: String...) throws -> Config {
    var config = try Config.parse(example)
    config.github.urls = names.map { "https://github.com/\($0)" }
    config.github.runnerGroup = nil
    config.github.allowedRepositories = []
    return config
}

@Test func savesSeveralRepositories() throws {
    let directory = try TemporaryDirectory()
    let path = directory.file("config.json")
    let config = try several("me/one", "Me/two")
    try config.save(path)
    #expect(try Config.load(path) == config)
    #expect(try config.github.targets().map(\.name) == ["me/one", "Me/two"])
    try several("me/one").save(path)
    #expect(try directory.read("config.json").contains("\"url\" : \"https://github.com/me/one\""))
}

@Test func normalizesOnlyWhatTheURLsForbid() throws {
    var config = try Config.parse(example)
    config.vm.warm = 1
    config.linux = Config.Linux()
    config.linux?.warm = 1
    #expect(config.normalized() == config)
    config.github.urls = ["https://github.com/me/one"]
    var next = config.normalized()
    #expect(next.github.runnerGroup == nil && next.github.allowedRepositories.isEmpty)
    #expect(next.vm.warm == 1)
    config.github.urls.append("https://github.com/me/two")
    next = config.normalized()
    #expect(next.vm.warm == 0 && next.linux?.warm == 0)
    try next.validate()
}

@Test func rejectsUnsafeRepositoryLists() throws {
    #expect(message { try several().validate() }.contains("must not be empty"))
    #expect(message { try several("me/one", "me").validate() }.contains("point to repositories"))
    #expect(message { try several("me/one", "you/two").validate() }.contains("same owner"))
    #expect(message { try several("me/one", "Me/ONE").validate() }.contains("twice"))
    var config = try several("me/one", "me/two")
    config.vm.warm = 1
    #expect(message { try config.validate() }.contains("vm.warm"))
    config.vm.warm = 0
    config.linux = Config.Linux()
    config.linux?.warm = 1
    #expect(message { try config.validate() }.contains("linux.warm"))
    config.linux = nil
    config.github.allowedRepositories = ["me/one"]
    #expect(message { try config.validate() }.contains("must contain me/two"))
    config.github.allowedRepositories = ["me/one", "me/TWO"]
    try config.validate()
    config.github.urls[1] = "https://git.example.com/me/two"
    #expect(message { try config.validate() }.contains("same server"))
    let both = example.replacingOccurrences(of: "\"url\":", with: "\"urls\": [], \"url\":")
    #expect(message { try Config.parse(both) }.contains("either url or urls"))
}

private func withTokens(_ names: String...) throws -> Config {
    var config = try several("me/one", "you/two")
    config.github.appClientID = nil
    config.github.installationID = nil
    config.github.privateKeyFile = nil
    config.github.tokenFile = "/shared"
    for name in names { config.github.tokenFiles[name] = "/\(name)" }
    return config
}

@Test func aRepositoryCanHaveItsOwnToken() throws {
    var config = try withTokens("You/two")
    try config.validate()
    let targets = try config.github.targets()
    #expect(try config.github.auth(for: targets[0]) == .token(file: "/shared"))
    #expect(try config.github.auth(for: targets[1]) == .token(file: "/You/two"))
    let directory = try TemporaryDirectory()
    try config.save(directory.file("config.json"))
    #expect(try Config.load(directory.file("config.json")) == config)

    config.github.tokenFile = nil
    #expect(message { try config.validate() }.contains("me/one has no token"))
    config.github.urls.removeLast()
    #expect(config.normalized().github.tokenFiles.isEmpty)
    #expect(message { try withTokens().validate() }.contains("same owner"))
    #expect(message { try withTokens("you/two", "x/y").validate() }.contains("not in the"))
    #expect(message { try withTokens("you/two", "You/two").validate() }.contains("twice"))
    config = try withTokens("you/two")
    config.github.tokenFiles["you/two"] = "relative"
    #expect(message { try config.validate() }.contains("absolute"))
    config = try several("me/one", "me/two")
    config.github.tokenFiles["me/two"] = "/t"
    #expect(message { try config.validate() }.contains("either"))
}

@Test func savesAllTokensOrNone() throws {
    let directory = try TemporaryDirectory()
    let path = directory.file("config.json")
    var new = NewCredentials()
    new.token = "github_pat_shared"
    new.tokens = ["You/two": "wrong"]
    let config = try withTokens()
    #expect(message { try new.save(config, to: path) }.contains("You/two"))
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)

    new.tokens = ["You/two": " github_pat_own "]
    try new.save(config, to: path)
    var saved = try Config.load(path)
    let file = try #require(try saved.github.ownTokenFile(for: saved.github.targets()[1]))
    #expect(try Credentials.readToken(file).reveal() == "github_pat_own")
    #expect(try directory.read("token") == "github_pat_shared\n")

    NewCredentials.removeUnusedTokens(saved, in: directory.path)
    #expect(FileManager.default.fileExists(atPath: file))
    saved.github.tokenFiles = [:]
    NewCredentials.removeUnusedTokens(saved, in: directory.path)
    #expect(!FileManager.default.fileExists(atPath: file))
    #expect(try directory.read("token") == "github_pat_shared\n")
}

@Test(arguments: [
    ("me/app", "https://github.com/me/app"),
    (" github.com/me/app.git ", "https://github.com/me/app"),
    ("https://git.example.com/me/app/", "https://git.example.com/me/app"),
    ("my-org", "https://github.com/my-org"),
])
func readsATypedRepository(text: String, url: String) throws {
    #expect(try Config.GitHub.target(typed: text).url == url)
}

@Test func prefillsTheTokenForm() throws {
    func form(_ text: String) throws -> String {
        try #require(try Config.GitHub.target(typed: text).tokenForm).absoluteString
    }
    let url = try form("me/app")
    #expect(url.hasPrefix("https://github.com/settings/personal-access-tokens/new?name=xrunner"))
    #expect(url.contains("target_name=me&") && url.hasSuffix("&administration=write"))
    #expect(try form("my-org").hasSuffix("&organization_self_hosted_runners=write"))
    #expect(throws: Failure.self) { try Config.GitHub.target(typed: "a b/c") }
}

@Test func acceptsATokenFile() throws {
    var config = try Config.parse(example)
    config.github.appClientID = nil
    config.github.installationID = nil
    config.github.privateKeyFile = nil
    config.github.tokenFile = "/t"
    try config.validate()
    #expect(try config.github.auth(for: config.github.targets()[0]) == .token(file: "/t"))
    config.github.tokenFile = "relative"
    #expect(throws: Failure.self) { try config.validate() }
}

@Test(arguments: [
    ("https://github.com/your-org", "http://github.com/your-org", "https"),
    ("https://github.com/your-org", "https://u:p@github.com/your-org", "https"),
    ("https://github.com/your-org", "https://github.com/your-org?x=1", "https"),
    ("https://github.com/your-org", "https://github.com/enterprises/x", "organization"),
    ("https://github.com/your-org", "https://github.com/..%2fx", "organization"),
    ("https://github.com/your-org", "https://github.com/../x", "organization"),
    ("\"installation_id\": 12345678,", "", "set either token_file"),
    ("\"installation_id\": 12345678", "\"installation_id\": 1, \"token_file\": \"/t\"", "either"),
    ("\"runner_group\": \"macos\",", "", "runner_group"),
    ("\"macos\"", "\"Default\"", "allow_default_group"),
    ("\"runner_group\"", "\"token\": \"x\", \"runner_group\"", "github.token: unknown setting"),
    ("\"name\": \"mac-vm\"", "\"name\": \"mac-vm\", \"x\": 1", "runner.x: unknown setting"),
    ("\"name\": \"mac-vm\"", "\"name\": \"-x\"", "runner.name"),
    ("\"name\": \"mac-vm\",", "", "runner.name: is missing"),
    ("macos-tahoe-base@sha256:", "macos-tahoe-base:latest#", "pinned"),
    ("\"max\": 1", "\"max\": 3", "vm.max"),
    ("\"max\": 1", "\"max\": 1, \"warm\": 2", "vm.warm"),
    ("\"max\": 1", "\"max\": 1, \"warm\": -1", "vm.warm"),
    ("\"max\": 1", "\"max\": \"1\"", "vm.max"),
    ("\"allow\": []", "\"allow\": [\"0.0.0.0/0\"]", "wider"),
    ("\"allow\": []", "\"allow\": [\"10.0.0.1/8\"]", "host bits"),
    ("\"allow\": []", "\"allow\": [\"10.0.0.0/8,out 0.0.0.0/0\"]", "not an IPv4 network"),
    ("\"allow\": []", "\"block_internet\": true", "block_internet"),
    ("\"allow\": []", "\"block_internets\": true", "unknown setting"),
    ("your-org/app", "other/app", "allowed_repositories"),
])
func rejectsUnsafeSettings(from: String, to: String, want: String) {
    #expect(example.contains(from))
    let error = message { try Config.parse(example.replacingOccurrences(of: from, with: to)) }
    #expect(error.contains(want), "\(error)")
}

@Test func rejectsOpenModesLinksAndLargeFiles() throws {
    let directory = try TemporaryDirectory()
    let path = directory.file("key")
    for (mode, access, valid) in [
        (0o600, SecureFile.Access.ownerOnly, true), (0o640, .ownerOnly, false),
        (0o604, .ownerOnly, false), (0o644, .ownerWrites, true), (0o664, .ownerWrites, false),
    ] {
        try directory.write("key", "secret", mode: mode)
        #expect((try? SecureFile.read(path, access, limit: 100) != "") == (valid ? true : nil))
    }
    try directory.write("key", "secret")
    #expect(throws: Failure.self) { try SecureFile.read(path, .ownerOnly, limit: 3) }
    try FileManager.default.createSymbolicLink(
        atPath: directory.file("link"), withDestinationPath: path)
    #expect(
        message { try SecureFile.read(directory.file("link"), .ownerOnly, limit: 9) }
            .contains("symbolic link"))
    #expect(throws: Failure.self) { try SecureFile.read(directory.path, .ownerOnly, limit: 9) }
}

@Test func replacesAFileWithAPrivateOne() throws {
    let directory = try TemporaryDirectory()
    try directory.write("token", "old", mode: 0o644)
    try SecureFile.replace(directory.file("token"), "new")
    #expect(try SecureFile.read(directory.file("token"), .ownerOnly, limit: 9) == "new")
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["token"])
}

@Test func blocksTheHostAndInboundTraffic() throws {
    var network = Config.Network()
    network.allow = ["10.1.0.0/16"]
    let host = try #require(IPv4("192.168.1.5"))
    #expect(
        softnetArguments(network, host: [host]) == [
            "--net-softnet",
            "--net-softnet-allow=out proto udp @host port 53,out proto tcp @host port 53,out 10.1.0.0/16",
            "--net-softnet-block=in 0.0.0.0/0,out @host,out 224.0.0.0/4,out 192.168.1.5/32",
        ])
    network.blockInternet = true
    #expect(softnetArguments(network, host: [])[2].contains("out 0.0.0.0/0"))
}

@Test func findsTheHostAddresses() throws {
    #expect(try !hostAddresses().contains { $0.description.hasPrefix("127.") })
}

@Test func cleansUntrustedText() {
    #expect(printable("a\u{1b}[31mb\u{202e}\u{7}\nc é") == "a[31mb c é")
}

@Test func secretsAreNotPrinted() {
    let secret = Secret("s3cret")
    var dumped = ""
    dump(secret, to: &dumped)
    #expect(!"\(secret) \(String(reflecting: secret)) \([secret]) \(dumped)".contains("s3cret"))
}

@Test func latchWakesEveryWaiterAndHonoursCancellation() async throws {
    let latch = Latch()
    let waiting = Task { try await latch.wait() }
    let cancelled = Task { try await latch.wait() }
    cancelled.cancel()
    await #expect(throws: CancellationError.self) { try await cancelled.value }
    latch.fire()
    try await waiting.value
    try await latch.wait()
}
