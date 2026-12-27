import SwiftUI
import CommittoCore

/// The form for a registry action, built from the same parameters that make its MCP schema.
struct ActionFormSheet: View {
    @Environment(AppModel.self) var model
    @Environment(\.dismiss) var dismiss
    let entry: PaletteEntry
    @State private var text: [String: String] = [:]
    @State private var on: Set<String> = []
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(entry.action.title).font(.title3.bold())
            Text(entry.action.summary).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) { ForEach(entry.fields, id: \.name) { field($0) } }.padding(2)
            }.frame(height: min(CGFloat(entry.fields.reduce(0) { $0 + height($1) }), 380))
            if entry.needsConfirmation {
                Label("This can't be undone with a click.", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.callout)
            }
            if let problem { Text(problem).foregroundStyle(.red).font(.callout) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(entry.needsConfirmation ? "Do it" : "Run") { run() }
                    .keyboardShortcut(entry.needsConfirmation ? nil : .defaultAction)
                    .disabled(missing)
            }
        }
        .padding(20).frame(width: 480)
    }

    private var missing: Bool {
        entry.fields.contains { $0.required && $0.kind != .boolean && (text[$0.name] ?? "").isEmpty && $0.name != "text" }
    }

    private func isLong(_ p: ActionParam) -> Bool { p.kind == .array || (p.kind == .string && p.choices == nil && p.maxLength >= ActionRegistry.defaultMaxString) }
    private func height(_ p: ActionParam) -> Int { isLong(p) ? 108 : p.kind == .boolean ? 30 : 56 }

    private func binding(_ name: String) -> Binding<String> { Binding(get: { text[name] ?? "" }, set: { text[name] = $0 }) }

    @ViewBuilder private func field(_ p: ActionParam) -> some View {
        if p.kind == .boolean {
            Toggle(p.summary, isOn: Binding(get: { on.contains(p.name) }, set: { if $0 { on.insert(p.name) } else { on.remove(p.name) } }))
        } else {
            VStack(alignment: .leading, spacing: 3) {
                Text(p.summary + (p.required ? "" : " (optional)") + (p.kind == .array ? ", one per line" : "")).font(.caption).foregroundStyle(.secondary)
                if let choices = p.choices {
                    Picker(p.name, selection: binding(p.name)) {
                        Text(p.required ? "Choose…" : "Default").tag("")
                        ForEach(choices, id: \.self) { Text($0).tag($0) }
                    }.labelsHidden()
                } else if isLong(p) {
                    TextEditor(text: binding(p.name)).font(.body.monospaced()).frame(height: 80)
                        .overlay(RoundedRectangle(cornerRadius: 5).stroke(.quaternary)).accessibilityLabel(p.summary)
                } else {
                    TextField(p.name.replacingOccurrences(of: "_", with: " "), text: binding(p.name)).textFieldStyle(.roundedBorder).onSubmit { if !entry.needsConfirmation && !missing { run() } }
                }
            }
        }
    }

    private func run() {
        do {
            var input: [String: JSONValue] = [:]
            for p in entry.fields { if let v = try p.value(fromForm: text[p.name] ?? "", isOn: on.contains(p.name)) { input[p.name] = v } }
            model.runRegistry(entry.action, input: input)
            dismiss()
        } catch { problem = error.localizedDescription }
    }
}
