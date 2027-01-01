import Foundation
import Virtualization

enum Doctor {
    static func check(_ config: Config) async throws {
        try require(geteuid() != 0, "do not run xrunner as root")
        let system = ProcessInfo.processInfo.operatingSystemVersion
        try compare(
            "macOS", [system.majorVersion, system.minorVersion, system.patchVersion], [26, 0, 0])
        try await tool("tart", config.tools.tart, minimum: [2, 43, 0])
        try await tool("softnet", config.tools.softnet, minimum: [0, 26, 0])
        try checkSetuid(config.tools.softnet)
        if config.linux?.rosetta == true {
            try checkRosetta(VZLinuxRosettaDirectoryShare.availability)
        }
    }

    static func checkRosetta(_ availability: VZLinuxRosettaAvailability) throws {
        try require(
            availability != .notSupported,
            "linux.rosetta: this Mac does not support it, set it to false")
        try require(
            availability == .installed,
            "linux.rosetta: Rosetta is not installed. Set it to false, or run:\n"
                + "softwareupdate --install-rosetta")
    }

    static func checkSetuid(_ path: String) throws {
        let shown = try realPath(path, "softnet")
        var info = stat()
        guard stat(shown, &info) == 0 else { throw systemError(shown) }
        try require(
            info.st_uid == 0 && info.st_mode & S_ISUID != 0,
            "softnet cannot isolate the network without root rights. Run:\n"
                + "sudo chown root:wheel '\(shown)' && sudo chmod 4755 '\(shown)'")
        try require(
            info.st_mode & 0o022 == 0, "\(shown): must not be writable by group or others")
    }

    private static func tool(_ name: String, _ path: String, minimum: [Int]) async throws {
        let child = try Child(path, ["--version"], environment: [:])
        let output = try await context(name) {
            try await withLimit(.seconds(20)) { try await collect(child) }
        }
        let found = try parseVersion(String(decoding: output, as: UTF8.self))
            .orThrow("\(name): unknown version")
        try compare(name, found, minimum)
    }

    private static func compare(_ name: String, _ found: [Int], _ minimum: [Int]) throws {
        func text(_ parts: [Int]) -> String { parts.map(String.init).joined(separator: ".") }
        try require(
            !found.lexicographicallyPrecedes(minimum),
            "\(name): version \(text(found)) is too old, \(text(minimum)) or later is required")
    }

    static func parseVersion(_ text: String) -> [Int]? {
        let words = text.split(whereSeparator: \.isWhitespace)
        guard let word = words.first(where: { ("0"..."9").contains($0.first ?? " ") }),
            let core = word.split(whereSeparator: { "-+".contains($0) }).first
        else { return nil }
        let parts = core.split(separator: ".", omittingEmptySubsequences: false).prefix(3)
            .map { Int($0) }
        let numbers = parts.compactMap(\.self)
        guard numbers.count == parts.count else { return nil }
        return numbers + Array(repeating: 0, count: 3 - numbers.count)
    }
}
