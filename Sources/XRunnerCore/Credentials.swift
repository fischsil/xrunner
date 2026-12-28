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

public enum CredentialFile {
    public static func tokenPath(in directory: String) -> String { directory + "/token" }
    public static func keyPath(in directory: String) -> String { directory + "/app.pem" }

    public static func saveToken(_ text: String, in directory: String) throws {
        let token = try Credentials.parseToken(text).reveal()
        try SecureFile.replace(tokenPath(in: directory), token + "\n")
    }

    public static func saveKey(_ pem: String, in directory: String) throws {
        _ = try RSAKey(pem: pem)
        try SecureFile.replace(keyPath(in: directory), pem)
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
