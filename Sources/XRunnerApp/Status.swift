import SwiftUI
import XRunnerCore

struct Status {
    let title: String
    let detail: String
    let symbol: String
    let color: Color
    var menuText: String?
    var isWorking = false
    var progress: Double?
}

extension AppModel {
    var status: Status {
        switch activity {
        case .none:
            if let problem {
                return Status(
                    title: "Stopped with an error", detail: problem,
                    symbol: "exclamationmark.triangle.fill", color: .red)
            }
            return Status(
                title: "Stopped", detail: "No jobs are accepted.",
                symbol: "stop.circle", color: .secondary)
        case .checking:
            return Status(
                title: "Checking", detail: "Host tools and the GitHub login",
                symbol: "stethoscope", color: .blue, menuText: "Checking", isWorking: true)
        case .stopping: return stopping
        case .running: return running
        }
    }

    var menuBar: (symbol: String, text: String?) {
        let status = status
        guard activity == .running, [.waiting, .reconnecting].contains(snapshot.stage) else {
            return (status.symbol, status.menuText)
        }
        if isBusy {
            let name = jobs.first?.name ?? "Running"
            let short = name.count > 24 ? name.prefix(23) + "…" : name
            return ("play.circle.fill", jobs.count > 1 ? "\(jobs.count) jobs" : short)
        }
        if snapshot.stage == .waiting {
            let phases = snapshot.vms.map(\.phase)
            if phases.contains(.booting) { return ("circle.dotted", "Starting VM") }
            if phases.contains(.stopping) { return ("circle.dotted", "Cleaning up") }
        }
        return (status.symbol, status.menuText)
    }

    private var stopping: Status {
        Status(
            title: "Stopping", detail: "The VMs are being destroyed. This can take some minutes.",
            symbol: "stop.circle.fill", color: .orange, menuText: "Stopping", isWorking: true)
    }

    private var running: Status {
        switch snapshot.stage {
        case .checking:
            Status(
                title: "Starting", detail: "Checking the host tools",
                symbol: "circle.dotted", color: .blue, menuText: "Starting", isWorking: true)
        case .preparing:
            if let download = snapshot.download {
                Status(
                    title: "Downloading the VM image",
                    detail: "\(download.percent)% of \(download.gigabytes) GB",
                    symbol: "square.and.arrow.down", color: .blue,
                    menuText: "Downloading \(download.percent)%",
                    progress: Double(download.percent) / 100)
            } else {
                Status(
                    title: "Preparing the VM image", detail: "This can take some minutes.",
                    symbol: "shippingbox", color: .blue, menuText: "Building", isWorking: true)
            }
        case .connecting:
            Status(
                title: "Connecting to GitHub", detail: config.github.urls.joined(separator: "\n"),
                symbol: "network", color: .blue, menuText: "Connecting", isWorking: true)
        case .reconnecting:
            Status(
                title: "Reconnecting to GitHub", detail: snapshot.error ?? "",
                symbol: "wifi.exclamationmark", color: .orange, menuText: "Reconnecting",
                isWorking: true)
        case .waiting:
            isBusy
                ? Status(
                    title: jobs.count == 1 ? "Running \(jobs[0].name)" : "Running jobs",
                    detail: "runs-on: \(config.labels.joined(separator: " or "))",
                    symbol: "play.circle.fill", color: .green)
                : Status(
                    title: "Waiting for jobs",
                    detail: "runs-on: \(config.labels.joined(separator: " or "))",
                    symbol: "clock", color: .green, menuText: "Waiting")
        case .stopping, .stopped: stopping
        }
    }
}

extension Snapshot.Phase {
    var title: String {
        switch self {
        case .booting: "Starting"
        case .idle: "Ready"
        case .busy: "Running"
        case .stopping: "Cleaning up"
        }
    }

    var color: Color {
        switch self {
        case .booting: .blue
        case .idle: .secondary
        case .busy: .green
        case .stopping: .orange
        }
    }
}

extension Guest {
    var title: String {
        switch self {
        case .macOS: "macOS"
        case .linux: "Linux"
        }
    }

    var symbol: String {
        switch self {
        case .macOS: "desktopcomputer"
        case .linux: "terminal"
        }
    }
}
