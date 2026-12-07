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
    var rows: [GraphRow] = []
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
    /// True from opening a repository until its status and history are in: panes show a loading state, not "empty".
    var loading = false
    /// A background refresh is running (shown as a quiet indicator, never blocks input).
    var refreshing = false
    var lastFetch: Date?
    /// Bumped after every status read, so views showing a diff can reload even when the file list looks the same.
    var statusVersion = 0
    var showPalette = false
    var showClone = false
    var showRepoSwitcher = false
    /// Folder waiting to be set up as a repository (Add Project sheet).
    var addProject: IdentifiableURL?
    var accounts: [Account] = AccountStore.shared.all()
    var registry = AgentRegistry()
    var selectedAgentID: String = UserDefaults.standard.string(forKey: "agentID") ?? "claude-code" { didSet { UserDefaults.standard.set(selectedAgentID, forKey: "agentID") } }
    var openMainWindow: (() -> Void)?
    var closePopover: (() -> Void)?
    var search = ""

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
        let repos = Array(RepoStore.shared.all().prefix(12))
        // Summaries run git per repo; do them concurrently instead of one after another.
        recents = await withTaskGroup(of: (Int, RepoSummary?).self) { g in
            for (i, r) in repos.enumerated() { g.addTask { (i, await RepoStore.shared.summary(r)) } }
            var out: [(Int, RepoSummary)] = []
            for await (i, s) in g { if let s { out.append((i, s)) } }
            return out.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    func open(_ url: URL, show: Bool = false) async {
        guard GitRepository.isRepository(url) else { addProject = IdentifiableURL(url: url); if show { openMainWindow?(); closePopover?() }; return }
        RepoStore.shared.touch(url)
        if current?.url != url {
            current = GitRepository(url: url)
            status = RepoStatus(); rows = []; branches = []; stashes = []; tags = []; worktrees = []; reflog = []; lens = []; inProgress = nil
            signatures = [:]; lastFetch = nil; loading = true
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
        let (s, b, o) = await (st, br, op)
        guard current?.url == r.url else { return }
        if let s { status = s }
        branches = b ?? branches; inProgress = o
        statusVersion &+= 1

        async let log = try? r.log(limit: 400)
        async let sh = try? r.stashes()
        async let tg = try? r.tags()
        async let wt = try? r.worktrees()
        async let rl = try? r.reflog()
        let (l, s2, t, w, rf) = await (log, sh, tg, wt, rl)
        guard current?.url == r.url else { return }
        // Graph layout walks every row; do it off the main actor.
        let commits = l ?? []
        rows = await Task.detached(priority: .userInitiated) { CommitGraph.layout(commits) }.value
        stashes = s2 ?? []; tags = t ?? []; worktrees = w ?? []; reflog = rf ?? []
        loading = false

        let scanned = await AgentLens.scan(r)
        guard current?.url == r.url else { return }
        lens = scanned
        await loadSignatures(r)
    }

    func loadSignatures(_ r: GitRepository) async {
        let todo = rows.prefix(100).map(\.commit.hash).filter { signatures[$0] == nil }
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
    func pull() {
        let behind = status.behind
        perform("Pulling", key: "pull", success: behind > 0 ? "Pulled \(behind) commit\(behind == 1 ? "" : "s")" : "Up to date", cancellable: true) { try await $0.pull() }
    }
    func pullRebase() { perform("Pulling with rebase", key: "pull", success: "Pulled and rebased", cancellable: true) { try await $0.pull(rebase: true) } }
    func push() {
        let ahead = status.ahead, publish = status.upstream == nil, branch = status.branch
        perform(publish ? "Publishing \(branch)" : "Pushing", key: "push",
                success: publish ? "Published \(branch)" : "Pushed \(ahead) commit\(ahead == 1 ? "" : "s")", cancellable: true) { r in
            try await r.push(setUpstream: publish)
        }
    }
    func undo() { perform("Undoing", key: "undo", success: "Undid the last change to history") { try await $0.undoLast() } }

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
        perform("Continuing \(op.title.lowercased())", key: "op-continue", success: "\(op.title) finished") { try await $0.continueOperation(op) }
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
            var notes: [String] = []
            for try await event in Clone.run(remote, into: dest, options: options) {
                switch event {
                case .progress(let line):
                    if let p = GitProgress.parse(line) { a.progress = p.fraction; a.detail = p.phase } else { a.detail = String(line.prefix(80)) }
                case .lfsDetected(let installed):
                    if !installed && options.lfs != .onDemand { notes.append("This repository uses Git LFS but git-lfs isn't installed, so large files stay as small pointer files. Install it with `brew install git-lfs`.") }
                case .submodule(let r): a.detail = "Submodule \(r.path)"; if let e = r.error { notes.append("Submodule \(r.path) failed: \(e)") }
                case .finished: a.progress = 1
                }
            }
            for n in notes { self?.ops.post(Notice(kind: .info, title: n)) }
            await self?.open(dest, show: true)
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

struct IdentifiableURL: Identifiable, Equatable { let url: URL; var id: String { url.path } }
