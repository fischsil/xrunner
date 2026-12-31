import Foundation
import XRunnerCore

struct SettingsDraft: Equatable {
    enum Login: String, CaseIterable {
        case token = "Token"
        case app = "GitHub App"
    }

    struct Repository: Equatable, Identifiable {
        let target: Config.Target
        var hasOwnToken = false
        var isTokenSaved = false
        var token = ""

        var id: String { target.name.lowercased() }
    }

    var config: Config
    var login: Login
    var repositories: [Repository]
    var typedRepository = ""
    var token = ""
    var registryTokens: [String: String] = [:]
    var key: String?
    var allowed: String
    var networks: String

    init(_ config: Config) {
        self.config = config
        login = config.github.appClientID == nil ? .token : .app
        repositories = ((try? config.github.targets()) ?? []).map {
            let isSaved = config.github.ownTokenFile(for: $0) != nil
            return Repository(target: $0, hasOwnToken: isSaved, isTokenSaved: isSaved)
        }
        allowed = config.github.allowedRepositories.joined(separator: ", ")
        networks = config.network.allow.joined(separator: ", ")
    }

    var organization: Config.Target? {
        repositories.map(\.target).first { $0.repository == nil }
    }

    var usesSharedToken: Bool {
        repositories.isEmpty || repositories.contains { !$0.hasOwnToken }
    }

    mutating func addTypedRepository() throws {
        let target = try Config.GitHub.target(typed: typedRepository)
        var added = Repository(target: target)
        guard !repositories.contains(where: { $0.id == added.id }) else {
            throw Failure("github.urls: \(target.name) is already in the list")
        }
        guard repositories.isEmpty || target.repository != nil else {
            throw Failure("github.urls: enter owner/repository, an organization must be alone")
        }
        let shared = repositories.first { !$0.hasOwnToken }?.target.owner
        added.hasOwnToken =
            login == .token && shared.map { $0.lowercased() != target.owner.lowercased() } ?? false
        repositories.append(added)
        typedRepository = ""
    }

    func merged() throws -> SaveRequest {
        var draft = self
        if !typedRepository.trimmingCharacters(in: .whitespaces).isEmpty {
            try draft.addTypedRepository()
        }
        return try draft.result()
    }

    private func result() throws -> SaveRequest {
        var next = config
        var new = SaveRequest.Secrets()
        new.registryTokens = registryTokens
        next.github.urls = repositories.map(\.target.url)
        next.github.allowedRepositories = list(allowed)
        next.network.allow = list(networks)
        switch login {
        case .token:
            next.github.appClientID = nil
            next.github.installationID = nil
            next.github.privateKeyFile = nil
            if usesSharedToken { new.token = token }
            for one in repositories {
                let name = one.target.name
                if one.hasOwnToken {
                    if one.token.isEmpty, !one.isTokenSaved {
                        throw Failure("github.token_files: enter the token for \(name)")
                    }
                    new.tokens[name] = one.token
                } else {
                    next.github.setOwnTokenFile(nil, for: name)
                }
            }
        case .app:
            next.github.tokenFile = nil
            next.github.tokenFiles = [:]
            new.key = key
        }
        return SaveRequest(next, new)
    }

    private func list(_ text: String) -> [String] {
        text.split { ", \n".contains($0) }.map(String.init)
    }
}

enum SettingsPane: String, CaseIterable {
    case github = "GitHub"
    case mac = "macOS"
    case linux = "Linux"
    case network = "Network"
    case advanced = "Advanced"

    /// The errors of the config start with the name of the setting.
    init?(problem: String) {
        let advanced = [
            "vm.bake_scripts", "vm.boot", "vm.idle", "vm.job", "runner.version",
            "runner.sha256", "tools.", "linux.bake_scripts",
            "linux.runner_sha256",
        ]
        if advanced.contains(where: problem.hasPrefix) {
            self = .advanced
        } else if problem.hasPrefix("vm.") || problem.hasPrefix("regist")
            || problem.hasPrefix("runner.")
        {
            self = .mac
        } else if problem.hasPrefix("linux.") {
            self = .linux
        } else if problem.hasPrefix("network.") {
            self = .network
        } else if problem.hasPrefix("github") {
            self = .github
        } else {
            return nil
        }
    }
}
