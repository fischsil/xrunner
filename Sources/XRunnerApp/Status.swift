import SwiftUI
import XRunnerCore

struct Status {
    let title: String
    let detail: String
    let symbol: String
    let color: Color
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
                symbol: "stethoscope", color: .blue, isWorking: true)
        case .stopping: return stopping
        case .running: return running
        }
    }

    private var stopping: Status {
        Status(
            title: "Stopping", detail: "The VMs are being destroyed. This can take some minutes.",
            symbol: "stop.circle.fill", color: .orange, isWorking: true)
    }

    private var running: Status {
        switch snapshot.stage {
        case .checking:
            Status(
                title: "Starting", detail: "Checking the host tools",
                symbol: "circle.dotted", color: .blue, isWorking: true)
        case .preparing:
            if let download = snapshot.download {
                Status(
                    title: "Downloading the VM image",
                    detail: "\(download.percent)% of \(download.gigabytes) GB",
                    symbol: "square.and.arrow.down", color: .blue,
                    progress: Double(download.percent) / 100)
            } else {
                Status(
                    title: "Preparing the VM image", detail: "This can take some minutes.",
                    symbol: "shippingbox", color: .blue, isWorking: true)
            }
        case .connecting:
            Status(
                title: "Connecting to GitHub", detail: config.github.urls.joined(separator: "\n"),
                symbol: "network", color: .blue, isWorking: true)
        case .reconnecting:
            Status(
                title: "Reconnecting to GitHub", detail: snapshot.error ?? "",
                symbol: "wifi.exclamationmark", color: .orange, isWorking: true)
        case .waiting:
            isBusy
                ? Status(
                    title: "Running a job", detail: "runs-on: \(config.runner.name)",
                    symbol: "play.circle.fill", color: .green)
                : Status(
                    title: "Waiting for jobs", detail: "runs-on: \(config.runner.name)",
                    symbol: "checkmark.circle.fill", color: .green)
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
