import SwiftUI
import CommittoCore

enum DiffSettings {
    static let ignoreWhitespace = "diffIgnoreWhitespace"
}

/// What a diff view needs besides the text: syntax tokens and which lines only moved.
struct DiffDecoration {
    var tokens: [Int: [SyntaxHighlighter.Token]] = [:]
    var moved: Set<Int> = []
    init() {}
    init(_ diff: FileDiff) { tokens = SyntaxHighlighter.tokens(for: diff); moved = MovedLines.ids(in: diff) }

    func text(_ line: DiffLine) -> AttributedString {
        var a = AttributedString(line.text)
        for t in tokens[line.id] ?? [] {
            if let r = Self.range(t.range, in: line.text, a) { a[r].foregroundColor = Self.color(t.kind) }
        }
        return a
    }
    static func range(_ span: Range<Int>, in text: String, _ a: AttributedString) -> Range<AttributedString.Index>? {
        guard let r = Range(NSRange(location: span.lowerBound, length: span.count), in: text),
              let lo = AttributedString.Index(r.lowerBound, within: a), let hi = AttributedString.Index(r.upperBound, within: a) else { return nil }
        return lo..<hi
    }
    static func color(_ k: SyntaxHighlighter.Kind) -> Color {
        switch k { case .keyword: .pink; case .string: .orange; case .comment: .secondary; case .number: .purple; case .type: .teal }
    }

    func background(_ line: DiffLine) -> Color {
        if moved.contains(line.id) { return (line.kind == .added ? Color.cyan : Color.indigo).opacity(0.2) }
        return line.kind == .added ? Theme.added.opacity(0.14) : line.kind == .removed ? Theme.removed.opacity(0.14) : .clear
    }
}

/// Hides changes that are only spacing; one choice for every diff.
struct WhitespaceToggle: View {
    @AppStorage(DiffSettings.ignoreWhitespace) private var ignore = false
    var body: some View {
        Toggle(isOn: $ignore) { Image(systemName: "paragraphsign") }
            .toggleStyle(.button)
            .help(ignore ? "Whitespace changes are hidden; click to show them" : "Hide whitespace-only changes")
    }
}

/// ✦ Explain this change, or ask about it.
struct AskAIButton: View {
    @Environment(AppModel.self) var model
    let context: () -> String
    var help = "Explain or ask about this change"
    var small = false
    @State private var shown = false
    var body: some View {
        Button { shown = true } label: { Image(systemName: "sparkles.rectangle.stack").frame(width: small ? 24 : nil, height: small ? 22 : nil) }
            .buttonStyle(.borderless).disabled(model.agent == nil)
            .help(model.agent == nil ? "No AI agent is available (Settings → Agents)" : help)
            .popover(isPresented: $shown, arrowEdge: .bottom) { AskAIView(context: context()) }
    }
}

struct AskAIView: View {
    @Environment(AppModel.self) var model
    let context: String
    @State private var question = ""
    @State private var answer = ""
    @State private var asking: Task<Void, Never>?
    /// What to send once the first use in this repository has been confirmed.
    @State private var pending: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button("Explain", systemImage: "text.magnifyingglass") { start(DiffAssist.prompt(context: context)) }
                TextField("Or ask a question…", text: $question).textFieldStyle(.roundedBorder).onSubmit(ask)
                Button("Ask", action: ask).disabled(question.trimmingCharacters(in: .whitespaces).isEmpty)
            }.disabled(asking != nil || pending != nil)
            if let p = pending {
                Text("This will be sent to \(model.agent?.displayName ?? "the agent"):").font(.caption.weight(.semibold))
                ScrollView { Text(p).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }.frame(height: 180)
                HStack { Text("Shown once per repository.").font(.caption).foregroundStyle(.secondary); Spacer()
                    Button("Cancel") { pending = nil }
                    Button("Send") { if let r = model.current { UserDefaults.standard.set(true, forKey: MergeEditorSheet.consentKey(r.url)) }; pending = nil; send(p) }.buttonStyle(.borderedProminent) }
            }
            if asking != nil { HStack { ProgressView().controlSize(.small); Button("Stop") { asking?.cancel(); asking = nil } } }
            if !answer.isEmpty { ScrollView { Text(LocalizedStringKey(answer)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }.frame(maxHeight: 320) }
        }
        .padding(14).frame(width: 520)
        .onDisappear { asking?.cancel() }
    }

    func ask() {
        let q = question.trimmingCharacters(in: .whitespaces)
        if !q.isEmpty { start(DiffAssist.prompt(context: context, question: q)) }
    }
    func start(_ prompt: String) {
        guard let repo = model.current else { return }
        if UserDefaults.standard.bool(forKey: MergeEditorSheet.consentKey(repo.url)) { send(prompt) } else { pending = prompt }
    }
    func send(_ prompt: String) {
        guard let agent = model.agent, let repo = model.current else { return }
        answer = ""
        asking = Task {
            do {
                let r = try await agent.complete(AgentTask(prompt: prompt, workingDirectory: repo.url, maxTurns: 6))
                if !Task.isCancelled { answer = r.text }
            } catch { if !Task.isCancelled { answer = "The agent failed: \(error.localizedDescription)" } }
            if !Task.isCancelled { asking = nil }
        }
    }
}
