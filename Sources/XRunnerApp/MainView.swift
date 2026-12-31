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
    @State private var shownJobs = 20

    var body: some View {
        @Bindable var model = model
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
                Section("GitHub") {
                    ForEach(model.repositories) { RepositoryRow(repository: $0) }
                }
                Section("Virtual Machines") {
                    if model.snapshot.vms.isEmpty {
                        Text(emptyText).foregroundStyle(.secondary)
                    }
                    ForEach(model.snapshot.vms) { vm in
                        LogDisclosure(log: vm.job?.log, open: $model.openLogs) { VMRow(vm: vm) }
                    }
                }
                Section("Job History") {
                    let history = model.history
                    if history.isEmpty { Text("No jobs yet").foregroundStyle(.secondary) }
                    ForEach(history.prefix(shownJobs)) { record in
                        LogDisclosure(log: record.job.log, open: $model.openLogs) {
                            JobRow(record: record)
                        }
                    }
                    if history.count > shownJobs {
                        Button("Show More") { shownJobs += 50 }
                    }
                }
            }
            .formStyle(.grouped)
        }
    }

    private var emptyText: String {
        let limit = [
            model.config.vm.enabled ? "\(model.config.vm.max) macOS" : nil,
            model.config.linux.map { "\($0.max) Linux" },
        ].compactMap(\.self).joined(separator: " and ")
        return model.activity == .running
            ? "xrunner starts a VM for each job, at most \(limit) at the same time"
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
            Image(systemName: vm.guest.symbol).foregroundStyle(vm.phase.color).frame(width: 22)
            RowTitle(
                title: vm.job?.name ?? vm.name,
                detail: "\(vm.guest.title) · \(vm.job?.repository ?? "No job yet")")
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
    let record: JobRecord

    var body: some View {
        let (title, symbol, color) = outcome
        HStack(spacing: 12) {
            Image(systemName: symbol).foregroundStyle(color).frame(width: 22)
            RowTitle(title: record.job.name, detail: detail)
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text(verbatim: title).foregroundStyle(color)
                Text(verbatim: times).font(.callout).monospacedDigit().foregroundStyle(.secondary)
            }
            .fixedSize()
            JobLink(job: record.job)
        }
    }

    private var detail: String {
        [record.guest?.title, record.job.repository, record.vm].compactMap(\.self)
            .joined(separator: " · ")
    }

    private var times: String {
        let date = (record.started ?? record.finished).map {
            Date(timeIntervalSince1970: Double($0))
                .formatted(.dateTime.day().month().hour().minute())
        }
        let duration = record.duration?.formatted(
            .units(allowed: [.hours, .minutes, .seconds], width: .narrow))
        return [date, duration].compactMap(\.self).joined(separator: " · ")
    }

    private var outcome: (title: String, symbol: String, color: Color) {
        switch record.result?.lowercased() {
        case nil: ("No result", "questionmark.circle.fill", .secondary)
        case "succeeded": ("Succeeded", "checkmark.circle.fill", .green)
        case "failed": ("Failed", "xmark.circle.fill", .red)
        case let other?: (other.capitalized, "minus.circle.fill", .secondary)
        }
    }
}

private struct RowTitle: View {
    let title: String
    let detail: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: title).lineLimit(1)
            Text(verbatim: detail).font(.callout).foregroundStyle(.secondary).lineLimit(1)
        }
    }
}

private struct RepositoryRow: View {
    let repository: Snapshot.Repository

    var body: some View {
        let (title, color) = state
        HStack(spacing: 12) {
            Image(systemName: "circle.fill")
                .imageScale(.small).foregroundStyle(color).frame(width: 22)
            Text(verbatim: repository.name).lineLimit(1)
            Spacer()
            Text(title).foregroundStyle(.secondary)
            WebLink(address: repository.url, help: "Open the repository on GitHub")
        }
        .help(Text(verbatim: repository.problem ?? ""))
    }

    private var state: (title: String, color: Color) {
        switch repository.state {
        case .disconnected: ("Not connected", .secondary)
        case .connecting: ("Connecting", .blue)
        case .connected: ("Connected", .green)
        case .lost: ("Reconnecting", .orange)
        }
    }
}

private struct LogDisclosure<Row: View>: View {
    let log: String?
    @Binding var open: Set<String>
    @ViewBuilder let row: Row

    var body: some View {
        if let log {
            DisclosureGroup(isExpanded: isOpen(log)) {
                JobLogView(path: log)
            } label: {
                row.contentShape(.rect).onTapGesture {
                    withAnimation { isOpen(log).wrappedValue.toggle() }
                }
            }
        } else {
            row
        }
    }

    private func isOpen(_ log: String) -> Binding<Bool> {
        Binding {
            open.contains(log)
        } set: {
            if $0 { open.insert(log) } else { open.remove(log) }
        }
    }
}

private struct JobLink: View {
    let job: Snapshot.Job?

    var body: some View { WebLink(address: job?.url, help: "Open the run on GitHub") }
}

private struct WebLink: View {
    let address: String?
    let help: String

    var body: some View {
        if let address, let url = URL(string: address), url.scheme == "https" {
            Link(destination: url) { Image(systemName: "arrow.up.right.square") }
                .help(help)
                .accessibilityLabel(help)
        }
    }
}
