import SwiftUI
import AppKit
import CommittoCore

/// A commit that the next commit folds into with `rebase --autosquash` (set from the options menu or History).
struct ComposerTarget: Equatable {
    var squash: Bool
    var hash: String
    var subject: String
    var shortHash: String { String(hash.prefix(7)) }
    var option: CommitOptions.Target { squash ? .squash(hash) : .fixup(hash) }
    var verb: String { squash ? "Squash" : "Fixup" }
}

/// The commit area under Changes: message, templates, co-authors, signoff, message history, options, length hints,
/// AI message. The message is cleared only after git accepts the commit; every attempt is kept in the message history.
struct CommitComposerView: View {
    @Environment(AppModel.self) var model
    @State private var message = ""
    @State private var amend = false
    @State private var keepMessage = false
    @State private var allowEmpty = false
    @State private var signoff = false
    /// `--no-verify` for the next commit only.
    @State private var skipHooks = false
    @State private var generating = false
    /// The message was started from a template with `#` lines, so commit with `--cleanup=strip`.
    @State private var fromCommentTemplate = false
    /// The git `commit.template` text put in an empty field; still "empty" for ↑ recall while unchanged.
    @State private var pristineTemplate: String?
    @State private var templates: [CommitTemplate] = []
    @State private var recent: [Commit] = []
    @State private var history: [CommitMessageHistory.Entry] = []
    @State private var showCoAuthors = false
    @State private var showSaveTemplate = false
    @FocusState private var editorFocused: Bool
    /// ↑ in an empty field: NSTextView handles arrows before SwiftUI's `onKeyPress`, so a local key monitor catches it.
    @State private var upMonitor: Any?

    var store: CommitMessageHistory { .shared }
    var target: ComposerTarget? { model.composerTarget }
    var options: CommitOptions {
        CommitOptions(amend: amend && target == nil, keepMessage: keepMessage, signoff: signoff, allowEmpty: allowEmpty,
                      target: target?.option, stripComments: fromCommentTemplate,
                      skipHooks: skipHooks && !(model.hooksInfo?.commitHooks.isEmpty ?? true))
    }
    var isBlank: Bool { message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || message == pristineTemplate }
    var check: CommitMessageCheck { CommitMessage.check(message) }

    var canCommit: Bool {
        (!options.needsMessage || !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            && (model.status.stagedTotal > 0 || options.amend || allowEmpty) && !model.status.hasConflicts
    }

    var body: some View {
        VStack(spacing: 6) {
            tools
            editor
            if let t = target { targetChip(t) }
            footer
        }
        .padding(10).background(.bar)
        .task(id: model.current?.url) { await loadRepository() }
        .task(id: "\(model.current?.url.path ?? "")#\(model.statusVersion)") { await loadRecent() }
        // A message prepared elsewhere (squash merge from the Merge sheet); a typed draft goes to the history first.
        .onChange(of: model.preparedMessage, initial: true) { _, m in
            if let m { replaceMessage(m); pristineTemplate = nil; fromCommentTemplate = false; model.preparedMessage = nil }
        }
        .onChange(of: amend) { _, on in if on { loadLastMessage() } else { keepMessage = false } }
    }

    // MARK: Pieces

    var tools: some View {
        HStack(spacing: 2) {
            Menu {
                if templates.isEmpty { Text("No templates yet") }
                ForEach(templates) { t in
                    Button(t.name, systemImage: t.source == .gitConfig ? "gearshape" : "doc.text") { apply(t) }
                }
                Divider()
                Button("Save message as template…", systemImage: "square.and.arrow.down") { showSaveTemplate = true }.disabled(isBlank)
                let own = templates.filter { $0.source == .repository }
                if !own.isEmpty {
                    Menu("Delete template", systemImage: "trash") {
                        ForEach(own) { t in Button(t.name) { deleteTemplate(t) } }
                    }
                }
            } label: { ToolIcon(symbol: "doc.text") }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width: 26, height: 26).contentShape(Rectangle())
            .help("Templates: commit.template and this repository's \(GitRepository.templatesFolder)")
            .popover(isPresented: $showSaveTemplate) { SaveTemplatePopover(message: message) { name in saveTemplate(name) } }

            Button { showCoAuthors.toggle() } label: {
                ToolIcon(symbol: "person.2", active: !CommitMessage.coAuthors(in: message).isEmpty)
            }.buttonStyle(.plain).help("Co-authors (adds Co-authored-by trailers)")
            .popover(isPresented: $showCoAuthors, arrowEdge: .top) { CoAuthorPicker(message: $message) }

            Button { setSignoff(!signoff) } label: {
                ToolIcon(symbol: "signature", active: signoff, running: model.ops.isRunning("signoff-default"))
            }.buttonStyle(.plain).help(signoff ? "Signoff is on for this repository (adds Signed-off-by)" : "Add Signed-off-by (remembered for this repository)")

            Menu {
                if history.isEmpty { Text("No messages yet") }
                ForEach(history) { e in
                    Button(e.failed ? "\(e.subject) · not committed" : e.subject, systemImage: e.failed ? "exclamationmark.circle" : "clock") { recall(e.message) }
                }
                if !history.isEmpty {
                    Divider()
                    Button("Clear message history", systemImage: "trash") { if let r = model.current { store.clear(for: r.url); reloadHistory() } }
                }
            } label: { ToolIcon(symbol: "clock.arrow.circlepath") }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width: 26, height: 26).contentShape(Rectangle())
            .help("Recent messages (↑ in an empty field recalls the last one)")

            Menu {
                Toggle("Amend last commit", isOn: $amend).disabled(target != nil)
                if amend { Toggle("Keep its message", isOn: $keepMessage) }
                Toggle("Allow empty commit", isOn: $allowEmpty)
                if let hooks = model.hooksInfo?.commitHooks, !hooks.isEmpty {
                    Toggle("Skip hooks this time (\(hooks.map(\.name).joined(separator: ", ")))", isOn: $skipHooks)
                }
                Divider()
                Menu("Fixup commit for…") { targetItems(squash: false) }
                Menu("Squash commit for…") { targetItems(squash: true) }
                if target != nil { Button("No fixup / squash", systemImage: "xmark") { model.composerTarget = nil } }
            } label: { ToolIcon(symbol: "slider.horizontal.3", active: amend || allowEmpty || target != nil || options.skipHooks) }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width: 26, height: 26).contentShape(Rectangle())
            .help("Commit options: amend, empty, skip hooks, fixup / squash")

            Spacer()
            lengthHint
            Button { generate() } label: {
                ZStack { if generating { ProgressView().controlSize(.small) } else { ToolIcon(symbol: "sparkles") } }.frame(width: 26, height: 26)
            }
            .buttonStyle(.plain).help(generating ? "Writing a message…" : "Write commit message with \(model.agent?.displayName ?? "an agent")")
            .disabled(generating || model.status.stagedTotal == 0 || model.agent == nil)
        }
    }

    @ViewBuilder func targetItems(squash: Bool) -> some View {
        if recent.isEmpty { Text("No commits") }
        ForEach(recent) { c in
            Button("\(c.shortHash)  \(c.subject)") { model.composerTarget = ComposerTarget(squash: squash, hash: c.hash, subject: c.subject); amend = false }
        }
    }

    var editor: some View {
        TextEditor(text: $message).font(.system(size: 13)).frame(height: 84).scrollContentBackground(.hidden)
            .padding(6).background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
            .overlay(alignment: .topLeading) {
                if message.isEmpty {
                    Text(placeholder).foregroundStyle(.tertiary).padding(.horizontal, 11).padding(.vertical, 6).allowsHitTesting(false)
                }
            }
            .focused($editorFocused)
            .onAppear { installUpMonitor() }
            .onDisappear { if let m = upMonitor { NSEvent.removeMonitor(m); upMonitor = nil } }
            .onChange(of: message) { _, m in if m.isEmpty { fromCommentTemplate = false } }
    }

    var placeholder: String {
        if let t = target { return t.squash ? "Optional message to add to “\(t.subject)”" : "fixup! \(t.subject)" }
        if amend { return keepMessage ? "Keeping the last commit's message" : "New message for the last commit" }
        return "Commit message (↑ recalls the last)"
    }

    @ViewBuilder var lengthHint: some View {
        let c = check
        if c.subjectLength > 0 {
            let tint: Color = c.worst == .warning ? .orange : c.worst == .info ? .yellow : .secondary
            HStack(spacing: 4) {
                if c.worst != nil { Image(systemName: c.worst == .warning ? "exclamationmark.triangle.fill" : "info.circle") }
                Text("\(c.subjectLength)/\(c.subjectLength > CommitMessageCheck.softLimit ? CommitMessageCheck.hardLimit : CommitMessageCheck.softLimit)").monospacedDigit()
            }
            .font(.caption).foregroundStyle(tint).padding(.horizontal, 4)
            .help(c.hints.isEmpty ? "Subject length (50 ideal, 72 at most)" : c.hints.map(\.text).joined(separator: "\n"))
        }
    }

    func targetChip(_ t: ComposerTarget) -> some View {
        HStack(spacing: 6) {
            Image(systemName: t.squash ? "square.stack" : "wrench.adjustable").foregroundStyle(Theme.accent)
            Text("\(t.verb) for \(t.shortHash)").font(.caption.weight(.semibold))
            Text(t.subject).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            Spacer()
            RowAction(symbol: "xmark", help: "No fixup / squash", key: "composer-target") { model.composerTarget = nil }
        }
        .padding(.horizontal, 8).padding(.vertical, 2).background(Theme.accent.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
        .help("Folds into \(t.shortHash) on the next interactive rebase with autosquash")
    }

    var footer: some View {
        HStack {
            IdentityChip()
            if options.skipHooks {
                Label("Hooks skipped", systemImage: "forward.end").font(.caption).foregroundStyle(.orange)
                    .help("This commit runs with --no-verify. Turn it off in Commit options.")
            }
            if let hint = check.hints.first(where: { $0.level == .warning }) {
                Text(hint.text).font(.caption).foregroundStyle(.orange).lineLimit(1).truncationMode(.tail).help(hint.text)
            }
            Spacer()
            if model.status.hasConflicts { Text("Resolve conflicts first").font(.caption).foregroundStyle(.orange) }
            else if model.status.stagedTotal == 0 && !options.amend && !allowEmpty && !model.status.isClean { Text("Stage changes to commit").font(.caption).foregroundStyle(.secondary) }
            ActionButton(title: commitTitle, symbol: "checkmark.circle.fill", key: "commit", help: commitHelp, prominent: true, enabled: canCommit) { commit() }
                .keyboardShortcut(.return, modifiers: .command)
        }
    }

    var commitTitle: String {
        if let t = target { return "\(t.verb) \(t.shortHash)" }
        if options.amend { return "Amend" }
        if allowEmpty && model.status.stagedTotal == 0 { return "Commit empty" }
        return "Commit\(model.status.stagedTotal > 0 ? " \(model.status.stagedTotal.formatted())" : "")"
    }
    var commitHelp: String {
        var parts = ["Commit staged changes (⌘↩)"]
        if signoff { parts.append("with Signed-off-by") }
        if options.skipHooks { parts.append("without running hooks") }
        if let t = target { parts = ["\(t.verb) commit for \(t.shortHash), folded in by rebase --autosquash (⌘↩)"] }
        return parts.joined(separator: " ")
    }

    // MARK: Actions

    func installUpMonitor() {
        guard upMonitor == nil else { return }
        upMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            let mods = e.modifierFlags.intersection([.command, .option, .control, .shift])
            guard e.keyCode == 126, mods.isEmpty, editorFocused, recallLast() else { return e }
            return nil
        }
    }
    /// Puts the newest message (failed attempts included) into a blank field. False when there is nothing to do.
    func recallLast() -> Bool {
        guard isBlank, let r = model.current, let last = store.last(for: r.url) else { return false }
        recall(last.message); return true
    }

    /// Git gets the message; the field is cleared only when git accepts it (and only if it wasn't edited meanwhile).
    func commit() {
        guard canCommit, let repo = model.current else { return }
        let m = message, opts = options, url = repo.url
        // What history keeps is what git will keep: template comments are not part of it.
        let remembered = opts.stripComments ? CommitMessage.strippingComments(m) : m
        let keep = opts.needsMessage || !m.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if keep && !(opts.amend && opts.keepMessage) { store.record(remembered, for: url, failed: true) }
        let label = target.map { "\($0.verb) commit for \($0.shortHash)" } ?? (opts.amend ? "Amending" : "Committing")
        let done = target.map { "\($0.verb) commit created" } ?? (opts.amend ? "Commit amended" : "Committed")
        model.perform(label, key: "commit", success: done, onSuccess: {
            if keep && !(opts.amend && opts.keepMessage) { store.record(remembered, for: url, failed: false) }
            if message == m { message = ""; fromCommentTemplate = false; prefillGitTemplate() }
            amend = false; keepMessage = false; allowEmpty = false; skipHooks = false; model.composerTarget = nil
            reloadHistory()
        }) { try await $0.commit(m, options: opts) }
        reloadHistory()
    }

    /// Replacing a typed message keeps it in the history first, so nothing is lost.
    func replaceMessage(_ new: String) {
        if !isBlank, message != new, let r = model.current { store.record(message, for: r.url, failed: true); reloadHistory() }
        message = new
    }

    func recall(_ m: String) { replaceMessage(m); fromCommentTemplate = false; pristineTemplate = nil }

    func apply(_ t: CommitTemplate) {
        replaceMessage(t.text)
        fromCommentTemplate = t.hasComments
        pristineTemplate = t.source == .gitConfig ? t.text : nil
    }

    func saveTemplate(_ name: String) {
        let text = message
        model.perform("Saving template", key: "template-save", success: "Template “\(name)” saved in \(GitRepository.templatesFolder)",
                      onSuccess: { Task { await loadTemplates() } }) { try $0.saveCommitTemplate(name: name, text: text) }
    }
    func deleteTemplate(_ t: CommitTemplate) {
        model.perform("Deleting template", key: "template-delete", success: "Template “\(t.name)” deleted",
                      onSuccess: { Task { await loadTemplates() } }) { try $0.deleteCommitTemplate(name: t.name) }
    }

    func setSignoff(_ on: Bool) {
        model.perform(on ? "Turning signoff on" : "Turning signoff off", key: "signoff-default",
                      success: on ? "Signoff on for this repository" : "Signoff off for this repository",
                      onSuccess: { signoff = on }) { try await $0.setSignoffDefault(on) }
    }

    func loadLastMessage() {
        guard isBlank, let repo = model.current else { return }
        Task {
            if let m = try? await Shell.check("git", ["log", "-1", "--format=%B"], cwd: repo.url), isBlank, amend {
                message = m.trimmingCharacters(in: .whitespacesAndNewlines); pristineTemplate = nil
            }
        }
    }

    func generate() {
        guard let agent = model.agent, let repo = model.current else { return }
        generating = true
        Task {
            defer { generating = false }
            do {
                let d = try await Shell.check("git", ["diff", "--cached"], cwd: repo.url, maxOutput: 4 << 20)
                let prompt = "Write a concise Conventional Commits message (subject ≤72 chars, optional short body) for this staged diff. Output only the message, no code fences.\n\n\(d.prefix(30_000))"
                let r = try await agent.complete(AgentTask(prompt: prompt, workingDirectory: repo.url, maxTurns: 1))
                let new = r.text.trimmingCharacters(in: .whitespacesAndNewlines)
                // Keep co-authors already picked.
                let people = CommitMessage.coAuthors(in: message).map(CommitTrailer.coAuthor)
                replaceMessage(CommitMessage.adding(people, to: new))
            } catch { model.report(error) }
        }
    }

    // MARK: Loading

    func loadRepository() async {
        guard let repo = model.current else { return }
        signoff = await repo.signoffDefault()
        await loadTemplates()
        reloadHistory()
        prefillGitTemplate()
    }
    /// Like `git commit`, an empty field starts from `commit.template`.
    func prefillGitTemplate() {
        guard message.isEmpty, let t = templates.first(where: { $0.source == .gitConfig }) else { return }
        message = t.text; pristineTemplate = t.text; fromCommentTemplate = t.hasComments
    }
    func loadTemplates() async {
        guard let repo = model.current else { return }
        let t = await repo.commitTemplates()
        if model.current?.url == repo.url { templates = t }
    }
    func loadRecent() async {
        guard let repo = model.current else { return }
        let c = (try? await repo.log(limit: 20, all: false)) ?? []
        if model.current?.url == repo.url { recent = c.filter { !$0.isMerge } }
    }
    func reloadHistory() { history = model.current.map { store.entries(for: $0.url) } ?? [] }
}

/// A 26pt icon for the composer's tool row; tinted when its option is on.
struct ToolIcon: View {
    let symbol: String
    var active = false
    var running = false
    @State private var hover = false
    var body: some View {
        ZStack {
            if running { ProgressView().controlSize(.mini) }
            else { Image(systemName: symbol).font(.system(size: 13, weight: .medium)) }
        }
        .frame(width: 26, height: 26)
        .foregroundStyle(active ? Theme.accent : .primary)
        .background(active ? Theme.accent.opacity(0.15) : hover ? Color.primary.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle()).onHover { hover = $0 }
    }
}

/// Searchable list of people from this repository's history; ticking one adds or removes its Co-authored-by trailer.
struct CoAuthorPicker: View {
    @Environment(AppModel.self) var model
    @Binding var message: String
    @State private var people: [CommitPerson] = []
    @State private var loaded = false
    @State private var query = ""

    var credited: Set<String> { Set(CommitMessage.coAuthors(in: message).map(\.id)) }
    var shown: [CommitPerson] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        let extra = CommitMessage.coAuthors(in: message).filter { p in !people.contains { $0.id == p.id } }
        let all = extra + people
        return q.isEmpty ? all : all.filter { $0.name.lowercased().contains(q) || $0.email.lowercased().contains(q) }
    }
    /// What was typed, if it is a full `Name <email>` not in the list.
    var typedPerson: CommitPerson? {
        guard let p = CommitPerson(trailerValue: query), !p.name.isEmpty, !people.contains(where: { $0.id == p.id }) else { return nil }
        return p
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Search, or type Name <email>", text: $query).textFieldStyle(.roundedBorder)
                .onSubmit { if let p = typedPerson { toggle(p); query = "" } else if shown.count == 1 { toggle(shown[0]) } }
            if !loaded { ProgressView().controlSize(.small).frame(maxWidth: .infinity) }
            else if shown.isEmpty && typedPerson == nil {
                Text(people.isEmpty ? "No other authors in this branch's history yet." : "No match. Type Name <email> to add someone new.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if let p = typedPerson { row(p, note: "new") }
                    ForEach(shown) { p in row(p, note: p.commits > 0 ? "\(p.commits)" : nil) }
                }
            }.frame(height: min(CGFloat(shown.count + (typedPerson == nil ? 0 : 1)) * 32, 260))
        }
        .padding(12).frame(width: 320)
        .task {
            if let r = model.current { people = await r.coAuthorCandidates() }
            loaded = true
        }
    }

    func row(_ p: CommitPerson, note: String?) -> some View {
        let on = credited.contains(p.id)
        return Button { toggle(p) } label: {
            HStack(spacing: 8) {
                Image(systemName: on ? "checkmark.circle.fill" : "circle").foregroundStyle(on ? Theme.accent : .secondary)
                VStack(alignment: .leading, spacing: 0) {
                    Text(p.name.isEmpty ? p.email : p.name).lineLimit(1)
                    Text(p.email).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                if let note { Text(note).font(.caption2).foregroundStyle(.tertiary).monospacedDigit() }
            }.frame(minHeight: 30).contentShape(Rectangle())
        }.buttonStyle(.plain).help(on ? "Remove \(p.trailerValue)" : "Add Co-authored-by: \(p.trailerValue)")
    }

    func toggle(_ p: CommitPerson) {
        message = credited.contains(p.id) ? CommitMessage.removing([.coAuthor(p)], from: message) : CommitMessage.adding([.coAuthor(p)], to: message)
    }
}

/// Asks for a template name; the name is never invented.
struct SaveTemplatePopover: View {
    let message: String
    let save: (String) -> Void
    @State private var name = ""
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Save as template").font(.headline)
            Text("Stored in \(GitRepository.templatesFolder)/, so it can be committed and shared.").font(.caption).foregroundStyle(.secondary)
            TextField("Template name", text: $name).textFieldStyle(.roundedBorder).onSubmit(submit)
            HStack { Spacer(); Button("Save", action: submit).keyboardShortcut(.defaultAction).disabled(name.trimmingCharacters(in: .whitespaces).isEmpty) }
        }.padding(12).frame(width: 280)
    }
    func submit() {
        let n = name.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty else { return }
        save(n); dismiss()
    }
}
