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
            case .mac: MacSettings(draft: $model.draft)
            case .linux: LinuxSettings(draft: $model.draft)
            case .network: NetworkSettings(draft: $model.draft)
            case .advanced: AdvancedSettings(config: $model.draft.config)
            }
        }
        .formStyle(.grouped)
        .disabled(model.isSaving)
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
            if model.isSaving {
                ProgressView().controlSize(.small)
            } else if model.hasChanges {
                Button("Revert") { model.revert() }
                Button("Save", action: save)
                    .buttonStyle(.borderedProminent).keyboardShortcut("s")
            } else if model.hasSecretFiles {
                Button("Move to Keychain", action: save)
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
        } else if model.hasSecretFiles {
            Text("Your GitHub login is in a file. The keychain is safer.")
                .foregroundStyle(.secondary)
        } else if model.needsRestart {
            Text("Saved. Restart xrunner to use the new settings.").foregroundStyle(.secondary)
        } else if model.isConfigured {
            Label("All changes are saved", systemImage: "checkmark.circle")
                .foregroundStyle(.secondary)
        }
    }

    private func save() {
        Task {
            do { try await model.save() } catch {
                problem = readable(error)
                if let pane = SettingsPane(problem: "\(error)") { model.settingsPane = pane }
            }
        }
    }
}

private struct MacSettings: View {
    @Environment(AppModel.self) private var model
    @Binding var draft: SettingsDraft
    @State private var isChoosingXcode = false

    var body: some View {
        Section {
            Toggle("Run macOS jobs", isOn: $draft.config.vm.enabled)
        } footer: {
            if draft.config.vm.enabled {
                Text("Each job gets a macOS VM. The first start downloads about 25 GB.")
            } else if model.isConfigured, model.config.vm.enabled {
                Text(
                    "The next start deletes the macOS image. To use it again, xrunner must download about 25 GB."
                )
                Text(leftLabel(model.config.runner.name))
            }
        }
        if draft.config.vm.enabled {
            JobsSection(
                label: $draft.config.runner.name, max: $draft.config.vm.max,
                warm: $draft.config.vm.warm, limit: Config.maxMacVMs,
                canWait: draft.repositories.count <= 1,
                note: "macOS permits at most \(Config.maxMacVMs) macOS VMs.")
            SizeSection(
                cpus: $draft.config.vm.cpus, memoryMB: $draft.config.vm.memoryMB, minMemoryMB: 4096)
            ImageSection(
                draft: $draft, image: $draft.config.vm.baseImage, standard: Config().vm.baseImage,
                needs: "a macOS image")
            xcode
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
}

private struct LinuxSettings: View {
    @Environment(AppModel.self) private var model
    @Binding var draft: SettingsDraft

    var body: some View {
        Section {
            Toggle("Run Linux jobs", isOn: isOn)
        } footer: {
            if draft.config.linux == nil, let saved = model.config.linux {
                Text(leftLabel(saved.name))
            } else {
                Text(
                    "Each job gets an Ubuntu VM (arm64) with Docker. The first start downloads about 3 GB."
                )
            }
        }
        if let linux = unwrapped($draft.config.linux) {
            JobsSection(
                label: linux.name, max: linux.max, warm: linux.warm,
                limit: Config.maxLinuxVMs, canWait: draft.repositories.count <= 1,
                note: "The macOS VMs have their own limit.")
            SizeSection(
                cpus: linux.cpus, memoryMB: linux.memoryMB, minMemoryMB: 2048,
                diskGB: linux.diskGB)
            Section {
                Toggle("Use Rosetta for x86-64 programs", isOn: linux.rosetta)
            } header: {
                Text("x86-64")
            } footer: {
                Text(
                    "Runs x86-64 programs next to arm64 programs, directly in the VM or in linux/amd64 containers. Much faster than QEMU. This Mac must have Rosetta."
                )
            }
            ImageSection(
                draft: $draft, image: linux.baseImage, standard: Config.Linux().baseImage,
                needs: "an Ubuntu or Debian image")
        }
    }

    private var isOn: Binding<Bool> {
        Binding {
            draft.config.linux != nil
        } set: {
            draft.config.linux = $0 ? model.config.linux ?? Config.Linux() : nil
        }
    }
}

private func leftLabel(_ name: String) -> LocalizedStringKey {
    "The label \(name) stays on GitHub, and its jobs wait without a runner. To delete it, run `xrunner unregister` before you save."
}

private struct JobsSection: View {
    @Binding var label: String
    @Binding var max: Int
    @Binding var warm: Int
    let limit: Int
    let canWait: Bool
    let note: String

    var body: some View {
        Section {
            TextField("Label for runs-on", text: $label)
            Picker("VMs at the same time", selection: $max) {
                ForEach(1...limit, id: \.self) { Text("\($0)") }
            }
            if canWait {
                Stepper(value: $warm, in: 0...max) {
                    StepperLabel(title: "VMs that wait for a job", value: "\(warm)")
                }
            }
        } header: {
            Text("Jobs")
        } footer: {
            Text(
                canWait
                    ? "A VM that waits starts a job faster, but it uses memory all the time."
                    : "All repositories share these VMs. \(note)")
        }
        .onChange(of: max) { warm = min(warm, max) }
    }
}

private struct SizeSection: View {
    @Binding var cpus: Int
    @Binding var memoryMB: Int
    let minMemoryMB: Int
    var diskGB: Binding<Int>?

    var body: some View {
        let hostCPUs = ProcessInfo.processInfo.processorCount
        let hostMemoryMB = Int(ProcessInfo.processInfo.physicalMemory >> 20)
        Section {
            Stepper(value: $cpus, in: 1...max(cpus, hostCPUs)) {
                StepperLabel(title: "CPUs", value: "\(cpus)")
            }
            Stepper(
                value: $memoryMB, in: minMemoryMB...max(memoryMB, hostMemoryMB), step: 1024
            ) {
                StepperLabel(
                    title: "Memory", value: "\((Double(memoryMB) / 1024).formatted()) GB")
            }
            if let diskGB {
                Stepper(value: diskGB, in: Config.linuxDiskGB, step: 10) {
                    StepperLabel(title: "Disk", value: "\(diskGB.wrappedValue) GB")
                }
            }
        } header: {
            Text("Each VM")
        } footer: {
            Text("This Mac has \(hostCPUs) CPUs and \(hostMemoryMB / 1024) GB of memory.")
        }
    }
}

private struct ImageSection: View {
    @Environment(AppModel.self) private var model
    @Binding var draft: SettingsDraft
    @Binding var image: String
    let standard: String
    let needs: String

    var body: some View {
        Section {
            TextField("Base image", text: $image, prompt: hint("ghcr.io/you/image:latest"))
            if image != standard {
                if let host = imageHost(image) { login(host) }
                Button("Use the Default Image") { image = standard }
            }
        } header: {
            Text("Image")
        } footer: {
            Text(
                "Enter \(needs) for Tart, for example ghcr.io/you/image:latest. Save pins its current version. To update, enter the name again."
            )
        }
    }

    @ViewBuilder private func login(_ host: String) -> some View {
        Toggle("Private image", isOn: isPrivate(host))
        if let registry = unwrapped($draft.config.registries[host]) {
            TextField("User name for \(host)", text: registry.username)
            SecureField(
                "Token for \(host)", text: optional($draft.registryTokens[host]),
                prompt: hint(
                    model.config.registries[host] == nil
                        ? "Token that can read packages" : "Saved, paste to replace"))
        }
    }

    private func isPrivate(_ host: String) -> Binding<Bool> {
        Binding {
            draft.config.registries[host] != nil
        } set: {
            draft.config.registries[host] =
                $0 ? model.config.registries[host] ?? Config.Registry() : nil
            draft.registryTokens[host] = nil
        }
    }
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
        Section("macOS Image") {
            TextField("Bake scripts", text: optional($config.vm.bakeScripts), prompt: hint("None"))
            TextField("Runner version", text: $config.runner.version)
            TextField("Runner SHA-256", text: $config.runner.sha256)
        }
        if let linux = unwrapped($config.linux) {
            Section {
                TextField("Bake scripts", text: optional(linux.bakeScripts), prompt: hint("None"))
                TextField("Runner SHA-256", text: linux.runnerSHA256)
            } header: {
                Text("Linux Image")
            } footer: {
                Text("Both images use the same runner version. Each system has its own SHA-256.")
            }
        }
        Section {
            Toggle("Show the VM window", isOn: $config.vm.showWindow)
        } footer: {
            Text("If you close the window of a VM, the VM stops and its job fails.")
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

// SwiftUI can read `Binding(_: Binding<Value?>)` again after the value is gone, and then it crashes.
private func unwrapped<Value: Sendable>(_ value: Binding<Value?>) -> Binding<Value>? {
    guard let last = value.wrappedValue else { return nil }
    return Binding {
        value.wrappedValue ?? last
    } set: {
        if value.wrappedValue != nil { value.wrappedValue = $0 }
    }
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
