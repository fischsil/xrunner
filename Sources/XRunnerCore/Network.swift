import Foundation

struct IPv4: Hashable, Comparable, CustomStringConvertible {
    let bits: UInt32

    init(bits: UInt32) {
        self.bits = bits
    }

    init?(_ text: some StringProtocol) {
        var address = in_addr()
        guard inet_pton(AF_INET, String(text), &address) == 1 else { return nil }
        bits = UInt32(bigEndian: address.s_addr)
    }

    var description: String {
        [24, 16, 8, 0].map { String(bits >> $0 & 0xFF) }.joined(separator: ".")
    }

    static func < (a: Self, b: Self) -> Bool { a.bits < b.bits }

    var socketAddress: sockaddr_in {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = bits.bigEndian
        return address
    }
}

struct Subnet: CustomStringConvertible {
    let address: IPv4
    let prefix: Int

    init?(_ text: String) {
        let parts = text.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[1].utf8.allSatisfy({ (0x30...0x39).contains($0) }),
            let address = IPv4(parts[0]), let prefix = Int(parts[1]), prefix <= 32
        else { return nil }
        self.address = address
        self.prefix = prefix
    }

    var network: IPv4 {
        IPv4(bits: prefix == 0 ? 0 : address.bits & (UInt32.max << UInt32(32 - prefix)))
    }

    var description: String { "\(address)/\(prefix)" }
}

/// Softnet lets a guest reach the host by default, so the host is blocked
/// explicitly and only its DNS resolver stays open. Rules with a port win over
/// rules without one, then the longest prefix wins.
func softnetArguments(_ network: Config.Network, host: [IPv4]) -> [String] {
    let allow =
        ["out proto udp @host port 53", "out proto tcp @host port 53"]
        + network.allow.compactMap(Subnet.init).map { "out \($0)" }
    var block = ["in 0.0.0.0/0", "out @host", "out 224.0.0.0/4"]
    if network.blockInternet { block.append("out 0.0.0.0/0") }
    block += host.map { "out \($0)/32" }
    return [
        "--net-softnet",
        "--net-softnet-allow=\(allow.joined(separator: ","))",
        "--net-softnet-block=\(block.joined(separator: ","))",
    ]
}

func hostAddresses() throws -> [IPv4] {
    var list: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&list) == 0 else { throw systemError("read the host addresses") }
    defer { freeifaddrs(list) }
    var found: Set<IPv4> = []
    var next = list
    while let entry = next?.pointee {
        next = entry.ifa_next
        guard let address = entry.ifa_addr, address.pointee.sa_family == sa_family_t(AF_INET)
        else { continue }
        let raw = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
            $0.pointee.sin_addr.s_addr
        }
        let ip = IPv4(bits: UInt32(bigEndian: raw))
        if ip.bits >> 24 != 127 { found.insert(ip) }
    }
    return found.sorted()
}
