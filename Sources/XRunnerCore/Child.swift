import Foundation
import Synchronization

/// A child process in its own process group. It inherits no other descriptors,
/// so parallel children cannot hold each other's pipes open.
public final class Child: Sendable {
    public enum Stream: Sendable {
        case null, pipe
    }

    public enum Exit: Equatable, Sendable, CustomStringConvertible {
        case signal(Int32)
        case status(Int32)

        public var description: String {
            switch self {
            case .signal(let number): "signal \(number)"
            case .status(let code): "exit status \(code)"
            }
        }
    }

    private let pid: pid_t
    public let stdin: Int32?
    public let stdout: Int32?
    public let stderr: Int32?
    private let exited = Latch()
    private let status = Mutex<Int32?>(nil)

    public init(
        _ path: String, _ arguments: [String], environment: [String: String],
        stdin: Stream = .null, output: Stream = .pipe
    ) throws {
        var opened: [Int32] = []
        var childEnds: [Int32] = []
        var started = false
        defer {
            for file in childEnds { close(file) }
            if !started { for file in opened { close(file) } }
        }
        func makePipe(childReads: Bool) throws -> (parent: Int32, child: Int32) {
            var ends: [Int32] = [0, 0]
            guard pipe(&ends) == 0 else { throw systemError("create a pipe") }
            let (parent, child) = childReads ? (ends[1], ends[0]) : (ends[0], ends[1])
            opened.append(parent)
            childEnds.append(child)
            _ = fcntl(parent, F_SETFD, FD_CLOEXEC)
            return (parent, child)
        }

        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attributes)
        }

        var parentEnds: [Int32?] = [nil, nil, nil]
        for (target, piped) in [(0, stdin == .pipe), (1, output == .pipe), (2, output == .pipe)] {
            if piped {
                let ends = try makePipe(childReads: target == 0)
                posix_spawn_file_actions_adddup2(&actions, ends.child, Int32(target))
                parentEnds[target] = ends.parent
            } else {
                posix_spawn_file_actions_addopen(
                    &actions, Int32(target), "/dev/null", target == 0 ? O_RDONLY : O_WRONLY, 0)
            }
        }
        posix_spawn_file_actions_addchdir(&actions, "/")

        var allSignals = sigset_t()
        var noSignals = sigset_t()
        sigfillset(&allSignals)
        sigemptyset(&noSignals)
        posix_spawnattr_setsigdefault(&attributes, &allSignals)
        posix_spawnattr_setsigmask(&attributes, &noSignals)
        posix_spawnattr_setpgroup(&attributes, 0)
        let flags =
            POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT
            | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
        posix_spawnattr_setflags(&attributes, Int16(flags))

        var argv = ([path] + arguments).map { strdup($0) } + [nil]
        var envp = environment.map { strdup("\($0)=\($1)") } + [nil]
        defer { for text in argv + envp { free(text) } }
        var pid: pid_t = 0
        let code = posix_spawn(&pid, path, &actions, &attributes, &argv, &envp)
        guard code == 0 else { throw systemError("start \(path)", code) }
        started = true
        self.pid = pid
        self.stdin = parentEnds[0]
        self.stdout = parentEnds[1]
        self.stderr = parentEnds[2]
        Thread.detachNewThread { self.reap() }
    }

    // The process stays a zombie until the lock is held, so a signal can never
    // reach another process that got the same PID.
    private func reap() {
        var info = siginfo_t()
        while waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) != 0, errno == EINTR {}
        status.withLock {
            var code: Int32 = 0
            while waitpid(pid, &code, 0) < 0, errno == EINTR {}
            $0 = code
        }
        exited.fire()
    }

    public func signal(_ number: Int32) {
        status.withLock { if $0 == nil { _ = kill(pid, number) } }
    }

    func killGroup() {
        status.withLock { if $0 == nil { _ = killpg(pid, SIGKILL) } }
    }

    func waitKillingOnCancel() async -> Exit? {
        await withTaskCancellationHandler {
            await wait()
        } onCancel: {
            killGroup()
        }
    }

    /// Returns nil after a successful exit.
    public func wait() async -> Exit? {
        await exited.waitIgnoringCancellation()
        let code = status.withLock { $0 } ?? 0
        if code & 0x7F != 0 { return .signal(code & 0x7F) }
        return code == 0 ? nil : .status(code >> 8 & 0xFF)
    }
}
