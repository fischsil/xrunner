import SwiftUI
import UniformTypeIdentifiers
import XRunnerCore

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var problem: String?

    var body: some View {
        @Bindable var model = model
        Form {
            switch model.settingsPane {
            case .github: GitHubSettings(draft: $model.draft)
            case .machines: MachineSettings(draft: $model.draft)
            case .network: NetworkSettings(draft: $model.draft)
            case .advanced: AdvancedSettings(config: $model.draft.config)
            }
        }
        .formStyle(.grouped)
        .safeAreaInset(edge: .top) {
            Picker("Settings", selection: $model.settingsPane) {
                ForEach(SettingsPane.allCases, id: \.self) { Text($0.rawValue) }
            }
            .pickerStyle(.segmented).labelsHidden()
            .padding(.horizontal, 20).padding(.vertical, 8)
        }
        .safeAreaInset(edge: .bottom) { footer }
        .onChange(of: model.draft) { problem = nil }
    }

    private var footer: some View {
        HStack {
            message
            Spacer()
            if model.hasChanges {
                Button("Revert") { model.revert() }
                Button("Save", action: save)
                    .buttonStyle(.borderedProminent).keyboardShortcut("s")
            } else if model.needsRestart {
                Button("Restart Now") {
                    if confirmStop(model) { model.restart() }
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .frame(minHeight: 28)
        .padding()
        .background(.bar)
    }

    @ViewBuilder private var message: some View {
        if let problem {
            Label {
                Text(verbatim: problem).textSelection(.enabled)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
            }
        } else if model.configProblem != nil {
            Text("Save replaces the config file that is not valid.").foregroundStyle(.secondary)
        } else if model.hasChanges {
            Text(
                model.isConfigured && model.draft.config.needsNewImage(after: model.config)
                    ? "Unsaved changes. The next start builds the VM image again."
                    : "Unsaved changes"
            )
            .foregroundStyle(.secondary)
        } else if model.needsRestart {
            Text("Saved. Restart xrunner to use the new settings.").foregroundStyle(.secondary)
        } else if model.isConfigured {
            Label("All changes are saved", systemImage: "checkmark.circle")
                .foregroundStyle(.secondary)
        }
    }

    private func save() {
        do { try model.save() } catch {
            problem = readable(error)
            if let pane = SettingsPane(problem: "\(error)") { model.settingsPane = pane }
        }
    }
}

private struct MachineSettings: View {
    @Binding var draft: SettingsDraft
    @State private var isChoosingXcode = false

    var body: some View {
        jobs
        size
        xcode
        Section {
            Toggle("Show the VM window", isOn: $draft.config.vm.showWindow)
        } footer: {
            Text("If you close the window of a VM, the VM stops and its job fails.")
        }
    }

    private var jobs: some View {
        Section {
            TextField("Label for runs-on", text: $draft.config.runner.name)
            Picker("VMs at the same time", selection: $draft.config.vm.max) {
                ForEach(1...Config.maxMacVMs, id: \.self) { Text("\($0)") }
            }
            if draft.repositories.count <= 1 {
                Stepper(value: $draft.config.vm.warm, in: 0...draft.config.vm.max) {
                    StepperLabel(
                        title: "VMs that wait for a job", value: "\(draft.config.vm.warm)")
                }
            }
        } header: {
            Text("Jobs")
        } footer: {
            Text(
                draft.repositories.count <= 1
                    ? "A VM that waits starts a job faster, but it uses memory all the time."
                    : "All repositories share these VMs. macOS permits at most \(Config.maxMacVMs)."
            )
        }
        .onChange(of: draft.config.vm.max) {
            draft.config.vm.warm = min(draft.config.vm.warm, draft.config.vm.max)
        }
    }

    private var size: some View {
        Section {
            Stepper(
                value: $draft.config.vm.cpus,
                in: 1...max(draft.config.vm.cpus, ProcessInfo.processInfo.processorCount)
            ) {
                StepperLabel(title: "CPUs", value: "\(draft.config.vm.cpus)")
            }
            Stepper(
                value: $draft.config.vm.memoryMB,
                in: 4096...max(draft.config.vm.memoryMB, hostMemoryMB), step: 1024
            ) {
                StepperLabel(
                    title: "Memory",
                    value: "\((Double(draft.config.vm.memoryMB) / 1024).formatted()) GB")
            }
        } header: {
            Text("Each VM")
        } footer: {
            Text(
                "This Mac has \(ProcessInfo.processInfo.processorCount) CPUs and \(hostMemoryMB / 1024) GB of memory."
            )
        }
    }

    private var xcode: some View {
        Section {
            Toggle("Copy Xcode from this Mac into the VMs", isOn: usesXcode)
            if let path = draft.config.vm.xcode {
                LabeledContent("Xcode") {
                    HStack {
                        Text(verbatim: path).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                        Button("Choose…") { isChoosingXcode = true }
                    }
                }
            }
        } header: {
            Text("Xcode")
        } footer: {
            Text("xrunner builds the VM image again after each Xcode update.")
        }
        .fileImporter(isPresented: $isChoosingXcode, allowedContentTypes: [.applicationBundle]) {
            if let url = try? $0.get() { draft.config.vm.xcode = url.path(percentEncoded: false) }
        }
    }

    private var usesXcode: Binding<Bool> {
        Binding {
            draft.config.vm.xcode != nil
        } set: {
            draft.config.vm.xcode = $0 ? "/Applications/Xcode.app" : nil
        }
    }

    private var hostMemoryMB: Int { Int(ProcessInfo.processInfo.physicalMemory >> 20) }
}

private struct NetworkSettings: View {
    @Binding var draft: SettingsDraft

    var body: some View {
        Section {
            Toggle("Block the internet", isOn: $draft.config.network.blockInternet)
            TextField(
                "Allowed private networks", text: $draft.networks, prompt: hint("None"))
        } footer: {
            Text(
                "Example: 10.1.0.0/16. This Mac and all other private networks always stay blocked."
            )
        }
    }
}

private struct AdvancedSettings: View {
    @Binding var config: Config

    var body: some View {
        Section("VM Image") {
            TextField("Base image", text: $config.vm.baseImage)
            TextField("Bake scripts", text: optional($config.vm.bakeScripts), prompt: hint("None"))
            TextField("Runner version", text: $config.runner.version)
            TextField("Runner SHA-256", text: $config.runner.sha256)
        }
        Section("Timeouts") {
            TextField("Start, in seconds", value: $config.vm.bootTimeoutSeconds, format: .number)
            TextField("Idle, in minutes", value: $config.vm.idleTimeoutMinutes, format: .number)
            TextField("Job, in minutes", value: $config.vm.jobTimeoutMinutes, format: .number)
        }
        Section("Tools") {
            TextField("Tart", text: $config.tools.tart)
            TextField("Softnet", text: $config.tools.softnet)
            Toggle("Debug logs", isOn: $config.debug)
        }
    }
}

private struct StepperLabel: View {
    let title: LocalizedStringKey
    let value: String

    var body: some View {
        HStack {
            Text(title)
            Spacer()
            Text(verbatim: value).monospacedDigit().foregroundStyle(.secondary)
        }
    }
}

func hint(_ text: String) -> Text {
    Text(verbatim: text).foregroundStyle(.tertiary)
}

func optional(_ value: Binding<String?>) -> Binding<String> {
    Binding {
        value.wrappedValue ?? ""
    } set: {
        value.wrappedValue = $0.isEmpty ? nil : $0
    }
}

func readable(_ error: any Error) -> String {
    let text = "\(error)"
    guard text.hasPrefix("github.url"), let colon = text.firstRange(of: ": ") else { return text }
    let rest = text[colon.upperBound...]
    return rest.prefix(1).uppercased() + rest.dropFirst()
}
