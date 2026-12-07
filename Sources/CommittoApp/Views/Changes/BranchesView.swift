import SwiftUI
import AppKit
import CommittoCore

struct BranchesView: View {
    @Environment(AppModel.self) var model
    enum Prompt: Identifiable { case newBranch, rename(Branch), newTag
        var id: String { switch self { case .newBranch: "new"; case .rename(let b): "rename-\(b.id)"; case .newTag: "tag" } } }
    enum Confirm: Identifiable { case deleteBranch(Branch), deleteRemote(Branch), dropStash(Stash), deleteTag(Tag)
        var id: String { switch self { case .deleteBranch(let b), .deleteRemote(let b): b.id; case .dropStash(let s): s.id; case .deleteTag(let t): "t-\(t.id)" } } }
    @State private var prompt: Prompt?
    @State private var confirm: Confirm?
    @State private var filter = ""

    func matches(_ b: Branch) -> Bool { filter.isEmpty || b.name.localizedCaseInsensitiveContains(filter) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Filter branches", text: $filter).textFieldStyle(.plain)
                ActionButton(title: "New Branch", symbol: "plus", key: "create-branch", help: "Create a branch from the current commit and switch to it") { prompt = .newBranch }
                    .keyboardShortcut("b", modifiers: [.command, .shift])
            }.padding(10).background(.bar)
            if model.loading { LoadingState(title: "Reading branches…") } else { list }
        }
        .sheet(item: $prompt) { p in
            switch p {
            case .newBranch: NamePrompt(title: "New branch", placeholder: "feature/awesome", message: "From \(model.status.branch). Uncommitted changes come along.", action: "Create and Switch") { n in
                model.perform("Creating \(n)", key: "create-branch", success: "On new branch \(n)") { try await $0.createBranch(n) } }
            case .rename(let b): NamePrompt(title: "Rename \(b.name)", placeholder: b.name, action: "Rename", initial: b.name) { n in
                model.perform("Renaming", key: "rename:\(b.id)", success: "Renamed to \(n)") { try await $0.renameBranch(b.name, to: n) } }
            case .newTag: NamePrompt(title: "New tag at HEAD", placeholder: "v1.2.0", action: "Create Tag") { n in
                model.perform("Tagging", key: "tag", success: "Tagged \(n)") { try await $0.tag(n) } }
            }
        }
        .confirmationDialog(confirmTitle, isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }), titleVisibility: .visible, presenting: confirm) { c in
            switch c {
            case .deleteBranch(let b):
                Button("Delete \(b.name)", role: .destructive) { deleteBranch(b) }
            case .deleteRemote(let b):
                Button("Delete \(b.name) on the remote", role: .destructive) { model.perform("Deleting \(b.name)", key: "delete:\(b.id)", success: "Deleted \(b.name)") { try await $0.deleteRemoteBranch(b.name) } }
            case .dropStash(let s):
                Button("Drop stash", role: .destructive) { model.perform("Dropping stash", key: "stash:\(s.ref)") { try await $0.stashDrop(s.ref) } }
            case .deleteTag(let t):
                Button("Delete tag \(t.name)", role: .destructive) { model.perform("Deleting tag", key: "tag:\(t.name)") { try await $0.deleteTag(t.name) } }
            }
        } message: { c in
            switch c {
            case .deleteBranch: Text("If it has unmerged commits you'll be asked again. You can restore it from Time Machine.")
            case .deleteRemote: Text("Removes the branch for everyone using this remote.")
            case .dropStash: Text("The stashed changes are gone (recoverable only with git fsck).")
            case .deleteTag: Text("Deletes the local tag only.")
            }
        }
    }

    var confirmTitle: String {
        switch confirm { case .deleteBranch(let b): "Delete branch \(b.name)?"; case .deleteRemote(let b): "Delete \(b.name) on the remote?"
        case .dropStash: "Drop this stash?"; case .deleteTag(let t): "Delete tag \(t.name)?"; case nil: "" }
    }

    /// Safe delete first; only if git says it's unmerged, ask once more and force.
    func deleteBranch(_ b: Branch) {
        model.perform("Deleting \(b.name)", key: "delete:\(b.id)", success: "Deleted \(b.name)") { r in
            do { try await r.deleteBranch(b.name) }
            catch where "\(error)".contains("not fully merged") {
                let force = await MainActor.run { () -> Bool in
                    let a = NSAlert(); a.messageText = "\(b.name) has commits that aren't merged anywhere"
                    a.informativeText = "Delete it anyway? You can bring it back from Time Machine (reflog)."
                    a.addButton(withTitle: "Delete Anyway"); a.addButton(withTitle: "Keep"); a.buttons.first?.hasDestructiveAction = true
                    return a.runModal() == .alertFirstButtonReturn
                }
                if force { try await r.deleteBranch(b.name, force: true) } else { throw CancellationError() }
            }
        }
    }

    var list: some View {
        List {
            SwiftUI.Section("Local") { ForEach(model.branches.filter { !$0.isRemote && matches($0) }) { branchRow($0) } }
            let remote = model.branches.filter { $0.isRemote && matches($0) && !$0.name.hasSuffix("/HEAD") }
            if !remote.isEmpty { SwiftUI.Section("Remote") { ForEach(remote) { branchRow($0) } } }
            if !model.stashes.isEmpty {
                SwiftUI.Section("Stashes") {
                    ForEach(model.stashes) { s in
                        HStack { Image(systemName: "tray.full").foregroundStyle(.secondary); Text(s.message).lineLimit(1); Spacer()
                            if model.ops.isRunning("stash:\(s.ref)") { ProgressView().controlSize(.mini) }
                            Button("Apply") { model.perform("Applying stash", key: "stash:\(s.ref)", success: "Stash applied") { try await $0.stashApply(s.ref) } }
                            Button("Pop") { model.perform("Popping stash", key: "stash:\(s.ref)", success: "Stash applied and removed") { try await $0.stashPop(s.ref) } }
                            Button("Drop…", role: .destructive) { confirm = .dropStash(s) }
                        }.buttonStyle(.link).disabled(model.ops.isRunning("stash:\(s.ref)"))
                    }
                }
            }
            if model.worktrees.count > 1 {
                SwiftUI.Section("Worktrees") {
                    ForEach(model.worktrees) { w in
                        HStack { Image(systemName: "square.on.square"); VStack(alignment: .leading) { Text(w.branch ?? "detached").fontWeight(.medium); Text(w.path).font(.caption).foregroundStyle(.secondary) }
                            Spacer(); Button("Open") { Task { await model.open(URL(fileURLWithPath: w.path)) } }.buttonStyle(.link) }
                    }
                }
            }
            SwiftUI.Section {
                ForEach(model.tags.prefix(50)) { t in
                    HStack { Image(systemName: "tag").foregroundStyle(.orange); Text(t.name); Spacer(); Text(t.date.relative).font(.caption).foregroundStyle(.secondary) }
                        .contextMenu {
                            Button("Push tag") { model.perform("Pushing tag \(t.name)", key: "tag:\(t.name)", success: "Pushed \(t.name)") { try await $0.pushTag(t.name) } }
                            Button("Copy name") { model.copyToPasteboard(t.name) }
                            Divider(); Button("Delete…", role: .destructive) { confirm = .deleteTag(t) }
                        }
                }
            } header: { HStack { Text("Tags"); Spacer(); Button("New tag…") { prompt = .newTag }.buttonStyle(.link).font(.caption) } }
        }
    }

    func branchRow(_ b: Branch) -> some View {
        HStack(spacing: 8) {
            Image(systemName: b.isCurrent ? "location.fill" : b.isRemote ? "cloud" : "arrow.triangle.branch").foregroundStyle(b.isCurrent ? Theme.accent : .secondary).frame(width: 16)
            VStack(alignment: .leading, spacing: 1) { Text(b.name).fontWeight(b.isCurrent ? .semibold : .regular)
                Text("\(b.subject) · \(b.lastCommit.relative)").font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            Spacer()
            if model.ops.isRunning(prefix: "checkout:\(b.id)") || model.ops.isRunning("delete:\(b.id)") || model.ops.isRunning("rename:\(b.id)") { ProgressView().controlSize(.mini) }
            SyncBadge(ahead: b.ahead, behind: b.behind)
            if !b.isCurrent {
                Menu { menu(b) } label: { Image(systemName: "ellipsis.circle").frame(width: 26, height: 26).contentShape(Rectangle()) }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width: 30).help("Branch actions")
            }
        }
        .frame(minHeight: 32)
        .contentShape(Rectangle())
        // Double-click switches, like every desktop git client.
        .onTapGesture(count: 2) { checkout(b) }
        .contextMenu { menu(b) }
    }

    @ViewBuilder func menu(_ b: Branch) -> some View {
        if !b.isCurrent { Button(b.isRemote ? "Check out as local branch" : "Switch to \(b.name)") { checkout(b) } }
        if !b.isCurrent {
            Button("Merge into \(model.status.branch)") { model.perform("Merging \(b.name)", key: "merge", success: "Merged \(b.name)") { try await $0.merge(b.name) } }
            Button("Rebase \(model.status.branch) onto \(b.name)") { model.perform("Rebasing onto \(b.name)", key: "rebase", success: "Rebased onto \(b.name)") { try await $0.rebase(onto: b.name) } }
        }
        if !b.isRemote {
            Divider()
            Button("Rename…") { prompt = .rename(b) }
            Button("Copy name") { model.copyToPasteboard(b.name) }
            if !b.isCurrent { Button("Delete…", role: .destructive) { confirm = .deleteBranch(b) } }
        } else {
            Divider()
            Button("Delete on remote…", role: .destructive) { confirm = .deleteRemote(b) }
        }
    }

    func checkout(_ b: Branch) {
        guard !b.isCurrent else { return }
        model.perform("Switching to \(b.name)", key: "checkout:\(b.id)", success: "On \(b.isRemote ? String(b.name.split(separator: "/", maxSplits: 1).last ?? "") : b.name)") { r in
            if b.isRemote { try await r.checkoutTracking(b.name) } else { try await r.checkout(b.name) }
        }
    }
}

struct ReflogView: View {
    @Environment(AppModel.self) var model
    var body: some View {
        List(model.reflog) { e in
            HStack {
                Image(systemName: "clock.arrow.circlepath").foregroundStyle(Theme.gradient)
                VStack(alignment: .leading) { Text(e.message).lineLimit(1); Text("\(e.selector) · \(e.date.relative)").font(.caption).foregroundStyle(.secondary) }
                Spacer()
                Chip(text: String(e.hash.prefix(7)), tint: Theme.accent)
                Button("Restore to new branch") { model.perform("Restoring", key: "restore:\(e.hash)", success: "Restored to restore-\(e.hash.prefix(7))") { try await $0.createBranch("restore-\(e.hash.prefix(7))", from: e.hash) } }
                    .buttonStyle(.link).disabled(model.ops.isRunning("restore:\(e.hash)"))
            }
        }.overlay { if model.reflog.isEmpty { EmptyState(symbol: "clock.arrow.circlepath", title: "Nothing to recover", message: "The reflog shows every place HEAD has been — lost commits show up here.") } }
    }
}
