import Foundation

/// The app sends this to the engine, which stores the secrets.
public struct SaveRequest: Codable, Sendable {
    public struct Secrets: Codable, Equatable, Sendable {
        public var token = ""
        public var key: String?
        public var tokens: [String: String] = [:]
        public var registryTokens: [String: String] = [:]

        public init() {}
    }

    var config: Config
    var secrets: Secrets

    public init(_ config: Config, _ secrets: Secrets) {
        self.config = config
        self.secrets = secrets
    }

    public func save(to path: String) async throws {
        try await save(to: path, store: Keychain(configPath: path)) {
            try await pinnedImage($0, login: $1)
        }
    }

    /// Writes nothing if one of the values is not valid.
    func save(
        to path: String, store: any SecretStore,
        pin: (String, RegistryLogin?) async throws -> String
    ) async throws {
        let (next, new) = try collect(ManagedFiles(path))
        var config = next.normalized()
        try config.checkRegistries()
        let saved = Set(try store.names())
        for name in config.keychainNames where new[name] == nil {
            try require(saved.contains(name), "\(name): is missing, enter it in Settings")
        }
        let overlay = Overlay(new: new, store: store)
        config = try await config.pinningImages {
            try await pin($0, try config.registryLogin(for: $0, overlay))
        }
        try config.validate()
        for (name, value) in new where config.keychainNames.contains(name) {
            try store.write(name, value)
        }
        try config.save(path)
        removeUnusedSecrets(config, path, store)
    }

    private func collect(_ files: ManagedFiles) throws -> (Config, [String: String]) {
        var config = config
        var new: [String: String] = [:]
        func token(_ typed: String, _ setting: String?, _ name: String) throws -> String? {
            if !typed.isEmpty {
                new[name] = try Credentials.parseToken(typed).reveal()
            } else if let setting, files.contains(setting) {
                new[name] = try Credentials.readToken(.file(setting), files.noStore).reveal()
            } else {
                return setting
            }
            return Config.keychain
        }
        config.github.tokenFile = try token(
            secrets.token, config.github.tokenFile, Config.tokenName)
        let typed = secrets.tokens.filter { !$0.value.isEmpty }.map(\.key)
        for repository in Set(typed + config.github.tokenFiles.keys) {
            let setting = config.github.tokenFiles.first { sameName($0.key, repository) }?.value
            let file = try context(repository) {
                try token(
                    secrets.tokens[repository] ?? "", setting, Config.tokenName(repository))
            }
            config.github.setOwnTokenFile(file, for: repository)
        }
        let keyFile = config.github.privateKeyFile.flatMap { files.contains($0) ? $0 : nil }
        if let key = try secrets.key
            ?? keyFile.map({ try SecureFile.read($0, .ownerOnly, limit: 64 << 10) })
        {
            _ = try RSAKey(pem: key)
            new[Config.appKeyName] = key
            config.github.privateKeyFile = Config.keychain
        }
        for (host, token) in secrets.registryTokens where !token.isEmpty {
            new[Config.registryName(host)] = token.trimmingCharacters(in: .whitespacesAndNewlines)
            config.registries[host]?.tokenFile = Config.keychain
        }
        return (config, new)
    }
}

/// The credential files that old versions of the app made next to the config.
private struct ManagedFiles {
    struct NoStore: SecretStore {
        func read(_ name: String) throws -> String { throw Failure("\(name): no keychain") }
        func write(_: String, _: String) throws {}
        func delete(_: String) throws {}
        func names() throws -> [String] { [] }
    }

    let noStore = NoStore()
    let token: String
    let key: String
    let tokens: String

    init(_ configPath: String) {
        let directory = (configPath as NSString).deletingLastPathComponent
        token = "\(directory)/token"
        key = "\(directory)/app.pem"
        tokens = "\(directory)/tokens"
    }

    func contains(_ path: String) -> Bool {
        path == token || path == key || path.hasPrefix(tokens + "/")
    }
}

private struct Overlay: SecretStore {
    let new: [String: String]
    let store: any SecretStore

    func read(_ name: String) throws -> String { try new[name] ?? store.read(name) }
    func write(_: String, _: String) throws {}
    func delete(_: String) throws {}
    func names() throws -> [String] { [] }
}

public func removeUnusedSecrets(_ config: Config, _ path: String) {
    removeUnusedSecrets(config, path, Keychain(configPath: path))
}

/// A running engine can still use the old secrets, and it holds the lock.
func removeUnusedSecrets(_ config: Config, _ path: String, _ store: any SecretStore) {
    guard (try? SecureFile.privateDirectory(config.stateRoot)) != nil,
        let lock = try? lock(config.stateRoot)
    else { return }
    defer { close(lock) }
    let files = ManagedFiles(path)
    if config.github.tokenFile == Config.keychain { unlink(files.token) }
    if config.github.privateKeyFile == Config.keychain { unlink(files.key) }
    let used = Set(config.github.tokenFiles.values)
    let owners = (try? FileManager.default.subpathsOfDirectory(atPath: files.tokens)) ?? []
    for name in owners where name.split(separator: "/").count == 2 {
        if !used.contains("\(files.tokens)/\(name)") { unlink("\(files.tokens)/\(name)") }
    }
    let names = config.keychainNames
    for name in (try? store.names()) ?? [] where !names.contains(name) {
        do { try store.delete(name) } catch { Log.warn("\(error)") }
    }
}

extension Config {
    static let tokenName = "github token"
    static let appKeyName = "github app key"
    static func tokenName(_ repository: String) -> String {
        "\(tokenName) \(repository.lowercased())"
    }
    static func registryName(_ host: String) -> String { "registry \(host)" }

    var keychainNames: Set<String> {
        var sources = github.tokenFiles.map { SecretSource($0.value, Self.tokenName($0.key)) }
        sources += registries.map { SecretSource($0.value.tokenFile, Self.registryName($0.key)) }
        if let file = github.tokenFile { sources.append(SecretSource(file, Self.tokenName)) }
        if let file = github.privateKeyFile { sources.append(SecretSource(file, Self.appKeyName)) }
        return Set(sources.compactMap(\.name))
    }

    /// Old versions of the app kept the secrets in files.
    public func hasSecretFiles(for path: String) -> Bool {
        let files = ManagedFiles(path)
        let shared = [github.tokenFile, github.privateKeyFile].compactMap(\.self)
        return (shared + github.tokenFiles.values).contains(where: files.contains)
    }
}
