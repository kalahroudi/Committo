import SwiftUI
import AppKit
import CommittoCore

enum Pane: String, CaseIterable, Identifiable {
    case changes = "Changes", history = "History", branches = "Branches", lens = "Agent Lens", pulls = "Pull Requests"
    case security = "Security", ci = "CI Runners", insights = "Insights", reflog = "Time Machine"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .changes: "square.and.pencil"; case .history: "point.topleft.down.curvedto.point.bottomright.up"; case .branches: "arrow.triangle.branch"
        case .lens: "eye.circle"; case .pulls: "arrow.triangle.pull"; case .security: "lock.shield"; case .ci: "gearshape.2"
        case .insights: "chart.bar.xaxis"; case .reflog: "clock.arrow.circlepath"
        }
    }
    /// ⌘1…⌘9, in sidebar order.
    var shortcut: KeyEquivalent { KeyEquivalent(Character(String((Pane.allCases.firstIndex(of: self) ?? 0) + 1))) }
}

@MainActor @Observable
final class AppModel {
    static let shared = AppModel()

    let ops = OperationCenter()
    var recents: [RepoSummary] = []
    var current: GitRepository?
    var status = RepoStatus()
    /// History rows, filters and paging for the current repository.
    let history = HistoryStore()
    var branches: [Branch] = []
    var stashes: [Stash] = []
    var tags: [Tag] = []
    var worktrees: [Worktree] = []
    var lens: [AgentWorkItem] = []
    var reflog: [ReflogEntry] = []
    var inProgress: OperationInProgress?
    /// Verification results for the newest commits of the current repo (signed commits cost a verifier process each).
    var signatures: [String: SignatureInfo] = [:]
    var pane: Pane = .changes
    /// The agent console: one run at a time, shared by the Agent Lens pane and "Issue to agent".
    let agentRun = AgentRunModel()
    /// True from opening a repository until its status and history are in: panes show a loading state, not "empty".
    var loading = false
    /// A background refresh is running (shown as a quiet indicator, never blocks input).
    var refreshing = false
    var lastFetch: Date?
    /// Bumped after every status read, so views showing a diff can reload even when the file list looks the same.
    var statusVersion = 0
    /// Bumped on memory pressure, so views holding their own caches (file history) can drop them.
    var memoryPressureCount = 0
    var showPalette = false
    var registryForm: PaletteEntry?
    var showClone = false
    /// New repository wizard (SPEC §6).
    var showNewRepo = false
    var showStash = false
    var stashPreselect = Set<String>()
    /// Repository tool sheets (add / remove submodule, orphan branch, maintenance, sparse checkout, LFS clean-up).
    var repoTool: RepoToolSheet?
    /// Last result of each maintenance task in the open repository.
    var maintenanceReports: [MaintenanceTask: MaintenanceReport] = [:]
    var showRepoSwitcher = false
    /// Folder waiting to be set up as a repository (Add Project sheet).
    var addProject: IdentifiableURL?
    /// File history / blame sheet (see `showFileHistory`).
    var fileHistory: FileHistoryTarget?
    /// The file selected in Changes, offered by ⌘K ("Show history of…", "Blame…").
    var selectedFile: String?
    var accounts: [Account] = AccountStore.shared.all()
    /// Set by the popover's counters; the pull request pane takes it and clears it.
    var requestedPullMode: PRIssueMode?
    /// Set from the ambient CI status; the CI pane takes it and clears it.
    var requestedCIRun: CIActivity?
    /// The CI pane's state, kept here so a run and its output survive switching panes.
    let ci = CIModel()
    var registry = AgentRegistry()
    var selectedAgentID: String = UserDefaults.standard.string(forKey: "agentID") ?? "claude-code" { didSet { UserDefaults.standard.set(selectedAgentID, forKey: "agentID") } }
    var openMainWindow: (() -> Void)?
    /// Opens a repository in a window of its own (set by `WindowManager`).
    var openNewWindow: ((URL?) -> Void)?
    /// Switcher layout: pinned, groups, recent (`RepoSection`); `recents` holds a summary for every listed repository.
    var repoSections: [RepoSection] = []
    /// Keyboard shortcut reference (⌘/).
    var showShortcuts = false
    var closePopover: (() -> Void)?
    var search = ""
    /// Fork, add-upstream or sync-with-upstream sheet (`AppModel+Fork.swift`).
    var forkSheet: ForkSheetMode?
    /// Built-in 3-way merge editor (`Views/Merge/MergeEditor.swift`).
    var mergeEditor: MergeTarget?
    /// Merge preview sheet (`Views/Merge/MergeSheet.swift`).
    var mergeRequest: MergeRequest?
    /// Branch comparison sheet (`Views/Sheets/CompareSheet.swift`).
    var compareRequest: CompareRequest?
    /// Range-diff sheet and remove-from-history sheet (`Views/Sheets/HistoryToolsViews.swift`).
    var rangeDiffRequest: RangeDiffRequest?
    var scrubRequest: ScrubRequest?
    /// ⌘K or the Security header asked for a whole-tree secret scan; the Security pane takes it.
    var secretScanRequested = false
    /// Branch dropped onto another in Branches: the merge / rebase choices.
    var branchDrop: BranchDropRequest?
    /// Right-click branch menu (`Views/Changes/BranchMenu.swift`): naming sheet, delete and reset confirmations, PR head.
    var branchPrompt: BranchPrompt?
    var branchToDelete: Branch?
    var tagsToDelete: [Tag] = []
    var remoteTagToDelete: RemoteTag?
    var resetRequest: ResetRequest?
    var requestedPRHead: String?
    /// A commit message prepared by an operation (squash); the commit box takes it once.
    var preparedMessage: String?
    /// Paths resolved during the current operation that "Undo resolution" can put back into conflict.
    var resolvedConflicts: [String] = []
    /// Working-copy extras (`AppModel+WorkingCopy.swift`): clean sheet, rename/move/delete, restore from a commit, multi-pick.
    var showClean = false
    var showPushBranches = false
    var fileAction: FileActionTarget?
    var restoreFile: RestoreFileTarget?
    var multiPick: MultiPickRequest?
    /// Remotes of the current repository (`AppModel+Branches.swift`).
    var remotes: [Remote] = []
    /// Set while HEAD is detached: drives the detached-HEAD banner.
    var detached: DetachedHead?
    /// Switch sheet for a dirty working copy (carry / stash / discard).
    var switchRequest: SwitchRequest?
    /// New-tag / move-tag sheet.
    var tagSheet: TagSheetRequest?
    /// Tags timeline and release draft.
    var showReleases = false
    /// Branch cleanup (SPEC §7.12): the last plan, the sheet, restack sheet and the 30-day deletion log.
    var cleanupPlan: BranchCleanupPlan?
    var showCleanup = false
    var restackRequest: RestackRequest?
    var deletedBranches: [DeletionLogEntry] = []
    var pendingRestack: RestackPlan?
    /// Add / edit remote sheet.
    var remoteSheet: RemoteSheetRequest?
    /// The detached-HEAD banner's "Save to branch" name prompt (also opened from ⌘K).
    var namingDetached = false
    /// Fixup / squash target handed from History to the commit composer (`Views/Changes/CommitComposer.swift`).
    var composerTarget: ComposerTarget?
    /// Top-level submodules of the current repository (`AppModel+SubmodulesLFS.swift`).
    var submodules: [Submodule] = []
    /// git-flow settings of the current repository; nil when it isn't set up.
    var gitFlow: GitFlowConfig?
    var gitFlowSheet: GitFlowSheetRequest?
    /// Who commits here and where it comes from; hooks git would run. Loaded with the slower data on refresh.
    var identity: RepoIdentity?
    var hooksInfo: HooksInfo?
    /// Saved identity profiles (Settings → Identities), applied per repository.
    var profiles = IdentityProfiles(data: UserDefaults.standard.data(forKey: "identityProfiles")) {
        didSet { UserDefaults.standard.set(profiles.encoded(), forKey: "identityProfiles") }
    }
    /// Shows the Identity & Hooks sheet for the current repository.
    var showRepoSetup = false
    /// A running `git bisect`, read on every refresh (it decides the banner).
    var bisect: BisectState?
    var showAddWorktree = false
    var patchRequest: PatchRequest?
    var bisectStart: BisectStartRequest?
    /// Git LFS patterns, files and setup; nil until read.
    var lfs: LFSOverview?
    /// Locks from the LFS server, loaded on request (a network call); nil until loaded.
    var lfsLocks: [LFSLock]?
    /// Track-pattern sheet (Branches › Git LFS, ⌘K).
    var lfsTrackRequest: LFSTrackRequest?

    private var refreshTask: Task<Void, Never>?
    private var refreshAgain = false
    private var autoFetch: Task<Void, Never>?

    var agent: AgentBackend? { registry.backend(id: selectedAgentID).flatMap { $0.isAvailable ? $0 : nil } ?? registry.preferred }
    /// Kept for views that show a single busy indicator (menu-bar popover).
    var busy: Bool { ops.isBusy }
    var busyLabel: String { ops.current?.title ?? "" }

    func bootstrap() async {
        // Directory walk is blocking file I/O; keep it off the main actor.
        await Task.detached(priority: .utility) { _ = RepoStore.shared.discover() }.value
        await refreshRecents()
        if current == nil, let first = recents.first { await open(first.repo.url) }
        startAutoFetch()
    }

    func refreshRecents() async {
        let sections = RepoStore.shared.sections()
        let repos = sections.flatMap(\.repos)
        // Summaries run git per repo; do them concurrently instead of one after another.
        recents = await withTaskGroup(of: (Int, RepoSummary?).self) { g in
            for (i, r) in repos.enumerated() { g.addTask { (i, await RepoStore.shared.summary(r)) } }
            var out: [(Int, RepoSummary)] = []
            for await (i, s) in g { if let s { out.append((i, s)) } }
            return out.sorted { $0.0 < $1.0 }.map(\.1)
        }
        repoSections = sections
    }

    /// Stops background work owned by this model (a closed secondary window).
    func shutdown() {
        autoFetch?.cancel(); autoFetch = nil
        refreshTask?.cancel()
    }

    func open(_ url: URL, show: Bool = false) async {
        guard GitRepository.isRepository(url) else { addProject = IdentifiableURL(url: url); if show { openMainWindow?(); closePopover?() }; return }
        RepoStore.shared.touch(url)
        if current?.url != url {
            current = GitRepository(url: url)
            history.reset(for: current)
            status = RepoStatus(); branches = []; stashes = []; tags = []; worktrees = []; reflog = []; lens = []; inProgress = nil
            remotes = []; detached = nil; submodules = []; lfs = nil; lfsLocks = nil; gitFlow = nil; maintenanceReports = [:]; identity = nil; hooksInfo = nil; bisect = nil
            signatures = [:]; lastFetch = nil; loading = true; fileHistory = nil; selectedFile = nil
        }
        if show { openMainWindow?(); closePopover?() }
        await refresh()
    }

    /// Coalesced refresh: a request while one runs schedules exactly one more pass afterwards.
    /// Fast data (status, branches, in-progress state) lands first so the window is usable at once.
    func refresh() async {
        if let running = refreshTask { refreshAgain = true; await running.value; return }
        let task = Task { [weak self] in
            guard let self else { return }
            repeat {
                self.refreshAgain = false
                await self.refreshOnce()
            } while self.refreshAgain
            self.refreshTask = nil
        }
        refreshTask = task
        await task.value
    }

    private func refreshOnce() async {
        guard let r = current else { loading = false; return }
        refreshing = true
        defer { refreshing = false }
        async let st = try? r.status()
        async let br = try? r.branches()
        async let op = r.operationInProgress()
        async let bs = r.bisectState()
        let (s, b, o, bisecting) = await (st, br, op, bs)
        guard current?.url == r.url else { return }
        if let s { status = s }
        branches = b ?? branches; inProgress = o; bisect = bisecting
        resolvedConflicts = o == nil ? [] : await r.undoableResolutions()
        statusVersion &+= 1
        // A remembered History scope whose branch is gone (deleted, renamed) falls back to all branches.
        if b != nil { history.dropMissingRef(knownRefs: Set(branches.map(\.name))) }

        async let log: Void = history.refresh()
        async let sh = try? r.stashes()
        async let tg = try? r.tags()
        async let wt = try? r.worktrees()
        async let rl = try? r.reflog()
        async let rm = try? r.remoteList()
        async let dh = r.detachedHead()
        async let sm = try? r.submoduleList()
        async let lf = r.lfsOverview()
        async let gf = r.gitFlowConfig()
        async let idn = r.identity()
        async let hk = try? r.hooks()
        let (_, s2, t, w, rf) = await (log, sh, tg, wt, rl)
        let (rms, det, sms, lfo) = await (rm, dh, sm, lf)
        let (ident, hooks) = await (idn, hk)
        guard current?.url == r.url else { return }
        stashes = s2 ?? []; tags = t ?? []; worktrees = w ?? []; reflog = rf ?? []
        remotes = rms ?? []; detached = det; submodules = sms ?? []; lfs = lfo
        identity = ident; hooksInfo = hooks; gitFlow = await gf
        loading = false

        let scanned = await AgentLens.scan(r)
        guard current?.url == r.url else { return }
        lens = scanned
        await loadSignatures(r)
    }

    /// Drops what can be read again. User state (selections, drafts, merge choices, console output) stays.
    func releaseMemory() {
        history.releaseMemory()
        // Keep the newest commits' badges, which `loadSignatures` would ask for at once; other rows lose theirs.
        let shown = Set(history.rows.prefix(100).map(\.commit.hash))
        signatures = signatures.filter { shown.contains($0.key) }
        memoryPressureCount &+= 1
    }

    func loadSignatures(_ r: GitRepository) async {
        let todo = history.rows.prefix(100).map(\.commit.hash).filter { signatures[$0] == nil }
        guard !todo.isEmpty, let got = try? await r.signatures(for: todo), current?.url == r.url else { return }
        signatures.merge(got) { _, new in new }
    }

    /// Runs a repository action with tracked state, queueing and error reporting, then refreshes.
    /// `key` defaults to the label, so the same button can't start the same work twice.
    @discardableResult
    func perform(_ label: String, key: String? = nil, success: String? = nil, cancellable: Bool = false,
                 onSuccess: (@MainActor () -> Void)? = nil, _ work: @escaping (GitRepository) async throws -> Void) -> Activity? {
        guard let r = current else { return nil }
        return ops.run(key ?? label, label, cancellable: cancellable, success: success, onSuccess: onSuccess,
                       onFinish: { [weak self] in await self?.refresh(); await self?.refreshRecents() }) { _ in try await work(r) }
    }

    // MARK: Sync

    func fetch() {
        perform("Fetching", key: "fetch", success: "Fetched", cancellable: true) { try await $0.fetch() }
        lastFetch = Date()
    }
    /// The open repository's pull default (`pull.rebase` / `pull.ff`), read by the pull menu.
    var pullDefault: PullStrategy = .fastForwardOnly
    /// Push options sheet (⌥-click Push, the chevron, ⌘K "Push to…", or a lease offer).
    var pushRequest: PushRequest?

    func loadPullDefault() async {
        guard let r = current else { return }
        let d = await r.pullDefault()
        if current?.url == r.url { pullDefault = d }
    }
    func setPullDefault(_ s: PullStrategy) {
        perform("Setting pull default", key: "pull-default", success: "Pull now uses \(s.title.lowercased()) in this repository",
                onSuccess: { [weak self] in self?.pullDefault = s }) { try await $0.setPullDefault(s) }
    }

    /// Pull with `strategy`, or the repository default when nil.
    func pull(_ strategy: PullStrategy? = nil) {
        let behind = status.behind
        let how = strategy.map { switch $0 { case .rebase: " with rebase"; case .merge: " with merge"; case .fastForwardOnly: " (fast-forward only)" } } ?? ""
        perform("Pulling\(how)", key: "pull", success: behind > 0 ? "Pulled \(behind) commit\(behind == 1 ? "" : "s")" : "Up to date", cancellable: true) {
            try await $0.pull(strategy: strategy)
        }
    }
    func pullRebase() { pull(.rebase) }

    /// Plain push to where git would push (push remote / upstream). New branches are published with an upstream.
    /// When git refuses, the notice says why: rewritten history gets a "Push with lease…" button, new remote work gets pull buttons.
    func push() {
        let ahead = status.ahead, publish = status.upstream == nil, branch = status.branch
        perform(publish ? "Publishing \(branch)" : "Pushing", key: "push",
                success: publish ? "Published \(branch)" : "Pushed \(ahead) commit\(ahead == 1 ? "" : "s")", cancellable: true) { [weak self] r in
            let target = try await r.pushTarget()
            do { try await r.push(remote: target.remote, branch: target.branch, setUpstream: publish) }
            catch let e as ShellError where e.result.stderr.contains("[rejected]") && !e.result.stderr.contains("stale info") {
                guard let self else { throw e }
                throw await self.explainRejectedPush(r, target: target, error: e)
            }
        }
    }

    /// Push with explicit options from the push sheet. `leaseOn` non-nil = force-with-lease on that SHA ("" = must not exist).
    func push(remote: String, branch: String, setUpstream: Bool, tags: Bool, leaseOn: String?, skipHooks: Bool = false, plainForce: Bool = false) {
        let dest = "\(remote)/\(branch)"
        let patterns = cleanupPolicy.protectedPatterns
        perform(plainForce ? "Force pushing to \(dest)" : leaseOn == nil ? "Pushing to \(dest)" : "Pushing to \(dest) with lease", key: "push", cancellable: true) { [weak self] r in
            let backup = try await r.push(remote: remote, branch: branch, setUpstream: setUpstream, tags: tags, leaseOn: leaseOn, skipHooks: skipHooks,
                                         plainForce: plainForce, protectedPatterns: patterns)
            await MainActor.run {
                self?.ops.post(Notice(kind: .success, title: plainForce ? "Replaced \(dest) (forced)" : leaseOn == nil ? "Pushed to \(dest)" : "Replaced \(dest) (with lease)",
                                      details: backup.map { "The previous remote tip is kept as \($0) (Time Machine can restore it)." }))
            }
        }
    }

    func showPushOptions(lease: Bool = false, remote: String? = nil, branch: String? = nil, expected: String? = nil) {
        pushRequest = PushRequest(remote: remote, branch: branch, lease: lease, expected: expected)
    }

    private func explainRejectedPush(_ r: GitRepository, target: (remote: String, branch: String), error: ShellError) async -> Error {
        let diag: PushRejection?
        do { diag = try await r.diagnoseRejectedPush(remote: target.remote, remoteBranch: target.branch) } catch { return error }
        let dest = "\(target.remote)/\(target.branch)", raw = error.errorDescription ?? ""
        switch diag {
        case .rewritten(let expected, let lost):
            return NoticeError(notice: Notice(kind: .error, title: "\(dest) still has the history you rewrote",
                suggestion: "Pushing with lease replaces \(lost) commit\(lost == 1 ? "" : "s") on the remote. You'll see them before anything is pushed, and a backup is kept.",
                details: raw, actions: [NoticeAction(title: "Push with lease…") { [weak self] in
                    self?.showPushOptions(lease: true, remote: target.remote, branch: target.branch, expected: expected) }]))
        case .remoteAhead(let n):
            return NoticeError(notice: Notice(kind: .error, title: "\(dest) has \(n) commit\(n == 1 ? "" : "s") you don't have",
                suggestion: "Pull them in first, then push again.", details: raw,
                actions: [NoticeAction(title: "Pull with rebase") { [weak self] in self?.pull(.rebase) },
                          NoticeAction(title: "Pull with merge") { [weak self] in self?.pull(.merge) }]))
        case nil:
            return error
        }
    }

    /// After history was rewritten (interactive rebase, continued rebase): if those commits were already pushed, offer a
    /// lease push on the remote SHA seen before the rewrite (`expected`), or the last fetched one.
    func offerLeasePushIfRewritten(_ r: GitRepository, expected: String? = nil, title: String, details: String? = nil, extraActions: [NoticeAction] = []) async {
        guard let target = try? await r.pushTarget(), await r.upstream() != nil,
              let p = try? await r.pushPreview(remote: target.remote, remoteBranch: target.branch, expectedRemote: expected, fetch: false),
              p.needsForce, let tip = p.remoteHead else { return }
        let n = p.lost.count
        ops.post(Notice(kind: .info, title: title,
                        suggestion: "These commits were already on \(target.remote)/\(target.branch). Push with lease to replace the \(n) old commit\(n == 1 ? "" : "s") there.",
                        details: details, actions: [NoticeAction(title: "Push with lease…") { [weak self] in
                            self?.showPushOptions(lease: true, remote: target.remote, branch: target.branch, expected: tip) }] + extraActions))
    }
    func undo() { undo(steps: 1) }

    func fetchAll() {
        let repos = recents.map(\.repo)
        ops.run("fetch-all", "Fetching \(repos.count) repositories", serial: false, cancellable: true, success: "Fetched all repositories",
                onFinish: { [weak self] in await self?.refreshRecents() }) { a in
            for (i, r) in repos.enumerated() {
                try Task.checkCancellation()
                a.detail = r.name; a.progress = Double(i) / Double(max(repos.count, 1))
                try? await r.fetch()
            }
        }
    }

    /// Quiet background fetch for the open repository (every 10 minutes by default), skipped while anything else runs.
    func startAutoFetch() {
        autoFetch?.cancel()
        autoFetch = Task { [weak self] in
            while !Task.isCancelled {
                let minutes = max(UserDefaults.standard.integer(forKey: "autoFetchMinutes"), 0)
                try? await Task.sleep(for: .seconds(Double(minutes == 0 ? 10 : minutes) * 60))
                guard let self, UserDefaults.standard.object(forKey: "autoFetchMinutes") as? Int != -1,
                      !self.ops.isBusy, let r = self.current else { continue }
                self.ops.run("autofetch", "Checking for new commits", quiet: true,
                             onFinish: { [weak self] in await self?.refresh() }) { _ in try await r.fetch() }
                self.lastFetch = Date()
            }
        }
    }

    // MARK: Conflicts and in-progress operations

    func continueOperation() {
        guard let op = inProgress else { return }
        perform("Continuing \(op.title.lowercased())", key: "op-continue", success: op == .rebase ? nil : "\(op.title) finished") { [weak self] r in
            try await r.continueOperation(op)
            guard op == .rebase, let self else { return }
            if await r.operationInProgress() == nil, await r.pendingRestack() != nil { await self.resumeRestack(r); return }
            if await r.operationInProgress() == nil {
                await self.offerLeasePushIfRewritten(r, title: "Rebase finished")
                if !self.ops.notices.contains(where: { $0.title == "Rebase finished" }) { self.ops.post(Notice(kind: .success, title: "Rebase finished")) }
            }
        }
    }
    func skipOperation() {
        guard let op = inProgress else { return }
        perform("Skipping commit", key: "op-skip") { try await $0.skipOperation(op) }
    }
    func abortOperation() {
        guard let op = inProgress else { return }
        perform("Aborting \(op.title.lowercased())", key: "op-abort", success: "\(op.title) aborted; nothing changed") { try await $0.abortOperation(op) }
    }

    // MARK: Large changes

    /// Stage everything through the engine, with live "n of total" progress.
    func stageAllWithProgress() {
        guard let r = current else { return }
        ops.run("stage-all", "Staging all changes", cancellable: true,
                onFinish: { [weak self] in await self?.refresh() }) { a in
            for try await e in Engine.stage(r) {
                switch e {
                case .listing: a.detail = "Finding changes…"
                case .started(let total): a.detail = "0 of \(total.formatted())"; a.progress = total > 0 ? 0 : nil
                case .progress(let done, let total): a.detail = "\(done.formatted()) of \(total.formatted()) files"; a.progress = Double(done) / Double(max(total, 1))
                case .done: a.progress = 1
                }
            }
        }
    }

    // MARK: External tools

    func reveal(_ url: URL) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
    func openTerminal(_ url: URL) { NSWorkspace.shared.open([url], withApplicationAt: URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app"), configuration: NSWorkspace.OpenConfiguration()) }
    func openEditor(_ url: URL) {
        Task { if let code = Shell.which("code") ?? Shell.which("cursor") { _ = try? await Shell.run(code, [url.path]) } else { NSWorkspace.shared.open(url) } }
    }
    func openOnWeb() {
        Task { guard let r = current, var u = await r.remoteURL() else { return }
            u = u.replacingOccurrences(of: "git@github.com:", with: "https://github.com/").replacingOccurrences(of: "git@gitlab.com:", with: "https://gitlab.com/").replacingOccurrences(of: ".git", with: "")
            if let url = URL(string: u) { NSWorkspace.shared.open(url) } }
    }
    func pickFolderAndOpen() {
        let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = false
        p.message = "Choose a repository, or any project folder to put under git"; p.prompt = "Open"
        if p.runModal() == .OK, let u = p.url { Task { await open(u, show: true) } }
    }
    func pickFolderToAdd() {
        let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true
        p.message = "Choose the project folder to put under git"; p.prompt = "Add"
        if p.runModal() == .OK, let u = p.url {
            if GitRepository.isRepository(u) { Task { await open(u, show: true) } } else { addProject = IdentifiableURL(url: u); openMainWindow?() }
        }
    }

    func clone(_ remote: String, to parent: URL, options: CloneOptions = CloneOptions()) {
        let name = remote.split(separator: "/").last.map { String($0).replacingOccurrences(of: ".git", with: "") } ?? "repo"
        let dest = parent.appendingPathComponent(name)
        ops.run("clone:\(remote)", "Cloning \(name)", serial: false, cancellable: true, success: "Cloned \(name)") { [weak self] a in
            var notes: [String] = [], failed: [String] = [], lfsInstalled: Bool?
            for try await event in Clone.run(remote, into: dest, options: options) {
                switch event {
                case .progress(let line):
                    if let p = GitProgress.parse(line) { a.progress = p.fraction; a.detail = p.phase } else { a.detail = String(line.prefix(80)) }
                case .lfsDetected(let installed): lfsInstalled = installed
                case .submodule(let r): a.detail = "Submodule \(r.path)"; if let e = r.error { notes.append("Submodule \(r.path) failed: \(e)") }
                case .finished(let f): a.progress = 1; failed = f
                }
            }
            await self?.open(dest, show: true)
            for n in notes { self?.ops.post(Notice(kind: .info, title: n)) }
            if !failed.isEmpty {
                let paths = failed, opts = options
                self?.ops.post(Notice(kind: .info, title: "\(paths.count) submodule\(paths.count == 1 ? "" : "s") failed to initialise",
                                      actions: [NoticeAction(title: "Retry Failed") { [weak self] in self?.retrySubmodules(paths, in: dest, options: opts) }]))
            }
            if let lfsInstalled { await self?.offerLFSAfterClone(GitRepository(url: dest), installed: lfsInstalled, mode: options.lfs) }
        }
    }

    func retrySubmodules(_ paths: [String], in dest: URL, options: CloneOptions) {
        ops.run("clone-retry:\(dest.path)", "Retrying submodules", cancellable: true, onFinish: { [weak self] in await self?.refresh() }) { [weak self] _ in
            let bad = await Clone.retrySubmodules(paths, in: GitRepository(url: dest), options: options).filter { !$0.ok }
            for r in bad { self?.ops.post(Notice(kind: .info, title: "Submodule \(r.path) failed again", details: r.error)) }
            if bad.isEmpty { self?.ops.post(Notice(kind: .success, title: "Submodules initialised")) }
        }
    }

    /// Shows a failure from work that doesn't go through `ops.run` (e.g. view-local loads).
    func report(_ error: Error) {
        guard !(error is CancellationError) else { return }
        let e = GitErrorExplainer.explain(error)
        ops.post(Notice(kind: .error, title: e.title, suggestion: e.suggestion, details: e.details))
    }

    func copyToPasteboard(_ s: String) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(s, forType: .string) }
}

/// Prefill for the push options sheet.
struct PushRequest: Identifiable {
    let id = UUID()
    var remote: String?
    var branch: String?
    var lease = false
    /// Remote SHA the lease must match (e.g. seen before a rebase). Nil = the tip fetched when the sheet opens.
    var expected: String?
}

struct IdentifiableURL: Identifiable, Equatable { let url: URL; var id: String { url.path } }
