import Foundation

let verifyPrefix = "verify-"

private let addresses = #"""
    set -e
    if [ "$(uname)" = Darwin ]; then
      echo "$(route -n get default | awk '/gateway:/ {print $2}') $(ipconfig getifaddr en0)"
    else
      ip -4 route get 1.1.1.1 | sed -nE 's/.* via ([0-9.]+) .* src ([0-9.]+) .*/\1 \2/p'
    fi
    """#

private let internet = "curl -sS -o /dev/null --max-time 20 https://github.com"

private let connect = #"""
    command -v nc > /dev/null || { echo missing; exit; }
    connect_limit=
    if [ "$(uname)" = Darwin ]; then connect_limit=-G3; fi
    if nc -z $connect_limit -w 3 "$1" "$2" 2> /dev/null; then echo open; else echo blocked; fi
    """#

func verify(
    _ vms: some VMs, image: String, rosetta: Bool, boot: Duration, reachesInternet: Bool
) async throws {
    let vm = verifyPrefix + String(getpid())
    let result: Result<Void, any Error>
    do {
        try await vms.clone(image, to: vm)
        let exited = try vms.start(vm, rosetta: rosetta)
        try await unless(exited, "the VM exited") {
            try await runChecks(vms, vm, boot, reachesInternet)
        }
        result = .success(())
    } catch { result = .failure(error) }
    if !Task.isCancelled { try await vms.destroy(vm) }
    try result.get()
}

private func runChecks(_ vms: some VMs, _ vm: String, _ boot: Duration, _ reachesInternet: Bool)
    async throws
{
    try await withLimit(boot, "boot timeout") { try await vms.waitReady(vm) }
    let output = try await vms.execute(vm, addresses, [], .none)
    let found = output.split(whereSeparator: \.isWhitespace).suffix(2).compactMap { IPv4($0) }
    guard found.count == 2 else { throw Failure("cannot read the guest addresses") }
    let (gateway, guest) = (found[0], found[1])

    if reachesInternet {
        _ = try await context("the guest cannot reach GitHub") {
            try await vms.execute(vm, internet, [], .none)
        }
        let answer = try await vms.execute(vm, connect, ["github.com", "443"], .none)
        try require(answer.hasSuffix("open"), "the port test does not work in the guest")
        say("ok    guest resolves DNS and reaches https://github.com")
    }

    let (listener, port) = try openListener(on: IPv4(bits: 0))
    defer { close(listener) }
    var tested = 0
    var failures = 0
    func report(_ blocked: Bool, _ path: String) {
        say("\(blocked ? "ok   " : "FAIL ") \(path)")
        failures += blocked ? 0 : 1
    }
    for ip in Set(try hostAddresses() + [gateway]).sorted() {
        guard await connects(ip, port) else {
            say("skip  \(ip): the host cannot reach its own test port there")
            continue
        }
        let answer = try await vms.execute(vm, connect, ["\(ip)", "\(port)"], .none)
        report(answer.hasSuffix("blocked"), "guest to host \(ip)")
        tested += 1
    }
    try require(tested > 0, "no host address could be tested")

    report(await !connects(guest, 22), "host to guest \(guest) port 22")
    try require(failures == 0, "\(failures) isolation checks failed")
}

func openListener(on ip: IPv4) throws -> (Int32, UInt16) {
    let socket = socket(AF_INET, SOCK_STREAM, 0)
    guard socket >= 0 else { throw systemError("open a test port") }
    _ = fcntl(socket, F_SETFD, FD_CLOEXEC)
    var address = ip.socketAddress
    var size = socklen_t(MemoryLayout<sockaddr_in>.size)
    let ready = withUnsafeMutablePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(socket, $0, size) == 0 && listen(socket, 16) == 0
                && getsockname(socket, $0, &size) == 0
        }
    }
    guard ready else {
        defer { close(socket) }
        throw systemError("open a test port")
    }
    return (socket, UInt16(bigEndian: address.sin_port))
}

func connects(_ ip: IPv4, _ port: UInt16) async -> Bool {
    await onThread {
        let socket = socket(AF_INET, SOCK_STREAM, 0)
        guard socket >= 0 else { return false }
        defer { close(socket) }
        _ = fcntl(socket, F_SETFD, FD_CLOEXEC)
        _ = fcntl(socket, F_SETFL, O_NONBLOCK)
        var address = ip.socketAddress
        address.sin_port = port.bigEndian
        let started = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if started == 0 { return true }
        guard errno == EINPROGRESS else { return false }
        var poller = pollfd(fd: socket, events: Int16(POLLOUT), revents: 0)
        guard poll(&poller, 1, 3000) == 1 else { return false }
        var error: Int32 = 0
        var size = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(socket, SOL_SOCKET, SO_ERROR, &error, &size)
        return error == 0
    }
}

public func say(_ text: String) {
    _ = writeAll(STDOUT_FILENO, "\(text)\n")
}
