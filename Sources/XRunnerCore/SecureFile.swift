import Foundation

enum SecureFile {
    enum Access: mode_t {
        case ownerOnly = 0o077
        case ownerWrites = 0o022
    }

    static func read(_ path: String, _ access: Access, from offset: Int = 0, limit: Int) throws
        -> String
    {
        let file = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else {
            throw errno == ELOOP
                ? Failure("\(path): must not be a symbolic link") : systemError("open \(path)")
        }
        defer { close(file) }
        var info = stat()
        guard fstat(file, &info) == 0 else { throw systemError(path) }
        try require(info.st_mode & S_IFMT == S_IFREG, "\(path): must be a regular file")
        try check(path, info, access)
        guard offset == 0 || lseek(file, off_t(offset), SEEK_SET) >= 0 else {
            throw systemError(path)
        }

        var bytes: [UInt8] = []
        while true {
            let chunk = readSome(file)
            if chunk.isEmpty { break }
            bytes += chunk
            try require(bytes.count <= limit, "\(path): larger than \(limit) bytes")
        }
        return try String(validating: bytes, as: UTF8.self).orThrow("\(path): must be UTF-8 text")
    }

    static func checkDirectory(_ path: String, _ access: Access) throws {
        var info = stat()
        guard lstat(path, &info) == 0 else { throw systemError(path) }
        try require(info.st_mode & S_IFMT == S_IFDIR, "\(path): must be a directory")
        try check(path, info, access)
    }

    static func privateDirectory(_ path: String) throws {
        try FileManager.default.createDirectory(
            atPath: path, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try checkDirectory(path, .ownerOnly)
    }

    static func createPrivate(_ path: String) throws -> Int32 {
        let file = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw systemError("create \(path)") }
        return file
    }

    static func replace(_ path: String, _ text: String) throws {
        let directory = (path as NSString).deletingLastPathComponent
        if !FileManager.default.fileExists(atPath: directory) {
            try privateDirectory(directory)
        }
        let draft = path + ".new"
        let file = try createPrivate(draft)
        defer { close(file) }
        guard fchmod(file, 0o600) == 0, writeAll(file, Array(text.utf8)), fsync(file) == 0,
            rename(draft, path) == 0
        else {
            let error = systemError("replace \(path)")
            unlink(draft)
            throw error
        }
    }

    private static func check(_ path: String, _ info: stat, _ access: Access) throws {
        try require(info.st_uid == getuid(), "\(path): must be owned by the current user")
        let mode = info.st_mode & 0o777
        let bad = mode & access.rawValue
        try require(
            bad == 0,
            "\(path): mode 0\(String(mode, radix: 8)) is too open, remove 0\(String(bad, radix: 8))"
        )
    }
}
