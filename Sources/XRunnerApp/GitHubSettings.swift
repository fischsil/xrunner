import SwiftUI
import UniformTypeIdentifiers
import XRunnerCore

struct GitHubSettings: View {
    @Binding var draft: SettingsDraft
    @State private var isImporting = false
    @State private var problem: String?

    var body: some View {
        repositories
        if draft.organization != nil { organization }
        login
    }

    private var repositories: some View {
        Section {
            ForEach($draft.repositories) { $repository in
                RepositoryEditor(
                    repository: $repository,
                    canHaveOwnToken: draft.login == .token
                        && (draft.repositories.count > 1 || repository.hasOwnToken)
                ) {
                    draft.repositories.removeAll { $0.id == repository.id }
                }
            }
            if draft.organization == nil {
                HStack {
                    TextField(
                        "New repository", text: $draft.typedRepository,
                        prompt: hint(
                            draft.repositories.isEmpty
                                ? "owner/repository or organization" : "owner/repository")
                    )
                    .onSubmit(add)
                    Button("Add", action: add).disabled(draft.typedRepository.isEmpty)
                }
            }
            if let problem {
                Text(verbatim: problem).font(.callout).foregroundStyle(.red)
            }
        } header: {
            Text("Repositories")
        } footer: {
            Text(
                draft.organization == nil
                    ? "xrunner runs the jobs of these repositories. You can also paste a URL. To use a runner group, add an organization instead."
                    : "xrunner runs the jobs of all repositories in the runner group.")
        }
        .onChange(of: draft.typedRepository) { problem = nil }
    }

    private var organization: some View {
        Section("Organization") {
            TextField("Runner group", text: optional($draft.config.github.runnerGroup))
            if draft.config.github.usesDefaultGroup {
                Toggle(
                    "Allow the default group, which all repositories can use",
                    isOn: $draft.config.github.allowDefaultGroup)
            }
            TextField(
                "Allowed repositories", text: $draft.allowed, prompt: hint("All in the group"))
        }
    }

    private var login: some View {
        Section {
            Picker("Log in with", selection: $draft.login) {
                ForEach(SettingsDraft.Login.allCases, id: \.self) { Text($0.rawValue) }
            }
            .pickerStyle(.segmented)
            switch draft.login {
            case .token:
                if draft.usesSharedToken {
                    TokenField(
                        title: draft.repositories.contains(where: \.hasOwnToken)
                            ? "Shared token" : "Token",
                        token: $draft.token, isSaved: draft.config.github.tokenFile != nil,
                        target: draft.repositories.first { !$0.hasOwnToken }?.target)
                }
            case .app: app
            }
        } header: {
            Text("Login")
        } footer: {
            Text(loginHelp)
        }
        .fileImporter(
            isPresented: $isImporting, allowedContentTypes: [.item], onCompletion: importKey)
    }

    @ViewBuilder private var app: some View {
        TextField("Client ID", text: optional($draft.config.github.appClientID))
        TextField(
            "Installation ID", value: $draft.config.github.installationID,
            format: .number.grouping(.never))
        LabeledContent("Private key") {
            HStack {
                Text(
                    draft.key != nil
                        ? "Selected"
                        : draft.config.github.privateKeyFile == nil ? "None" : "Saved"
                )
                .foregroundStyle(.secondary)
                Button("Choose…") { isImporting = true }
            }
        }
    }

    private var loginHelp: String {
        if draft.login == .app {
            return "Install the app on the account that owns the repositories."
        }
        if draft.repositories.isEmpty { return "Add a repository first." }
        let text =
            "Create opens GitHub with the owner and the permission filled in. There, select the repositories, and then paste the token here."
        return draft.repositories.count > 1
            ? text + " Repositories of different owners cannot share a token." : text
    }

    private func add() {
        do { try draft.addTypedRepository() } catch { problem = readable(error) }
    }

    private func importKey(_ result: Result<URL, any Error>) {
        do {
            let handle = try FileHandle(forReadingFrom: try result.get())
            defer { try? handle.close() }
            let data = try handle.read(upToCount: 64 << 10) ?? Data()
            draft.key = String(decoding: data, as: UTF8.self)
        } catch { problem = readable(error) }
    }
}

private struct RepositoryEditor: View {
    @Binding var repository: SettingsDraft.Repository
    let canHaveOwnToken: Bool
    let remove: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: repository.target.repository == nil ? "building.2" : "book.closed")
                .foregroundStyle(.secondary).frame(width: 20)
            Text(verbatim: repository.target.name).lineLimit(1).help(repository.target.url)
            Spacer()
            if canHaveOwnToken {
                Picker("Token for \(repository.target.name)", selection: $repository.hasOwnToken) {
                    Text("Shared token").tag(false)
                    Text("Own token").tag(true)
                }
                .labelsHidden().fixedSize()
            }
            Button("Remove \(repository.target.name)", systemImage: "minus.circle", action: remove)
                .labelStyle(.iconOnly).buttonStyle(.borderless)
        }
        if canHaveOwnToken, repository.hasOwnToken {
            TokenField(
                title: "Token", token: $repository.token, isSaved: repository.isTokenSaved,
                target: repository.target
            )
            .padding(.leading, 30)
        }
    }
}

private struct TokenField: View {
    let title: LocalizedStringKey
    @Binding var token: String
    let isSaved: Bool
    let target: Config.Target?

    var body: some View {
        HStack {
            SecureField(
                title, text: $token,
                prompt: hint(isSaved ? "Saved, paste to replace" : "github_pat_…"))
            if let form = target?.tokenForm { Link("Create…", destination: form) }
        }
    }
}
