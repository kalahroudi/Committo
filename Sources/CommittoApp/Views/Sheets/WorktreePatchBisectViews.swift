import SwiftUI
import AppKit
import CommittoCore

// MARK: Worktrees section (Branches)

/// Every worktree with its branch, lock and missing-folder state; add, open, lock, move, remove, prune.
struct WorktreesSection: View {
    @Environment(AppModel.self) var model
    @State private var removing: Worktree?
    @State private var removingChanges = 0
    @State private var locking: Worktree?

    var body: some View {
        SwiftUI.Section {
            ForEach(model.worktrees.filter { !$0.isMain }) { row($0) }
            if model.worktrees.count <= 1 {
                Text("Work on another branch in its own folder, without switching here.").font(.caption).foregroundStyle(.secondary)
            }
        } header: {
            HStack(spacing: 2) {
                Text("Worktrees"); Spacer()
                if model.worktrees.contains(where: { $0.prunableReason != nil }) {
                    RowAction(symbol: "scissors", help: "Prune: forget worktrees whose folders were deleted", key: "worktree-prune") { model.pruneWorktrees() }
                }
                RowAction(symbol: "plus.square.on.square", help: "Add worktree…", key: "worktree-add") { model.showAddWorktree = true }
            }
        }
        .confirmationDialog(removeTitle, isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible) {
            if let w = removing {
                Button(removingChanges > 0 ? "Remove and Discard \(removingChanges) Change\(removingChanges == 1 ? "" : "s")" : "Remove Worktree", role: .destructive) {
                    model.removeWorktree(w, force: removingChanges > 0 || w.isLocked)
                }
            }
        } message: { Text(removeMessage) }
        .sheet(item: $locking) { w in LockWorktreePrompt { model.setWorktreeLocked(w, true, reason: $0) } }
    }

    var removeTitle: String { "Remove the worktree at \((removing?.path as NSString?)?.lastPathComponent ?? "")?" }
    var removeMessage: String {
        guard let w = removing else { return "" }
        var parts = ["The folder \(w.path) is deleted."]
        if removingChanges > 0 { parts.append("\(removingChanges) uncommitted change\(removingChanges == 1 ? " is" : "s are") lost with it.") }
        if w.isLocked { parts.append("It is locked\(w.lockReason.map { " (\($0))" } ?? "").") }
        parts.append(w.branch.map { "Branch \($0) and its commits are kept." } ?? "Its detached commits stay in Time Machine (reflog).")
        return parts.joined(separator: " ")
    }

    func row(_ w: Worktree) -> some View {
        HStack(spacing: 8) {
            Image(systemName: w.prunableReason != nil ? "questionmark.folder" : w.isLocked ? "lock.square.stack" : "square.on.square")
                .foregroundStyle(w.prunableReason != nil ? .orange : .secondary).frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(w.branch ?? "detached at \(String(w.head.prefix(7)))").fontWeight(.medium)
                    if w.isLocked { tag("locked", .secondary).help(w.lockReason ?? "Locked") }
                    if w.prunableReason != nil { tag("folder missing", .orange).help(w.prunableReason ?? "") }
                }
                Text(w.path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            if w.prunableReason == nil {
                RowAction(symbol: "arrow.up.forward.app", help: "Open this worktree", key: "open-worktree:\(w.path)") { Task { await model.open(URL(fileURLWithPath: w.path)) } }
            }
            Menu { menu(w) } label: { Image(systemName: "ellipsis.circle").frame(width: 26, height: 26).contentShape(Rectangle()) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width: 30).help("Worktree actions")
        }
        .frame(minHeight: 34)
        .contextMenu { menu(w) }
    }

    @ViewBuilder func menu(_ w: Worktree) -> some View {
        let url = URL(fileURLWithPath: w.path)
        if w.prunableReason == nil {
            Button("Open", systemImage: "arrow.up.forward.app") { Task { await model.open(url) } }
            Button("Show in Finder", systemImage: "folder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            Button("Open in Terminal", systemImage: "terminal") { model.openTerminal(url) }
            Button("Copy path", systemImage: "doc.on.doc") { model.copyToPasteboard(w.path) }
            Divider()
            if w.isLocked { Button("Unlock", systemImage: "lock.open") { model.setWorktreeLocked(w, false) } }
            else { Button("Lock…", systemImage: "lock") { locking = w } }
            Button("Move…", systemImage: "folder.badge.gearshape") { model.moveWorktree(w) }.disabled(w.isLocked)
            Divider()
            Button("Remove…", systemImage: "trash", role: .destructive) {
                Task { removingChanges = await model.current?.worktreeChanges(w.path) ?? 0; removing = w }
            }
        } else {
            Button("Prune missing worktrees", systemImage: "scissors") { model.pruneWorktrees() }
        }
    }

    func tag(_ text: String, _ c: Color) -> some View {
        Text(text).font(.system(size: 10, weight: .medium)).foregroundStyle(c)
            .padding(.horizontal, 5).padding(.vertical, 1).background(c.opacity(0.12), in: Capsule())
    }
}

/// Asks for an optional lock reason.
struct LockWorktreePrompt: View {
    @Environment(\.dismiss) var dismiss
    let lock: (String) -> Void
    @State private var reason = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Lock worktree").font(.headline)
            Text("A locked worktree is kept by prune and can't be removed or moved by accident.").font(.callout).foregroundStyle(.secondary)
            TextField("Reason (optional)", text: $reason, prompt: Text("on an external drive"))
            HStack { Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Lock") { lock(reason); dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.padding(20).frame(width: 380)
    }
}

/// New worktree: a new branch, an existing branch, or a commit; a folder next to the repository by default.
struct AddWorktreeSheet: View {
    @Environment(AppModel.self) var model
    @Environment(\.dismiss) var dismiss
    enum Kind: String, CaseIterable, Identifiable { case newBranch = "New branch", branch = "Existing branch", commit = "Commit or tag"; var id: String { rawValue } }
    @State private var kind: Kind = .newBranch
    @State private var name = ""
    @State private var base = ""
    @State private var existing = ""
    @State private var rev = ""
    @State private var path = ""
    @State private var pathEdited = false
    @State private var openAfter = true

    /// Branches checked out in some worktree can't be checked out again.
    var busyBranches: Set<String> { Set(model.worktrees.compactMap(\.branch)) }
    var freeBranches: [Branch] { model.branches.filter { !$0.isRemote && !busyBranches.contains($0.name) } }
    var label: String {
        switch kind { case .newBranch: name; case .branch: existing; case .commit: rev }
    }
    var checkout: WorktreeCheckout? {
        let t = label.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return nil }
        switch kind {
        case .newBranch: return .newBranch(t, from: base.isEmpty ? nil : base)
        case .branch: return .branch(t)
        case .commit: return .detached(t)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Add worktree", systemImage: "plus.square.on.square").font(.title3.weight(.semibold))
            Text("A second working folder for this repository, on its own branch. Commits made there show up here.").font(.callout).foregroundStyle(.secondary)
            Picker("Check out", selection: $kind) { ForEach(Kind.allCases) { Text($0.rawValue).tag($0) } }.pickerStyle(.segmented)
            Form {
                switch kind {
                case .newBranch:
                    TextField("Branch name", text: $name, prompt: Text("feature/new-thing"))
                    Picker("Starting from", selection: $base) {
                        Text("Current commit (\(model.status.branch))").tag("")
                        ForEach(model.branches.filter { !$0.isCurrent }) { Text($0.name).tag($0.name) }
                    }
                case .branch:
                    Picker("Branch", selection: $existing) {
                        Text("Choose…").tag("")
                        ForEach(freeBranches) { Text($0.name).tag($0.name) }
                    }
                    if freeBranches.isEmpty { Text("Every local branch is already checked out somewhere.").font(.caption).foregroundStyle(.secondary) }
                case .commit:
                    TextField("Commit, tag or remote branch", text: $rev, prompt: Text("v1.2.0 or origin/main"))
                    Text("The worktree starts on a detached HEAD.").font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    TextField("Folder", text: Binding(get: { path }, set: { path = $0; pathEdited = true }))
                    Button("Choose…") { choose() }
                }
                Toggle("Open it after creating", isOn: $openAfter)
            }.formStyle(.grouped)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add Worktree") {
                    guard let checkout else { return }
                    model.addWorktree(at: URL(fileURLWithPath: (path as NSString).expandingTildeInPath), checkout: checkout, open: openAfter)
                    dismiss()
                }.keyboardShortcut(.defaultAction).disabled(checkout == nil || path.isEmpty)
            }
        }
        .padding(20).frame(width: 520)
        .onChange(of: label, initial: true) { _, l in
            if !pathEdited, let r = model.current { path = r.suggestedWorktreePath(for: l.isEmpty ? "worktree" : l).path }
        }
    }

    func choose() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.canCreateDirectories = true
        panel.prompt = "Use Folder"
        if panel.runModal() == .OK, let u = panel.url { path = u.path; pathEdited = true }
    }
}

// MARK: Patch apply

/// Preview of a patch file before applying it: files and line counts, commits in a mailbox, whether it applies.
struct PatchApplySheet: View {
    @Environment(AppModel.self) var model
    @Environment(\.dismiss) var dismiss
    let request: PatchRequest
    @State private var preview: PatchPreview?
    @State private var failure: String?
    @State private var mode: PatchApplyMode = .workTree

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Apply patch", systemImage: "doc.badge.plus").font(.title3.weight(.semibold))
                Text(request.source).foregroundStyle(.secondary).lineLimit(1)
            }
            if let failure {
                Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).frame(maxWidth: .infinity, minHeight: 120, alignment: .leading)
            } else if let p = preview {
                status(p)
                if p.isMailbox && !p.subjects.isEmpty {
                    Text("\(p.subjects.count) commit\(p.subjects.count == 1 ? "" : "s")").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(p.subjects.prefix(20).enumerated()), id: \.offset) { _, s in Label(s, systemImage: "circle.fill").font(.callout).labelStyle(.titleAndIcon) }
                        if p.subjects.count > 20 { Text("and \(p.subjects.count - 20) more").font(.caption).foregroundStyle(.secondary) }
                    }
                }
                Text("\(p.files.count) file\(p.files.count == 1 ? "" : "s") · +\(p.added) −\(p.removed)").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                List(p.files, id: \.path) { f in
                    HStack {
                        Text(f.path).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        if f.isBinary { Text("binary").font(.caption).foregroundStyle(.secondary) }
                        else {
                            Text("+\(f.added ?? 0)").foregroundStyle(Theme.added).monospacedDigit()
                            Text("−\(f.removed ?? 0)").foregroundStyle(Theme.removed).monospacedDigit()
                        }
                    }.font(.callout)
                }.frame(minHeight: 140, maxHeight: 260)
                Picker("Apply as", selection: $mode) {
                    ForEach(PatchApplyMode.allCases.filter { $0 != .commits || p.isMailbox }) { Text($0.title).tag($0) }
                }.pickerStyle(.segmented)
                Text(modeHelp(p)).font(.caption).foregroundStyle(.secondary)
            } else { LoadingState(title: "Reading the patch…").frame(minHeight: 160) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(applyTitle) {
                    guard let p = preview else { return }
                    model.applyPatch(request, mode: mode, threeWay: !p.appliesCleanly)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(preview.map { !$0.appliesWithThreeWay && mode != .commits } ?? true)
            }
        }
        .padding(20).frame(width: 560)
        .task { await load() }
    }

    var applyTitle: String {
        guard let p = preview else { return "Apply" }
        if mode == .commits { return "Commit \(p.subjects.count)" }
        return p.appliesCleanly ? "Apply" : "Apply with 3-way merge"
    }

    @ViewBuilder func status(_ p: PatchPreview) -> some View {
        if p.appliesCleanly { Label("Applies cleanly", systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
        else if p.appliesWithThreeWay {
            Label("Doesn't apply as it is. A 3-way merge can apply it; overlapping lines become conflicts to resolve.", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange).help(p.problem ?? "")
        } else {
            Label("Doesn't apply here: \(p.problem ?? "the files differ too much")", systemImage: "xmark.octagon.fill").foregroundStyle(.red).lineLimit(3)
        }
    }

    func modeHelp(_ p: PatchPreview) -> String {
        switch mode {
        case .workTree: p.appliesCleanly ? "Changes the files; nothing is staged. Review them in Changes." : "A 3-way merge stages what it applies."
        case .stage: "Changes the files and stages them, ready to commit."
        case .commits: "Makes one commit per patch with its author and message (git am). On a conflict it stops so you can resolve and continue."
        }
    }

    func load() async {
        guard let r = model.current else { return }
        do {
            let p = try await r.previewPatch(request.text)
            preview = p
            if p.isMailbox { mode = .commits }
        } catch { failure = (error as? LocalizedError)?.errorDescription ?? GitErrorExplainer.explain(error).title }
    }
}

// MARK: Bisect

/// Shown while a bisect runs: how far along it is, good / bad / skip for the checked-out commit, an automatic run, and End.
struct BisectBanner: View {
    @Environment(AppModel.self) var model
    let state: BisectState
    @State private var showRun = false
    @AppStorage("bisectCommand") private var command = ""
    @State private var symptom = ""

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: state.firstBad == nil ? "scope" : "flag.checkered").foregroundStyle(.teal)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.callout.weight(.semibold))
                Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if state.firstBad == nil {
                ActionButton(title: "Good", symbol: "checkmark.circle", key: "bisect", help: "This commit works (git bisect good)") { model.markBisect(.good) }
                ActionButton(title: "Bad", symbol: "xmark.octagon", key: "bisect", help: "This commit is broken (git bisect bad)") { model.markBisect(.bad) }
                ActionButton(title: "Skip", symbol: "forward", key: "bisect", help: "Can't test this one (git bisect skip)") { model.markBisect(.skip) }
                    .disabled(state.needsGood || state.needsBad)
                Button("Run test…", systemImage: "play.rectangle") { showRun = true }.labelStyle(.iconOnly).buttonStyle(.borderless)
                    .help("Let a command decide each step: exit 0 good, 125 skip, other bad")
                    .popover(isPresented: $showRun) { runPopover }
            } else if let h = state.firstBad {
                Button("Copy hash", systemImage: "doc.on.doc") { model.copyToPasteboard(h) }.labelStyle(.iconOnly).buttonStyle(.borderless).help("Copy \(h)")
            }
            ActionButton(title: "End Bisect", symbol: "xmark.circle", key: "bisect",
                         help: "git bisect reset: back to \(state.startedFrom ?? "where you started")", prominent: state.firstBad != nil) { model.resetBisect() }
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(Color.teal.opacity(0.10))
        .overlay(alignment: .bottom) { Divider() }
    }

    var title: String {
        if let h = state.firstBad { return "First bad commit: \(String(h.prefix(7)))" }
        if state.needsGood { return "Bisect: mark a commit that works" }
        if state.needsBad { return "Bisect: mark a commit that is broken" }
        return "Bisecting \(String((state.current ?? "").prefix(7))): about \(state.stepsLeft + 1) step\(state.stepsLeft == 0 ? "" : "s") left"
    }
    var subtitle: String {
        if state.firstBad != nil { return "Found it. End the bisect to go back to \(state.startedFrom ?? "where you started")." }
        return "\(state.remaining) commit\(state.remaining == 1 ? "" : "s") could be the first bad one. Test this commit, then mark it."
    }

    var runPopover: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Run a test on each step").font(.headline)
            TextField("Command", text: $command, prompt: Text("swift test --filter LoginTests")).frame(width: 320)
            Text("Runs in the repository folder with sh. Exit 0 marks good, 125 skips, anything else marks bad. Cancel from the activity bar.")
                .font(.caption).foregroundStyle(.secondary).frame(width: 320, alignment: .leading)
            HStack { Spacer()
                Button("Run") { showRun = false; model.runBisect(command: command) }.keyboardShortcut(.defaultAction)
                    .disabled(command.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            Divider()
            Text("Or let the agent be the test").font(.headline)
            TextField("Problem", text: $symptom, prompt: Text("Login fails with an empty password"), axis: .vertical).lineLimit(2...4).frame(width: 320)
            Text("\(model.agent?.displayName ?? "An agent") builds and runs each commit with your permissions, in a throwaway checkout.")
                .font(.caption).foregroundStyle(.secondary).frame(width: 320, alignment: .leading)
            HStack { Spacer()
                Button("Run with agent") { showRun = false; model.runBisect(symptom: symptom) }
                    .disabled(model.agent == nil || state.needsGood || state.needsBad || symptom.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }.padding(14)
    }
}

/// Starts a bisect: the commit where it still worked, and the broken one (HEAD by default).
struct BisectStartSheet: View {
    @Environment(AppModel.self) var model
    @Environment(\.dismiss) var dismiss
    let request: BisectStartRequest
    @State private var good = ""
    @State private var bad = "HEAD"

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Find the commit that broke something", systemImage: "scope").font(.title3.weight(.semibold))
            Text("Git checks out the commit halfway between, you test it and say good or bad, and it halves again until one commit is left. Uncommitted changes must be committed or stashed first.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Form {
                HStack {
                    TextField("Still worked at", text: $good, prompt: Text("a tag, branch or commit, e.g. v1.4.0"))
                    Menu("Tags") { ForEach(model.tags.prefix(30)) { t in Button(t.name) { good = t.name } } }.fixedSize().disabled(model.tags.isEmpty)
                }
                TextField("Broken at", text: $bad, prompt: Text("HEAD"))
            }.formStyle(.grouped)
            if !model.status.isClean {
                Label("You have uncommitted changes. Commit or stash them before bisecting.", systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Start Bisect") { model.startBisect(bad: bad.isEmpty ? "HEAD" : bad, good: good.trimmingCharacters(in: .whitespaces)); dismiss() }
                    .keyboardShortcut(.defaultAction).disabled(good.trimmingCharacters(in: .whitespaces).isEmpty || !model.status.isClean)
            }
        }
        .padding(20).frame(width: 500)
        .onAppear { if let g = request.good { good = g } }
    }
}
