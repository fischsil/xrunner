import Foundation
import Testing

@testable import XRunnerCore

@Suite struct JobLogTests {
    @Test func cleansTheText() async throws {
        let directory = try TemporaryDirectory()
        let log = JobLog(directory.file("a.log"))
        log.write(Array("\u{FEFF}2026-12-28T22:31:56.7260140Z ##[group]Run x\n  in".utf8))
        log.write(
            Array("dented\u{1B}[31m red\u{1B}[0m\u{7}\n##[endgroup]\n##[error]bad\npart".utf8))
        let text = "##[group]Run x\n  indented red\n##[endgroup]\n##[error]bad\n"
        #expect(try directory.read("a.log") == text)
        let found = try #require(await JobLogReader(directory.file("a.log")).next())
        #expect(found.lines.map(\.text) == ["Run x", "  indented red", "bad"])
        #expect(found.lines.map(\.kind) == [.title, .plain, .error])
        #expect(await found.next() == nil)
        log.write(Array("\nmore\n".utf8))
        let more = try #require(await found.next())
        #expect(more.lines.map(\.text) == ["Run x", "  indented red", "bad", "part", "more"])
        #expect(more.lines.map(\.id) == [0, 1, 3, 4, 5])
    }

    @Test func limitsTheSizeAndTheNumber() throws {
        let directory = try TemporaryDirectory()
        for index in 0..<30 { JobLog(directory.file("\(index).log")).write([0x78, 0x0A]) }
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(names.count == JobLog.kept && names.contains("29.log"))

        let log = JobLog(directory.file("big.log"))
        log.write([UInt8](repeating: 0x78, count: 1 << 20))
        for _ in 0..<1200 { log.write([UInt8](repeating: 0x79, count: 5000) + [0x0A]) }
        let text = try directory.read("big.log")
        #expect(text.utf8.count < JobLog.maxSize + JobLog.maxLine)
        #expect(text.hasSuffix("only on GitHub\n"))
        #expect(text.prefix { $0 != "\n" }.count == JobLog.maxLine)
    }
}
