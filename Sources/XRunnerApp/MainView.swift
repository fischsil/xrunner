import SwiftUI
import XRunnerCore

enum Page: String, CaseIterable, Identifiable {
    case overview = "Overview"
    case logs = "Logs"
    case settings = "Settings"

    var id: Self { self }

    var symbol: String {
        switch self {
        case .overview: "square.grid.2x2"
        case .logs: "text.alignleft"
        case .settings: "gearshape"
        }
    }
}

struct MainView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            List(Page.allCases, selection: Binding($model.page)) { page in
                Label(page.rawValue, systemImage: page.symbol)
            }
            .navigationSplitViewColumnWidth(180)
        } detail: {
            Group {
                switch model.page {
                case .overview: OverviewView()
                case .logs: LogsView()
                case .settings: SettingsView()
                }
            }
            .navigationTitle(model.page.rawValue)
            .toolbar {
                ToolbarItem {
                    Button("Check", systemImage: "stethoscope") {
                        model.page = .overview
                        model.check()
                    }
                    .help("Check the host tools and the GitHub login")
                    .disabled(!model.isConfigured || model.activity != .none)
                }
                ToolbarItem(placement: .primaryAction) {
                    RunButton().labelStyle(.titleAndIcon)
                }
            }
        }
        .frame(minWidth: 680, minHeight: 440)
    }
}

struct OverviewView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let problem = model.configProblem {
            ContentUnavailableView {
                Label("The Config Is Not Valid", systemImage: "exclamationmark.triangle")
            } description: {
                Text(verbatim: problem).textSelection(.enabled)
            } actions: {
                Button("Load Again") { model.loadConfig() }
                Button("Open Settings") { model.page = .settings }
            }
        } else if !model.isConfigured {
            ContentUnavailableView {
                Label("Set Up xrunner", systemImage: "gearshape")
            } description: {
                Text("Enter your GitHub repository and a token to run jobs on this Mac.")
            } actions: {
                Button("Open Settings") { model.page = .settings }.buttonStyle(.borderedProminent)
            }
        } else {
            Form {
                Section { StatusRow(status: model.status) }
                CheckSection()
                Section("Virtual Machines") {
                    if model.snapshot.vms.isEmpty {
                        Text(emptyText).foregroundStyle(.secondary)
                    }
                    ForEach(model.snapshot.vms) { VMRow(vm: $0) }
                }
                Section("Recent Jobs") {
                    if model.snapshot.recent.isEmpty {
                        Text("No jobs since the last start").foregroundStyle(.secondary)
                    }
                    ForEach(model.snapshot.recent) { JobRow(finished: $0) }
                }
            }
            .formStyle(.grouped)
        }
    }

    private var emptyText: String {
        let max = model.config.vm.max
        return model.activity == .running
            ? "xrunner starts a VM for each job, at most \(max) at the same time"
            : "No VMs"
    }
}

private struct StatusRow: View {
    let status: Status

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: status.symbol)
                .font(.system(size: 30))
                .foregroundStyle(status.color)
                .frame(width: 40)
            VStack(alignment: .leading, spacing: 3) {
                Text(status.title).font(.title3.weight(.semibold))
                Text(verbatim: status.detail)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .monospacedDigit()
                    .fixedSize(horizontal: false, vertical: true)
                if let progress = status.progress { ProgressView(value: progress) }
            }
            Spacer()
            if status.isWorking { ProgressView().controlSize(.small) }
        }
        .padding(.vertical, 6)
    }
}

private struct CheckSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        switch model.checkResult {
        case nil: EmptyView()
        case .success:
            Section {
                Label("The host tools and the GitHub login work", systemImage: "checkmark.circle")
                    .foregroundStyle(.green)
            }
        case .failure(let failure):
            Section {
                Label {
                    Text(verbatim: failure.description).textSelection(.enabled)
                } icon: {
                    Image(systemName: "xmark.circle").foregroundStyle(.red)
                }
            }
        }
    }
}

private struct VMRow: View {
    let vm: Snapshot.VM

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "desktopcomputer").foregroundStyle(vm.phase.color).frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: vm.job?.name ?? vm.name).lineLimit(1)
                Text(verbatim: vm.job?.repository ?? "No job yet")
                    .font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Text(Date(timeIntervalSince1970: Double(vm.since)), style: .timer)
                .monospacedDigit().foregroundStyle(.secondary)
            Text(vm.phase.title)
                .font(.callout.weight(.medium)).foregroundStyle(vm.phase.color)
            JobLink(job: vm.job)
        }
    }
}

private struct JobRow: View {
    let finished: Snapshot.FinishedJob

    var body: some View {
        let (symbol, color) = outcome
        HStack(spacing: 12) {
            Image(systemName: symbol).foregroundStyle(color).frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: finished.job.name).lineLimit(1)
                Text(verbatim: finished.job.repository)
                    .font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Text(verbatim: finished.result).foregroundStyle(.secondary)
            Text(
                Date(timeIntervalSince1970: Double(finished.finished)),
                format: .dateTime.hour().minute()
            )
            .monospacedDigit().foregroundStyle(.secondary)
            JobLink(job: finished.job)
        }
    }

    private var outcome: (symbol: String, color: Color) {
        switch finished.result.lowercased() {
        case "succeeded": ("checkmark.circle.fill", .green)
        case "failed": ("xmark.circle.fill", .red)
        default: ("minus.circle.fill", .secondary)
        }
    }
}

private struct JobLink: View {
    let job: Snapshot.Job?

    var body: some View {
        if let text = job?.url, let url = URL(string: text), url.scheme == "https" {
            Link(destination: url) { Image(systemName: "arrow.up.right.square") }
                .help("Open the run on GitHub")
                .accessibilityLabel("Open the run on GitHub")
        }
    }
}

struct LogsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Group {
            if model.log.isEmpty {
                ContentUnavailableView("No Logs", systemImage: "text.alignleft")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(model.log) { line in
                            Text(verbatim: line.text)
                                .foregroundStyle(color(line.text))
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .padding()
                }
                .defaultScrollAnchor(.bottom, for: .initialOffset)
                .defaultScrollAnchor(.bottom, for: .sizeChanges)
            }
        }
        .toolbar {
            Button("Copy", systemImage: "doc.on.doc") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(
                    model.log.map(\.text).joined(separator: "\n"), forType: .string)
            }
            .disabled(model.log.isEmpty)
            Button("Clear", systemImage: "trash") { model.clearLog() }
                .disabled(model.log.isEmpty)
        }
    }

    private func color(_ text: String) -> Color {
        if text.contains(" ERROR ") || text.hasPrefix("error: ") { return .red }
        return text.contains("  WARN ") ? .orange : .primary
    }
}
