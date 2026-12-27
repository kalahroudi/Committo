import SwiftUI
import CommittoCore

struct MainWindow: View {
    @Environment(AppModel.self) var model
    /// The navigation sidebar is column one; hide it (toolbar button or ⌃⌘S) to give the list and details the room.
    @AppStorage("sidebarVisible") private var sidebarVisible = true

    var body: some View {
        @Bindable var model = model
        NavigationSplitView(columnVisibility: Binding(get: { sidebarVisible ? .all : .detailOnly },
                                                      set: { sidebarVisible = $0 != .detailOnly })) {
            Sidebar()
                .toolbar(removing: .sidebarToggle)
        } detail: {
            VStack(spacing: 0) {
                if let op = model.inProgress { OperationBanner(op: op) }
                if let b = model.bisect, model.inProgress == nil { BisectBanner(state: b) }
                else if let d = model.detached, model.inProgress == nil { DetachedHeadBanner(head: d) }
                content.frame(maxWidth: .infinity, maxHeight: .infinity)
                ActivityBar()
            }
            .overlay(alignment: .bottomTrailing) { NoticeStack().padding(.bottom, 30) }
            .toolbar { toolbar }
        }
        .sheet(isPresented: $model.showPalette) { CommandPalette() }
        .sheet(item: $model.registryForm) { ActionFormSheet(entry: $0) }
        .sheet(isPresented: $model.showClone) { CloneSheet() }
        .sheet(isPresented: $model.showNewRepo) { NewRepoSheet() }
        .sheet(isPresented: $model.showStash) { StashSheet() }
        .sheet(item: $model.addProject) { AddProjectSheet(folder: $0.url) }
        .sheet(item: $model.pushRequest) { PushSheet(request: $0) }
        .sheet(item: $model.fileHistory) { FileHistorySheet(target: $0) }
        .sheet(item: $model.mergeEditor) { MergeEditorSheet(target: $0) }
        .sheet(isPresented: $model.showClean) { CleanSheet() }
        .sheet(isPresented: $model.showPushBranches) { PushBranchesSheet() }
        .sheet(item: $model.fileAction) { FileActionSheet(target: $0) }
        .sheet(item: $model.restoreFile) { RestoreFileSheet(target: $0) }
        .sheet(item: $model.multiPick) { MultiPickSheet(request: $0) }
        .sheet(item: $model.mergeRequest) { MergeSheet(request: $0) }
        .sheet(item: $model.compareRequest) { CompareSheet(request: $0) }
        .sheet(item: $model.rangeDiffRequest) { RangeDiffSheet(request: $0) }
        .sheet(item: $model.scrubRequest) { ScrubSheet(request: $0) }
        .sheet(item: $model.gitFlowSheet) { GitFlowSheet(request: $0) }
        .sheet(isPresented: $model.showRepoSetup) { RepoSetupSheet() }
        .sheet(isPresented: $model.showAddWorktree) { AddWorktreeSheet() }
        .sheet(item: $model.patchRequest) { PatchApplySheet(request: $0) }
        .sheet(item: $model.bisectStart) { BisectStartSheet(request: $0) }
        .sheet(item: $model.switchRequest) { SwitchSheet(request: $0) }
        .sheet(item: $model.tagSheet) { TagSheet(request: $0) }
        .sheet(isPresented: $model.showReleases) { ReleasesSheet() }
        .sheet(isPresented: $model.showCleanup) { BranchCleanupSheet() }
        .sheet(item: $model.restackRequest) { RestackSheet(request: $0) }
        .sheet(item: $model.remoteSheet) { RemoteSheet(request: $0) }
        .sheet(item: $model.lfsTrackRequest) { LFSTrackSheet(request: $0) }
        .sheet(item: $model.repoTool) { RepoToolSheets.view($0) }
        .sheet(item: $model.forkSheet) { mode in
            if mode == .sync { SyncForkSheet() } else { ForkSheet(mode: mode) }
        }
        .sheet(isPresented: $model.showShortcuts) { ShortcutsSheet() }
        .modifier(BranchPresentations(model: model))
        .background { PaneShortcuts(toggleSidebar: toggleSidebar) }
        .background { WindowTitle(title: model.current?.name ?? "Committo") }
    }

    @ViewBuilder var content: some View {
        if model.current == nil {
            WelcomeView()
        } else {
            switch model.pane {
            case .changes: ChangesView()
            case .history: HistoryView(filter: model.history.filter)
            case .branches: BranchesView()
            case .lens: LensView()
            case .pulls: PullRequestsView()
            case .security: SecurityView()
            case .ci: CIView()
            case .insights: InsightsView()
            case .reflog: ReflogView()
            }
        }
    }

    func toggleSidebar() { withAnimation(.snappy(duration: 0.25)) { sidebarVisible.toggle() } }

    var publish: Bool { model.status.upstream == nil && model.current != nil && !model.loading }

    @ToolbarContentBuilder var toolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Button { toggleSidebar() } label: { Label("Sidebar", systemImage: "sidebar.leading") }
                .help(sidebarVisible ? "Hide the sidebar (⌃⌘S)" : "Show the sidebar (⌃⌘S)")
        }
        ToolbarItemGroup(placement: .navigation) {
            ActionButton(title: "Fetch", symbol: "arrow.triangle.2.circlepath", key: "fetch", help: "Fetch from all remotes (⇧⌘F)", showTitle: false) { model.fetch() }
            ActionButton(title: "Pull", symbol: "arrow.down.to.line", key: "pull", badge: model.status.behind,
                         help: (model.status.behind > 0 ? "Pull \(model.status.behind) commits" : "Pull") + " (\(model.pullDefault.title.lowercased())) (⇧⌘L)", showTitle: false) { model.pull() }
            PullOptionsMenu()
            ActionButton(title: publish ? "Publish" : "Push",
                         symbol: publish ? "icloud.and.arrow.up" : "arrow.up.to.line", key: "push", badge: model.status.ahead,
                         help: (publish ? "Publish this branch" : "Push") + " (⇧⌘P). ⌥-click for options", prominent: model.status.ahead > 0, showTitle: false) {
                if NSEvent.modifierFlags.contains(.option) { model.showPushOptions() } else { model.push() }
            }
            PushOptionsMenu()
        }
        ToolbarItemGroup(placement: .primaryAction) {
            ActionButton(title: "Stash", symbol: "tray.and.arrow.down", key: "stash",
                         help: "Stash changes: message, new files, only some files…", enabled: !model.status.isClean, showTitle: false) { model.showStash = true }
            ActionButton(title: "Undo", symbol: "arrow.uturn.backward", key: "undo", help: "Undo the last change to history (⌥⌘Z)", showTitle: false) { model.undo() }
            UndoHistoryMenu()
            RegistryActionsMenu()
            ActionButton(title: "Command Palette", symbol: "command", key: "palette", help: "Do anything by typing (⌘K)", showTitle: false) { model.showPalette = true }
            Menu {
                Button("Sync with upstream…", systemImage: "arrow.triangle.merge") { model.forkSheet = .sync }
                    .disabled(model.current == nil || model.ops.isRunning("fork-sync"))
                Button("Add upstream remote…", systemImage: "link") { model.forkSheet = .addUpstream }.disabled(model.current == nil)
                Divider()
                Button("Fork repository…", systemImage: "tuningfork") { model.forkSheet = .fork }
                Button("Clone repository…", systemImage: "square.and.arrow.down") { model.showClone = true }
                Button("New repository…", systemImage: "plus.square.on.square") { model.showNewRepo = true }
            } label: { Label("More", systemImage: "ellipsis.circle") }
            .help("Fork, sync with upstream, clone")
        }
    }
}

/// Chevron next to Pull: pull with a chosen strategy, and this repository's default (`pull.rebase`).
struct PullOptionsMenu: View {
    @Environment(AppModel.self) var model
    var body: some View {
        Menu {
            Button("Pull (\(model.pullDefault.title.lowercased()))", systemImage: "arrow.down.to.line") { model.pull() }
            Divider()
            Button("Pull with Rebase", systemImage: "arrow.down.to.line") { model.pull(.rebase) }
            Button("Pull with Merge", systemImage: "arrow.triangle.merge") { model.pull(.merge) }
            Button("Pull, Fast-forward Only", systemImage: "forward") { model.pull(.fastForwardOnly) }
            Divider()
            Picker("Default for This Repository", selection: Binding(get: { model.pullDefault }, set: { model.setPullDefault($0) })) {
                ForEach(PullStrategy.allCases) { Text($0.title).tag($0) }
            }
        } label: { Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)) }
        .menuIndicator(.hidden).fixedSize()
        .disabled(model.current == nil || model.ops.isRunning("pull"))
        .help("Pull options")
        .task(id: model.current?.id) { await model.loadPullDefault() }
    }
}

/// Chevron next to Push: push options sheet and force-with-lease.
struct PushOptionsMenu: View {
    @Environment(AppModel.self) var model
    var body: some View {
        Menu {
            Button("Push", systemImage: "arrow.up.to.line") { model.push() }
            Button("Push to…", systemImage: "arrow.up.right") { model.showPushOptions() }
            Button("Push several branches…", systemImage: "arrow.up.to.line.compact") { model.showPushBranches = true }
            Divider()
            Button("Push with Lease…", systemImage: "exclamationmark.arrow.triangle.2.circlepath") { model.showPushOptions(lease: true) }
        } label: { Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)) }
        .menuIndicator(.hidden).fixedSize()
        .disabled(model.current == nil || model.ops.isRunning("push"))
        .help("Push options (⌥⇧⌘P)")
    }
}

/// Global shortcuts for panes and sync actions. Real buttons (zero-size) so they work wherever focus is.
struct PaneShortcuts: View {
    @Environment(AppModel.self) var model
    var toggleSidebar: () -> Void = {}
    var body: some View {
        ZStack {
            Button("") { toggleSidebar() }.keyboardShortcut("s", modifiers: [.command, .control])
            ForEach(Pane.allCases) { p in Button("") { model.pane = p }.keyboardShortcut(p.shortcut, modifiers: .command) }
            Button("") { model.showPalette = true }.keyboardShortcut("k", modifiers: .command)
            Button("") { model.fetch() }.keyboardShortcut("f", modifiers: [.command, .shift])
            Button("") { model.pull() }.keyboardShortcut("l", modifiers: [.command, .shift])
            Button("") { model.push() }.keyboardShortcut("p", modifiers: [.command, .shift])
            Button("") { model.showPushOptions() }.keyboardShortcut("p", modifiers: [.command, .shift, .option])
            Button("") { Task { await model.refresh() } }.keyboardShortcut("r", modifiers: .command)
            Button("") { model.pickFolderAndOpen() }.keyboardShortcut("o", modifiers: .command)
            Button("") { model.showRepoSwitcher = true }.keyboardShortcut("o", modifiers: [.command, .shift])
            Button("") { model.undo() }.keyboardShortcut("z", modifiers: [.command, .option])
        }
        .frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
    }
}

struct Sidebar: View {
    @Environment(AppModel.self) var model
    static let minWidth: CGFloat = 190, maxWidth: CGFloat = 360
    /// The width the user dragged the sidebar to, restored next launch. Double-click the edge for the default.
    @AppStorage("sidebarWidth") private var savedWidth: Double = 230
    @State private var live: CGFloat?
    @State private var dragStart: CGFloat?
    var width: CGFloat { min(max(live ?? CGFloat(savedWidth), Self.minWidth), Self.maxWidth) }

    var resizeHandle: some View {
        Color.clear.frame(width: 8).frame(maxHeight: .infinity).contentShape(Rectangle())
            .onHover { inside in if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() } }
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { v in
                    if dragStart == nil { dragStart = width }
                    live = min(max((dragStart ?? width) + v.translation.width, Self.minWidth), Self.maxWidth)
                }
                .onEnded { _ in
                    if let live { savedWidth = Double(live.rounded()) }
                    live = nil; dragStart = nil
                })
            .onTapGesture(count: 2) { savedWidth = 230 }
            .help("Drag to resize the sidebar; double-click for the default width")
    }
    var body: some View {
        VStack(spacing: 0) {
            RepoSwitcherButton().padding(.horizontal, 10).padding(.top, 6).padding(.bottom, 8)
            List(selection: Binding(get: { Optional(model.pane) }, set: { if let p = $0 { model.pane = p } })) {
                SwiftUI.Section("Work") {
                    row(.changes, badge: model.status.totalCount, alert: model.status.hasConflicts)
                    row(.history); row(.branches, badge: model.stashes.count)
                }
                SwiftUI.Section("Agents") { row(.lens, badge: model.lens.filter(\.isLive).count); row(.pulls) }
                SwiftUI.Section("Quality") { row(.security); row(.ci) }
                SwiftUI.Section("Explore") { row(.insights); row(.reflog) }
            }
            .listStyle(.sidebar)
            .disabled(model.current == nil)
            CIFooter()
        }
        // The handle sets the width. In this AppKit-hosted window the split view honours only the
        // content's own frame (it ignores `ideal` and squeezes below `min`), so the frame carries it.
        .frame(width: width)
        .overlay(alignment: .trailing) { resizeHandle }
        .navigationSplitViewColumnWidth(width)
    }

    func row(_ p: Pane, badge: Int = 0, alert: Bool = false) -> some View {
        HStack(spacing: 8) {
            Image(systemName: p.symbol).frame(width: 18).foregroundStyle(model.pane == p ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
            Text(p.rawValue)
            Spacer(minLength: 4)
            if alert { Image(systemName: "exclamationmark.triangle.fill").font(.caption2).foregroundStyle(.orange) }
            if badge > 0 {
                Text(badge > 9999 ? "9999+" : "\(badge)").font(.system(size: 10, weight: .semibold).monospacedDigit())
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .background(Color.primary.opacity(model.pane == p ? 0.14 : 0.08), in: Capsule())
                    .foregroundStyle(.secondary)
            }
        }
        .frame(minHeight: 28)
        .contentShape(Rectangle())
        .tag(p)
        .help("\(p.rawValue) (⌘\(String(p.shortcut.character)))")
    }
}

/// The current repository as one large, always-clickable button; opens a searchable list.
struct RepoSwitcherButton: View {
    @Environment(AppModel.self) var model
    @State private var hover = false

    var body: some View {
        @Bindable var model = model
        Button { model.showRepoSwitcher.toggle() } label: {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Theme.accent.opacity(0.15))
                    Text(String((model.current?.name ?? "?").prefix(1)).uppercased()).font(.system(size: 13, weight: .bold, design: .rounded)).foregroundStyle(Theme.accent)
                }.frame(width: 30, height: 30)
                VStack(alignment: .leading, spacing: 1) {
                    Text(model.current?.name ?? "Open a repository").font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    if model.current != nil {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.triangle.branch").font(.system(size: 9))
                            Text(model.loading ? "Loading…" : model.status.branch).lineLimit(1)
                        }.font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 4)
                SyncBadge(ahead: model.status.ahead, behind: model.status.behind)
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
            }
            .padding(8)
            .background(Color.primary.opacity(hover || model.showRepoSwitcher ? 0.1 : 0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(PressableStyle())
        .onHover { hover = $0 }
        .help("Switch repository (⇧⌘O)")
        .popover(isPresented: $model.showRepoSwitcher, arrowEdge: .bottom) { RepoSwitcherList() }
    }
}

struct WelcomeView: View {
    @Environment(AppModel.self) var model
    var body: some View {
        VStack(spacing: 18) {
            CommittoLogo().frame(width: 64, height: 64)
            Text("Open a repository to get started").font(.title3.weight(.semibold))
            HStack(spacing: 12) {
                WelcomeTile(title: "Open", subtitle: "An existing repository", symbol: "folder") { model.pickFolderAndOpen() }
                WelcomeTile(title: "Clone", subtitle: "From a URL or account", symbol: "square.and.arrow.down") { model.showClone = true }
                WelcomeTile(title: "New", subtitle: "Create and publish a repo", symbol: "plus.square.on.square") { model.showNewRepo = true }
                WelcomeTile(title: "Add Project", subtitle: "Put any folder under git", symbol: "plus.rectangle.on.folder") { model.pickFolderToAdd() }
            }
            if !model.recents.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("RECENT").font(.system(size: 10, weight: .semibold)).foregroundStyle(.tertiary)
                    ForEach(model.recents.prefix(6)) { s in
                        Button { Task { await model.open(s.repo.url) } } label: {
                            HStack { Image(systemName: "shippingbox"); Text(s.repo.name); Spacer(); Text(s.branch).foregroundStyle(.secondary) }
                                .padding(.vertical, 5).padding(.horizontal, 8).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }.frame(width: 420)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct WelcomeTile: View {
    let title: String, subtitle: String, symbol: String, action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: symbol).font(.system(size: 22)).foregroundStyle(Theme.gradient)
                Text(title).font(.callout.weight(.semibold))
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
            }.frame(width: 150, height: 100)
            .background(Color.primary.opacity(hover ? 0.1 : 0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }.buttonStyle(PressableStyle()).onHover { hover = $0 }
    }
}

struct PaletteAction: Identifiable {
    let id = UUID(); let title: String; let symbol: String; var hint: String = ""; var key: String? = nil
    let run: @MainActor (AppModel) -> Void
}

/// ⌘K: one place to do anything. ↑/↓ to move, ↩ to run, Esc to close.
struct CommandPalette: View {
    @Environment(AppModel.self) var model
    @Environment(\.dismiss) var dismiss
    @State private var q = ""
    @State private var highlighted = 0
    @FocusState private var focused: Bool

    var actions: [PaletteAction] {
        var a: [PaletteAction] = Pane.allCases.map { p in PaletteAction(title: "Go to \(p.rawValue)", symbol: p.symbol, hint: "⌘\(String(p.shortcut.character))") { $0.pane = p } }
        a += [
            .init(title: "Fetch", symbol: "arrow.triangle.2.circlepath", hint: "⇧⌘F", key: "fetch") { $0.fetch() },
            .init(title: "Pull", symbol: "arrow.down.to.line", hint: "⇧⌘L", key: "pull") { $0.pull() },
            .init(title: "Pull with rebase", symbol: "arrow.down.to.line.compact", key: "pull") { $0.pull(.rebase) },
            .init(title: "Pull with merge", symbol: "arrow.triangle.merge", key: "pull") { $0.pull(.merge) },
            .init(title: "Push", symbol: "arrow.up.to.line", hint: "⇧⌘P", key: "push") { $0.push() },
            .init(title: "Push to…", symbol: "arrow.up.forward.square", hint: "⌥⇧⌘P", key: "push") { $0.showPushOptions() },
            .init(title: "Push with lease…", symbol: "exclamationmark.arrow.triangle.2.circlepath", key: "push") { $0.showPushOptions(lease: true) },
            .init(title: "Undo last action", symbol: "arrow.uturn.backward", hint: "⌥⌘Z", key: "undo") { $0.undo() },
            .init(title: "Merge…", symbol: "arrow.triangle.merge", key: "merge") { $0.showMerge(afterDismiss: true) },
            .init(title: "Rebase onto…", symbol: "arrow.triangle.capsulepath", key: "merge") { $0.showMerge(mode: .rebase, afterDismiss: true) },
            .init(title: "Scan all files for secrets", symbol: "doc.text.magnifyingglass") { m in m.secretScanRequested = true; m.pane = .security },
            .init(title: "Remove a file from all history…", symbol: "eraser", key: "scrub") { m in m.afterPalette { m.scrubRequest = ScrubRequest() } },
            .init(title: "Stage all changes", symbol: "plus.circle", key: "stage-all") { $0.stageAllWithProgress() },
            .init(title: "Stash changes…", symbol: "tray.and.arrow.down", key: "stash") { $0.showStash = true },
            .init(title: "Stash everything now", symbol: "tray.and.arrow.down.fill", key: "stash") { $0.saveStash() },
            .init(title: "Push several branches…", symbol: "arrow.up.to.line.compact", key: "push-branches") { m in m.afterPalette { m.showPushBranches = true } },
            .init(title: "Clean untracked files…", symbol: "xmark.bin", key: "clean") { m in m.afterPalette { m.showClean = true } },
            .init(title: "Open repository…", symbol: "folder", hint: "⌘O") { $0.pickFolderAndOpen() },
            .init(title: "New window", symbol: "macwindow.badge.plus", hint: "⌘N") { m in m.openNewWindow?(m.current?.url) },
            .init(title: "New tab", symbol: "plus.rectangle.on.rectangle", hint: "⌘T") { m in WindowManager.shared.openTab(m.current?.url) },
            .init(title: "Keyboard shortcuts", symbol: "keyboard", hint: "⌘/") { m in m.afterPalette { m.showShortcuts = true } },
            .init(title: "Switch repository…", symbol: "shippingbox", hint: "⇧⌘O") { $0.showRepoSwitcher = true },
            .init(title: "Clone repository…", symbol: "square.and.arrow.down") { $0.showClone = true },
            .init(title: "New repository…", symbol: "plus.square.on.square", hint: "⇧⌘N") { m in m.afterPalette { m.showNewRepo = true } },
            .init(title: "Fork repository…", symbol: "tuningfork") { $0.forkSheet = .fork },
            .init(title: "Sync with upstream…", symbol: "arrow.triangle.merge", key: "fork-sync") { $0.forkSheet = .sync },
            .init(title: "Add upstream remote…", symbol: "link", key: "fork-upstream") { $0.forkSheet = .addUpstream },
            .init(title: "Add project folder…", symbol: "plus.rectangle.on.folder") { $0.pickFolderToAdd() },
            .init(title: "Fetch all repositories", symbol: "arrow.triangle.2.circlepath.circle", key: "fetch-all") { $0.fetchAll() },
            .init(title: "Refresh", symbol: "arrow.clockwise", hint: "⌘R") { m in Task { await m.refresh() } },
            .init(title: "Open on web", symbol: "safari") { $0.openOnWeb() },
            .init(title: "Open in editor", symbol: "chevron.left.forwardslash.chevron.right") { m in if let u = m.current?.url { m.openEditor(u) } },
            .init(title: "Open in Terminal", symbol: "terminal") { m in if let u = m.current?.url { m.openTerminal(u) } },
            .init(title: "Reveal in Finder", symbol: "folder.badge.gearshape") { m in if let u = m.current?.url { m.reveal(u) } },
        ]
        a += PullStrategy.allCases.filter { $0 != model.pullDefault }.map { s in
            PaletteAction(title: "Set pull default: \(s.title)", symbol: "gearshape", key: "pull-default") { $0.setPullDefault(s) }
        }
        if model.current != nil, let f = model.selectedFile {
            let name = (f as NSString).lastPathComponent
            a.insert(.init(title: "Show history of \(name)", symbol: "clock.arrow.circlepath") { $0.showFileHistory(f, afterDismiss: true) }, at: 0)
            a.insert(.init(title: "Blame \(name)", symbol: "text.line.first.and.arrowtriangle.forward") { $0.showFileHistory(f, tab: .blame, afterDismiss: true) }, at: 1)
            if model.status.changes.first(where: { $0.path == f })?.kind != .untracked {
                a.insert(.init(title: "Rename or move \(name)…", symbol: "pencil.and.list.clipboard", key: "move:\(f)") { m in m.afterPalette { m.fileAction = .move(f) } }, at: 2)
                a.insert(.init(title: "Delete \(name)…", symbol: "trash", key: "delete:\(f)") { m in m.afterPalette { m.fileAction = .delete(f) } }, at: 3)
            }
        }
        for (i, f) in model.conflictedPaths.prefix(20).enumerated() {
            a.insert(.init(title: "Resolve \((f as NSString).lastPathComponent)…", symbol: "arrow.triangle.merge") { $0.openMergeEditor(f, afterDismiss: true) }, at: i)
        }
        for f in model.resolvedConflicts.prefix(20) {
            a.append(.init(title: "Undo resolution of \((f as NSString).lastPathComponent)", symbol: "arrow.uturn.backward", key: "unresolve:\(f)") { $0.undoResolution(f) })
        }
        if let op = model.inProgress {
            a.insert(.init(title: "Continue \(op.title.lowercased())", symbol: "play.fill", key: "op-continue") { $0.continueOperation() }, at: 0)
            a.insert(.init(title: "Abort \(op.title.lowercased())", symbol: "xmark.circle", key: "op-abort") { $0.abortOperation() }, at: 1)
        }
        a += model.branches.filter { !$0.isRemote && !$0.isCurrent }.map { b in
            PaletteAction(title: "Switch to \(b.name)", symbol: "arrow.triangle.branch", key: AppModel.switchKey(.branch(b.name))) { $0.requestSwitch(.branch(b.name)) }
        }
        a += branchAndRemoteActions
        if model.current != nil {
            a.append(.init(title: "Compare branches…", symbol: "arrow.left.arrow.right") { $0.showCompare(afterDismiss: true) })
            if model.gitFlow == nil {
                a.append(.init(title: "Set up git-flow…", symbol: "arrow.triangle.branch") { $0.showGitFlow(.setup, afterDismiss: true) })
            } else {
                for k in GitFlowKind.allCases {
                    a.append(.init(title: "Start \(k.rawValue)…", symbol: "arrow.triangle.branch", key: "gitflow") { $0.showGitFlow(.start(k), afterDismiss: true) })
                }
                if let b = model.currentFlowBranch {
                    a.append(.init(title: "Finish \(b)…", symbol: "flag.checkered", key: "gitflow") { $0.showGitFlow(.finish(b), afterDismiss: true) })
                }
            }
            a.append(.init(title: "Identity & hooks…", symbol: "person.badge.key") { $0.showRepoSetup(afterDismiss: true) })
            for p in model.profiles.profiles where p.id != model.currentProfile?.id {
                a.append(.init(title: "Commit as \(p.label) here (\(p.email))", symbol: "person.crop.circle.badge.checkmark", key: "identity") { $0.applyProfile(p) })
            }
            a.append(.init(title: "Add worktree…", symbol: "square.on.square.badge.person.crop") { m in m.afterPalette { m.showAddWorktree = true } })
            a.append(.init(title: "Apply patch file…", symbol: "doc.badge.plus") { m in m.afterPalette { m.choosePatchFile() } })
            a.append(.init(title: "Apply patch from clipboard", symbol: "doc.on.clipboard") { m in m.afterPalette { m.applyPatchFromClipboard() } })
            if model.bisect == nil {
                a.append(.init(title: "Start bisect…", symbol: "scope") { $0.showBisectStart(afterDismiss: true) })
            } else {
                a.append(.init(title: "End bisect", symbol: "xmark.circle", key: "bisect") { $0.resetBisect() })
            }
            if model.worktrees.contains(where: { $0.prunableReason != nil }) {
                a.append(.init(title: "Prune missing worktrees", symbol: "scissors", key: "worktree-prune") { $0.pruneWorktrees() })
            }
            a += model.branches.filter { !$0.isRemote && !$0.isCurrent }.prefix(20).map { b in
                PaletteAction(title: "Compare \(b.name) with \(model.status.branch)", symbol: "arrow.left.arrow.right") {
                    $0.showCompare(base: $0.status.branch, head: b.name, afterDismiss: true) }
            }
        }
        a += submoduleAndLFSActions
        for st in model.stashes.prefix(10) {
            a.append(PaletteAction(title: "Pop stash “\(st.message)”", symbol: "tray.and.arrow.up.fill", key: model.stashKey(st)) { $0.applyStash(st, pop: true) })
            a.append(PaletteAction(title: "Apply stash “\(st.message)”", symbol: "tray.and.arrow.up", key: model.stashKey(st)) { $0.applyStash(st, pop: false) })
        }
        a += model.recents.map { s in PaletteAction(title: "Open \(s.repo.name)", symbol: "shippingbox") { m in Task { await m.open(s.repo.url) } } }
        a += registryActions   // generated from ActionRegistry (SPEC §11.1); hand-built entries above win
        return q.isEmpty ? a : a.filter { $0.title.localizedCaseInsensitiveContains(q) || fuzzy(q, $0.title) }
    }
    func fuzzy(_ needle: String, _ hay: String) -> Bool {
        var it = hay.lowercased().makeIterator()
        return needle.lowercased().allSatisfy { ch in while let c = it.next() { if c == ch { return true } }; return false }
    }

    var body: some View {
        let list = Array(actions.prefix(40))
        VStack(spacing: 0) {
            HStack { Image(systemName: "command").foregroundStyle(Theme.gradient)
                TextField("Type a command…", text: $q).textFieldStyle(.plain).font(.title3).focused($focused)
                    .onSubmit { run(list[safe: highlighted]) }
                    .onKeyPress(.downArrow) { highlighted = min(highlighted + 1, max(list.count - 1, 0)); return .handled }
                    .onKeyPress(.upArrow) { highlighted = max(highlighted - 1, 0); return .handled }
                    .onKeyPress(.escape) { dismiss(); return .handled }
            }.padding(14)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 1) {
                        if list.isEmpty { Text("No matching command").foregroundStyle(.secondary).padding(24) }
                        ForEach(Array(list.enumerated()), id: \.element.id) { i, a in
                            let running = a.key.map { model.ops.isRunning($0) } ?? false
                            Button { run(a) } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: a.symbol).frame(width: 18).foregroundStyle(Theme.accent)
                                    Text(a.title)
                                    Spacer()
                                    if running { ProgressView().controlSize(.mini); Text("Running").font(.caption).foregroundStyle(.secondary) }
                                    else if !a.hint.isEmpty { Text(a.hint).font(.caption.monospaced()).foregroundStyle(.tertiary) }
                                }
                                .padding(.horizontal, 10).padding(.vertical, 7)
                                .background(i == highlighted ? Theme.accent.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 7))
                                .contentShape(Rectangle())
                            }.buttonStyle(.plain).disabled(running).id(i)
                            .onHover { if $0 { highlighted = i } }
                        }
                    }.padding(6)
                }
                .onChange(of: highlighted) { _, h in proxy.scrollTo(h) }
            }
        }
        .frame(width: 560, height: 420)
        .onAppear { focused = true }
        .onChange(of: q) { _, _ in highlighted = 0 }
    }
    func run(_ a: PaletteAction?) { guard let a else { return }; dismiss(); a.run(model) }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}
