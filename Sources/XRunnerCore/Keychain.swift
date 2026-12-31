import Foundation
import Security

protocol SecretStore: Sendable {
    func read(_ name: String) throws -> String
    func write(_ name: String, _ value: String) throws
    func delete(_ name: String) throws
    func names() throws -> [String]
}

/// macOS lets only the program that made an item read it without a dialog, so the app must
/// leave all access to the engine.
struct Keychain: SecretStore {
    private let service: String

    init(configPath: String) {
        service = configPath == Config.defaultPath ? "xrunner" : "xrunner \(configPath)"
    }

    private func query(_ name: String?) -> [CFString: Any] {
        var query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword, kSecAttrService: service,
        ]
        query[kSecAttrAccount] = name
        return query
    }

    private func check(_ status: OSStatus, _ name: String) throws {
        if status == errSecSuccess { return }
        let text = SecCopyErrorMessageString(status, nil) as String? ?? "error \(status)"
        throw Failure("\(name): cannot use the keychain: \(text)")
    }

    func read(_ name: String) throws -> String {
        var query = query(name)
        query[kSecReturnData] = true
        var found: CFTypeRef?
        try check(SecItemCopyMatching(query as CFDictionary, &found), name)
        return String(decoding: found as? Data ?? Data(), as: UTF8.self)
    }

    func write(_ name: String, _ value: String) throws {
        let data = Data(value.utf8)
        var status = SecItemUpdate(
            query(name) as CFDictionary, [kSecValueData: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query(name)
            item[kSecValueData] = data
            item[kSecAttrLabel] = "xrunner: \(name)"
            status = SecItemAdd(item as CFDictionary, nil)
        }
        try check(status, name)
        // An item of another build can be written but not read. This asks for the permission now.
        try require(try read(name) == value, "\(name): the keychain did not save it")
    }

    func delete(_ name: String) throws {
        let status = SecItemDelete(query(name) as CFDictionary)
        if status != errSecItemNotFound { try check(status, name) }
    }

    func names() throws -> [String] {
        var query = query(nil)
        query[kSecMatchLimit] = kSecMatchLimitAll
        query[kSecReturnAttributes] = true
        var found: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &found)
        if status == errSecItemNotFound { return [] }
        try check(status, "list")
        let items = found as? [[CFString: Any]] ?? []
        return items.compactMap { $0[kSecAttrAccount] as? String }
    }
}

enum SecretSource: Hashable, Sendable {
    case file(String)
    case keychain(String)

    init(_ setting: String, _ name: String) {
        self = setting == Config.keychain ? .keychain(name) : .file(setting)
    }

    var name: String? {
        if case .keychain(let name) = self { name } else { nil }
    }

    func read(limit: Int = 4096, _ keychain: (String) throws -> String) throws -> String {
        switch self {
        case .file(let path): try SecureFile.read(path, .ownerOnly, limit: limit)
        case .keychain(let name): try keychain(name)
        }
    }
}
