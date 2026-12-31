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
        pin: (String, () throws -> RegistryLogin?) async throws -> String
    ) async throws {
        let (next, new) = try collect(ManagedFiles(path), store)
        var config = next.normalized()
        let saved = Set(try store.names()).union(new.keys)
        for pool in config.pools {
            guard let host = imageHost(pool.baseImage), let registry = config.registries[host]
            else { continue }
            let setting = pool.guest == .linux ? "linux.base_image" : "vm.base_image"
            try require(!registry.username.isEmpty, "\(setting): enter the user name for \(host)")
            try require(
                registry.tokenFile != Config.keychain
                    || saved.contains(Config.registryName(host)),
                "\(setting): enter the token for \(host)")
        }
        for name in config.keychainNames {
            try require(saved.contains(name), "\(name): is missing, enter it in Settings")
        }
        config = try await config.pinningImages { image in
            try await pin(image) {
                try config.registryLogin(for: image) { try new[$0] ?? store.read($0) }
            }
        }
        try config.validate()
        for (name, value) in new where config.keychainNames.contains(name) {
            try store.write(name, value)
        }
        try config.save(path)
        // A running engine holds the lock. It can still use the old secrets, so the next start
        // removes them.
        guard (try? SecureFile.privateDirectory(config.stateRoot)) != nil,
            let lock = try? lock(config.stateRoot)
        else { return }
        defer { unlock(lock) }
        removeUnusedSecrets(config, path, store)
    }

    private func collect(_ files: ManagedFiles, _ store: any SecretStore) throws -> (
        Config, [String: String]
    ) {
        var config = config
        var new: [String: String] = [:]
        func token(_ typed: String, _ setting: String?, _ name: String) throws -> String? {
            if !typed.isEmpty {
                new[name] = try Credentials.parseToken(typed).reveal()
            } else if let setting, files.contains(setting) {
                new[name] = try SharedToken(.file(setting), store).read().reveal()
            } else {
                return setting
            }
            return Config.keychain
        }
        config.github.tokenFile = try token(
            secrets.token, config.github.tokenFile, Config.tokenName)
        let typed = secrets.tokens.filter { !$0.value.isEmpty }.map(\.key)
        for repository in Set(typed + config.github.tokenFiles.keys) {
            let setting = config.github.ownTokenFile(for: repository)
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

/// The caller must hold the lock of the state directory.
func removeUnusedSecrets(_ config: Config, _ path: String, _ store: any SecretStore) {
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

    private var secretSources: [SecretSource] {
        var sources = github.tokenFiles.map { SecretSource($0.value, Self.tokenName($0.key)) }
        sources += registries.map { SecretSource($0.value.tokenFile, Self.registryName($0.key)) }
        if let file = github.tokenFile { sources.append(SecretSource(file, Self.tokenName)) }
        if let file = github.privateKeyFile { sources.append(SecretSource(file, Self.appKeyName)) }
        return sources
    }

    var keychainNames: Set<String> { Set(secretSources.compactMap(\.name)) }

    /// Old versions of the app kept the secrets in files.
    public func hasSecretFiles(for path: String) -> Bool {
        let files = ManagedFiles(path)
        return secretSources.contains {
            if case .file(let file) = $0 { files.contains(file) } else { false }
        }
    }
}
