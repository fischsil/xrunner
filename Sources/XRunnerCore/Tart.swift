import Foundation
import Synchronization

/// Data for a guest command. Secrets go here and never into arguments, because
/// arguments are visible in the host and guest process lists.
enum Input: Sendable {
    case none
    case secret(Secret)
    case text(String)
    case data([UInt8])
}

let sharedName = "xrunner"
let rosettaTag = "rosetta"

private let launcher = #"""
    if [ "$(uname)" = Darwin ]; then exec /bin/zsh -lc "$@"; else exec /bin/bash -lc "$@"; fi
    """#

protocol VMs: Sendable {
    func list() async throws -> [String]
    func clone(_ source: String, to name: String) async throws
    func resize(_ name: String, cpus: Int, memoryMB: Int, diskGB: Int?) async throws
    func rename(_ name: String, to newName: String) async throws
    func start(_ name: String, sharing directory: String?, rosetta: Bool) throws -> Latch
    func waitReady(_ name: String) async throws
    func execute(_ name: String, _ script: String, _ arguments: [String], _ input: Input)
        async throws -> String
    func stream(_ name: String, _ script: String, to sink: @escaping @Sendable ([UInt8]) -> Void)
        async throws
    func destroy(_ name: String) async throws
    func removeDownloads(except bases: [String]) async throws
}

extension VMs {
    func start(_ name: String, rosetta: Bool) throws -> Latch {
        try start(name, sharing: nil, rosetta: rosetta)
    }
}

final class Tart: VMs {
    private struct Running {
        let child: Child
        let exited: Latch
    }

    private let binary: String
    private let environment: [String: String]
    private let network: Config.Network
    private let showWindow: Bool
    private let running = Mutex<[String: Running]>([:])
    private let login: @Sendable (String) throws -> RegistryLogin?
    private let onDownload: @Sendable (Snapshot.Download?) -> Void

    init(
        tools: Config.Tools, home: String, network: Config.Network, showWindow: Bool = false,
        login: @escaping @Sendable (String) throws -> RegistryLogin? = { _ in nil },
        onDownload: @escaping @Sendable (Snapshot.Download?) -> Void = { _ in }
    ) throws {
        self.login = login
        self.onDownload = onDownload
        self.showWindow = showWindow
        let softnet = try realPath(tools.softnet, "softnet")
        let directory = (softnet as NSString).deletingLastPathComponent
        var environment = hostEnvironment()
        environment["PATH"] = "\(directory):/usr/bin:/bin:/usr/sbin:/sbin"
        environment["TART_HOME"] = home
        environment["TART_NO_AUTO_PRUNE"] = "1"
        environment["LANG"] = "en_US.UTF-8"
        self.environment = environment
        self.network = network
        binary = tools.tart
    }

    private func spawn(
        _ arguments: [String], extra: [String: String] = [:], stdin: Child.Stream = .null,
        output: Child.Stream = .pipe
    ) throws -> Child {
        let environment = environment.merging(extra) { $1 }
        return try Child(binary, arguments, environment: environment, stdin: stdin, output: output)
    }

    @discardableResult
    private func run(_ arguments: String...) async throws -> String { try await run(arguments) }

    @discardableResult
    private func run(_ arguments: [String]) async throws -> String {
        let child = try spawn(arguments)
        return try await drive(child, arguments[0], .none)
    }

    func destroyLeftovers(_ prefixes: [String]) async throws {
        var failure: (any Error)?
        for name in try await list() where prefixes.contains(where: name.hasPrefix) {
            Log.warn("removing leftover VM vm=\(name)")
            do { try await destroy(name) } catch { failure = error }
        }
        if let failure { throw failure }
    }

    func killAll() {
        for process in running.withLock({ $0 }).values { process.child.killGroup() }
    }

    func list() async throws -> [String] { try await list("local") }

    private func list(_ source: String) async throws -> [String] {
        struct Entry: Decodable {
            let name: String
            enum CodingKeys: String, CodingKey { case name = "Name" }
        }
        let child = try spawn(["list", "--source", source, "--format", "json"])
        return try await context("tart list") {
            let output = try await withLimit(.seconds(60)) { try await collect(child) }
            return try JSONDecoder().decode([Entry].self, from: output).map(\.name)
        }
    }

    func clone(_ source: String, to name: String) async throws {
        let login = try await onThread { [login] in try login(source) }
        let extra = login.map {
            [
                "TART_REGISTRY_HOSTNAME": $0.host, "TART_REGISTRY_USERNAME": $0.username,
                "TART_REGISTRY_PASSWORD": $0.token.reveal(),
            ]
        }
        let child = try spawn(["clone", source, name], extra: extra ?? [:])
        let progress = Mutex(DownloadProgress())
        defer { onDownload(nil) }
        _ = try await drive(child, "clone", .none) { [onDownload] line in
            onDownload(
                progress.withLock {
                    $0.read(line)
                    return $0.current
                })
        }
    }

    func removeDownloads(except bases: [String]) async throws {
        for name in try await list("oci") where !bases.contains(name) {
            Log.info("removing unused base image image=\(name)")
            try await run("delete", name)
        }
    }

    func resize(_ name: String, cpus: Int, memoryMB: Int, diskGB: Int?) async throws {
        try await run(
            ["set", name, "--cpu", String(cpus), "--memory", String(memoryMB)]
                + (diskGB.map { ["--disk-size", String($0)] } ?? []))
    }

    func rename(_ name: String, to newName: String) async throws {
        try await run("rename", name, newName)
    }

    func start(_ name: String, sharing directory: String?, rosetta: Bool) throws -> Latch {
        let options =
            (showWindow ? [] : ["--no-graphics"])
            + ["--no-audio", "--no-clipboard", "--no-usb-accessories"]
            + (directory.map { ["--dir=\(sharedName):\($0):ro"] } ?? [])
            + (rosetta ? ["--rosetta=\(rosettaTag)"] : [])
        let arguments =
            ["run"] + options
            + softnetArguments(network, host: try hostAddresses()) + [name]
        let child = try spawn(arguments)
        let exited = Latch()
        running.withLock { $0[name] = Running(child: child, exited: exited) }
        Task {
            defer { exited.fire() }
            do {
                _ = try await drive(child, "run", .none)
                Log.debug("VM process exited vm=\(name)")
            } catch {
                Log.debug("VM process exited vm=\(name): \(error)")
            }
        }
        return exited
    }

    func waitReady(_ name: String) async throws {
        while true {
            let child = try spawn(["exec", name, "/usr/bin/true"], output: .null)
            let ready = try? await withLimit(.seconds(10)) {
                try await drive(child, "exec", .none)
            }
            if ready != nil { return }
            try await Task.sleep(for: .seconds(2))
        }
    }

    func execute(_ name: String, _ script: String, _ arguments: [String], _ input: Input)
        async throws -> String
    {
        var argv = ["exec"]
        var stdin = Child.Stream.pipe
        if case .none = input { stdin = .null } else { argv.append("-i") }
        argv += [name, "/bin/sh", "-c", launcher, "sh", script, "xrunner"] + arguments
        let child = try spawn(argv, stdin: stdin)
        return try await drive(child, "exec", input)
    }

    func stream(_ name: String, _ script: String, to sink: @escaping @Sendable ([UInt8]) -> Void)
        async throws
    {
        let child = try spawn(["exec", name, "/bin/sh", "-c", launcher, "sh", script])
        try await context("tart exec") {
            try await follow(child) { if let file = $0 { drain(file, sink) } }
        }
    }

    func destroy(_ name: String) async throws {
        try await context("destroy VM \(name)") {
            try await withLimit(.seconds(120)) { [self] in
                let process = running.withLock { $0[name] }
                let existed = try await list().contains(name)
                if existed {
                    do { try await run("stop", "--timeout", "5", name) } catch {
                        Log.debug("\(error) vm=\(name)")
                    }
                }
                if let process {
                    do {
                        try await withLimit(.seconds(5)) { try await process.exited.wait() }
                    } catch {
                        process.child.killGroup()
                        try await process.exited.wait()
                    }
                }
                var failure: any Error = Failure("tart did not delete it")
                if existed {
                    do { try await run("delete", name) } catch { failure = error }
                }
                if try await list().contains(name) { throw failure }
                running.withLock { $0[name] = nil }
            }
        }
    }
}

func onThread<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in
        Thread.detachNewThread { continuation.resume(returning: work()) }
    }
}

func onThread<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await onThread { Result { try work() } }.get()
}

private func readAll(_ file: Int32?) -> [UInt8] {
    var bytes: [UInt8] = []
    if let file { drain(file) { if bytes.count < 16 << 20 { bytes += $0 } } }
    return bytes
}

private func follow<T: Sendable>(
    _ child: Child, _ read: @escaping @Sendable (Int32?) -> T
) async throws -> T {
    async let output = onThread { read(child.stdout) }
    async let errors = onThread { readAll(child.stderr) }
    let problem = await child.waitKillingOnCancel()
    let (out, err) = await (output, errors)
    try Task.checkCancellation()
    if let problem {
        throw Failure("\(problem): \(printable(String(decoding: err.suffix(1024), as: UTF8.self)))")
    }
    return out
}

func collect(_ child: Child) async throws -> Data {
    Data(try await follow(child, readAll))
}

private func drive(
    _ child: Child, _ operation: String, _ input: Input,
    onLine: (@Sendable (String) -> Void)? = nil
) async throws -> String {
    let output = OutputPump(operation, child.stdout, onLine)
    let errors = OutputPump(operation, child.stderr)
    if let stdin = child.stdin {
        Thread.detachNewThread {
            if !feed(stdin, input) { Log.debug("command closed its input early op=\(operation)") }
            close(stdin)
        }
    }
    let problem = await child.waitKillingOnCancel()
    // A grandchild can keep the pipes open after the command exits.
    try? await withLimit(.seconds(5)) {
        try await output.done.wait()
        try await errors.done.wait()
    }
    try Task.checkCancellation()
    guard let problem else { return output.tail }
    let detail = errors.tail
    throw Failure("tart \(operation): \(problem)" + (detail.isEmpty ? "" : ": \(detail)"))
}

private func feed(_ stdin: Int32, _ input: Input) -> Bool {
    switch input {
    case .none: return true
    case .secret(let secret): return writeAll(stdin, secret.reveal())
    case .text(let text): return writeAll(stdin, text)
    case .data(let bytes): return writeAll(stdin, bytes)
    }
}

private final class OutputPump: Sendable {
    let done = Latch()
    private let log: Mutex<OutputLog>

    init(
        _ operation: String, _ file: Int32?, _ onLine: (@Sendable (String) -> Void)? = nil
    ) {
        log = Mutex(OutputLog(operation, onLine))
        guard let file else {
            done.fire()
            return
        }
        Thread.detachNewThread { [self] in
            drain(file) { chunk in log.withLock { $0.push(chunk) } }
            log.withLock { $0.endLine() }
            done.fire()
        }
    }

    var tail: String {
        log.withLock { printable(String(decoding: $0.tail, as: UTF8.self)) }
    }
}

/// Reads the lines that `tart clone` prints while it downloads an image.
struct DownloadProgress {
    private(set) var current: Snapshot.Download?

    mutating func read(_ line: String) {
        if let match = line.wholeMatch(of: /pulling disk \(([0-9.]{1,8}) GB compressed\)\.\.\./) {
            current = .init(percent: 0, gigabytes: String(match.1))
        } else if let match = line.wholeMatch(of: /([0-9]{1,3})%/), let percent = Int(match.1) {
            current?.percent = min(percent, 100)
        } else if line.hasPrefix("pulling NVRAM") {
            current = nil
        }
    }
}

struct OutputLog {
    static let maxLine = 512
    static let maxTail = 1024
    static let maxLogged = 256 << 10

    private let operation: String
    private let onLine: (@Sendable (String) -> Void)?
    private(set) var line: [UInt8] = []
    private(set) var tail: [UInt8] = []
    private(set) var logged = 0

    init(_ operation: String, _ onLine: (@Sendable (String) -> Void)? = nil) {
        self.operation = operation
        self.onLine = onLine
    }

    mutating func push(_ bytes: [UInt8]) {
        for byte in bytes {
            if byte == 0x0A || byte == 0x0D {
                endLine()
            } else if line.count < Self.maxLine {
                line.append(byte)
            }
        }
        tail = (tail + bytes.suffix(Self.maxTail)).suffix(Self.maxTail)
    }

    mutating func endLine() {
        let text = printable(String(decoding: line, as: UTF8.self))
        line = []
        onLine?(text)
        if text.isEmpty || logged >= Self.maxLogged { return }
        logged += text.utf8.count
        let limited = logged >= Self.maxLogged
        Log.info(
            "tart \(operation): \(limited ? "output limit reached, the rest is dropped" : text)")
    }
}
