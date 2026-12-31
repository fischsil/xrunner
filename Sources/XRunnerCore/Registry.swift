import CryptoKit
import Foundation

private let manifestTypes =
    "application/vnd.oci.image.manifest.v1+json, application/vnd.oci.image.index.v1+json, "
    + "application/vnd.docker.distribution.manifest.v2+json, "
    + "application/vnd.docker.distribution.manifest.list.v2+json"
private let registryTimeout = Duration.seconds(30)

extension Config {
    /// Replaces an image name such as `ghcr.io/you/image:latest` with its current digest.
    func pinningImages(_ pin: (String) async throws -> String) async throws -> Self {
        var next = self
        next.vm.baseImage = try await context("vm.base_image") {
            try await pin(vm.baseImage)
        }
        if let linux {
            next.linux?.baseImage = try await context("linux.base_image") {
                try await pin(linux.baseImage)
            }
        }
        return next
    }

    func registryLogin(for image: String, _ keychain: (String) throws -> String) throws
        -> RegistryLogin?
    {
        guard let host = imageHost(image), let registry = registries[host] else { return nil }
        let source = SecretSource(registry.tokenFile, Self.registryName(host))
        let text = try source.read(keychain).trimmingCharacters(in: .whitespacesAndNewlines)
        return RegistryLogin(host: host, username: registry.username, token: Secret(text))
    }
}

struct RegistryLogin: Sendable {
    let host: String
    let username: String
    let token: Secret

    var header: String {
        "Basic " + Data("\(username):\(token.reveal())".utf8).base64EncodedString()
    }
}

public func imageHost(_ image: String) -> String? {
    let parts = image.trimmingCharacters(in: .whitespaces).split(
        separator: "/", omittingEmptySubsequences: false)
    guard parts.count > 1, let host = parts.first, host.contains(".") else { return nil }
    return String(host)
}

func pinnedImage(
    _ text: String, login: () throws -> RegistryLogin? = { nil }, registry: String? = nil,
    http: HTTP = HTTP()
) async throws -> String {
    let text = text.trimmingCharacters(in: .whitespaces)
    if text.contains("@") { return text }
    let match = try text.wholeMatch(
        of:
            /([a-z0-9-]+(?:\.[a-z0-9-]+)+(?::[0-9]+)?)\/([a-z0-9._\/-]+)(?::([A-Za-z0-9_][A-Za-z0-9._-]*))?/
    ).orThrow("enter the registry and the name, for example ghcr.io/you/image:latest")
    let (host, name, tag) = (match.1, match.2, match.3 ?? "latest")
    let address = "\(registry ?? "https://\(host)")/v2/\(name)/manifests/\(tag)"
    var request = URLRequest(url: try URL(string: address).orThrow("invalid image name"))
    request.setValue(manifestTypes, forHTTPHeaderField: "Accept")
    var reply = try await http.send(request, timeout: registryTimeout)
    let login = reply.status == 401 ? try login() : nil
    if reply.status == 401, let challenge = reply.challenge,
        let header = try await answer(to: challenge, login, http)
    {
        request.setValue(header, forHTTPHeaderField: "Authorization")
        reply = try await http.send(request, timeout: registryTimeout)
    }
    if [401, 403, 404].contains(reply.status) {
        throw Failure(
            login == nil
                ? "\(text) does not exist, or it is private"
                : "\(text) does not exist, or the login cannot read it")
    }
    try require(reply.status == 200, "\(host) answered \(reply.status)")
    try require(isTartImage(reply.body), "\(text) is not a Tart VM image")
    return "\(host)/\(name)@sha256:\(hex(SHA256.hash(data: reply.body)))"
}

private func isTartImage(_ manifest: Data) -> Bool {
    struct Manifest: Decodable {
        struct Layer: Decodable { let mediaType: String }
        let layers: [Layer]
    }
    let layers = (try? JSONDecoder().decode(Manifest.self, from: manifest))?.layers ?? []
    return layers.contains { $0.mediaType.contains(".tart.disk.") }
}

private func answer(to challenge: String, _ login: RegistryLogin?, _ http: HTTP) async throws
    -> String?
{
    struct Answer: Decodable {
        let token: String?
        let accessToken: String?

        enum CodingKeys: String, CodingKey {
            case token
            case accessToken = "access_token"
        }
    }
    if challenge.lowercased().hasPrefix("basic") { return login?.header }
    guard challenge.lowercased().hasPrefix("bearer ") else { return nil }
    var values: [String: String] = [:]
    for match in challenge.matches(of: /([a-z]+)="([^"]*)"/) {
        values[String(match.1)] = String(match.2)
    }
    guard let realm = values.removeValue(forKey: "realm"), var url = URLComponents(string: realm)
    else { return nil }
    url.queryItems = ["service", "scope"].compactMap { key in
        values[key].map { URLQueryItem(name: key, value: $0) }
    }
    guard let url = url.url else { return nil }
    var request = URLRequest(url: url)
    request.setValue(login?.header, forHTTPHeaderField: "Authorization")
    let reply = try await http.send(request, timeout: registryTimeout)
    let answer = try? JSONDecoder().decode(Answer.self, from: reply.body)
    return (answer?.token ?? answer?.accessToken).map { "Bearer \($0)" }
}
