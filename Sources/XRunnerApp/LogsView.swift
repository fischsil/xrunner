import SwiftUI
import XRunnerCore

struct LogsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Group {
            if model.log.isEmpty {
                ContentUnavailableView("No Logs", systemImage: "text.alignleft")
            } else {
                LogText(lines: model.log) { line in
                    Text(verbatim: line.text).foregroundStyle(color(line.text))
                }
            }
        }
        .toolbar {
            CopyButton(isDisabled: model.log.isEmpty) { model.log.map(\.text) }
            Button("Clear", systemImage: "trash") { model.clearLog() }
                .disabled(model.log.isEmpty)
        }
    }

    private func color(_ text: String) -> Color {
        if text.contains(" ERROR ") || text.hasPrefix(Log.errorPrefix) { return .red }
        return text.contains("  WARN ") ? .orange : .primary
    }
}

struct JobLogView: View {
    @State private var reader: JobLogReader

    init(path: String) {
        _reader = State(initialValue: JobLogReader(path))
    }

    var body: some View {
        Group {
            if reader.lines.isEmpty {
                Text("No output yet").foregroundStyle(.secondary)
            } else {
                LogText(lines: reader.lines) { line in
                    Text(verbatim: line.text)
                        .fontWeight(line.kind == .title ? .semibold : .regular)
                        .foregroundStyle(color(line.kind))
                }
                .frame(height: min(320, CGFloat(reader.lines.count) * 19 + 32))
                .overlay(alignment: .topTrailing) {
                    CopyButton(isDisabled: false) { reader.lines.map(\.text) }
                        .labelStyle(.iconOnly)
                }
            }
        }
        .task {
            while !Task.isCancelled {
                if let next = await reader.next() { reader = next }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func color(_ kind: JobLogLine.Kind) -> Color {
        switch kind {
        case .plain, .title: .primary
        case .command: .blue
        case .warning: .orange
        case .error: .red
        }
    }
}

private struct LogText<Line: Identifiable, Row: View>: View {
    let lines: [Line]
    @ViewBuilder let row: (Line) -> Row

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 3) {
                ForEach(lines) { row($0).frame(maxWidth: .infinity, alignment: .leading) }
            }
            .font(.system(.callout, design: .monospaced))
            .textSelection(.enabled)
            .padding()
        }
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .defaultScrollAnchor(.bottom, for: .sizeChanges)
    }
}

private struct CopyButton: View {
    let isDisabled: Bool
    let lines: () -> [String]

    var body: some View {
        Button("Copy", systemImage: "doc.on.doc") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(lines().joined(separator: "\n"), forType: .string)
        }
        .disabled(isDisabled)
    }
}
