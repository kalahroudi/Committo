import SwiftUI
import AppKit
import CommittoCore

struct BranchesView: View {
    @Environment(AppModel.self) var model
    enum Prompt: Identifiable { case newBranch, newTag, stashBranch(Stash)
        var id: String { switch self { case .newBranch: "new"; case .newTag: "tag"; case .stashBranch(let s): "stash-\(s.id)" } } }
    enum Confirm: Identifiable { case dropStashes([Stash]), deleteBranches([String])
        var id: String { switch self { case .dropStashes(let s): s.map(\.id).joined(); case .deleteBranches(let n): n.joined() } } }
    @State private var prompt: Prompt?
    @State private var confirm: Confirm?
    @State private var dropTarget: String?
    @State private var filter = ""
    /// Selected rows: a branch (`b:` + full ref name), a tag (`t:` + name) or a stash (its hash). One shows in the details column.
    @State private var selection = Set<String>()
    var single: String? { selection.count == 1 ? selection.first : nil }
    var shownStash: Stash? { single.flatMap { h in model.stashes.first { $0.hash == h } } }
    var shownBranch: Branch? { selectedBranches.count == 1 && single != nil ? selectedBranches.first : nil }
    var shownTag: Tag? { single == nil ? nil : selectedTags.first }
    var selectedBranches: [Branch] { model.branches.filter { selection.contains("b:" + $0.id) } }
    var selectedTags: [Tag] { model.tags.filter { selection.contains("t:" + $0.name) } }
    var selectedStashes: [Stash] { model.stashes.filter { selection.contains($0.hash) } }
    /// Local branches that can be deleted (not the one you're on).
    var deletable: [String] { selectedBranches.filter { !$0.isRemote && !$0.isCurrent }.map(\.name) }

    func matches(_ b: Branch) -> Bool { filter.isEmpty || b.name.localizedCaseInsensitiveContains(filter) }

    var body: some View {
        ListDetailSplit(key: "branches", listMin: 300, listIdeal: 360, listMax: 520) {
            VStack(spacing: 0) {
                ColumnHeader(title: "Branches", subtitle: "\(model.branches.filter { !$0.isRemote }.count) local · \(model.stashes.count) stashes", symbol: Pane.branches.symbol) {
                    ActionButton(title: "Clean Up", symbol: "sparkles", key: "cleanup", badge: model.cleanupPlan?.safe.count ?? 0,
                                 help: "Delete branches whose pull requests merged", showTitle: false) { model.showCleanup = true }
                    ActionButton(title: "New Branch", symbol: "plus", key: "create-branch", help: "New branch from the current commit (⇧⌘B)", showTitle: false) { prompt = .newBranch }
                        .keyboardShortcut("b", modifiers: [.command, .shift])
                }
                ColumnSearchField(prompt: "Filter branches", text: $filter).padding(.horizontal, 10).padding(.vertical, 8)
                if let p = model.pendingRestack, model.inProgress == nil {
                    HStack(spacing: 8) {
                        Image(systemName: "square.stack.3d.up").foregroundStyle(.orange)
                        Text("A restack is waiting: \(p.steps.count) branch\(p.steps.count == 1 ? "" : "es") left").font(.callout)
                        Spacer()
                        ActionButton(title: "Continue", symbol: "play.fill", key: "restack", help: "Carry on restacking the rest of the stack") { model.continueRestack() }
                        ActionButton(title: "Abort", symbol: "xmark", key: "restack-abort", help: "Stop; branches already moved stay moved", showTitle: false) { model.abortRestack() }
                    }.padding(.horizontal, 10).padding(.vertical, 6).background(.orange.opacity(0.12))
                }
                Divider()
                if model.loading { LoadingState(title: "Reading branches…") }
                else { list }
            }
        } detail: {
            if let s = shownStash {
                StashDetail(stash: s, onBranch: { prompt = .stashBranch(s) }, onDrop: { confirm = .dropStashes([s]) }, onClose: { selection = [] })
            } else if let b = shownBranch {
                BranchDetail(branch: b, menu: { BranchMenuItems(model: model, branch: b) }, onSwitch: { checkout(b) })
            } else if let t = shownTag {
                CommitDetailLoader(rev: "refs/tags/\(t.name)").id(t.name)
            } else if selection.count > 1 {
                batchPanel
            } else {
                EmptyState(symbol: "arrow.triangle.branch", title: "Select a branch or stash", message: "See where it points, how it compares with its upstream, and what its last commit changed.")
            }
        }
        .task(id: model.current?.id) { _ = await model.loadCleanupPlan() }
        .sheet(item: $prompt) { p in
            switch p {
            case .newBranch: NamePrompt(title: "New branch", placeholder: "feature/awesome", message: "From \(model.status.branch). Uncommitted changes come along.", action: "Create and Switch") { n in
                model.perform("Creating \(n)", key: "create-branch", success: "On new branch \(n)") { try await $0.createBranch(n) } }
            case .newTag: NamePrompt(title: "New tag at HEAD", placeholder: "v1.2.0", action: "Create Tag") { n in
                model.perform("Tagging", key: "tag", success: "Tagged \(n)") { try await $0.tag(n) } }
            case .stashBranch(let s): NamePrompt(title: "Apply stash to a new branch", placeholder: "feature/from-stash",
                                                 message: "The branch starts at the commit the stash was made on\(s.branch.map { " (on \($0))" } ?? ""), so the stash applies cleanly; then the stash is removed.",
                                                 action: "Create Branch") { n in model.stashToBranch(s, name: n) }
            }
        }
        .confirmationDialog(confirmTitle, isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }), titleVisibility: .visible, presenting: confirm) { c in
            switch c {
            case .dropStashes(let s):
                Button(s.count == 1 ? "Drop stash" : "Drop \(s.count) stashes", role: .destructive) {
                    selection.subtract(s.map(\.hash)); if s.count == 1 { model.dropStash(s[0]) } else { model.dropStashes(s) } }
            case .deleteBranches(let names):
                Button(names.count == 1 ? "Delete \(names[0])" : "Delete \(names.count) branches", role: .destructive) { selection = []; model.deleteBranches(names) }
            }
        } message: { c in
            switch c {
            case .dropStashes(let s): Text(s.count == 1 ? "“\(s[0].message)” and its changed files are deleted (recoverable only with git fsck)." : "Their changes are deleted (recoverable only with git fsck).")
            case .deleteBranches(let n): Text("\(n.joined(separator: ", "))\nUnmerged branches are kept unless you ask again. Each tip is kept for 30 days.")
            }
        }
    }

    var confirmTitle: String {
        switch confirm { case .dropStashes(let s): s.count == 1 ? "Drop this stash?" : "Drop \(s.count) stashes?"; case .deleteBranches(let n): n.count == 1 ? "Delete branch \(n[0])?" : "Delete \(n.count) branches?"; case nil: "" }
    }

    /// ⌫ on the list: the same confirmations as the menus.
    func deleteSelection() {
        if !selectedStashes.isEmpty { confirm = .dropStashes(selectedStashes) }
        else if !selectedTags.isEmpty { model.tagsToDelete = selectedTags }
        else if selectedBranches.count == 1, let b = selectedBranches.first, !b.isCurrent { model.branchToDelete = b }
        else if !deletable.isEmpty { confirm = .deleteBranches(deletable) }
    }

    @ViewBuilder var batchPanel: some View {
        VStack(spacing: 14) {
            Image(systemName: "checklist").font(.system(size: 34, weight: .light)).foregroundStyle(.secondary)
            Text("\(selection.count) selected").font(.headline)
            HStack(spacing: 10) {
                if !deletable.isEmpty { Button("Delete \(deletable.count) branch\(deletable.count == 1 ? "" : "es")…", systemImage: "trash") { confirm = .deleteBranches(deletable) } }
                if selectedTags.count > 1 {
                    ForEach(model.remotes) { r in Button("Push \(selectedTags.count) tags to \(r.name)", systemImage: "arrow.up.to.line") { model.pushTags(selectedTags, to: r.name) } }
                    Button("Delete \(selectedTags.count) tags…", systemImage: "trash") { model.tagsToDelete = selectedTags }
                }
                if selectedStashes.count > 1 { Button("Drop \(selectedStashes.count) stashes…", systemImage: "trash") { confirm = .dropStashes(selectedStashes) } }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    var list: some View {
        List(selection: $selection) {
            SwiftUI.Section { ForEach(model.branches.filter { !$0.isRemote && matches($0) }) { branchRow($0) } }
                header: { HStack { Text("Local"); Spacer(); RepoToolsMenu(); GitFlowMenu() } }
            let remote = model.branches.filter { $0.isRemote && matches($0) && !$0.name.hasSuffix("/HEAD") }
            if !remote.isEmpty { SwiftUI.Section("Remote") { ForEach(remote) { branchRow($0) } } }
            if !model.stashes.isEmpty {
                SwiftUI.Section {
                    ForEach(model.stashes) { s in
                        StashRow(stash: s, onBranch: { prompt = .stashBranch(s) }, onDrop: {
                            confirm = .dropStashes(selection.contains(s.hash) && selectedStashes.count > 1 ? selectedStashes : [s]) }).tag(s.hash)
                    }
                } header: {
                    HStack { Text("Stashes"); Spacer(); Button("Stash changes…", systemImage: "tray.and.arrow.down") { model.showStash = true }.buttonStyle(.borderless).labelStyle(.iconOnly).help("Stash changes…").disabled(model.status.isClean) }
                }
            }
            WorktreesSection()
            SwiftUI.Section {
                ForEach(model.tags.prefix(50)) { t in
                    HStack { Image(systemName: "tag").foregroundStyle(.orange); Text(t.name); Spacer(); Text(t.date.relative).font(.caption).foregroundStyle(.secondary) }
                        .contentShape(Rectangle())
                        .tag("t:" + t.name)
                        .onTapGesture(count: 2) { model.checkoutDetached("refs/tags/\(t.name)", label: t.name) }
                        .contextMenu {
                            if selection.contains("t:" + t.name) && selectedTags.count > 1 {
                                ForEach(model.remotes) { r in Button("Push \(selectedTags.count) tags to \(r.name)", systemImage: "arrow.up.to.line") { model.pushTags(selectedTags, to: r.name) } }
                                Button("Delete \(selectedTags.count) tags…", systemImage: "trash", role: .destructive) { model.tagsToDelete = selectedTags }
                            } else { TagMenuItems(model: model, tag: t) }
                        }
                }
            } header: { HStack { Text("Tags"); Spacer(); Button("Releases…", systemImage: "shippingbox") { model.showReleases = true }.buttonStyle(.borderless).labelStyle(.iconOnly).help("Tag timeline and release draft"); Button("New tag…", systemImage: "tag") { model.tagSheet = TagSheetRequest(mode: .create) }.buttonStyle(.borderless).labelStyle(.iconOnly).help("New tag…") } }
            RemotesSection()
            SubmodulesSection()
            LFSSection()
        }
        .onDeleteKey { deleteSelection() }
        .onKeyPress(.return) { guard let b = shownBranch else { return .ignored }; checkout(b); return .handled }
    }

    func branchRow(_ b: Branch) -> some View {
        HStack(spacing: 8) {
            Image(systemName: b.isCurrent ? "location.fill" : b.isRemote ? "cloud" : "arrow.triangle.branch").foregroundStyle(b.isCurrent ? Theme.accent : .secondary).frame(width: 16)
            VStack(alignment: .leading, spacing: 1) { Text(b.name).fontWeight(b.isCurrent ? .semibold : .regular)
                Text("\(b.subject) · \(b.lastCommit.relative)").font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            Spacer()
            if model.ops.isRunning(AppModel.switchKey(switchTarget(b))) || model.ops.isRunning(AppModel.branchKey(b)) { ProgressView().controlSize(.mini) }
            SyncBadge(ahead: b.ahead, behind: b.behind)
            Menu { BranchMenuItems(model: model, branch: b) } label: { Image(systemName: "ellipsis.circle").frame(width: 26, height: 26).contentShape(Rectangle()) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width: 30).help("Branch actions")
        }
        .frame(minHeight: 32)
        .contentShape(Rectangle())
        .tag("b:" + b.id)
        // Double-click switches, like every desktop git client.
        .onTapGesture(count: 2) { checkout(b) }
        .contextMenu {
            if selection.contains("b:" + b.id) && selectedBranches.count > 1 {
                if !deletable.isEmpty { Button("Delete \(deletable.count) branch\(deletable.count == 1 ? "" : "es")…", systemImage: "trash", role: .destructive) { confirm = .deleteBranches(deletable) } }
                Button("Copy \(selectedBranches.count) names", systemImage: "doc.on.doc") { model.copyToPasteboard(selectedBranches.map(\.name).joined(separator: "\n")) }
            } else { BranchMenuItems(model: model, branch: b) }
        }
        // Drag a branch onto another (the current one or any local branch) to choose merge or rebase.
        .draggable(b.name)
        .dropDestination(for: String.self, action: { names, _ in
            guard let n = names.first, n != b.name else { return false }
            return model.dropBranch(n, onto: b.name)
        }, isTargeted: { dropTarget = $0 ? b.id : (dropTarget == b.id ? nil : dropTarget) })
        .background(dropTarget == b.id ? Theme.accent.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 6))
    }

    /// Double-click, context menu and remote checkout all go through the switch flow (sheet when there are changes).
    func checkout(_ b: Branch) {
        guard !b.isCurrent else { return }
        model.requestSwitch(switchTarget(b))
    }
    func switchTarget(_ b: Branch) -> SwitchTarget { b.isRemote ? .remoteBranch(b.name) : .branch(b.name) }
}

/// Column three for a branch: where it points, its upstream, actions, then its tip commit.
struct BranchDetail<Actions: View>: View {
    @Environment(AppModel.self) var model
    let branch: Branch
    @ViewBuilder var menu: () -> Actions
    let onSwitch: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: branch.isCurrent ? "location.fill" : branch.isRemote ? "cloud" : "arrow.triangle.branch")
                    .font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.accent)
                    .frame(width: 32, height: 32)
                    .background(Theme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(branch.name).font(.system(size: 15, weight: .semibold)).textSelection(.enabled)
                        if branch.isCurrent { Chip(text: "current", tint: Theme.accent) }
                    }
                    HStack(spacing: 6) {
                        if let up = branch.upstream { Label(up, systemImage: "arrow.up.arrow.down") } else if !branch.isRemote { Text("No upstream") }
                        if branch.upstream != nil || !branch.isRemote { Text("·").foregroundStyle(.tertiary) }
                        Text("updated \(branch.lastCommit.relative)")
                    }.font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                SyncBadge(ahead: branch.ahead, behind: branch.behind)
                if !branch.isCurrent {
                    Button(branch.isRemote ? "Check Out" : "Switch", systemImage: "arrow.right.circle") { onSwitch() }
                        .buttonStyle(.borderedProminent).tint(Theme.accent).controlSize(.small)
                }
                Menu { menu() } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("Branch actions")
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            Divider()
            CommitDetailLoader(rev: branch.fullName).id(branch.id)
        }
    }
}

/// Every place HEAD has been: the entries in column two, the commit each points at in column three.
struct ReflogView: View {
    @Environment(AppModel.self) var model
    @State private var selected: ReflogEntry.ID?
    var entry: ReflogEntry? { model.reflog.first { $0.id == selected } }

    var body: some View {
        ListDetailSplit(key: "reflog", listMin: 300, listIdeal: 380, listMax: 560) {
            VStack(spacing: 0) {
                ColumnHeader(title: "Time Machine", subtitle: "\(model.reflog.count) places HEAD has been", symbol: Pane.reflog.symbol)
                FileSnapshotsStrip()
                DeletedBranchesStrip()
                List(model.reflog, selection: $selected) { e in
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(e.message).lineLimit(1)
                            HStack(spacing: 5) {
                                Text(e.selector).font(.system(size: 10.5, design: .monospaced))
                                Text("·"); Text(e.date.relative)
                            }.font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 4)
                        if model.ops.isRunning("restore:\(e.hash)") { ProgressView().controlSize(.mini) }
                        Text(String(e.hash.prefix(7))).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.tertiary)
                    }
                    .padding(.vertical, 3)
                    .tag(e.id)
                    .contextMenu {
                        Button("Restore to new branch", systemImage: "arrow.uturn.backward.circle") { restore(e) }
                        Button("Copy hash", systemImage: "number") { model.copyToPasteboard(e.hash) }
                    }
                }
                .listStyle(.inset).scrollContentBackground(.hidden)
                .overlay { if model.reflog.isEmpty { EmptyState(symbol: "clock.arrow.circlepath", title: "Nothing to recover", message: "The reflog shows every place HEAD has been — lost commits show up here.") } }
            }
        } detail: {
            if let e = entry {
                VStack(spacing: 0) {
                    HStack(spacing: 10) {
                        Image(systemName: "clock.arrow.circlepath").foregroundStyle(Theme.gradient)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(e.message).font(.callout.weight(.medium)).lineLimit(1)
                            Text("\(e.selector) · \(e.date.formatted(date: .abbreviated, time: .shortened))").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        ActionButton(title: "Restore to New Branch", symbol: "arrow.uturn.backward.circle", key: "restore:\(e.hash)",
                                     help: "Create restore-\(e.hash.prefix(7)) at this commit") { restore(e) }
                    }
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    Divider()
                    CommitDetailLoader(rev: e.hash).id(e.id)
                }
            } else {
                EmptyState(symbol: "clock.arrow.circlepath", title: "Select an entry", message: "See the commit HEAD pointed at, and bring it back on a new branch.")
            }
        }
    }

    func restore(_ e: ReflogEntry) {
        model.perform("Restoring", key: "restore:\(e.hash)", success: "Restored to restore-\(e.hash.prefix(7))") { try await $0.createBranch("restore-\(e.hash.prefix(7))", from: e.hash) }
    }
}
