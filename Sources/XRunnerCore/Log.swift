import Foundation
import Synchronization

public enum Log {
    public static let errorPrefix = "error: "

    private static let debugEnabled = Atomic(false)

    public static func enableDebug() {
        debugEnabled.store(true, ordering: .relaxed)
    }

    static func debug(_ message: @autoclosure () -> String) {
        if debugEnabled.load(ordering: .relaxed) { write("DEBUG", message()) }
    }

    static func info(_ message: String) { write(" INFO", message) }
    static func warn(_ message: String) { write(" WARN", message) }
    static func error(_ message: String) { write("ERROR", message) }

    private static func write(_ level: String, _ message: String) {
        let line = "\(Date().formatted(.iso8601)) \(level) \(printable(message))\n"
        _ = writeAll(STDERR_FILENO, line)
    }
}

func printable(_ text: String) -> String {
    visible(text).trimmingCharacters(in: .whitespaces)
}

func visible(_ text: some StringProtocol) -> String {
    let kept = text.unicodeScalars.compactMap { scalar -> Unicode.Scalar? in
        if scalar.properties.isWhitespace { return " " }
        let visible =
            (0x21...0x7E).contains(scalar.value)
            || (!scalar.isASCII && scalar.properties.isAlphabetic)
            || scalar.properties.numericType != nil
        return visible ? scalar : nil
    }
    var out = String.UnicodeScalarView()
    out.append(contentsOf: kept)
    return String(out)
}

public func writeAll(_ descriptor: Int32, _ text: String) -> Bool {
    writeAll(descriptor, Array(text.utf8))
}

public func writeAll(_ descriptor: Int32, _ bytes: [UInt8]) -> Bool {
    var rest = bytes[...]
    while !rest.isEmpty {
        let count = rest.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
        if count > 0 {
            rest = rest.dropFirst(count)
        } else if errno != EINTR {
            return false
        }
    }
    return true
}

public func lines(of file: Int32) -> AsyncStream<String> {
    AsyncStream { continuation in
        Thread.detachNewThread {
            var line: [UInt8] = []
            drain(file) { chunk in
                for byte in chunk {
                    if byte == 0x0A {
                        continuation.yield(String(decoding: line, as: UTF8.self))
                        line = []
                    } else if line.count < 1 << 20 {
                        line.append(byte)
                    }
                }
            }
            if !line.isEmpty { continuation.yield(String(decoding: line, as: UTF8.self)) }
            continuation.finish()
        }
    }
}

func drain(_ file: Int32, _ sink: ([UInt8]) -> Void) {
    defer { close(file) }
    while case let chunk = readSome(file), !chunk.isEmpty { sink(chunk) }
}

public func readSome(_ descriptor: Int32, _ size: Int = 64 << 10) -> [UInt8] {
    var buffer = [UInt8](repeating: 0, count: size)
    while true {
        let count = read(descriptor, &buffer, size)
        if count >= 0 { return Array(buffer.prefix(count)) }
        if errno != EINTR { return [] }
    }
}
