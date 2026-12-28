import Foundation
import Security

enum Credentials: Sendable {
    case app(clientID: String, installationID: Int, key: RSAKey)
    case token(file: String)

    static func load(_ auth: Config.Auth) throws -> Self {
        switch auth {
        case .app(let clientID, let installationID, let keyFile):
            let pem = try context("GitHub App private key") {
                try SecureFile.read(keyFile, .ownerOnly, limit: 64 << 10)
            }
            return .app(
                clientID: clientID, installationID: installationID, key: try RSAKey(pem: pem))
        case .token(let file):
            _ = try readToken(file)
            return .token(file: file)
        }
    }

    // The file is read again for each login, so a new token works without a restart.
    static func readToken(_ file: String) throws -> Secret {
        let text = try context("GitHub token") {
            try SecureFile.read(file, .ownerOnly, limit: 4096)
        }
        return try context(file) { try parseToken(text) }
    }

    static func parseToken(_ text: String) throws -> Secret {
        let token = text.trimmingCharacters(in: .whitespacesAndNewlines)
        try require(
            token.hasPrefix("github_pat_")
                && token.utf8.allSatisfy { isAlphanumeric($0) || $0 == 0x5F },
            "a fine-grained GitHub token (github_pat_...) is required")
        return Secret(token)
    }
}

public struct NewCredentials: Equatable, Sendable {
    public var token = ""
    public var key: String?
    public var tokens: [String: String] = [:]

    public init() {}

    private static func tokens(in directory: String) -> String { "\(directory)/tokens" }

    /// Writes nothing if one of the values is not valid.
    public func save(_ config: Config, to path: String) throws {
        let directory = (path as NSString).deletingLastPathComponent
        var config = config
        var files: [(path: String, text: String)] = []
        if !token.isEmpty {
            let file = "\(directory)/token"
            files.append((file, try Credentials.parseToken(token).reveal() + "\n"))
            config.github.tokenFile = file
        }
        for (name, token) in tokens where !token.isEmpty {
            let file = "\(Self.tokens(in: directory))/\(name.lowercased())"
            try context(name) {
                files.append((file, try Credentials.parseToken(token).reveal() + "\n"))
            }
            config.github.setOwnTokenFile(file, for: name)
        }
        if let key {
            _ = try RSAKey(pem: key)
            let file = "\(directory)/app.pem"
            files.append((file, key))
            config.github.privateKeyFile = file
        }
        config = config.normalized()
        try config.validate()
        for file in files { try SecureFile.replace(file.path, file.text) }
        try config.save(path)
    }

    /// Call this only while no engine runs, it reads a token again for each login.
    public static func removeUnusedTokens(_ config: Config, in directory: String) {
        let root = tokens(in: directory)
        let used = Set(config.github.tokenFiles.values)
        let names = (try? FileManager.default.subpathsOfDirectory(atPath: root)) ?? []
        for name in names where name.split(separator: "/").count == 2 {
            if !used.contains("\(root)/\(name)") { unlink("\(root)/\(name)") }
        }
    }
}

struct RSAKey: @unchecked Sendable {
    private let key: SecKey

    init(pem: String) throws {
        let invalid = Failure("GitHub App private key: must be an RSA key in a PEM file")
        var format = SecExternalFormat.formatUnknown
        var type = SecExternalItemType.itemTypePrivateKey
        var items: CFArray?
        let status = SecItemImport(
            Data(pem.utf8) as CFData, "pem" as CFString, &format, &type, [], nil, nil, &items)
        guard status == errSecSuccess, type == .itemTypePrivateKey,
            let found = (items as? [AnyObject])?.first, CFGetTypeID(found) == SecKeyGetTypeID()
        else { throw invalid }
        key = found as! SecKey
        guard SecKeyIsAlgorithmSupported(key, .sign, .rsaSignatureMessagePKCS1v15SHA256)
        else { throw invalid }
    }

    func signedToken(issuer: String) throws -> Secret {
        struct Header: Encodable {
            let alg = "RS256"
            let typ = "JWT"
        }
        struct Claims: Encodable {
            let iss: String
            let iat: Int
            let exp: Int
        }
        let issued = unixNow() - 60
        let claims = Claims(iss: issuer, iat: issued, exp: issued + 540)
        let head = base64URL(try JSONEncoder().encode(Header()))
        let input = "\(head).\(base64URL(try JSONEncoder().encode(claims)))"
        let signature = SecKeyCreateSignature(
            key, .rsaSignatureMessagePKCS1v15SHA256, Data(input.utf8) as CFData, nil)
        let signed = try signature.orThrow("cannot sign the GitHub App token")
        return Secret("\(input).\(base64URL(signed as Data))")
    }

    var publicKey: SecKey? { SecKeyCopyPublicKey(key) }
}

func base64URL(_ data: Data) -> String {
    data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
}

func decodeBase64URL(_ text: some StringProtocol) -> Data? {
    let plain = text.replacingOccurrences(of: "-", with: "+")
        .replacingOccurrences(of: "_", with: "/")
    return Data(base64Encoded: plain + String(repeating: "=", count: (4 - plain.count % 4) % 4))
}
