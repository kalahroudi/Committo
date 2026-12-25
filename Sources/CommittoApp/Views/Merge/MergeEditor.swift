import SwiftUI
import CommittoCore

/// Which conflicted file the merge editor opens on.
struct MergeTarget: Identifiable, Equatable {
    let path: String
    var id: String { path }
}

extension AppModel {
    var conflictedPaths: [String] { status.changes.filter { $0.kind == .conflicted }.map(\.path) }

    /// Opens the built-in merge editor. `afterDismiss` waits for another sheet (the palette) to close first.
    func openMergeEditor(_ path: String, afterDismiss: Bool = false) {
        let target = MergeTarget(path: path)
        guard afterDismiss else { mergeEditor = target; return }
        Task { try? await Task.sleep(for: .milliseconds(300)); mergeEditor = target }
    }

    /// Puts a resolved file back into conflict exactly as it was before it was resolved.
    func undoResolution(_ path: String) {
        let name = (path as NSString).lastPathComponent
        perform("Putting \(name) back into conflict", key: "unresolve:\(path)", success: "\(name) is in conflict again") { try await $0.undoResolution(path) }
    }

    func openExternalMergeTool(_ path: String) {
        perform("Opening merge tool", key: "mergetool:\(path)") { r in
            if try await !r.openMergeTool(path) { throw EngineError(message: "No merge tool is configured. Set one with git config merge.tool (e.g. opendiff, kaleidoscope).") }
        }
    }
}

/// The built-in 3-way merge editor: mine | result | theirs (base on demand), one row per region,
/// per-hunk choices, direct editing, AI suggestions applied only on click.
struct MergeEditorSheet: View {
    @Environment(AppModel.self) var model
    @Environment(\.dismiss) var dismiss
    @State private var path: String
    init(target: MergeTarget) { _path = State(initialValue: target.path) }

    @State private var versions: ConflictVersions?
    /// Choices per file, kept while the sheet is open so switching files loses nothing.
    @State private var docs: [String: MergeDocument] = [:]
    /// Whole-file editing text per file (with markers around unresolved hunks).
    @State private var whole: [String: String] = [:]
    @State private var sides = ConflictSides()
    @State private var loadError: String?
    @State private var loading = true
    @State private var showBase = false
    @State private var current = 0
    @State private var expanded: Set<Int> = []
    @State private var suggestions: [Int: MergeAssist.Suggestion] = [:]
    @State private var asking: Set<Int> = []
    @State private var pendingAI: PendingAI?
    /// Choice a hunk had before an AI suggestion was applied, so Apply can be undone.
    @State private var beforeAI: [Int: MergeChoice?] = [:]
    @State private var confirmDiscard = false
    @State private var confirmLeaveWhole = false
    @State private var confirmUndo: String?

    struct PendingAI: Equatable { let hunk: Int; let prompt: String }

    static let displayCap = 400

    var name: String { (path as NSString).lastPathComponent }
    var doc: MergeDocument? { docs[path] }
    var isConflicted: Bool { model.conflictedPaths.contains(path) }
    var wholeText: String? { whole[path] }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HStack(spacing: 0) {
                fileList.frame(width: 220)
                Divider()
                content.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        // Sized to fit inside a normal main window: a sheet wider than its window is clipped.
        .frame(minWidth: 860, idealWidth: 1080, minHeight: 560, idealHeight: 740)
        .task(id: "\(path)#\(isConflicted)") { await load() }
        .confirmationDialog("Discard your resolution of \(name)?", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("Discard choices and edits", role: .destructive) { discardResolution() }
        } message: { Text("Every hunk goes back to unresolved. Nothing on disk changes.") }
        .confirmationDialog("Stop editing the whole file?", isPresented: $confirmLeaveWhole, titleVisibility: .visible) {
            Button("Drop whole-file edits", role: .destructive) { whole[path] = nil }
        } message: { Text("Your edits in the whole-file view are dropped; per-hunk choices are kept.") }
        .confirmationDialog("Put \(confirmUndo.map { ($0 as NSString).lastPathComponent } ?? "") back into conflict?",
                            isPresented: Binding(get: { confirmUndo != nil }, set: { if !$0 { confirmUndo = nil } }), titleVisibility: .visible) {
            Button("Undo resolution", role: .destructive) { if let p = confirmUndo { model.undoResolution(p); path = p } }
        } message: { Text("The resolved version is replaced by the conflicted file as it was before you resolved it. You can resolve it again.") }
    }

    // MARK: Header

    var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.triangle.merge").foregroundStyle(.orange).font(.system(size: 15, weight: .semibold))
            VStack(alignment: .leading, spacing: 1) {
                Text(name).font(.headline).lineLimit(1)
                let dir = (path as NSString).deletingLastPathComponent
                if !dir.isEmpty { Text(dir).font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head) }
            }
            Chip(text: "mine · \(sides.ours)", tint: .green).help(sides.oursSubject.isEmpty ? "Mine" : "Mine: \(sides.oursSubject)")
            Chip(text: "theirs · \(sides.theirs)", tint: .blue).help(sides.theirsSubject.isEmpty ? "Theirs" : "Theirs: \(sides.theirsSubject)")
            Spacer(minLength: 8)
            if isConflicted, let doc, versions?.isTextMergeable == true {
                counter(doc)
                Divider().frame(height: 18)
                MergeIcon(symbol: "chevron.up", help: "Previous conflict (⌥↑)", enabled: wholeText == nil && !doc.hunks.isEmpty) { move(-1) }
                    .keyboardShortcut(.upArrow, modifiers: .option)
                MergeIcon(symbol: "chevron.down", help: "Next conflict (⌥↓)", enabled: wholeText == nil && !doc.hunks.isEmpty) { move(1) }
                    .keyboardShortcut(.downArrow, modifiers: .option)
                MergeIcon(symbol: "arrow.left.to.line", help: "Take mine for every conflict", enabled: wholeText == nil) { docs[path]?.chooseAll(.ours) }
                MergeIcon(symbol: "arrow.right.to.line", help: "Take theirs for every conflict", enabled: wholeText == nil) { docs[path]?.chooseAll(.theirs) }
                MergeIcon(symbol: showBase ? "b.circle.fill" : "b.circle", help: showBase ? "Hide base" : "Show base (common ancestor)", active: showBase, enabled: wholeText == nil) { showBase.toggle() }
                MergeIcon(symbol: "pencil.line", help: wholeText == nil ? "Edit the whole result" : "Back to hunks", active: wholeText != nil) { toggleWhole() }
                MergeIcon(symbol: "arrow.counterclockwise", help: "Discard my resolution", enabled: doc.unresolvedCount < doc.hunks.count || wholeText != nil) { confirmDiscard = true }
            }
            if isConflicted {
                MergeIcon(symbol: "arrow.up.forward.app", help: "Open in external merge tool (merge.tool)") { model.openExternalMergeTool(path) }
                MergeIcon(symbol: "square.and.pencil", help: "Open in editor") { if let r = model.current { model.openEditor(r.url.appendingPathComponent(path)) } }
            }
            if isConflicted, versions?.isTextMergeable == true {
                ActionButton(title: "Mark resolved", symbol: "checkmark.circle.fill", key: "merge-save:\(path)",
                             help: canSave ? "Save the result and mark it resolved (⌘S)" : saveBlocker, prominent: true, enabled: canSave) { save() }
                    .keyboardShortcut("s", modifiers: .command)
            }
            MergeIcon(symbol: "xmark", help: "Close (Esc)") { dismiss() }.keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    @ViewBuilder func counter(_ doc: MergeDocument) -> some View {
        if let t = wholeText {
            let marked = GitRepository.hasConflictMarkers(t)
            Chip(text: marked ? "markers left" : "ready", symbol: marked ? "exclamationmark.triangle.fill" : "checkmark", tint: marked ? .orange : .green)
        } else if doc.hunks.isEmpty {
            Chip(text: "no conflicting hunks", symbol: "checkmark", tint: .green)
        } else {
            let n = doc.unresolvedCount
            Chip(text: n == 0 ? "all \(doc.hunks.count) resolved" : "\(n) of \(doc.hunks.count) unresolved",
                 symbol: n == 0 ? "checkmark" : "exclamationmark.triangle.fill", tint: n == 0 ? .green : .orange)
                .help("Conflict \(min(current + 1, doc.hunks.count)) of \(doc.hunks.count)")
        }
    }

    var canSave: Bool {
        if let t = wholeText { return !GitRepository.hasConflictMarkers(t) }
        return doc?.isResolved ?? false
    }
    var saveBlocker: String { wholeText != nil ? "Remove the conflict markers first" : "Resolve every conflict first" }

    // MARK: File list

    var fileList: some View {
        List {
            let conflicts = model.conflictedPaths
            SwiftUI.Section {
                ForEach(conflicts, id: \.self) { p in fileRow(p, resolved: false) }
                if conflicts.isEmpty { Text("None left").font(.caption).foregroundStyle(.secondary) }
            } header: { Text("Conflicts · \(conflicts.count)") }
            if !model.resolvedConflicts.isEmpty {
                SwiftUI.Section {
                    ForEach(model.resolvedConflicts, id: \.self) { p in fileRow(p, resolved: true) }
                } header: { Text("Resolved · \(model.resolvedConflicts.count)") }
            }
        }.listStyle(.sidebar)
    }

    func fileRow(_ p: String, resolved: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: resolved ? "checkmark.circle.fill" : "exclamationmark.triangle.fill").foregroundStyle(resolved ? .green : .orange).frame(width: 16)
            Text((p as NSString).lastPathComponent).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
            if resolved { RowAction(symbol: "arrow.uturn.backward", help: "Undo resolution: put it back into conflict", key: "unresolve:\(p)") { confirmUndo = p } }
        }
        .frame(minHeight: 26)
        .contentShape(Rectangle())
        .onTapGesture { path = p }
        .listRowBackground(p == path ? Theme.accent.opacity(0.18) : Color.clear)
        .help(p)
    }

    // MARK: Content

    @ViewBuilder var content: some View {
        if loading { LoadingState(title: "Reading the three versions…") }
        else if !isConflicted { resolvedState }
        else if let loadError { EmptyState(symbol: "exclamationmark.triangle", title: "Can't read this conflict", message: loadError) }
        else if let v = versions, !v.isTextMergeable { WholeFileChoice(versions: v, sides: sides) { advance(after: v.path) } }
        else if wholeText != nil { wholeEditor }
        else if let doc { hunkEditor(doc) }
    }

    var resolvedState: some View {
        VStack(spacing: 12) {
            Image(systemName: "checkmark.circle").font(.system(size: 34, weight: .light)).foregroundStyle(.green)
            Text("\(name) is resolved").font(.headline)
            if model.resolvedConflicts.contains(path) {
                ActionButton(title: "Undo resolution", symbol: "arrow.uturn.backward", key: "unresolve:\(path)", help: "Put it back into conflict") { confirmUndo = path }
            }
            if model.conflictedPaths.isEmpty, let op = model.inProgress {
                Text("No conflicts left. Close this and Continue the \(op.title.lowercased()).").font(.callout).foregroundStyle(.secondary)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    var wholeEditor: some View {
        TextEditor(text: Binding(get: { whole[path] ?? "" }, set: { whole[path] = $0 }))
            .font(.system(size: 12, design: .monospaced))
            .scrollContentBackground(.hidden)
            .padding(8)
    }

    func hunkEditor(_ doc: MergeDocument) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    columnHeader
                    ForEach(doc.regions) { r in
                        if let i = r.hunkIndex { hunkRow(doc.hunks[i], index: i, total: doc.hunks.count).id(r.id) }
                        else { stableRow(r) }
                    }
                }.padding(.bottom, 24)
            }
            .onChange(of: current) { _, i in
                if let r = doc.regions.first(where: { $0.hunkIndex == i }) { withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(r.id, anchor: .top) } }
            }
        }
    }

    var columnHeader: some View {
        HStack(spacing: 1) {
            if showBase { colTitle("Base", .gray) }
            colTitle("Mine", .green); colTitle("Result", Theme.accent); colTitle("Theirs", .blue)
        }.background(.bar)
    }
    func colTitle(_ t: String, _ c: Color) -> some View {
        Text(t).font(.caption.weight(.semibold)).foregroundStyle(c).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 8).padding(.vertical, 5)
    }

    // MARK: Regions

    @ViewBuilder func stableRow(_ r: MergeRegion) -> some View {
        let long = r.kind == .unchanged && r.merged.count > 8 && !expanded.contains(r.id)
        if long {
            VStack(spacing: 0) {
                columns(r, slice: { Array($0.prefix(3)) })
                Button { expanded.insert(r.id) } label: {
                    Label("\(r.merged.count - 6) unchanged lines", systemImage: "ellipsis").font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 24).background(Color.primary.opacity(0.04)).contentShape(Rectangle())
                }.buttonStyle(.plain).help("Show them")
                columns(r, slice: { Array($0.suffix(3)) })
            }
        } else { columns(r, slice: { $0 }) }
    }

    func columns(_ r: MergeRegion, slice: ([String]) -> [String]) -> some View {
        let oursTint: Color = r.kind == .changedByOurs || r.kind == .changedByBoth ? .green : .clear
        let theirsTint: Color = r.kind == .changedByTheirs || r.kind == .changedByBoth ? .blue : .clear
        let resultTint: Color = r.kind == .changedByOurs ? .green : r.kind == .changedByTheirs ? .blue : r.kind == .changedByBoth ? .teal : .clear
        return HStack(alignment: .top, spacing: 1) {
            if showBase { code(slice(r.base), .clear) }
            code(slice(r.ours), oursTint)
            code(slice(r.merged), resultTint)
            code(slice(r.theirs), theirsTint)
        }.fixedSize(horizontal: false, vertical: true)
    }

    func code(_ lines: [String], _ tint: Color) -> some View {
        let shown = lines.prefix(Self.displayCap)
        var text = shown.joined()
        if text.hasSuffix("\n") { text.removeLast() }
        return VStack(alignment: .leading, spacing: 2) {
            Text(text.isEmpty && !lines.isEmpty ? " " : text).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
            if lines.count > Self.displayCap {
                Label("\(lines.count - Self.displayCap) more lines not shown", systemImage: "scissors").font(.caption2).foregroundStyle(.orange)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(.horizontal, 8).padding(.vertical, lines.isEmpty ? 0 : 1)
        .background(tint.opacity(0.10))
    }

    // MARK: Hunks

    func hunkRow(_ h: MergeHunk, index i: Int, total: Int) -> some View {
        let focused = i == current
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: h.isResolved ? "checkmark.circle.fill" : "exclamationmark.triangle.fill").foregroundStyle(h.isResolved ? .green : .orange)
                Text("Conflict \(i + 1) of \(total)").font(.caption.weight(.semibold))
                if let c = h.choice { Text(c.title).font(.caption).foregroundStyle(.secondary) }
                Spacer()
                hunkActions(h)
            }
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background((h.isResolved ? Color.green : Color.orange).opacity(0.12))
            HStack(alignment: .top, spacing: 1) {
                if showBase { code(h.base, .gray) }
                code(h.ours, .green)
                resultCell(h)
                code(h.theirs, .blue)
            }.fixedSize(horizontal: false, vertical: true)
            if let p = pendingAI, p.hunk == h.id { consentCard(p) }
            if let s = suggestions[h.id] { suggestionCard(h, s) }
        }
        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(focused ? Theme.accent.opacity(0.8) : Color.orange.opacity(0.25), lineWidth: focused ? 1.5 : 1))
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onTapGesture { current = i }
    }

    @ViewBuilder func hunkActions(_ h: MergeHunk) -> some View {
        MergeIcon(symbol: "arrow.left.circle", help: "Take mine", active: h.choice == .ours, small: true) { choose(.ours, h) }
        MergeIcon(symbol: "arrow.right.circle", help: "Take theirs", active: h.choice == .theirs, small: true) { choose(.theirs, h) }
        MergeIcon(symbol: "text.append", help: "Take both: mine, then theirs", active: h.choice == .oursThenTheirs, small: true) { choose(.oursThenTheirs, h) }
        MergeIcon(symbol: "text.insert", help: "Take both: theirs, then mine", active: h.choice == .theirsThenOurs, small: true) { choose(.theirsThenOurs, h) }
        MergeIcon(symbol: "b.circle", help: h.base.isEmpty ? "Take base (nothing: the file had no such lines)" : "Take base (drop both changes)", active: h.choice == .base, small: true) { choose(.base, h) }
        Divider().frame(height: 14)
        if asking.contains(h.id) { ProgressView().controlSize(.mini).frame(width: 24, height: 22) }
        else {
            MergeIcon(symbol: "sparkles", help: model.agent.map { "Suggest a resolution with \($0.displayName)" } ?? "No AI agent is available (Settings → Agents)",
                      enabled: model.agent != nil, small: true) { askAI(h) }
        }
        AskAIButton(context: { doc.map { MergeAssist.prompt(path: path, hunk: h, in: $0, sides: sides) } ?? "" },
                    help: "Explain this conflict or ask about it", small: true)
        if let prev = beforeAI[h.id] {
            MergeIcon(symbol: "arrow.uturn.backward", help: "Undo the applied suggestion", small: true) { docs[path]?.choose(prev, hunk: h.id); beforeAI[h.id] = nil }
        }
        MergeIcon(symbol: "xmark.circle", help: "Clear this choice", enabled: h.isResolved, small: true) { choose(nil, h) }
    }

    func resultCell(_ h: MergeHunk) -> some View {
        let text = h.resolvedText ?? ""
        let lines = max(1, LineDiff.lines(text).count)
        return TextEditor(text: Binding(get: { docs[path]?.hunks.first { $0.id == h.id }?.resolvedText ?? "" },
                                        set: { docs[path]?.choose(.manual($0), hunk: h.id); beforeAI[h.id] = nil }))
            .font(.system(size: 12, design: .monospaced))
            .scrollContentBackground(.hidden)
            .scrollDisabled(true)
            .frame(height: CGFloat(min(lines, Self.displayCap)) * 15 + 8)
            .overlay(alignment: .topLeading) {
                if !h.isResolved {
                    Text("Pick a side, or type the result here").font(.system(size: 12)).foregroundStyle(.tertiary).padding(.leading, 5).padding(.top, 1).allowsHitTesting(false)
                }
            }
            .padding(.horizontal, 3)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background((h.isResolved ? Theme.accent : Color.orange).opacity(0.08))
    }

    func consentCard(_ p: PendingAI) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("First use in this repository: this is everything \(model.agent?.displayName ?? "the agent") receives", systemImage: "eye")
                .font(.callout.weight(.semibold))
            ScrollView { Text(p.prompt).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                .frame(maxHeight: 220).padding(6).background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
            HStack {
                Text("Only this hunk, a few lines around it and the two commit subjects are sent. Nothing is written until you press Apply.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { pendingAI = nil }
                Button("Send") {
                    if let r = model.current { UserDefaults.standard.set(true, forKey: Self.consentKey(r.url)) }
                    pendingAI = nil; send(p.hunk, p.prompt)
                }.buttonStyle(.borderedProminent)
            }
        }.padding(10).background(Theme.accent.opacity(0.08))
    }

    func suggestionCard(_ h: MergeHunk, _ s: MergeAssist.Suggestion) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "sparkles").foregroundStyle(Theme.accent)
                Text(s.explanation.isEmpty ? "Suggested resolution" : s.explanation).font(.callout).fixedSize(horizontal: false, vertical: true)
                Spacer()
                MergeIcon(symbol: "checkmark.circle.fill", help: "Apply to result", tint: Theme.accent) {
                    beforeAI[h.id] = .some(h.choice)
                    docs[path]?.choose(.manual(s.text), hunk: h.id); suggestions[h.id] = nil
                }
                MergeIcon(symbol: "xmark", help: "Dismiss the suggestion") { suggestions[h.id] = nil }
            }
            code(LineDiff.lines(s.text), Theme.accent)
        }.padding(8).background(Theme.accent.opacity(0.06))
    }

    // MARK: Actions

    static func consentKey(_ repo: URL) -> String { "mergeAIConsent:" + repo.path }

    func choose(_ c: MergeChoice?, _ h: MergeHunk) {
        docs[path]?.choose(c, hunk: h.id)
        beforeAI[h.id] = nil
        // Move on to the next unresolved hunk, so a file resolves with one click per conflict.
        if c != nil, let d = docs[path], let next = (d.hunks.indices.filter { $0 > h.id } + d.hunks.indices.filter { $0 < h.id }).first(where: { !d.hunks[$0].isResolved }) {
            current = next
        }
    }

    func move(_ delta: Int) {
        guard let n = doc?.hunks.count, n > 0 else { return }
        current = (current + delta + n) % n
    }

    func toggleWhole() {
        guard let doc else { return }
        if let t = wholeText {
            if t == doc.textWithMarkers(oursLabel: sides.ours, theirsLabel: sides.theirs) { whole[path] = nil } else { confirmLeaveWhole = true }
        } else {
            whole[path] = doc.textWithMarkers(oursLabel: sides.ours, theirsLabel: sides.theirs)
        }
    }

    func discardResolution() {
        docs[path]?.reset(); whole[path] = nil; suggestions = [:]; beforeAI = [:]; current = 0
    }

    func save() {
        guard canSave, let text = wholeText ?? doc?.result() else { return }
        let p = path, n = name
        model.perform("Saving \(n)", key: "merge-save:\(p)", success: "Resolved \(n)", onSuccess: { advance(after: p) }) {
            try await $0.saveResolution(p, text: text)
        }
    }

    /// After a file is resolved: forget its edits and go to the next conflicted file, or close when none are left.
    func advance(after p: String) {
        docs[p] = nil; whole[p] = nil
        if let next = model.conflictedPaths.first(where: { $0 != p }) { path = next } else { dismiss() }
    }

    func askAI(_ h: MergeHunk) {
        guard let repo = model.current, let doc else { return }
        let prompt = MergeAssist.prompt(path: path, hunk: h, in: doc, sides: sides)
        if !UserDefaults.standard.bool(forKey: Self.consentKey(repo.url)) { pendingAI = PendingAI(hunk: h.id, prompt: prompt); return }
        send(h.id, prompt)
    }

    func send(_ id: Int, _ prompt: String) {
        guard let agent = model.agent, let repo = model.current else { return }
        let p = path
        asking.insert(id)
        Task {
            defer { asking.remove(id) }
            do {
                let r = try await agent.complete(AgentTask(prompt: prompt, workingDirectory: repo.url, readOnly: true, maxTurns: 1))
                let s = try MergeAssist.parse(r.text)
                if path == p { suggestions[id] = s }
            } catch { model.report(error) }
        }
    }

    func load() async {
        suggestions = [:]; pendingAI = nil; beforeAI = [:]; expanded = []; current = 0; loadError = nil
        guard let repo = model.current else { loading = false; return }
        guard isConflicted else { versions = nil; loading = false; return }
        // Drop the previous file's versions so the header never shows its actions while this one loads.
        if versions?.path != path { versions = nil }
        if docs[path] == nil || versions == nil { loading = true }
        defer { loading = false }
        do {
            let p = path
            async let s = repo.conflictSides()
            let v = try await repo.conflictVersions(p)
            sides = await s
            guard p == path else { return }
            versions = v
            if docs[p] == nil, let d = v.document() { docs[p] = d }
            if let d = docs[p], let first = d.hunks.firstIndex(where: { !$0.isResolved }) { current = first }
        } catch {
            loadError = GitErrorExplainer.explain(error).title
        }
    }
}

/// Delete/modify, binary and very large conflicts: keep one side whole (or delete the file).
struct WholeFileChoice: View {
    @Environment(AppModel.self) var model
    let versions: ConflictVersions, sides: ConflictSides
    let done: () -> Void

    var body: some View {
        let p = versions.path, name = (p as NSString).lastPathComponent
        VStack(spacing: 14) {
            Image(systemName: symbol).font(.system(size: 34, weight: .light)).foregroundStyle(.orange)
            Text(title).font(.headline)
            Text(message).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 440)
            HStack(spacing: 10) {
                ActionButton(title: oursTitle, symbol: versions.ours == nil ? "trash" : "arrow.left.circle", key: "resolve:\(p)", help: "Resolve with mine (\(sides.ours))") {
                    model.perform("Using my version of \(name)", key: "resolve:\(p)", success: "Resolved \(name)", onSuccess: done) { try await $0.resolve(p, using: .ours) }
                }
                ActionButton(title: theirsTitle, symbol: versions.theirs == nil ? "trash" : "arrow.right.circle", key: "resolve:\(p)", help: "Resolve with theirs (\(sides.theirs))") {
                    model.perform("Using their version of \(name)", key: "resolve:\(p)", success: "Resolved \(name)", onSuccess: done) { try await $0.resolve(p, using: .theirs) }
                }
            }
            Text("You can undo this from the Resolved list.").font(.caption).foregroundStyle(.tertiary)
        }.padding(40).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    var symbol: String { versions.isBinary ? "doc.zipper" : versions.isTooLarge ? "doc.text.magnifyingglass" : "trash.slash" }
    var title: String {
        switch versions.kind {
        case .deletedByUs: "You deleted this file; they changed it"
        case .deletedByThem: "They deleted this file; you changed it"
        default: versions.isBinary ? "Binary file changed on both sides" : "Too large for the built-in editor"
        }
    }
    var message: String {
        if versions.kind == .deletedByUs || versions.kind == .deletedByThem { return "Keep the changed version, or confirm the deletion." }
        return versions.isBinary ? "Hunks can't be combined in a binary file. Keep one side whole, or open the external merge tool."
            : "Keep one side whole, or open the external merge tool or your editor."
    }
    var oursTitle: String { versions.ours == nil ? "Delete it" : "Keep mine" }
    var theirsTitle: String { versions.theirs == nil ? "Delete it" : "Keep theirs" }
}

/// Small icon button used throughout the merge editor (24 pt target, tooltip, optional "on" state).
struct MergeIcon: View {
    let symbol: String, help: String
    var active = false, enabled = true, small = false
    var tint: Color? = nil
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: small ? 12 : 13, weight: .medium))
                .foregroundStyle(tint.map { AnyShapeStyle($0) } ?? (active ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.primary)))
                .frame(width: small ? 24 : 28, height: small ? 22 : 28)
                .background(active ? Theme.accent.opacity(0.18) : hover ? Color.primary.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }
        .buttonStyle(PressableStyle()).disabled(!enabled).opacity(enabled ? 1 : 0.4)
        .onHover { hover = $0 }.help(help).accessibilityLabel(help)
    }
}
