import SwiftUI
import UniformTypeIdentifiers
import XRunnerCore

struct SettingsView: View {
    private enum Login: String, CaseIterable {
        case token = "Token"
        case app = "GitHub App"
    }

    private struct Address: Identifiable {
        let id = UUID()
        var url = ""
    }

    @Environment(AppModel.self) private var model
    @State private var addresses = [Address()]
    @State private var draft = Config()
    @State private var login = Login.token
    @State private var token = ""
    @State private var key: String?
    @State private var repositories = ""
    @State private var networks = ""
    @State private var isImporting = false
    @State private var problem: String?
    @State private var isSaved = false

    var body: some View {
        Form {
            github
            machines
            network
            advanced
        }
        .formStyle(.grouped)
        .safeAreaInset(edge: .bottom) { footer }
        .onAppear(perform: load)
        .fileImporter(
            isPresented: $isImporting, allowedContentTypes: [.item], onCompletion: importKey)
    }

    private var github: some View {
        Section {
            ForEach($addresses) { $address in
                HStack {
                    TextField(
                        address.id == addresses.first?.id
                            ? "Repository or organization" : "Repository",
                        text: $address.url, prompt: hint("https://github.com/owner/repository"))
                    if addresses.count > 1 {
                        Button("Remove", systemImage: "minus.circle") {
                            addresses.removeAll { $0.id == address.id }
                        }
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                    }
                }
            }
            if Config.GitHub.isOrganization(urls) {
                TextField("Runner group", text: optional($draft.github.runnerGroup))
                TextField(
                    "Allowed repositories", text: $repositories,
                    prompt: hint("owner/app, owner/site"))
            } else {
                Button("Add Repository", systemImage: "plus") { addresses.append(Address()) }
                    .buttonStyle(.borderless)
            }
            Picker("Log in with", selection: $login) {
                ForEach(Login.allCases, id: \.self) { Text($0.rawValue) }
            }
            .pickerStyle(.segmented)
            if login == .token {
                SecureField(
                    "Fine-grained token", text: $token,
                    prompt: hint(draft.github.tokenFile == nil ? "github_pat_…" : "Saved"))
                Link(
                    "Create a token on GitHub",
                    destination: URL(
                        string: "https://github.com/settings/personal-access-tokens/new")
                        ?? URL(filePath: "/"))
            } else {
                TextField("Client ID", text: optional($draft.github.appClientID))
                TextField(
                    "Installation ID", value: $draft.github.installationID,
                    format: .number.grouping(.never))
                LabeledContent("Private key") {
                    HStack {
                        Text(
                            key != nil
                                ? "Selected" : draft.github.privateKeyFile == nil ? "None" : "Saved"
                        )
                        .foregroundStyle(.secondary)
                        Button("Choose…") { isImporting = true }
                    }
                }
            }
        } header: {
            Text("GitHub")
        } footer: {
            Text(
                "The token needs the permission Administration: read and write for each repository. For an organization, it needs Self-hosted runners: read and write."
            )
        }
    }

    private var machines: some View {
        Section {
            TextField("Label for runs-on", text: $draft.runner.name)
            Picker("VMs at the same time", selection: $draft.vm.max) {
                ForEach(1...Config.maxMacVMs, id: \.self) { Text("\($0)") }
            }
            Stepper(value: $draft.vm.warm, in: 0...draft.vm.max) {
                StepperLabel(title: "VMs that wait for a job", value: "\(draft.vm.warm)")
            }
            .disabled(urls.count > 1)
            Stepper(
                value: $draft.vm.cpus,
                in: 1...max(draft.vm.cpus, ProcessInfo.processInfo.processorCount)
            ) {
                StepperLabel(title: "CPUs for each VM", value: "\(draft.vm.cpus)")
            }
            Stepper(
                value: $draft.vm.memoryMB, in: 4096...max(draft.vm.memoryMB, hostMemoryMB),
                step: 1024
            ) {
                StepperLabel(
                    title: "Memory for each VM",
                    value: "\((Double(draft.vm.memoryMB) / 1024).formatted()) GB")
            }
            Toggle("Copy Xcode from this Mac into the VMs", isOn: usesXcode)
            if draft.vm.xcode != nil {
                TextField("Xcode", text: optional($draft.vm.xcode))
            }
            Toggle("Show the VM window", isOn: $draft.vm.showWindow)
        } header: {
            Text("Virtual Machines")
        } footer: {
            Text(
                "Xcode is copied when the image is built, and again after each Xcode update. If you close the window of a VM, the VM stops and its job fails."
            )
        }
        .onChange(of: draft.vm.max) { draft.vm.warm = min(draft.vm.warm, draft.vm.max) }
    }

    private var network: some View {
        Section {
            TextField(
                "Allowed private networks", text: $networks,
                prompt: hint("10.1.0.0/16"))
            Toggle("Block the internet", isOn: $draft.network.blockInternet)
        } header: {
            Text("Network")
        } footer: {
            Text("This Mac and all other private networks always stay blocked.")
        }
    }

    private var advanced: some View {
        Section("Advanced") {
            DisclosureGroup("Image, timeouts and tools") {
                TextField("Base image", text: $draft.vm.baseImage)
                TextField(
                    "Bake scripts", text: optional($draft.vm.bakeScripts), prompt: hint("None"))
                TextField("Runner version", text: $draft.runner.version)
                TextField("Runner SHA-256", text: $draft.runner.sha256)
                TextField(
                    "Start timeout in seconds", value: $draft.vm.bootTimeoutSeconds, format: .number
                )
                TextField(
                    "Idle timeout in minutes", value: $draft.vm.idleTimeoutMinutes, format: .number)
                TextField(
                    "Job timeout in minutes", value: $draft.vm.jobTimeoutMinutes, format: .number)
                TextField("Tart", text: $draft.tools.tart)
                TextField("Softnet", text: $draft.tools.softnet)
                Toggle("Allow the default runner group", isOn: $draft.github.allowDefaultGroup)
                Toggle("Debug logs", isOn: $draft.debug)
            }
        }
    }

    private var footer: some View {
        HStack {
            if let problem {
                Label {
                    Text(verbatim: problem).textSelection(.enabled)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                }
            } else if isSaved {
                Label(
                    model.activity == .running ? "Saved. Stop and start to use it." : "Saved",
                    systemImage: "checkmark.circle.fill"
                )
                .foregroundStyle(.green)
            } else if model.configProblem != nil {
                Text("Save replaces the config file that is not valid.").foregroundStyle(.secondary)
            }
            Spacer()
            Button("Save", action: save).buttonStyle(.borderedProminent).keyboardShortcut("s")
        }
        .padding()
        .background(.bar)
    }

    private var usesXcode: Binding<Bool> {
        Binding {
            draft.vm.xcode != nil
        } set: {
            draft.vm.xcode = $0 ? "/Applications/Xcode.app" : nil
        }
    }

    private var hostMemoryMB: Int { Int(ProcessInfo.processInfo.physicalMemory >> 20) }

    private var urls: [String] {
        addresses.map { $0.url.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    private func load() {
        draft = model.config
        addresses = draft.github.urls.map { Address(url: $0) }
        if addresses.isEmpty { addresses = [Address()] }
        login = draft.github.appClientID == nil ? .token : .app
        repositories = draft.github.allowedRepositories.joined(separator: ", ")
        networks = draft.network.allow.joined(separator: ", ")
        token = ""
        key = nil
    }

    private func save() {
        isSaved = false
        var next = draft
        next.github.urls = urls
        next.github.allowedRepositories = list(repositories)
        next.network.allow = list(networks)
        if login == .token {
            next.github.appClientID = nil
            next.github.installationID = nil
            next.github.privateKeyFile = nil
        } else {
            next.github.tokenFile = nil
        }
        do {
            try model.save(
                next, token: login == .token ? token : "", key: login == .app ? key : nil)
            problem = nil
            isSaved = true
            load()
        } catch {
            problem = "\(error)"
        }
    }

    private func importKey(_ result: Result<URL, any Error>) {
        do {
            let file = try result.get()
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: 64 << 10) ?? Data()
            key = String(decoding: data, as: UTF8.self)
            problem = nil
        } catch {
            problem = error.localizedDescription
        }
    }

    private func hint(_ text: String) -> Text {
        Text(verbatim: text).foregroundStyle(.tertiary)
    }

    private func list(_ text: String) -> [String] {
        text.split { ", \n".contains($0) }.map(String.init)
    }

    private func optional(_ value: Binding<String?>) -> Binding<String> {
        Binding {
            value.wrappedValue ?? ""
        } set: {
            value.wrappedValue = $0.isEmpty ? nil : $0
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
