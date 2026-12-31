import CryptoKit
import Foundation

private let manifestTypes =
    "application/vnd.oci.image.manifest.v1+json, application/vnd.oci.image.index.v1+json, "
    + "application/vnd.docker.distribution.manifest.v2+json, "
    + "application/vnd.docker.distribution.manifest.list.v2+json"
private let registryTimeout = Duration.seconds(30)

extension Config {
    /// Replaces an image name such as `ghcr.io/you/image:latest` with its current digest.
    public func pinningImages() async throws -> Self {
        var next = self
        next.vm.baseImage = try await context("vm.base_image") {
            try await pinnedImage(vm.baseImage)
        }
        if let linux {
            next.linux?.baseImage = try await context("linux.base_image") {
                try await pinnedImage(linux.baseImage)
            }
        }
        return next
    }
}

func pinnedImage(_ text: String, registry: String? = nil, http: HTTP = HTTP()) async throws
    -> String
{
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
    if reply.status == 401, let challenge = reply.challenge,
        let token = try await anonymousToken(challenge, http)
    {
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        reply = try await http.send(request, timeout: registryTimeout)
    }
    if [401, 403, 404].contains(reply.status) {
        throw Failure("\(text) does not exist, or it is private")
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

private func anonymousToken(_ challenge: String, _ http: HTTP) async throws -> String? {
    struct Answer: Decodable {
        let token: String?
        let accessToken: String?

        enum CodingKeys: String, CodingKey {
            case token
            case accessToken = "access_token"
        }
    }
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
    let reply = try await http.send(URLRequest(url: url), timeout: registryTimeout)
    let answer = try? JSONDecoder().decode(Answer.self, from: reply.body)
    return answer?.token ?? answer?.accessToken
}
