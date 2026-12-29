import SwiftUI
import AppKit
import CommittoCore

// The one right-click menu for a branch, used by Branches rows, the branch detail and the History graph,
// with the prompts and confirmations it needs (presented by the main window).

/// Name a new branch, or rename one.
enum BranchPrompt: Identifiable {
    /// `start` is a full ref or a commit hash; `label` is what the sheet calls it.
    case new(start: String, label: String, track: Bool)
    case rename(Branch)
    var id: String { switch self { case .new(let s, _, _): "new-\(s)"; case .rename(let b): "rename-\(b.id)" } }
}

/// A reset of the current branch waiting for soft / mixed / hard, with what it would cost.
struct ResetRequest: Identifiable {
    let id = UUID()
    let preview: ResetPreview
    let label: String
}

extension AppModel {
    static func branchKey(_ b: Branch) -> String { "branch:\(b.id)" }

    func newBranch(from b: Branch) {
        // A branch started at origin/x tracks it only when it keeps the name.
        branchPrompt = .new(start: b.fullName, label: b.name, track: !b.isRemote)
    }

    func createBranch(_ name: String, start: String, label: String, track: Bool, checkout: Bool) {
        perform("Creating \(name)", key: "create-branch", success: checkout ? "On new branch \(name)" : "Created \(name) from \(label)") {
            try await $0.createBranch(name, from: start, checkout: checkout, track: track || label.hasSuffix("/" + name))
        }
    }

    /// Reads what the reset would move and discard before asking how to do it.
    func requestReset(to target: String, label: String) {
        guard let r = current else { return }
        ops.run("reset-preview", "Checking what a reset would change", serial: false, quiet: true) { [weak self] _ in
            let p = try await r.resetPreview(to: target, mode: .hard)
            guard let self, self.current?.url == r.url else { return }
            self.resetRequest = ResetRequest(preview: p, label: label)
        }
    }

    func reset(_ req: ResetRequest, mode: ResetMode) {
        let branch = status.branch
        perform("Resetting \(branch) to \(req.label)", key: "reset") { [weak self] r in
            let snap = try await r.resetSafely(to: req.preview.target, mode: mode)
            await MainActor.run {
                self?.ops.post(Notice(kind: .success, title: "Reset \(branch) to \(req.label)", suggestion: "The old tip is kept for 30 days.", actions: [
                    NoticeAction(title: "Put it back") { [weak self] in
                        self?.perform("Restoring \(branch)", key: "reset", success: "\(branch) is back where it was") { try await $0.restore(snap) }
                    }]))
            }
        }
    }

    func pushBranch(_ b: Branch) {
        if b.isCurrent { push(); return }
        perform("Pushing \(b.name)", key: Self.branchKey(b), success: "Pushed \(b.name)", cancellable: true) { try await $0.publishBranch(b.name) }
    }

    func pullBranch(_ b: Branch) {
        if b.isCurrent { pull(); return }
        perform("Pulling \(b.name)", key: Self.branchKey(b), success: "\(b.name) is up to date", cancellable: true) { try await $0.fastForwardBranch(b.name) }
    }

    func fetchBranch(_ b: Branch) {
        perform("Fetching \(b.name)", key: Self.branchKey(b), success: "Fetched \(b.name)", cancellable: true) { try await $0.fetchBranch(b) }
    }

    func cherryPickTip(of b: Branch) {
        guard let r = current else { return }
        ops.run("cherry-pick-preview", "Reading \(b.name)", serial: false, quiet: true) { [weak self] _ in
            let commits = try await r.log(limit: 1, all: false, ref: b.fullName)
            guard let self, self.current?.url == r.url, !commits.isEmpty else { return }
            self.multiPick = MultiPickRequest(commits: commits, kind: .cherryPick)
        }
    }

    func copySHA(of b: Branch) {
        guard let r = current else { return }
        Task {
            if let sha = await r.revParse(b.fullName) { copyToPasteboard(sha) }
        }
    }

    func createPullRequest(for b: Branch) {
        requestedPRHead = b.isRemote ? SwitchTarget.remoteBranch(b.name).localName : b.name
        pane = .pulls
    }

    /// Safe delete first; only if git says it's unmerged, ask once more and force. The tip is kept either way.
    func deleteLocalBranch(_ b: Branch) {
        perform("Deleting \(b.name)", key: Self.branchKey(b)) { [weak self] r in
            let backup: String
            do { backup = try await r.deleteBranchKeepingBackup(b.name) }
            catch where "\(error)".contains("not fully merged") {
                let force = await MainActor.run { confirmTwice("\(b.name) has commits that aren't merged anywhere",
                                                               "Delete it anyway? You can bring it back from the notice or Time Machine.", action: "Delete Anyway") }
                guard force else { throw CancellationError() }
                backup = try await r.deleteBranchKeepingBackup(b.name, force: true)
            }
            await MainActor.run {
                self?.ops.post(Notice(kind: .success, title: "Deleted \(b.name)", actions: [NoticeAction(title: "Restore") { [weak self] in
                    self?.perform("Restoring \(b.name)", key: "restore:\(b.name)", success: "Restored \(b.name)") { try await $0.restoreBranch(b.name, from: backup) }
                }]))
            }
        }
    }

    /// Asked twice: this removes the branch for everyone using the remote.
    func deleteRemote(_ b: Branch) {
        guard confirmTwice("Really delete \(b.name) from the server?", "Everyone using this remote loses it. Committo keeps a copy of its tip for 30 days.",
                           action: "Delete on Remote") else { return }
        perform("Deleting \(b.name)", key: Self.branchKey(b)) { [weak self] r in
            let gone = try await r.deleteRemoteBranchKeepingBackup(b.name)
            await MainActor.run {
                self?.ops.post(Notice(kind: .success, title: "Deleted \(b.name)", actions: [NoticeAction(title: "Push it back") { [weak self] in
                    self?.perform("Restoring \(b.name)", key: "restore:\(b.name)", success: "Restored \(b.name)") { try await $0.restoreRemoteBranch(gone) }
                }]))
            }
        }
    }
}

@MainActor private func confirmTwice(_ title: String, _ message: String, action: String) -> Bool {
    let a = NSAlert(); a.messageText = title; a.informativeText = message
    a.addButton(withTitle: action); a.addButton(withTitle: "Keep"); a.buttons.first?.hasDestructiveAction = true
    return a.runModal() == .alertFirstButtonReturn
}

/// The menu itself. Which entries apply is decided in Core (`BranchActions`).
struct BranchMenuItems: View {
    let model: AppModel
    let branch: Branch

    var body: some View {
        let locals = model.branches.filter { !$0.isRemote }
        let groups = BranchActions.groups(for: branch, hasRemote: model.branches.contains(where: \.isRemote) || model.status.upstream != nil,
                                          localNames: Set(locals.map(\.name)))
        ForEach(groups.indices, id: \.self) { i in
            if i > 0 { Divider() }
            ForEach(groups[i], id: \.self) { item($0) }
        }
    }

    @ViewBuilder func item(_ action: BranchAction) -> some View {
        let b = branch, here = model.status.branch, busy = model.inProgress != nil
        switch action {
        case .checkout:
            Button(b.isRemote ? "Check out as local branch" : "Switch to \(b.name)", systemImage: "arrow.right.circle") {
                model.requestSwitch(b.isRemote ? .remoteBranch(b.name) : .branch(b.name))
            }
        case .newBranch: Button("New branch from \(b.name)…", systemImage: "arrow.triangle.branch") { model.newBranch(from: b) }
        case .newTag: Button("New tag at \(b.name)…", systemImage: "tag") { model.tagSheet = TagSheetRequest(mode: .create, at: b.fullName) }
        case .merge: Button("Merge into \(here)…", systemImage: "arrow.triangle.merge") { model.showMerge(b.name) }.disabled(busy)
        case .rebase: Button("Rebase \(here) onto \(b.name)…", systemImage: "arrow.triangle.capsulepath") { model.showMerge(b.name, mode: .rebase) }.disabled(busy)
        case .reset: Button("Reset \(here) to here…", systemImage: "arrow.uturn.backward", role: .destructive) { model.requestReset(to: b.fullName, label: b.name) }.disabled(busy)
        case .cherryPick: Button("Cherry-pick its latest commit…", systemImage: "arrow.down.right.and.arrow.up.left") { model.cherryPickTip(of: b) }.disabled(busy)
        case .restack:
            Menu("Restack onto", systemImage: "square.stack.3d.up") {
                ForEach(model.branches.filter { !$0.isRemote && $0.name != b.name }) { t in Button(t.name) { model.requestRestack(branch: b.name, onto: t.name) } }
            }.disabled(busy)
        case .push: Button(b.upstream == nil ? "Publish \(b.name)" : "Push \(b.name)", systemImage: "arrow.up.to.line") { model.pushBranch(b) }
        case .pull: Button(b.isCurrent ? "Pull" : "Pull (fast-forward)", systemImage: "arrow.down.to.line") { model.pullBranch(b) }
        case .fetch: Button("Fetch", systemImage: "arrow.clockwise") { model.fetchBranch(b) }
        case .setUpstream:
            if b.isRemote {
                Button("Make \(here) track \(b.name)", systemImage: "link") { model.setUpstream(b.name) }.disabled(model.detached != nil)
            } else {
                Menu("Set upstream", systemImage: "link") {
                    // Same-named remote branches first; the rest by name.
                    let remotes = model.branches.filter(\.isRemote)
                    let same = remotes.filter { $0.name.hasSuffix("/" + b.name) }
                    ForEach(same + remotes.filter { !same.contains($0) }.prefix(40)) { r in
                        Button(r.name) {
                            model.perform("Tracking \(r.name)", key: AppModel.branchKey(b), success: "\(b.name) now tracks \(r.name)") { try await $0.setUpstream(r.name, for: b.name) }
                        }
                    }
                }
            }
        case .unsetUpstream:
            Button("Stop tracking \(b.upstream ?? "upstream")", systemImage: "link.badge.plus") {
                model.perform("Removing upstream", key: AppModel.branchKey(b), success: "\(b.name) no longer tracks a remote branch") { try await $0.unsetUpstream(for: b.name) }
            }
        case .compare: Button("Compare with \(here)…", systemImage: "arrow.left.arrow.right") { model.showCompare(base: here, head: b.name) }
        case .compareUpstream: Button("Compare with \(b.upstream ?? "upstream")…", systemImage: "arrow.left.arrow.right") { model.showCompare(base: b.upstream, head: b.name) }
        case .createPR: Button("Create pull request…", systemImage: "arrow.triangle.pull") { model.createPullRequest(for: b) }
        case .rename: Button("Rename…", systemImage: "pencil") { model.branchPrompt = .rename(b) }
        case .delete: Button("Delete…", systemImage: "trash", role: .destructive) { model.branchToDelete = b }
        case .deleteRemote: Button("Delete on remote…", systemImage: "trash", role: .destructive) { model.branchToDelete = b }
        case .copyName: Button("Copy name", systemImage: "doc.on.doc") { model.copyToPasteboard(b.name) }
        case .copySHA: Button("Copy SHA", systemImage: "number") { model.copySHA(of: b) }
        }
    }
}

/// A ref label in History: branch labels get the branch menu and can be dragged onto each other.
struct BranchRefChip: View {
    @Environment(AppModel.self) var model
    let ref: String
    @State private var targeted = false

    var body: some View {
        let name = ref.replacingOccurrences(of: "HEAD -> ", with: "")
        if !ref.hasPrefix("tag: "), let b = model.branches.first(where: { $0.name == name }) {
            RefChip(ref: ref)
                .overlay { if targeted { Capsule().strokeBorder(Theme.accent, lineWidth: 2) } }
                .contextMenu { BranchMenuItems(model: model, branch: b) }
                .draggable(b.name)
                .dropDestination(for: String.self, action: { names, _ in
                    guard let n = names.first, n != b.name else { return false }
                    return model.dropBranch(n, onto: b.name)
                }, isTargeted: { targeted = $0 })
        } else {
            RefChip(ref: ref)
        }
    }
}

/// Sheets and confirmations behind the branch menu and the branch drop.
struct BranchPresentations: ViewModifier {
    @Bindable var model: AppModel
    @State private var switchToNew = true

    func body(content: Content) -> some View {
        content
            .sheet(item: $model.branchPrompt) { p in
                switch p {
                case .new(let start, let label, let track):
                    NamePrompt(title: "New branch from \(label)", placeholder: "feature/awesome", action: "Create Branch",
                               toggle: ("Switch to it", $switchToNew)) { n in
                        model.createBranch(n, start: start, label: label, track: track, checkout: switchToNew)
                    }
                case .rename(let b):
                    NamePrompt(title: "Rename \(b.name)", placeholder: b.name, action: "Rename", initial: b.name) { n in
                        model.perform("Renaming", key: AppModel.branchKey(b), success: "Renamed to \(n)") { try await $0.renameBranch(b.name, to: n) }
                    }
                }
            }
            .confirmationDialog(model.branchToDelete.map { $0.isRemote ? "Delete \($0.name) on the remote?" : "Delete branch \($0.name)?" } ?? "",
                                isPresented: Binding(get: { model.branchToDelete != nil }, set: { if !$0 { model.branchToDelete = nil } }),
                                titleVisibility: .visible, presenting: model.branchToDelete) { b in
                Button(b.isRemote ? "Delete \(b.name) on the remote" : "Delete \(b.name)", role: .destructive) {
                    if b.isRemote { Task { model.deleteRemote(b) } } else { model.deleteLocalBranch(b) }
                }
            } message: { b in
                Text(b.isRemote ? "Removes the branch for everyone using this remote." : "If it has unmerged commits you'll be asked again. Its tip is kept for 30 days.")
            }
            .confirmationDialog("Reset \(model.status.branch) to \(model.resetRequest?.label ?? "")?",
                                isPresented: Binding(get: { model.resetRequest != nil }, set: { if !$0 { model.resetRequest = nil } }),
                                titleVisibility: .visible, presenting: model.resetRequest) { r in
                Button("Keep changes, unstaged (mixed)") { model.reset(r, mode: .mixed) }
                Button("Keep changes, staged (soft)") { model.reset(r, mode: .soft) }
                Button(r.preview.changesLost > 0 ? "Reset hard, \(r.preview.changesLost) change\(r.preview.changesLost == 1 ? "" : "s") lost" : "Reset hard", role: .destructive) {
                    model.reset(r, mode: .hard)
                }
            } message: { r in
                let n = r.preview.leaving.count, pushed = r.preview.publishedLeaving
                Text("\(n) commit\(n == 1 ? "" : "s") leave\(n == 1 ? "s" : "") the branch\(pushed > 0 ? ", \(pushed) of them already pushed" : ""). The current tip and uncommitted changes are backed up first.")
            }
            .confirmationDialog(model.tagsToDelete.count == 1 ? "Delete tag \(model.tagsToDelete[0].name)?" : "Delete \(model.tagsToDelete.count) tags?",
                                isPresented: Binding(get: { !model.tagsToDelete.isEmpty }, set: { if !$0 { model.tagsToDelete = [] } }),
                                titleVisibility: .visible) {
                let tags = model.tagsToDelete
                Button("Delete", role: .destructive) { model.deleteTags(tags) }
            } message: { Text("Deletes the local tag only; copies on a remote stay.") }
            .confirmationDialog(model.remoteTagToDelete.map { "Delete tag \($0.name) on \($0.remote)?" } ?? "",
                                isPresented: Binding(get: { model.remoteTagToDelete != nil }, set: { if !$0 { model.remoteTagToDelete = nil } }),
                                titleVisibility: .visible, presenting: model.remoteTagToDelete) { t in
                Button("Delete on \(t.remote)", role: .destructive) {
                    model.perform("Deleting \(t.name) on \(t.remote)", key: "tags-delete", success: "\(t.name) is gone from \(t.remote)", cancellable: true) {
                        try await $0.deleteRemoteTag(t.name, remote: t.remote) }
                }
            } message: { t in Text("Everyone using \(t.remote) loses the tag. Your local tag stays.") }
            .branchDropDialog(model)
    }
}
