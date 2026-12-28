import Foundation
import XRunnerCore

let usage = """
    Usage: xrunner [--config FILE] COMMAND

    Commands:
      check         Check the config, the host tools and the GitHub login
      bake          Build the VM image
      verify        Boot a VM and test that it cannot reach this host
      run           Run jobs until SIGINT or SIGTERM
      run --events  Also write the status to stdout as JSON lines, stop when stdin closes
      unregister    Delete the scale set from GitHub

    """

func printError(_ text: String) {
    _ = writeAll(STDERR_FILENO, Array("\(text)\n".utf8))
}

func fail(_ text: String) -> Never {
    printError("\(text)\n\n\(usage)")
    exit(2)
}

var action: Action?
var path = Config.defaultPath
var events = false
var arguments = CommandLine.arguments.dropFirst()
while let argument = arguments.popFirst() {
    switch argument {
    case "-h", "--help":
        say(usage)
        exit(0)
    case "--config":
        guard let file = arguments.popFirst() else { fail("--config needs a file") }
        path = URL(filePath: file).path
    case "--events": events = true
    default:
        guard let next = Action(rawValue: argument) else {
            fail("unknown argument \(argument.debugDescription)")
        }
        if action != nil { fail("only one command is allowed") }
        action = next
    }
}
guard let action else { fail("a command is required") }
if events, action != .run { fail("--events is only valid for run") }

signal(SIGPIPE, SIG_IGN)
let monitor = Monitor()
let stop = Latch()
if events {
    monitor.write(to: STDOUT_FILENO)
    // Log lines are dropped if the app hangs, so it cannot stall the VM cleanup.
    var info = stat()
    if fstat(STDERR_FILENO, &info) == 0, info.st_mode & S_IFMT == S_IFIFO {
        _ = fcntl(STDERR_FILENO, F_SETFL, O_NONBLOCK)
    }
    // The app holds the other end of the pipe. The pipe also closes when the
    // app crashes, so the VMs never outlive it.
    Thread.detachNewThread {
        var byte: UInt8 = 0
        while true {
            let count = read(STDIN_FILENO, &byte, 1)
            if count == 0 || (count < 0 && errno != EINTR) { break }
        }
        stop.fire()
    }
}

nonisolated func watchSignals(_ stop: Latch) {
    for number in [SIGINT, SIGTERM] {
        signal(number, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
        // The handler keeps its source alive.
        source.setEventHandler { [source] in
            _ = source
            stop.fire()
        }
        source.resume()
    }
}

var code: Int32 = 0
do {
    let config = try Config.load(path)
    if config.debug { Log.enableDebug() }
    try await Engine(config, monitor: monitor, stop: stop).execute(action) {
        watchSignals(stop)
    }
    monitor.enter(.stopped)
} catch {
    monitor.enter(.stopped, error: error)
    printError("error: \(error)")
    code = 1
}
monitor.flush()
exit(code)
