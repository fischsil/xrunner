import CryptoKit
import Foundation
import Testing

@testable import XRunnerCore

private let tartManifest = #"{"layers":[{"mediaType":"application/vnd.cirruslabs.tart.disk.v2"}]}"#

@Suite struct RegistryTests {
    private let server: WebServer

    init() throws { server = try WebServer() }

    private func pin(_ text: String, _ login: RegistryLogin? = nil) async throws -> String {
        try await pinnedImage(
            text, login: { login }, registry: server.url, http: HTTP(httpsOnly: false))
    }

    @Test func replacesTheTagWithTheDigest() async throws {
        let url = server.url
        server.on { request in
            switch (request.path, request.headers["authorization"]) {
            case ("/token", _) where request.query.contains("scope=repository:me/vm:pull"):
                return .json(200, #"{"token":"t"}"#)
            case ("/v2/me/vm/manifests/v1", "Bearer t"), ("/v2/me/vm/manifests/latest", "Bearer t"):
                return .json(200, tartManifest)
            case ("/v2/me/vm/manifests/v1", nil), ("/v2/me/vm/manifests/latest", nil):
                let challenge =
                    #"Bearer realm="\#(url)/token",service="s",scope="repository:me/vm:pull""#
                return .init(status: 401, headers: ["WWW-Authenticate": challenge])
            default: return nil
            }
        }
        let digest = hex(SHA256.hash(data: Data(tartManifest.utf8)))
        #expect(try await pin(" ghcr.io/me/vm:v1 ") == "ghcr.io/me/vm@sha256:\(digest)")
        #expect(try await pin("ghcr.io/me/vm") == "ghcr.io/me/vm@sha256:\(digest)")
    }

    @Test(arguments: ["Bearer", "Basic"])
    func logsInForAPrivateImage(scheme: String) async throws {
        let url = server.url
        let login = RegistryLogin(host: "ghcr.io", username: "me", token: Secret("pw"))
        server.on { request in
            let header = request.headers["authorization"]
            if request.path == "/token" {
                return header == login.header ? .json(200, #"{"access_token":"t"}"#) : .status(401)
            }
            if header == (scheme == "Basic" ? login.header : "Bearer t") {
                return .json(200, tartManifest)
            }
            return .init(
                status: 401, headers: ["WWW-Authenticate": #"\#(scheme) realm="\#(url)/token""#])
        }
        #expect(try await pin("ghcr.io/me/vm", login).hasPrefix("ghcr.io/me/vm@sha256:"))
        #expect(await failure { try await pin("ghcr.io/me/vm") }.contains("it is private"))
    }

    @Test func keepsAPinnedImageWithoutARequest() async throws {
        let pinned = Config.Linux().baseImage
        #expect(try await pin(pinned) == pinned)
        #expect(server.requests.isEmpty)
        let config = try Config.parse(withLinux)
        #expect(try await config.pinningImages { try await pin($0) } == config)
    }

    @Test func refusesOtherImages() async throws {
        server.on("GET", "/v2/me/container/manifests/latest", .json(200, #"{"layers":[]}"#))
        #expect(await failure { try await pin("ghcr.io/me/container") }.contains("not a Tart VM"))
        #expect(await failure { try await pin("ghcr.io/me/gone") }.contains("does not exist"))
        for name in ["ubuntu", "me/vm", "https://ghcr.io/me/vm", "ghcr.io/me/vm:a b", ""] {
            #expect(await failure { try await pin(name) }.contains("enter the registry"))
        }
        #expect(server.requests.count == 2)
    }
}
