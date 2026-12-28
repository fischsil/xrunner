import Foundation
import Synchronization

// The runner writes one file for each step and deletes it after the upload. An
// open file stays readable. The file of the job itself repeats all steps.
let followJobLog = #"""
    exec /usr/bin/perl -e '
    use strict; $| = 1;
    my $diag = "$ENV{HOME}/actions-runner/_diag";
    my ($job, %known, @open);
    while (1) {
      for my $path ($job ? () : glob("$diag/Worker_*.log")) {
        open(my $log, "<", $path) or next;
        while (<$log>) { if (/"jobId": "([0-9a-f-]{36})"/i) { $job = lc $1; last } }
      }
      if ($job) {
        my @new;
        for my $path (glob("$diag/pages/*.log")) {
          next if $known{$path} || $path !~ /_([0-9a-f-]{36})_\d+\.log$/i;
          $known{$path} = 1;
          next if lc $1 eq $job;
          open(my $file, "<", $path) or next;
          push @new, [(stat $file)[1], $file];
        }
        push @open, map { $_->[1] } sort { $a->[0] <=> $b->[0] } @new;
        for my $file (@open) {
          while (sysread($file, my $data, 65536)) { print $data }
        }
        shift @open while @open > 20;
      }
      select(undef, undef, undef, 0.3);
    }'
    """#

/// The guest controls the text, so it is cleaned
/// and limited.
final class JobLog: Sendable {
    static let maxSize = 4 << 20
    static let maxLine = 8 << 10
    static let kept = 20

    private struct State {
        var file: Int32?
        var line: [UInt8] = []
        var size = 0
    }

    private let path: String
    private let state = Mutex(State())

    init(_ path: String) {
        self.path = path
    }

    static func directory(in state: String) -> String { "\(state)/logs" }

    deinit {
        if let file = state.withLock({ $0.file }) { close(file) }
    }

    func write(_ bytes: [UInt8]) {
        state.withLock { state in
            if state.size >= Self.maxSize { return }
            for byte in bytes {
                if byte == 0x0A {
                    endLine(&state)
                } else if state.line.count < Self.maxLine {
                    state.line.append(byte)
                }
            }
        }
    }

    private func endLine(_ state: inout State) {
        if state.size >= Self.maxSize { return }
        if state.file == nil {
            removeOldLogs()
            state.file = try? SecureFile.createPrivate(path)
        }
        guard let file = state.file else { return }
        let text = clean(String(decoding: state.line, as: UTF8.self)) + "\n"
        state.line = []
        state.size += text.utf8.count
        _ = writeAll(file, Array(text.utf8))
        if state.size >= Self.maxSize {
            _ = writeAll(file, Array("##[warning]The rest of the log is only on GitHub\n".utf8))
        }
    }

    private func clean(_ line: String) -> String {
        let text =
            line.utf8.contains(0x1B)
            ? line.replacing(/\u{1B}\[[0-9;?]*[@-~]/, with: "") : line
        return visible(text.trimmingPrefix(/\u{FEFF}?\d{4}-\d\d-\d\dT[0-9:.]+Z ?/))
    }

    private func removeOldLogs() {
        let directory = URL(filePath: path).deletingLastPathComponent()
        let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey])
        func date(_ file: URL) -> Date {
            (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
        }
        let logs = (files ?? []).filter { $0.pathExtension == "log" }
            .sorted { date($0) > date($1) }
        for old in logs.dropFirst(Self.kept - 1) { try? FileManager.default.removeItem(at: old) }
    }
}

public struct JobLogLine: Equatable, Identifiable, Sendable {
    public enum Kind: Sendable {
        case plain, title, command, warning, error
    }

    public let id: Int
    public let kind: Kind
    public let text: String

    private static let markers: [(String, Kind)] = [
        ("##[group]", .title), ("##[error]", .error), ("##[warning]", .warning),
        ("##[command]", .command), ("[command]", .command),
    ]

    init(id: Int, _ line: Substring) {
        self.id = id
        let marker = Self.markers.first { line.hasPrefix($0.0) }
        kind = marker?.1 ?? .plain
        text = String(line.dropFirst(marker?.0.count ?? 0))
    }
}

public struct JobLogReader: Sendable {
    private static let maxLines = 5000

    public private(set) var lines: [JobLogLine] = []
    private let path: String
    private var offset = 0
    private var count = 0

    public init(_ path: String) {
        self.path = path
    }

    public func next() async -> Self? {
        await onThread {
            var info = stat()
            guard stat(path, &info) == 0, info.st_size > offset,
                let text = try? SecureFile.read(
                    path, .ownerOnly, from: offset, limit: JobLog.maxSize * 2),
                let end = text.lastIndex(of: "\n")
            else { return nil }
            var next = self
            next.offset += text[...end].utf8.count
            for line in text[..<end].split(separator: "\n", omittingEmptySubsequences: false) {
                if line != "##[endgroup]" { next.lines.append(JobLogLine(id: next.count, line)) }
                next.count += 1
            }
            next.lines.removeFirst(max(0, next.lines.count - Self.maxLines))
            return next
        }
    }
}
