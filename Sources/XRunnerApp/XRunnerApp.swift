import SwiftUI
import XRunnerCore

@main
struct XRunnerApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    var body: some Scene {
        Window("xrunner", id: "main") {
            MainView().environment(delegate.model)
        }
        .defaultSize(width: 860, height: 600)
        .commands { CommandGroup(replacing: .newItem) {} }

        MenuBarExtra {
            MenuContent().environment(delegate.model)
        } label: {
            Image(systemName: delegate.model.status.symbol)
                .accessibilityLabel("xrunner: \(delegate.model.status.title)")
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()

    func applicationWillFinishLaunching(_: Notification) {
        signal(SIGPIPE, SIG_IGN)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ app: NSApplication) -> NSApplication.TerminateReply {
        if model.activity == .none { return .terminateNow }
        if model.isBusy, model.activity == .running, !confirmStop(model) { return .terminateCancel }
        model.stop { app.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }
}

@MainActor
func confirmStop(_ model: AppModel) -> Bool {
    let alert = NSAlert()
    alert.messageText = "A job is running"
    alert.informativeText = "If you stop now, the job fails and its VM is destroyed."
    alert.alertStyle = .warning
    alert.addButton(withTitle: "Stop the Job").hasDestructiveAction = true
    alert.addButton(withTitle: "Cancel")
    NSApp.activate()
    return alert.runModal() == .alertFirstButtonReturn
}

struct MenuContent: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(model.status.title)
        ForEach(model.snapshot.vms) { vm in
            Text(verbatim: "\(vm.phase.title): \(vm.job?.repository ?? vm.name)")
        }
        Divider()
        RunButton()
        Button("Open xrunner") {
            openWindow(id: "main")
            NSApp.activate()
        }
        Divider()
        // A quit from inside a main queue block would wait forever for the engine.
        Button("Quit xrunner") {
            NSApp.perform(#selector(NSApplication.terminate), with: nil, afterDelay: 0)
        }
        .keyboardShortcut("q")
    }
}

struct RunButton: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        switch model.activity {
        case .none, .checking:
            Button("Start", systemImage: "play.fill") { model.start() }
                .disabled(!model.isConfigured || model.activity == .checking)
        case .running:
            Button("Stop", systemImage: "stop.fill") {
                if !model.isBusy || confirmStop(model) { model.stop() }
            }
        case .stopping:
            Button("Stopping…", systemImage: "stop.fill") {}.disabled(true)
        }
    }
}
