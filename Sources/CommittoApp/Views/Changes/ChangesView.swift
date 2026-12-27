import SwiftUI
import CommittoCore

struct ChangesView: View {
    @Environment(AppModel.self) var model
    @State private var selection = Set<String>()
    /// The one selected change, whose diff is shown; nil when none or several are selected.
    private var selected: FileChange? { let c = selectedChanges; return c.count == 1 ? c.first : nil }
    private var selectedChanges: [FileChange] { model.status.changes.filter { selection.contains($0.id) } }
    /// Paths git can stash among `changes` (conflicted files can't be).
    private func stashable(_ changes: [FileChange]) -> [String] {
        Array(Set(changes.filter { $0.kind != .conflicted }.map(\.path))).sorted()
    }
    @State private var diff: FileDiff?
    @State private var loadingDiff = false
    @State private var confirmDiscard: FileChange?
    @State private var restoring: Stash?
    @State private var dropping: Stash?
    @AppStorage("changesAsTree") private var asTree = false
    @State private var collapsed: [Bool: Set<String>] = [:]

    var body: some View {
        ListDetailSplit(key: "changes", listMin: 300, listIdeal: 360, listMax: 520) {
            VStack(spacing: 0) {
                ColumnHeader(title: "Changes", subtitle: changesSubtitle, symbol: Pane.changes.symbol) {
                    IconButton(symbol: asTree ? "list.bullet" : "folder", help: asTree ? "Show as a flat list" : "Show as a folder tree") { asTree.toggle() }
                    if !model.status.isClean {
                        let all = Set(model.status.changes.map(\.id))
                        IconButton(symbol: selection == all ? "checklist.unchecked" : "checklist.checked", help: selection == all ? "Select none" : "Select all files (⌘A)") { selection = selection == all ? [] : all }
                        ActionButton(title: "Stash", symbol: "tray.and.arrow.down", key: "stash",
                                     help: selectedChanges.isEmpty ? "Stash all changes…" : "Stash the selected files…", showTitle: false) { model.openStash(stashable(selectedChanges)) }
                        ActionButton(title: "Stage all", symbol: "plus.circle", key: "stage-all", help: "Stage all changes", showTitle: false) { model.stageAllWithProgress() }
                    }
                }
                if model.status.isTruncated { truncatedBanner }
                Group {
                    if model.loading { LoadingState(title: "Reading changes…") }
                    else {
                        List(selection: $selection) {
                            conflictSection
                            fileSection("Staged", model.status.staged, staged: true, total: model.status.stagedTotal)
                            fileSection("Changes", model.status.unstaged.filter { $0.kind != .conflicted }, staged: false, total: model.status.unstagedTotal - model.status.conflictedTotal)
                            stashSection
                        }.listStyle(.inset).scrollContentBackground(.hidden)
                    }
                }.frame(maxHeight: .infinity)
                CommitComposerView()
            }
        } detail: {
            Group {
                if selectedChanges.count > 1 { selectionDetail }
                else if loadingDiff && diff == nil { LoadingState(title: "Loading diff…") }
                else if let diff { DiffView(diff: diff, staged: selected?.staged ?? false, imagePlace: (selected?.staged ?? false) ? .staged : .unstaged) }
                else if let f = selected, f.kind == .conflicted { ConflictDetail(path: f.path) }
                else { EmptyState(symbol: "doc.text.magnifyingglass", title: model.status.isClean ? "Working tree clean" : "Select a file",
                                  message: model.status.isClean ? "Nothing to commit." : "Pick a change to see its diff.") }
            }
        }
        .confirmationDialog("Restore “\(restoring?.message ?? "")”?",
                            isPresented: Binding(get: { restoring != nil }, set: { if !$0 { restoring = nil } }), titleVisibility: .visible, presenting: restoring) { s in
            Button("Restore and keep stash") { model.applyStash(s, pop: false) }
            Button("Restore and delete stash") { model.applyStash(s, pop: true) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in Text("Puts the changes back into your working copy. If they conflict, the stash is kept either way.") }
        .confirmationDialog("Delete “\(dropping?.message ?? "")”?",
                            isPresented: Binding(get: { dropping != nil }, set: { if !$0 { dropping = nil } }), titleVisibility: .visible, presenting: dropping) { s in
            Button("Delete stash", role: .destructive) { model.dropStash(s) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in Text("Its changes are not restored. This can't be undone from the app.") }
        .task(id: "\(selected?.id ?? "")#\(model.statusVersion)") { await load() }
        .onChange(of: selected?.path, initial: true) { _, p in model.selectedFile = p }
        .confirmationDialog("Discard changes to \(confirmDiscard.map { ($0.path as NSString).lastPathComponent } ?? "")?",
                            isPresented: Binding(get: { confirmDiscard != nil }, set: { if !$0 { confirmDiscard = nil } }), titleVisibility: .visible) {
            Button("Discard", role: .destructive) {
                if let f = confirmDiscard { model.perform("Discarding \((f.path as NSString).lastPathComponent)", key: "discard:\(f.path)") { try await $0.discard([f.path], untracked: f.kind == .untracked) } }
            }
        } message: { Text(confirmDiscard?.kind == .untracked ? "The new file is deleted from disk." : "Your edits to this file are lost. This can't be undone.") }
    }

    var selectionDetail: some View {
        let changes = selectedChanges
        let toStage = changes.filter { !$0.staged && $0.kind != .conflicted }.map(\.path)
        let toUnstage = changes.filter(\.staged).map(\.path)
        let toStash = stashable(changes)
        return VStack(spacing: 14) {
            Image(systemName: "checklist").font(.system(size: 34, weight: .light)).foregroundStyle(.secondary)
            Text("\(changes.count) files selected").font(.headline)
            HStack(spacing: 10) {
                if !toStash.isEmpty {
                    ActionButton(title: "Stash \(toStash.count)…", symbol: "tray.and.arrow.down", key: "stash", help: "Stash the selected files", prominent: true) { model.openStash(toStash) }
                }
                if !toStage.isEmpty {
                    ActionButton(title: "Stage \(toStage.count)", symbol: "plus.circle", key: "stage-selected") {
                        model.perform("Staging", key: "stage-selected") { try await $0.stage(toStage) } }
                }
                if !toUnstage.isEmpty {
                    ActionButton(title: "Unstage \(toUnstage.count)", symbol: "minus.circle", key: "unstage-selected") {
                        model.perform("Unstaging", key: "unstage-selected") { try await $0.unstage(toUnstage) } }
                }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    var changesSubtitle: String {
        if model.status.isClean { return "Working tree clean" }
        return "\(model.status.stagedTotal) staged · \(model.status.unstagedTotal) unstaged"
    }

    var truncatedBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "square.stack.3d.up.fill").foregroundStyle(.blue)
            VStack(alignment: .leading, spacing: 1) {
                Text("\(model.status.totalCount.formatted()) changes").font(.callout.weight(.semibold))
                Text("Showing the first \(model.status.changes.count.formatted()) to keep things fast.").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            ActionButton(title: "Stage all", symbol: "plus.circle", key: "stage-all", help: "Stage all changes", showTitle: false) { model.stageAllWithProgress() }
        }.padding(10).background(Color.blue.opacity(0.1))
    }

    /// Saved stashes, so what was put away from Changes can be brought back from here.
    @ViewBuilder var stashSection: some View {
        if !model.stashes.isEmpty {
            SwiftUI.Section {
                ForEach(model.stashes) { s in
                    HStack(spacing: 8) {
                        Image(systemName: "tray.full").foregroundStyle(.secondary).frame(width: 16)
                        Text(s.message).lineLimit(1)
                        Spacer()
                        RowAction(symbol: "tray.and.arrow.up", help: "Restore…", key: model.stashKey(s)) { restoring = s }
                        RowAction(symbol: "trash", help: "Delete stash…", key: model.stashKey(s)) { dropping = s }
                    }.selectionDisabled()
                    .contextMenu {
                        Button("Restore and keep stash", systemImage: "tray.and.arrow.up") { model.applyStash(s, pop: false) }
                        Button("Restore and delete stash", systemImage: "arrow.up.bin") { model.applyStash(s, pop: true) }
                        Divider()
                        Button("Delete stash…", systemImage: "trash", role: .destructive) { dropping = s }
                    }
                }
            } header: { Text("Stashes · \(model.stashes.count)") }
        }
    }

    @ViewBuilder var conflictSection: some View {
        let conflicts = model.status.changes.filter { $0.kind == .conflicted }
        if !conflicts.isEmpty {
            SwiftUI.Section {
                ForEach(conflicts) { f in
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).frame(width: 16)
                        fileName(f)
                        Spacer()
                        RowAction(symbol: "arrow.triangle.merge", help: "Resolve in the merge editor", key: "merge-open:\(f.path)") { model.openMergeEditor(f.path) }
                        RowAction(symbol: "arrow.left.circle", help: "Use my version (ours)", key: "resolve:\(f.path)") {
                            model.perform("Using my version of \((f.path as NSString).lastPathComponent)", key: "resolve:\(f.path)") { try await $0.resolve(f.path, using: .ours) } }
                        RowAction(symbol: "arrow.right.circle", help: "Use their version (theirs)", key: "resolve:\(f.path)") {
                            model.perform("Using their version of \((f.path as NSString).lastPathComponent)", key: "resolve:\(f.path)") { try await $0.resolve(f.path, using: .theirs) } }
                    }.tag(f.id).contextMenu { conflictMenu(f) }
                    .simultaneousGesture(TapGesture(count: 2).onEnded { model.openMergeEditor(f.path) })
                }
            } header: { Text("Conflicts · \(conflicts.count)").foregroundStyle(.orange) }
        }
    }

    @ViewBuilder func conflictMenu(_ f: FileChange) -> some View {
        Button("Resolve…", systemImage: "arrow.triangle.merge") { model.openMergeEditor(f.path) }
        Divider()
        Button("Use my version", systemImage: "arrow.left.circle") { model.perform("Resolving", key: "resolve:\(f.path)") { try await $0.resolve(f.path, using: .ours) } }
        Button("Use their version", systemImage: "arrow.right.circle") { model.perform("Resolving", key: "resolve:\(f.path)") { try await $0.resolve(f.path, using: .theirs) } }
        Button("Mark as resolved", systemImage: "checkmark.circle") { model.perform("Marking resolved", key: "resolve:\(f.path)") { try await $0.markResolved(f.path) } }
        Divider()
        Button("Open in external merge tool", systemImage: "arrow.up.forward.app") { model.openExternalMergeTool(f.path) }
        Button("Open in editor", systemImage: "square.and.pencil") { if let r = model.current { model.openEditor(r.url.appendingPathComponent(f.path)) } }
    }

    func fileName(_ f: FileChange) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text((f.path as NSString).lastPathComponent).lineLimit(1)
            let dir = (f.path as NSString).deletingLastPathComponent
            if !dir.isEmpty { Text(dir).font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head) }
        }
    }

    func folderRow(_ row: ChangeRow, staged: Bool) -> some View {
        let open = !(collapsed[staged] ?? []).contains(row.node.id)
        let paths = row.node.filePaths
        let key = "stage-folder:\(staged):\(row.node.path)"
        return HStack(spacing: 6) {
            Image(systemName: open ? "chevron.down" : "chevron.right").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary).frame(width: 14)
            Image(systemName: "folder.fill").foregroundStyle(.secondary)
            Text(row.node.name).lineLimit(1).truncationMode(.head)
            Text("\(row.node.fileCount)").font(.caption).foregroundStyle(.secondary)
            Spacer()
            RowAction(symbol: staged ? "minus.circle" : "plus.circle", help: staged ? "Unstage this folder" : "Stage this folder", key: key) {
                model.perform(staged ? "Unstaging folder" : "Staging folder", key: key) { staged ? try await $0.unstage(paths) : try await $0.stage(paths) }
            }
        }
        .padding(.leading, CGFloat(row.depth) * 14).frame(minHeight: 24).contentShape(Rectangle())
        .onTapGesture { if open { collapsed[staged, default: []].insert(row.node.id) } else { collapsed[staged, default: []].remove(row.node.id) } }
    }

    @ViewBuilder func fileSection(_ title: String, _ files: [FileChange], staged: Bool, total: Int) -> some View {
        if !files.isEmpty {
            SwiftUI.Section {
                ForEach(asTree ? ChangeTree.rows(ChangeTree.build(files), collapsed: collapsed[staged] ?? []) : ChangeTree.flat(files)) { row in
                    if let f = row.node.change {
                    HStack(spacing: 8) {
                        Text(f.kind.rawValue == "?" ? "U" : f.kind.rawValue).font(.system(size: 10, weight: .bold, design: .monospaced)).frame(width: 16, height: 16)
                            .background(color(f.kind).opacity(0.2), in: RoundedRectangle(cornerRadius: 4)).foregroundStyle(color(f.kind))
                        if asTree { Text(row.node.name).lineLimit(1) } else { fileName(f) }
                        Spacer()
                        RowAction(symbol: staged ? "minus.circle" : "plus.circle", help: staged ? "Unstage" : "Stage", key: "stage:\(f.path)") {
                            model.perform(staged ? "Unstaging" : "Staging", key: "stage:\(f.path)") { staged ? try await $0.unstage([f.path]) : try await $0.stage([f.path]) }
                        }
                    }.padding(.leading, CGFloat(row.depth) * 14).tag(f.id)
                    .contextMenu {
                        if selection.count > 1 && selection.contains(f.id) {
                            let paths = stashable(selectedChanges)
                            Button("Stash \(paths.count) selected files…", systemImage: "tray.and.arrow.down") { model.openStash(paths) }
                            Divider()
                        } else {
                            Button("Stash this file…", systemImage: "tray.and.arrow.down") { model.openStash([f.path]) }
                        }
                        Button(staged ? "Unstage" : "Stage") { model.perform(staged ? "Unstaging" : "Staging", key: "stage:\(f.path)") { staged ? try await $0.unstage([f.path]) : try await $0.stage([f.path]) } }
                        if !staged { Button("Discard changes…", role: .destructive) { confirmDiscard = f } }
                        if model.resolvedConflicts.contains(f.path) {
                            Button("Undo resolution", systemImage: "arrow.uturn.backward") { model.undoResolution(f.path) }
                        }
                        Button("Ignore", systemImage: "eye.slash") { model.perform("Ignoring", key: "ignore:\(f.path)") { try $0.gitignoreAdd(f.path) } }
                        if f.kind != .untracked && f.kind != .deleted {
                            Button("Rename or move…", systemImage: "pencil.and.list.clipboard") { model.fileAction = .move(f.path) }
                            Button("Delete…", systemImage: "trash") { model.fileAction = .delete(f.path) }
                        }
                        Divider()
                        Button("Show file history…", systemImage: "clock.arrow.circlepath") { model.showFileHistory(f.path) }.disabled(f.kind == .untracked)
                        Button("Blame…", systemImage: "person.text.rectangle") { model.showFileHistory(f.path, tab: .blame) }.disabled(f.kind == .untracked || f.kind == .deleted)
                        Divider()
                        Button("Open in editor", systemImage: "square.and.pencil") { if let r = model.current { model.openEditor(r.url.appendingPathComponent(f.path)) } }
                        Button("Reveal in Finder", systemImage: "folder") { if let r = model.current { model.reveal(r.url.appendingPathComponent(f.path)) } }
                        Button("Copy path", systemImage: "doc.on.doc") { model.copyToPasteboard(f.path) }
                    }
                    } else { folderRow(row, staged: staged) }
                }
            } header: {
                HStack { Text("\(title) · \(total.formatted())")
                    Spacer()
                    let key = staged ? "unstage-all" : "stage-all"
                    if model.ops.isRunning(key) { ProgressView().controlSize(.mini) }
                    if !staged { RowAction(symbol: "xmark.bin", help: "Clean untracked files…", key: "clean") { model.showClean = true } }
                    Button(staged ? "Unstage all" : "Stage all") {
                        if staged { model.perform("Unstaging all", key: key) { try await $0.unstage(["."]) } } else { model.stageAllWithProgress() }
                    }.buttonStyle(.link).font(.caption).disabled(model.ops.isRunning(key)) }
            }
        }
    }

    func load() async {
        guard let f = selected, let repo = model.current else { diff = nil; return }
        if f.kind == .conflicted { diff = nil; return }
        loadingDiff = true
        defer { loadingDiff = false }
        if f.kind == .untracked { diff = repo.untrackedContent(f.path); return }
        let d = try? await repo.diff(path: f.path, staged: f.staged).first
        if !Task.isCancelled { diff = d }
    }
    func color(_ k: ChangeKind) -> Color { switch k { case .added, .untracked: .green; case .deleted: .red; case .renamed, .copied: .blue; case .conflicted: .orange; default: .yellow } }
}

/// A small icon button for list rows with a 24pt target and a spinner while its work runs.
struct RowAction: View {
    @Environment(AppModel.self) var model
    let symbol: String, help: String, key: String, action: () -> Void
    @State private var hover = false
    var body: some View {
        let running = model.ops.isRunning(key)
        Button { if !running { action() } } label: {
            ZStack {
                if running { ProgressView().controlSize(.mini) } else { Image(systemName: symbol).font(.system(size: 13, weight: .medium)) }
            }
            .frame(width: 26, height: 26)
            .background(hover ? Color.primary.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }.buttonStyle(PressableStyle()).onHover { hover = $0 }.help(running ? "Working…" : help)
        .accessibilityLabel(help)
    }
}

/// Shown for a conflicted file: open the merge editor, or take a side whole.
struct ConflictDetail: View {
    @Environment(AppModel.self) var model
    let path: String
    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle").font(.system(size: 34, weight: .light)).foregroundStyle(.orange)
            Text((path as NSString).lastPathComponent).font(.headline)
            Text("Both sides changed this file. Resolve it hunk by hunk in the merge editor, or keep one side whole.").font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 380)
            ActionButton(title: "Resolve…", symbol: "arrow.triangle.merge", key: "merge-open:\(path)", help: "Open the 3-way merge editor", prominent: true) { model.openMergeEditor(path) }
            HStack(spacing: 10) {
                ActionButton(title: "Use mine", symbol: "arrow.left.circle", key: "resolve:\(path)") { model.perform("Using my version", key: "resolve:\(path)") { try await $0.resolve(path, using: .ours) } }
                ActionButton(title: "Use theirs", symbol: "arrow.right.circle", key: "resolve:\(path)") { model.perform("Using their version", key: "resolve:\(path)") { try await $0.resolve(path, using: .theirs) } }
                ActionButton(title: "Mark resolved", symbol: "checkmark.circle", key: "resolve:\(path)", help: "Stage the file as it is on disk (refused while it has conflict markers)") { model.perform("Marking resolved", key: "resolve:\(path)") { try await $0.markResolved(path) } }
            }
            HStack(spacing: 16) {
                Button("Open in editor", systemImage: "square.and.pencil") { if let r = model.current { model.openEditor(r.url.appendingPathComponent(path)) } }
                Button("Open in external merge tool", systemImage: "arrow.up.forward.app") { model.openExternalMergeTool(path) }
            }.buttonStyle(.link).font(.callout)
        }.padding(40).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct DiffView: View {
    @Environment(AppModel.self) var model
    let diff: FileDiff, staged: Bool
    /// What the two sides of an image are; nil shows no image preview (e.g. a stash).
    var imagePlace: ImageDiff.Place? = nil
    @AppStorage(DiffLayout.storageKey) private var layout: DiffLayout = .unified
    /// Changed lines ticked for line-level staging, by `DiffLine.id` (unique within one file's diff).
    @State private var selection = Set<Int>()
    @State private var discardHunk: DiffHunk?
    @AppStorage(DiffSettings.ignoreWhitespace) private var ignoreWhitespace = false

    var body: some View {
        let shown = ignoreWhitespace ? diff.ignoringWhitespace() : diff
        let decoration = DiffDecoration(shown)
        return ScrollView([.vertical, .horizontal]) {
            LazyVStack(alignment: .leading, spacing: 14, pinnedViews: []) {
                HStack { Text(diff.path).font(.system(.headline, design: .monospaced)); Spacer()
                    Text("+\(diff.additions)").foregroundStyle(.green); Text("−\(diff.deletions)").foregroundStyle(.red)
                    ExternalDiffButton(diff: diff, place: imagePlace)
                    if !diff.hunks.isEmpty { AskAIButton(context: { DiffAssist.text(of: diff) }); DiffLayoutToggle() } }
                if diff.isImage, let imagePlace { ImageDiffView(diff: diff, place: imagePlace) }
                else if diff.isBinary { Text("Binary file").foregroundStyle(.secondary) }
                if diff.isTruncated { Label("Large diff: showing the first \(FileDiff.maxLinesPerFile) lines", systemImage: "scissors").font(.caption).foregroundStyle(.orange) }
                if ignoreWhitespace && !diff.hunks.isEmpty {
                    Label(shown.hunks.isEmpty ? "Only whitespace changed." : "Whitespace changes are hidden, so staging is off.", systemImage: "paragraphsign").font(.caption).foregroundStyle(.secondary)
                }
                if layout == .sideBySide && !shown.hunks.isEmpty {
                    if shown.hunks.contains(where: { !$0.patch.isEmpty }) {
                        Label("Switch to the unified layout to stage single lines or hunks.", systemImage: "info.circle").font(.caption).foregroundStyle(.secondary)
                    }
                    SideBySideDiffBody(diff: shown)
                } else {
                    ForEach(shown.hunks) { h in hunkView(h, decoration) }
                }
            }.padding(16).frame(minWidth: 600, alignment: .leading)
        }
        .onChange(of: diff.id) { _, _ in selection = [] }
        .confirmationDialog("Discard the selected lines from the working copy?", isPresented: Binding(get: { discardHunk != nil }, set: { if !$0 { discardHunk = nil } }), titleVisibility: .visible) {
            Button("Discard \(discardHunk.map(selectedCount) ?? 0) lines", role: .destructive) { if let h = discardHunk { run(h, .discard) } }
        } message: { Text("This changes the file on disk and cannot be undone from Committo.") }
    }

    @ViewBuilder func hunkView(_ h: DiffHunk, _ decoration: DiffDecoration) -> some View {
        let selectable = !h.patch.isEmpty
        let count = selectedCount(h)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Text(h.header).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary); Spacer()
                if selectable {
                    if count > 0 {
                        Button("\(staged ? "Unstage" : "Stage") \(count) line\(count == 1 ? "" : "s")") { run(h, staged ? .unstage : .stage) }.buttonStyle(.borderedProminent).controlSize(.small)
                        if !staged { Button("Stash \(count)", systemImage: "tray.and.arrow.down") { stashPart(h, lines: Set(ids(h)).intersection(selection)) }.controlSize(.small).help("Stash only the selected lines; the rest of your changes stay") }
                        if !staged { Button("Discard \(count)", role: .destructive) { discardHunk = h }.controlSize(.small) }
                        Button("Clear", systemImage: "xmark.circle") { clear(h) }.buttonStyle(.borderless).labelStyle(.iconOnly).help("Clear")
                    } else {
                        Button("Select all", systemImage: "checklist") { selectAll(h) }.buttonStyle(.borderless).labelStyle(.iconOnly).help("Select all")
                        Button(staged ? "Unstage hunk" : "Stage hunk") { applyWhole(h) }.buttonStyle(.link).font(.caption)
                        if !staged { Button("Stash hunk") { stashPart(h, lines: nil) }.buttonStyle(.link).font(.caption).help("Save just this hunk in a stash; the rest of your changes stay") }
                    }
                }
            }.padding(.horizontal, 8).padding(.vertical, 4).background(Color.blue.opacity(0.1))
            ForEach(h.lines) { l in
                let changed = l.kind == .added || l.kind == .removed
                HStack(spacing: 0) {
                    if selectable {
                        Image(systemName: changed ? (selection.contains(l.id) ? "checkmark.square.fill" : "square") : "square")
                            .foregroundStyle(selection.contains(l.id) ? Theme.accent : .secondary.opacity(changed ? 0.7 : 0))
                            .font(.system(size: 11)).frame(width: 22)
                    }
                    Text(l.oldLine.map(String.init) ?? "").frame(width: 38, alignment: .trailing).foregroundStyle(.tertiary)
                    Text(l.newLine.map(String.init) ?? "").frame(width: 38, alignment: .trailing).foregroundStyle(.tertiary)
                    Text(AttributedString(prefix(l.kind)) + decoration.text(l)).padding(.leading, 8).frame(maxWidth: .infinity, alignment: .leading)
                }.font(.system(size: 12, design: .monospaced))
                .background(selection.contains(l.id) ? Theme.accent.opacity(0.22) : decoration.background(l))
                .contentShape(Rectangle())
                .onTapGesture { if selectable && changed { toggle(l.id) } }
            }
        }.clipShape(RoundedRectangle(cornerRadius: 8)).overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.white.opacity(0.07)))
    }

    enum Action { case stage, unstage, discard }

    func selectedCount(_ h: DiffHunk) -> Int { h.lines.filter { selection.contains($0.id) }.count }
    func toggle(_ id: Int) { if selection.contains(id) { selection.remove(id) } else { selection.insert(id) } }
    func ids(_ h: DiffHunk) -> [Int] { h.lines.filter { $0.kind == .added || $0.kind == .removed }.map(\.id) }
    func selectAll(_ h: DiffHunk) { selection.formUnion(ids(h)) }
    func clear(_ h: DiffHunk) { selection.subtract(ids(h)) }
    func prefix(_ k: DiffLine.Kind) -> String { k == .added ? "+" : k == .removed ? "-" : " " }

    func run(_ h: DiffHunk, _ action: Action) {
        let chosen = Set(ids(h)).intersection(selection), file = diff
        let label = action == .stage ? "Staging lines" : action == .unstage ? "Unstaging lines" : "Discarding lines"
        model.perform(label, key: "lines:\(file.path)#\(h.id)") { repo in
            switch action {
            case .stage: try await repo.stageLines(file, hunk: h, lines: chosen)
            case .unstage: try await repo.unstageLines(file, hunk: h, lines: chosen)
            case .discard: try await repo.discardLines(file, hunk: h, lines: chosen)
            }
        }
        selection = []; discardHunk = nil
    }
    func stashPart(_ h: DiffHunk, lines: Set<Int>?) {
        model.stashHunks([StashHunkSelection(file: diff, hunk: h, lines: lines)])
        selection = []
    }
    func applyWhole(_ h: DiffHunk) {
        let patch = diff.header + "\n" + h.patch
        model.perform(staged ? "Unstaging hunk" : "Staging hunk", key: "hunk:\(diff.path)#\(h.id)") { try await $0.applyPatch(patch, reverse: staged) }
    }
}
