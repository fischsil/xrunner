import Foundation
import Synchronization

@testable import XRunnerCore

final class WebServer: Sendable {
    struct Request: Sendable {
        var method = ""
        var path = ""
        var query = ""
        var headers: [String: String] = [:]
        var body = Data()

        var json: NSDictionary? {
            try? JSONSerialization.jsonObject(with: body) as? NSDictionary
        }
    }

    struct Answer: Sendable {
        var status = 200
        var body = Data()
        var headers: [String: String] = [:]

        static func json(_ status: Int = 200, _ text: String) -> Self {
            Self(status: status, body: Data(text.utf8))
        }

        static func status(_ status: Int) -> Self { Self(status: status) }
    }

    typealias Handler = @Sendable (Request) -> Answer?

    let url: String
    private let socket: Int32
    private let handlers = Mutex<[Handler]>([])
    private let log = Mutex<[Request]>([])

    var requests: [Request] { log.withLock { $0 } }

    init() throws {
        signal(SIGPIPE, SIG_IGN)
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        var address = IPv4(bits: 0x7F00_0001).socketAddress
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(socket, $0, size) == 0 && listen(socket, 16) == 0
                    && getsockname(socket, $0, &size) == 0
            }
        }
        guard bound else { throw systemError("start the test server") }
        self.socket = socket
        url = "http://127.0.0.1:\(UInt16(bigEndian: address.sin_port))"
        Thread.detachNewThread { [weak self] in
            while case let client = accept(socket, nil, nil), client >= 0 {
                Thread.detachNewThread { [weak self] in
                    self?.serve(client)
                    close(client)
                }
            }
        }
    }

    deinit {
        shutdown(socket, SHUT_RDWR)
        close(socket)
    }

    func on(_ handler: @escaping Handler) {
        handlers.withLock { $0.insert(handler, at: 0) }
    }

    func on(_ method: String, _ path: String, _ answer: Answer) {
        on { $0.method == method && $0.path == path ? answer : nil }
    }

    private func serve(_ client: Int32) {
        var bytes = Data()
        let end = Data("\r\n\r\n".utf8)
        while bytes.range(of: end) == nil {
            let chunk = readSome(client)
            if chunk.isEmpty { return }
            bytes += chunk
        }
        guard let split = bytes.range(of: end) else { return }
        let lines = String(decoding: bytes[..<split.lowerBound], as: UTF8.self)
            .components(separatedBy: "\r\n")
        let start = lines[0].split(separator: " ")
        let target = start[1].split(separator: "?", maxSplits: 1)
        var request = Request()
        request.method = String(start[0])
        request.path = String(target[0])
        request.query = target.count > 1 ? String(target[1]) : ""
        for line in lines.dropFirst() {
            let parts = line.split(separator: ":", maxSplits: 1)
            request.headers[parts[0].lowercased()] = parts[1].trimmingCharacters(in: .whitespaces)
        }
        request.body = Data(bytes[split.upperBound...])
        let length = Int(request.headers["content-length"] ?? "") ?? 0
        while request.body.count < length {
            let chunk = readSome(client)
            if chunk.isEmpty { return }
            request.body += chunk
        }
        let seen = request
        log.withLock { $0.append(seen) }
        let answer = handlers.withLock { $0 }.lazy.compactMap { $0(seen) }.first ?? .status(404)
        var head = "HTTP/1.1 \(answer.status) X\r\nConnection: close\r\n"
        head += "Content-Length: \(answer.body.count)\r\n"
        for (name, value) in answer.headers { head += "\(name): \(value)\r\n" }
        _ = writeAll(client, Array((head + "\r\n").utf8) + Array(answer.body))
    }
}
