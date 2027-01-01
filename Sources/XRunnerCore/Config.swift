import Foundation

public struct Config: Codable, Equatable, Sendable {
    public static let maxMacVMs = 2
    public static let maxLinuxVMs = 16
    public static let linuxDiskGB = 20...2048
    static let defaultGroup = "default"
    static let keychain = "keychain"

    public var github = GitHub()
    public var runner = Runner()
    public var vm = VM()
    public var linux: Linux?
    public var network = Network()
    public var tools = Tools()
    public var registries: [String: Registry] = [:]
    public var stateDirectory: String?
    public var debug = false

    enum CodingKeys: String, CodingKey, CaseIterable {
        case github, runner, vm, linux, network, tools, registries, debug
        case stateDirectory = "state_dir"
    }

    public struct GitHub: Codable, Equatable, Sendable {
        public var urls: [String] = []
        public var appClientID: String?
        public var installationID: Int?
        public var privateKeyFile: String?
        public var tokenFile: String?
        public var tokenFiles: [String: String] = [:]
        public var runnerGroup: String?
        public var allowDefaultGroup = false
        public var allowedRepositories: [String] = []

        enum CodingKeys: String, CodingKey, CaseIterable {
            case url, urls
            case appClientID = "app_client_id"
            case installationID = "installation_id"
            case privateKeyFile = "private_key_file"
            case tokenFile = "token_file"
            case tokenFiles = "token_files"
            case runnerGroup = "runner_group"
            case allowDefaultGroup = "allow_default_group"
            case allowedRepositories = "allowed_repositories"
        }
    }

    public struct Runner: Codable, Equatable, Sendable {
        public var name = "mac-vm"
        public var version = "2.339.1"
        public var sha256 = "7858ee3f0b31047857e4d2a5ab1858ac57dc585152033cc3c806434376826962"

        enum CodingKeys: String, CodingKey, CaseIterable {
            case name, version, sha256
        }
    }

    public struct VM: Codable, Equatable, Sendable {
        public var enabled = true
        public var baseImage =
            "ghcr.io/cirruslabs/macos-tahoe-base@sha256:f747a1980f560701c3f91ea5559371df4d12d2ff78a4b0bf34ba2d48135bb51a"
        public var bakeScripts: String?
        public var xcode: String?
        public var cpus = 4
        public var memoryMB = 8192
        public var max = 1
        public var warm = 0
        public var showWindow = false
        public var bootTimeoutSeconds = 300
        public var idleTimeoutMinutes = 60
        public var jobTimeoutMinutes = 360

        enum CodingKeys: String, CodingKey, CaseIterable {
            case enabled, cpus, max, warm, xcode
            case baseImage = "base_image"
            case bakeScripts = "bake_scripts"
            case showWindow = "show_window"
            case memoryMB = "memory_mb"
            case bootTimeoutSeconds = "boot_timeout_secs"
            case idleTimeoutMinutes = "idle_timeout_mins"
            case jobTimeoutMinutes = "job_timeout_mins"
        }
    }

    /// Turns on Linux VMs. They share the runner version, the network and the timeouts of `vm`.
    public struct Linux: Codable, Equatable, Sendable {
        public var name = "linux-vm"
        public var baseImage =
            "ghcr.io/cirruslabs/ubuntu@sha256:aea9de7faa787bb6552026acd4d822b7b42105fef992406b540616f61b9168d9"
        public var runnerSHA256 =
            "e281e58381a03c67a5f4387b0323ac57c879e24872a46e14570b1ef0690f49d0"
        public var bakeScripts: String?
        public var cpus = 4
        public var memoryMB = 4096
        public var diskGB = 50
        public var rosetta = true
        public var max = 2
        public var warm = 0

        enum CodingKeys: String, CodingKey, CaseIterable {
            case name, cpus, max, warm, rosetta
            case baseImage = "base_image"
            case runnerSHA256 = "runner_sha256"
            case bakeScripts = "bake_scripts"
            case memoryMB = "memory_mb"
            case diskGB = "disk_gb"
        }

        public init() {}
    }

    public struct Network: Codable, Equatable, Sendable {
        public var allow: [String] = []
        public var blockInternet = false

        enum CodingKeys: String, CodingKey, CaseIterable {
            case allow
            case blockInternet = "block_internet"
        }
    }

    /// The login for the private images of one registry.
    public struct Registry: Codable, Equatable, Sendable {
        public var username = ""
        public var tokenFile = Config.keychain

        enum CodingKeys: String, CodingKey, CaseIterable {
            case username
            case tokenFile = "token_file"
        }

        public init() {}
    }

    public struct Tools: Codable, Equatable, Sendable {
        public var tart = "/opt/homebrew/bin/tart"
        public var softnet = "/opt/homebrew/bin/softnet"

        enum CodingKeys: String, CodingKey, CaseIterable {
            case tart, softnet
        }
    }

    public struct Target: Equatable, Sendable {
        public let owner: String
        public let repository: String?
        let host: String
        let port: Int?

        var origin: String { "https://\(host)\(port.map { ":\($0)" } ?? "")" }
        public var name: String { owner + (repository.map { "/\($0)" } ?? "") }
        public var url: String { "\(origin)/\(name)" }

        /// The GitHub form for a new token, with the owner and the permission filled in.
        public var tokenForm: URL? {
            var form = URLComponents(string: "\(origin)/settings/personal-access-tokens/new")
            let permission =
                repository == nil ? "organization_self_hosted_runners" : "administration"
            form?.queryItems = [
                URLQueryItem(name: "name", value: String("xrunner \(name)".prefix(40))),
                URLQueryItem(name: "target_name", value: owner),
                URLQueryItem(name: "expires_in", value: "90"),
                URLQueryItem(name: permission, value: "write"),
            ]
            return form?.url
        }
    }

    enum Auth: Hashable {
        case app(clientID: String, installationID: Int, key: SecretSource)
        case token(SecretSource)
    }

    public init() {}
}

private struct AnyKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }
    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}

extension Decoder {
    fileprivate func strict<Key: CodingKey & CaseIterable>(_: Key.Type) throws
        -> KeyedDecodingContainer<Key>
    {
        let known = Set(Key.allCases.map(\.stringValue))
        for key in try container(keyedBy: AnyKey.self).allKeys
        where !known.contains(key.stringValue) {
            let path = (codingPath.map(\.stringValue) + [key.stringValue]).joined(separator: ".")
            throw Failure("\(path): unknown setting")
        }
        return try container(keyedBy: Key.self)
    }
}

extension KeyedDecodingContainer {
    fileprivate func read<T: Decodable>(_ key: Key, into value: inout T) throws {
        if let found = try decodeIfPresent(T.self, forKey: key) { value = found }
    }

    fileprivate func readRequired<T: Decodable>(_ key: Key, into value: inout T) throws {
        value = try decode(T.self, forKey: key)
    }
}

extension Config {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.strict(CodingKeys.self)
        try c.readRequired(.github, into: &github)
        try c.readRequired(.runner, into: &runner)
        try c.readRequired(.vm, into: &vm)
        linux = try c.decodeIfPresent(Linux.self, forKey: .linux)
        try c.read(.network, into: &network)
        try c.read(.tools, into: &tools)
        try c.read(.registries, into: &registries)
        try c.read(.stateDirectory, into: &stateDirectory)
        try c.read(.debug, into: &debug)
    }
}

extension Config.GitHub {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.strict(CodingKeys.self)
        if c.contains(.urls) {
            try require(!c.contains(.url), "github: set either url or urls")
            try c.readRequired(.urls, into: &urls)
        } else {
            urls = [try c.decode(String.self, forKey: .url)]
        }
        try c.read(.appClientID, into: &appClientID)
        try c.read(.installationID, into: &installationID)
        try c.read(.privateKeyFile, into: &privateKeyFile)
        try c.read(.tokenFile, into: &tokenFile)
        try c.read(.tokenFiles, into: &tokenFiles)
        try c.read(.runnerGroup, into: &runnerGroup)
        try c.read(.allowDefaultGroup, into: &allowDefaultGroup)
        try c.read(.allowedRepositories, into: &allowedRepositories)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        if urls.count == 1 {
            try c.encode(urls[0], forKey: .url)
        } else {
            try c.encode(urls, forKey: .urls)
        }
        try c.encodeIfPresent(appClientID, forKey: .appClientID)
        try c.encodeIfPresent(installationID, forKey: .installationID)
        try c.encodeIfPresent(privateKeyFile, forKey: .privateKeyFile)
        try c.encodeIfPresent(tokenFile, forKey: .tokenFile)
        if !tokenFiles.isEmpty { try c.encode(tokenFiles, forKey: .tokenFiles) }
        try c.encodeIfPresent(runnerGroup, forKey: .runnerGroup)
        try c.encode(allowDefaultGroup, forKey: .allowDefaultGroup)
        try c.encode(allowedRepositories, forKey: .allowedRepositories)
    }
}

extension Config.Runner {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.strict(CodingKeys.self)
        try c.readRequired(.name, into: &name)
        try c.readRequired(.version, into: &version)
        try c.readRequired(.sha256, into: &sha256)
    }
}

extension Config.VM {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.strict(CodingKeys.self)
        try c.read(.enabled, into: &enabled)
        try c.readRequired(.baseImage, into: &baseImage)
        try c.read(.bakeScripts, into: &bakeScripts)
        try c.read(.xcode, into: &xcode)
        try c.read(.cpus, into: &cpus)
        try c.read(.memoryMB, into: &memoryMB)
        try c.read(.max, into: &max)
        try c.read(.warm, into: &warm)
        try c.read(.showWindow, into: &showWindow)
        try c.read(.bootTimeoutSeconds, into: &bootTimeoutSeconds)
        try c.read(.idleTimeoutMinutes, into: &idleTimeoutMinutes)
        try c.read(.jobTimeoutMinutes, into: &jobTimeoutMinutes)
    }
}

extension Config.Linux {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.strict(CodingKeys.self)
        try c.read(.name, into: &name)
        try c.read(.baseImage, into: &baseImage)
        try c.read(.runnerSHA256, into: &runnerSHA256)
        try c.read(.bakeScripts, into: &bakeScripts)
        try c.read(.cpus, into: &cpus)
        try c.read(.memoryMB, into: &memoryMB)
        try c.read(.diskGB, into: &diskGB)
        try c.read(.rosetta, into: &rosetta)
        try c.read(.max, into: &max)
        try c.read(.warm, into: &warm)
    }
}

extension Config.Network {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.strict(CodingKeys.self)
        try c.read(.allow, into: &allow)
        try c.read(.blockInternet, into: &blockInternet)
    }
}

extension Config.Registry {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.strict(CodingKeys.self)
        try c.readRequired(.username, into: &username)
        try c.read(.tokenFile, into: &tokenFile)
    }
}

extension Config.Tools {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.strict(CodingKeys.self)
        try c.read(.tart, into: &tart)
        try c.read(.softnet, into: &softnet)
    }
}

extension Config {
    public static var defaultDirectory: String {
        NSHomeDirectory() + "/Library/Application Support/xrunner"
    }

    public static var defaultPath: String { defaultDirectory + "/config.json" }

    public static func load(_ path: String) throws -> Self {
        let text = try SecureFile.read(path, .ownerWrites, limit: 1 << 20)
        return try context(path) { try parse(text) }
    }

    static func parse(_ text: String) throws -> Self {
        let decoder = JSONDecoder()
        decoder.allowsJSON5 = true
        let config: Self
        do {
            config = try decoder.decode(Self.self, from: Data(text.utf8))
        } catch let error as DecodingError {
            throw Failure(explain(error))
        }
        try config.validate()
        return config
    }

    public func save(_ path: String) throws {
        try validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let text = String(decoding: try encoder.encode(self), as: UTF8.self)
        try SecureFile.replace(path, text + "\n")
    }

    var stateRoot: String { stateDirectory ?? Self.defaultDirectory }

    public func needsNewImage(after old: Self) -> Bool {
        func images(_ config: Self) -> [[String?]] {
            config.pools.map {
                [
                    $0.guest.rawValue, $0.baseImage, $0.bakeScripts, $0.xcode,
                    config.runner.version, $0.runnerSHA256, String($0.cpus), String($0.memoryMB),
                    $0.diskGB.map(String.init), String($0.rosetta),
                ]
            }
        }
        let built = images(old)
        return images(self).contains { !built.contains($0) }
    }

    /// Clears the settings that are not valid for the kind of the GitHub URLs.
    public func normalized() -> Self {
        var next = self
        let targets = try? github.targets()
        if targets == nil || targets?.first?.repository != nil {
            next.github.runnerGroup = nil
            next.github.allowedRepositories = []
        }
        if github.urls.count > 1 {
            next.vm.warm = 0
            next.linux?.warm = 0
        }
        let hosts = [vm.baseImage, linux?.baseImage].compactMap(\.self).compactMap(imageHost)
        next.registries = registries.filter { hosts.contains($0.key) }
        if let targets {
            next.github.tokenFiles = github.tokenFiles.filter { name, _ in
                targets.contains { sameName($0.name, name) }
            }
        }
        return next
    }

    public func validate() throws {
        try github.validate()
        try runner.validate()
        try vm.validate()
        try require(
            vm.warm == 0 || github.urls.count == 1,
            "vm.warm: must be 0 with several repositories, a VM belongs to one repository")
        try require(
            vm.enabled || linux != nil, "vm.enabled: turn on macOS jobs, Linux jobs or both")
        if let linux {
            try linux.validate()
            try require(
                !vm.enabled || !sameName(linux.name, runner.name),
                "linux.name: must differ from runner.name")
            try require(
                linux.warm == 0 || github.urls.count == 1,
                "linux.warm: must be 0 with several repositories, a VM belongs to one repository")
        }
        try network.validate()
        try checkRegistries()
        try require(isAbsolute(tools.tart), "tools.tart: must be an absolute path")
        try require(
            isAbsolute(tools.softnet) && tools.softnet.hasSuffix("/softnet"),
            "tools.softnet: must be an absolute path to a file named softnet")
        try require(
            stateDirectory.map(isAbsolute) ?? true, "state_dir: must be an absolute path")
    }

    func checkRegistries() throws {
        for (host, registry) in registries {
            let name = registry.username
            try require(
                !name.isEmpty && name.utf8.allSatisfy { $0 > 0x20 && $0 != 0x3A },
                "registries.\(host).username: enter the user name for the private image")
            try require(
                isSecret(registry.tokenFile),
                "registries.\(host).token_file: must be \"keychain\" or an absolute path")
        }
    }

    private static func explain(_ error: DecodingError) -> String {
        func path(_ keys: [any CodingKey]) -> String {
            keys.isEmpty ? "config" : keys.map(\.stringValue).joined(separator: ".")
        }
        switch error {
        case .keyNotFound(let key, let c): return "\(path(c.codingPath + [key])): is missing"
        case .typeMismatch(_, let c), .valueNotFound(_, let c):
            return "\(path(c.codingPath)): \(c.debugDescription)"
        case .dataCorrupted(let c):
            let detail = (c.underlyingError as NSError?)?.userInfo[NSDebugDescriptionErrorKey]
            return "\(path(c.codingPath)): \(detail ?? c.debugDescription)"
        @unknown default: return "the config is not valid"
        }
    }
}

extension Config.GitHub {
    fileprivate func validate() throws {
        let targets = try targets()
        let target = targets[0]
        for target in targets { _ = try auth(for: target) }
        for name in tokenFiles.keys {
            try require(
                targets.contains { sameName($0.name, name) },
                "github.token_files: \(name.debugDescription) is not in the repository list")
        }
        try require(
            Set(tokenFiles.keys.map { $0.lowercased() }).count == tokenFiles.count,
            "github.token_files: contains a repository twice")
        switch (target.repository, runnerGroup) {
        case (.some, .some):
            throw Failure("github.runner_group: only valid for an organization URL")
        case (nil, nil):
            throw Failure("github.runner_group: required for an organization URL")
        case (nil, _) where usesDefaultGroup:
            try require(
                allowDefaultGroup,
                "github.runner_group: every repository can use the default group, "
                    + "set allow_default_group to true to accept that")
        default: break
        }
        for name in allowedRepositories {
            let parts = name.split(separator: "/", omittingEmptySubsequences: false)
            try require(
                parts.count == 2 && isName(parts[1])
                    && targets.contains { sameName($0.owner, String(parts[0])) },
                "github.allowed_repositories: \(name.debugDescription) must be "
                    + "\"\(target.owner)/<repository>\"")
        }
        for target in targets where target.repository != nil && !allowedRepositories.isEmpty {
            try require(
                allowedRepositories.contains { sameName($0, target.name) },
                "github.allowed_repositories: must contain \(target.name), or be empty")
        }
    }

    public var usesDefaultGroup: Bool { runnerGroup?.lowercased() == Config.defaultGroup }

    public func ownTokenFile(for target: Config.Target) -> String? {
        ownTokenFile(for: target.name)
    }

    func ownTokenFile(for name: String) -> String? {
        tokenFiles.first { sameName($0.key, name) }?.value
    }

    public mutating func setOwnTokenFile(_ file: String?, for name: String) {
        tokenFiles = tokenFiles.filter { !sameName($0.key, name) }
        tokenFiles[name] = file
    }

    func auth(for target: Config.Target) throws -> Config.Auth {
        let own = ownTokenFile(for: target)
        switch (appClientID, installationID, privateKeyFile, own ?? tokenFile) {
        case (nil, nil, nil, let file?):
            let key = own == nil ? "token_file" : "token_files"
            try require(
                isSecret(file), "github.\(key): must be \"keychain\" or an absolute path")
            let name = own == nil ? Config.tokenName : Config.tokenName(target.name)
            return .token(SecretSource(file, name))
        case (nil, nil, nil, nil) where !tokenFiles.isEmpty:
            throw Failure("github.token_files: \(target.name) has no token")
        case (let clientID?, let installationID?, let keyFile?, nil):
            try require(!clientID.isEmpty, "github.app_client_id: must not be empty")
            try require(installationID > 0, "github.installation_id: must be positive")
            try require(
                isSecret(keyFile),
                "github.private_key_file: must be \"keychain\" or an absolute path")
            return .app(
                clientID: clientID, installationID: installationID,
                key: SecretSource(keyFile, Config.appKeyName))
        default:
            throw Failure(
                "github: set either token_file, or all of app_client_id, installation_id "
                    + "and private_key_file")
        }
    }

    /// Accepts a URL, "owner/repository" or the name of an organization.
    public static func target(typed text: String) throws -> Config.Target {
        let text = text.trimmingCharacters(in: .whitespaces)
        if text.contains("://") { return try target(text) }
        let path = text.hasPrefix("github.com/") ? String(text.dropFirst(11)) : text
        return try target("https://github.com/\(path)")
    }

    public func targets() throws -> [Config.Target] {
        let targets = try urls.map { try Self.target($0) }
        guard let first = targets.first else { throw Failure("github.urls: must not be empty") }
        try require(
            targets.count == 1 || targets.allSatisfy { $0.repository != nil },
            "github.urls: several URLs must all point to repositories")
        try require(
            targets.allSatisfy { $0.origin == first.origin },
            "github.urls: all repositories must be on the same server")
        let sharing = targets.filter { ownTokenFile(for: $0) == nil }
        try require(
            sharing.allSatisfy { sameName($0.owner, sharing[0].owner) },
            "github.urls: repositories that share a token must have the same owner")
        try require(
            Set(targets.map { $0.name.lowercased() }).count == targets.count,
            "github.urls: contains a repository twice")
        return targets
    }

    private static func target(_ url: String) throws -> Config.Target {
        guard let url = URLComponents(string: url), url.scheme?.lowercased() == "https",
            let host = url.percentEncodedHost?.lowercased(), !host.isEmpty,
            host.utf8.allSatisfy({ isAlphanumeric($0) || $0 == 0x2E || $0 == 0x2D }),
            url.user == nil, url.password == nil, url.query == nil, url.fragment == nil
        else { throw Failure("github.url: must be a plain https URL") }
        let path = url.percentEncodedPath.trimmingCharacters(in: ["/"])
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        let valid =
            (1...2).contains(parts.count) && parts.allSatisfy(isName)
            && !(parts.count == 2 && parts[0].lowercased() == "enterprises")
        try require(valid, "github.url: must point to one organization or one repository")
        let repository = parts.count == 2 ? String(parts[1]) : nil
        return Config.Target(
            owner: String(parts[0]),
            repository: repository.map { $0.hasSuffix(".git") ? String($0.dropLast(4)) : $0 },
            host: host, port: url.port == 443 ? nil : url.port)
    }
}

extension Config.Runner {
    fileprivate func validate() throws {
        try checkLabel(name, "runner.name")
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        try require(
            parts.count == 3
                && parts.allSatisfy {
                    !$0.isEmpty && $0.utf8.allSatisfy(isDigit)
                },
            "runner.version: must look like 2.339.1")
        try require(isSHA256(sha256), "runner.sha256: must be 64 lowercase hex digits")
    }
}

extension Config.VM {
    var bootTimeout: Duration { .seconds(bootTimeoutSeconds) }
    var idleTimeout: Duration { .seconds(idleTimeoutMinutes * 60) }
    var jobTimeout: Duration { .seconds(jobTimeoutMinutes * 60) }

    fileprivate func validate() throws {
        try checkMachine(self, "vm", minMemoryMB: 4096)
        let limit = Config.maxMacVMs
        try require(
            (1...limit).contains(max),
            "vm.max: must be 1 or \(limit), macOS runs at most \(limit) macOS VMs")
        for (name, value, limit) in [
            ("boot_timeout_secs", bootTimeoutSeconds, 3600),
            ("idle_timeout_mins", idleTimeoutMinutes, 7 * 24 * 60),
            ("job_timeout_mins", jobTimeoutMinutes, 5 * 24 * 60),
        ] {
            try require(
                (1...limit).contains(value), "vm.\(name): must be between 1 and \(limit)")
        }
        try require(
            xcode.map { isAbsolute($0) && $0.hasSuffix(".app") } ?? true,
            "vm.xcode: must be an absolute path to Xcode.app")
    }
}

extension Config.Linux {
    fileprivate func validate() throws {
        try checkLabel(name, "linux.name")
        try require(isSHA256(runnerSHA256), "linux.runner_sha256: must be 64 lowercase hex digits")
        try checkMachine(self, "linux", minMemoryMB: 2048)
        try require(
            (1...Config.maxLinuxVMs).contains(max),
            "linux.max: must be between 1 and \(Config.maxLinuxVMs)")
        try require(
            Config.linuxDiskGB.contains(diskGB), "linux.disk_gb: must be between 20 and 2048")
    }
}

private protocol Machine {
    var baseImage: String { get }
    var bakeScripts: String? { get }
    var cpus: Int { get }
    var memoryMB: Int { get }
    var max: Int { get }
    var warm: Int { get }
}

extension Config.VM: Machine {}
extension Config.Linux: Machine {}

private func checkMachine(_ machine: some Machine, _ key: String, minMemoryMB: Int) throws {
    let parts = machine.baseImage.components(separatedBy: "@sha256:")
    let pinned =
        parts.count == 2 && isSHA256(parts[1]) && parts[0].contains("/")
        && (parts[0].utf8.first.map(isAlphanumeric) ?? false)
        && parts[0].utf8.allSatisfy { isAlphanumeric($0) || "._-/:".utf8.contains($0) }
    try require(pinned, "\(key).base_image: must be pinned as registry/name@sha256:<digest>")
    try require(machine.warm >= 0, "\(key).warm: must not be negative")
    try require(machine.warm <= machine.max, "\(key).warm: must not exceed \(key).max")
    try require((1...1024).contains(machine.cpus), "\(key).cpus: must be between 1 and 1024")
    try require(
        (minMemoryMB...(1 << 24)).contains(machine.memoryMB),
        "\(key).memory_mb: must be at least \(minMemoryMB)")
    try require(
        machine.bakeScripts.map(isAbsolute) ?? true,
        "\(key).bake_scripts: must be an absolute path")
}

private func checkLabel(_ name: String, _ key: String) throws {
    try require(
        isName(name) && name.utf8.count <= 63,
        "\(key): use letters, digits, '.', '_' and '-'")
}

extension Config.Network {
    fileprivate func validate() throws {
        for text in allow {
            guard let net = Subnet(text) else {
                throw Failure("network.allow: \(text.debugDescription) is not an IPv4 network")
            }
            try require(
                net.network == net.address,
                "network.allow: \(net) has host bits, use \(net.network)/\(net.prefix)")
            try require(net.prefix >= 8, "network.allow: \(net) is wider than /8")
        }
        try require(
            !blockInternet || !allow.isEmpty,
            "network.block_internet: needs network.allow entries that include GitHub")
    }
}

func sameName(_ a: String, _ b: String) -> Bool {
    func lower(_ byte: UInt8) -> UInt8 { (0x41...0x5A).contains(byte) ? byte + 32 : byte }
    return a.utf8.count == b.utf8.count && zip(a.utf8, b.utf8).allSatisfy { lower($0) == lower($1) }
}

func isDigit(_ byte: UInt8) -> Bool { (0x30...0x39).contains(byte) }

func isAlphanumeric(_ byte: UInt8) -> Bool {
    switch byte {
    case 0x30...0x39, 0x41...0x5A, 0x61...0x7A: true
    default: false
    }
}

func isName(_ text: some StringProtocol) -> Bool {
    guard let first = text.utf8.first, first != 0x2D else { return false }
    return text.utf8.allSatisfy { isAlphanumeric($0) || "._-".utf8.contains($0) }
        && !text.utf8.allSatisfy { $0 == 0x2E }
}

private func isSHA256(_ text: String) -> Bool {
    text.utf8.count == 64
        && text.utf8.allSatisfy { isDigit($0) || (0x61...0x66).contains($0) }
}

private func isSecret(_ setting: String) -> Bool {
    setting == Config.keychain || isAbsolute(setting)
}

private func isAbsolute(_ path: String) -> Bool {
    path.hasPrefix("/") && !path.utf8.contains(0)
}
