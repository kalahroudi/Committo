import Foundation

/// One CI run for the ambient status (SPEC §7.9): the popover's "Live now" card, the sidebar footer and the menu-bar icon.
public struct CIActivity: Identifiable, Hashable, Sendable {
    public var id: String
    public var repoPath: String
    public var title: String
    public var ref: String
    /// Where it runs: "This Mac", a LAN runner's name, "GitHub Actions" or "GitLab CI".
    public var runner: String
    public var state: CIState
    /// Start of a run this app launched; last update of a hosted one.
    public var date: Date
    /// The provider's run id; nil for runs this app launched.
    public var hostedRunID: String?
    public var repoName: String { URL(fileURLWithPath: repoPath).lastPathComponent }
    public init(id: String, repoPath: String, title: String, ref: String, runner: String, state: CIState, date: Date = Date(), hostedRunID: String? = nil) {
        self.id = id; self.repoPath = repoPath; self.title = title; self.ref = ref; self.runner = runner
        self.state = state; self.date = date; self.hostedRunID = hostedRunID
    }
}

/// The runs this process launched with act or on a LAN runner. The runners report here, so the CI pane,
/// the pull request card, the new-repo wizard and the MCP `ci_run` tool all show up without doing anything.
public final class CIRunMonitor: Sendable {
    public static let shared = CIRunMonitor()
    private let runs = Locked<[CIActivity]>([])
    private let observer = Locked<(@Sendable () -> Void)?>(nil)
    public init() {}

    public var all: [CIActivity] { runs.value }
    public func observe(_ change: (@Sendable () -> Void)?) { observer.withLock { $0 = change } }

    public func add(_ run: CIActivity) {
        runs.withLock { list in
            list.append(run)
            // Keep every active run and the newest finished ones.
            while list.count > 30, let i = list.firstIndex(where: { !$0.state.isActive }) { list.remove(at: i) }
        }
        observer.value?()
    }
    public func finish(_ id: String, _ state: CIState) {
        runs.withLock { list in if let i = list.firstIndex(where: { $0.id == id }) { list[i].state = state } }
        observer.value?()
    }

    /// Records the start of a run; returns the id to finish it with.
    func begin(_ req: CIRunRequest, runner: String) async -> String {
        let repo = GitRepository(url: URL(fileURLWithPath: req.repoPath))
        // A run in a temporary worktree (the PR card) belongs to the repository the worktree came from.
        var path = req.repoPath
        if let r = try? await Shell.run("git", ["rev-parse", "--path-format=absolute", "--git-common-dir"], cwd: repo.url, timeout: 15), r.status == 0 {
            let common = URL(fileURLWithPath: r.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
            if common.lastPathComponent == ".git" { path = common.deletingLastPathComponent().path }
        }
        let id = UUID().uuidString
        let ref = (try? await repo.currentBranch()) ?? ""
        add(CIActivity(id: id, repoPath: path, title: req.job ?? req.workflowFile ?? "\(req.event) workflows",
                       ref: ref == "HEAD" ? "" : ref, runner: runner, state: .running))
        return id
    }
}

public struct CISummary: Equatable, Sendable {
    public var running = 0, queued = 0, failed = 0
    public var isIdle: Bool { running == 0 && queued == 0 && failed == 0 }
    public var isBusy: Bool { running > 0 || queued > 0 }
    public var text: String {
        [(running, "running"), (queued, "queued"), (failed, "failed")].filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }.joined(separator: " · ")
    }
    public init(_ items: [CIActivity]) {
        for i in items {
            switch i.state {
            case .running: running += 1
            case .queued: queued += 1
            case .failure: failed += 1
            default: break
            }
        }
    }
}

public enum CIBoard {
    /// How long a failure stays in the status when nothing newer has passed.
    public static let failureAge: TimeInterval = 24 * 3600

    /// What is worth showing: everything running or queued, and each workflow and branch whose newest finished
    /// run failed within a day. Cancelled and skipped runs say nothing about either.
    public static func items(local: [CIActivity], hosted: [String: [HostedRun]], providers: [String: String], now: Date = Date()) -> [CIActivity] {
        var all = local
        for (path, runs) in hosted {
            all += runs.map {
                CIActivity(id: "\(path)#\($0.id)", repoPath: path, title: $0.name, ref: $0.ref, runner: providers[path] ?? "Hosted",
                           state: $0.state, date: $0.updatedAt, hostedRunID: $0.id)
            }
        }
        var decided: Set<String> = []
        var out: [CIActivity] = []
        for run in all.sorted(by: { $0.date > $1.date }) {
            if run.state.isActive { out.append(run); continue }
            guard run.state == .success || run.state == .failure else { continue }
            guard decided.insert("\(run.repoPath)\n\(run.title)\n\(run.ref)\n\(run.runner)").inserted else { continue }
            if run.state == .failure, now.timeIntervalSince(run.date) < failureAge { out.append(run) }
        }
        let order: [CIState] = [.running, .queued, .failure]
        return out.enumerated().sorted { a, b in
            let x = order.firstIndex(of: a.element.state) ?? 3, y = order.firstIndex(of: b.element.state) ?? 3
            return x == y ? a.offset < b.offset : x < y
        }.map(\.element)
    }
}

/// Polls hosted CI for a few repositories: often while something runs there, rarely otherwise.
public actor HostedCIWatch {
    public struct Result: Sendable {
        public var runs: [HostedRun]
        public var provider: String
        public init(runs: [HostedRun], provider: String) { self.runs = runs; self.provider = provider }
    }
    public static let active: TimeInterval = 30, idle: TimeInterval = 300

    private struct Entry { var result: Result?; var at: Date }
    private var entries: [String: Entry] = [:]
    private let fetch: @Sendable (String) async -> Result?

    public init(fetch: @escaping @Sendable (String) async -> Result? = { await HostedCIWatch.live($0) }) { self.fetch = fetch }

    /// The newest runs of the repository at `path`; nil without a connected account or when the request fails.
    public static func live(_ path: String) async -> Result? {
        guard let (provider, slug) = await RemoteContext.resolve(GitRepository(url: URL(fileURLWithPath: path))), let ci = provider as? HostedCI,
              let runs = try? await ci.runs(repo: slug, branch: nil, limit: 20) else { return nil }
        return Result(runs: runs, provider: ci.ciName)
    }

    /// Fetches what is due and returns everything known for `paths`. `eager` (the popover opened) treats every
    /// repository like a busy one. A failed fetch keeps the old runs.
    public func refresh(_ paths: [String], eager: Bool = false, now: Date = Date()) async -> [String: Result] {
        entries = entries.filter { paths.contains($0.key) }
        let due = paths.filter { path in
            guard let e = entries[path] else { return true }
            let busy = e.result?.runs.contains { $0.state.isActive } == true
            return now.timeIntervalSince(e.at) >= (busy || eager ? Self.active : Self.idle)
        }
        // Marked before the fetch so a second refresh that overlaps this one does not ask again.
        for path in due { entries[path] = Entry(result: entries[path]?.result, at: now) }
        let fetch = fetch
        let fetched = await withTaskGroup(of: (String, Result?).self) { group in
            for path in due { group.addTask { (path, await fetch(path)) } }
            var out: [(String, Result?)] = []
            for await r in group { out.append(r) }
            return out
        }
        for (path, result) in fetched { if let result, entries[path] != nil { entries[path]?.result = result } }
        return entries.compactMapValues(\.result)
    }
}
