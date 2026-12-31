import Foundation
import Synchronization
import Testing

@testable import XRunnerCore

final class MemoryStore: SecretStore {
    let items: Mutex<[String: String]>

    init(_ items: [String: String] = [:]) { self.items = Mutex(items) }

    var all: [String: String] { items.withLock { $0 } }
    func read(_ name: String) throws -> String { try all[name].orThrow("\(name): missing") }
    func write(_ name: String, _ value: String) throws { items.withLock { $0[name] = value } }
    func delete(_ name: String) throws { items.withLock { $0[name] = nil } }
    func names() throws -> [String] { Array(all.keys) }
}

@Suite struct SaveTests {
    private let directory: TemporaryDirectory
    private let store = MemoryStore()
    private var path: String { directory.file("config.json") }

    init() throws { directory = try TemporaryDirectory() }

    private func config() throws -> Config {
        var config = try Config.parse(example)
        config.stateDirectory = directory.file("state")
        config.github = .init()
        config.github.urls = ["me/one", "you/two"].map { "https://github.com/\($0)" }
        return config
    }

    private func save(_ config: Config, _ secrets: SaveRequest.Secrets = .init()) async throws {
        try await SaveRequest(config, secrets).save(to: path, store: store) { image, login in
            image.contains("@")
                ? image
                : "\(image)-\(try login()?.token.reveal() ?? "none")@sha256:"
                    + String(repeating: "a", count: 64)
        }
    }

    private func exists(_ name: String) -> Bool {
        FileManager.default.fileExists(atPath: directory.file(name))
    }

    @Test func savesAllSecretsOrNone() async throws {
        var new = SaveRequest.Secrets()
        new.token = "github_pat_shared"
        new.tokens = ["You/two": "wrong"]
        #expect(await failure { try await save(config(), new) }.contains("You/two"))
        #expect(store.all.isEmpty && !exists("config.json"))

        new.tokens = ["You/two": " github_pat_own "]
        try await save(config(), new)
        #expect(
            store.all == [
                "github token": "github_pat_shared", "github token you/two": "github_pat_own",
            ])
        #expect(try !directory.read("config.json").contains("github_pat"))
        var saved = try Config.load(path)
        let auth = try saved.github.auth(for: saved.github.targets()[1])
        #expect(auth == .token(.keychain("github token you/two")))

        saved.github.urls.removeLast()
        try await save(saved)
        #expect(store.all == ["github token": "github_pat_shared"])
    }

    @Test func movesTheFilesOfTheAppToTheKeychain() async throws {
        try SecureFile.privateDirectory(directory.file("tokens/you"))
        try directory.write("token", "github_pat_a\n")
        try directory.write("tokens/you/two", "github_pat_b\n")
        var config = try config()
        config.github.tokenFile = directory.file("token")
        config.github.tokenFiles = ["you/two": directory.file("tokens/you/two")]
        #expect(config.hasSecretFiles(for: path))
        try SecureFile.privateDirectory(directory.file("state"))
        let running = try lock(directory.file("state"))
        try await save(config)
        #expect(
            store.all == [
                "github token": "github_pat_a", "github token you/two": "github_pat_b",
            ])
        #expect(exists("token") && exists("tokens/you/two"))
        close(running)
        let saved = try Config.load(path)
        #expect(!saved.hasSecretFiles(for: path))
        removeUnusedSecrets(saved, path, store)
        #expect(!exists("token") && !exists("tokens/you/two"))
        #expect(store.all.count == 2)
    }

    @Test func keepsOtherFiles() async throws {
        try directory.write("mine", "github_pat_a\n")
        var config = try config()
        config.github.urls.removeLast()
        config.github.tokenFile = directory.file("mine")
        try await save(config)
        #expect(try Config.load(path).github.tokenFile == directory.file("mine"))
        #expect(exists("mine") && store.all.isEmpty)
    }

    @Test func usesTheLoginOfAPrivateRegistry() async throws {
        var config = try config()
        config.github.urls.removeLast()
        config.vm.baseImage = "ghcr.io/me/vm"
        config.registries = ["ghcr.io": .init(), "old.example.com": .init()]
        var new = SaveRequest.Secrets()
        new.token = "github_pat_a"
        #expect(
            await failure { try await save(config, new) }.contains(
                "vm.base_image: enter the user name"))
        config.registries["ghcr.io"]?.username = "me"
        #expect(
            await failure { try await save(config, new) }.contains("vm.base_image: enter the token")
        )
        #expect(store.all.isEmpty)
        new.registryTokens = ["ghcr.io": "ghp_x\n"]
        try await save(config, new)
        var saved = try Config.load(path)
        #expect(saved.vm.baseImage.hasPrefix("ghcr.io/me/vm-ghp_x@"))
        #expect(saved.registries.keys.sorted() == ["ghcr.io"])
        let login = try #require(try saved.registryLogin(for: saved.vm.baseImage, store.read))
        #expect(login.username == "me" && login.token.reveal() == "ghp_x")
        #expect(try saved.registryLogin(for: "image-1", store.read) == nil)

        saved.vm.enabled = false
        saved.linux = Config.Linux()
        saved.linux?.baseImage = "example.com/linux@sha256:" + String(repeating: "b", count: 64)
        try await save(saved)
        #expect(try Config.load(path).registries.keys.sorted() == ["ghcr.io"])

        saved.registries = [:]
        try await save(saved)
        #expect(store.all == ["github token": "github_pat_a"])
    }
}
