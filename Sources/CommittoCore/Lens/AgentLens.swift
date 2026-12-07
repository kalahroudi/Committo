import Foundation

/// Who did the work. Detected from branch prefixes, commit trailers and author names.
public enum AgentKind: String, CaseIterable, Codable, Sendable {
    case claude, codex, cursor, copilot, gemini, aider, commandCode, devin, other, human
    public var displayName: String {
        switch self {
        case .claude: "Claude Code"; case .codex: "Codex"; case .cursor: "Cursor"; case .copilot: "Copilot"
        case .gemini: "Gemini"; case .aider: "Aider"; case .commandCode: "Command Code"; case .devin: "Devin"
        case .other: "Agent"; case .human: "Human"
        }
    }
    public var symbol: String {
        switch self {
        case .claude: "sparkle"; case .codex: "terminal"; case .cursor: "cursorarrow.rays"; case .copilot: "airplane"
        case .gemini: "diamond"; case .aider: "person.2.wave.2"; case .commandCode: "command"; case .devin: "cpu"
        case .other: "wand.and.stars"; case .human: "person.fill"
        }
    }

    public static func detect(branch: String? = nil, author: String = "", email: String = "", coAuthors: [String] = [], message: String = "") -> AgentKind {
        let hay = ([author, email, message] + coAuthors).joined(separator: " ").lowercased()
        let b = (branch ?? "").lowercased()
        let table: [(AgentKind, [String])] = [
            (.claude, ["claude/", "claude-"]), (.codex, ["codex/"]), (.cursor, ["cursor/"]), (.copilot, ["copilot/"]),
            (.gemini, ["gemini/"]), (.aider, ["aider/"]), (.commandCode, ["commandcode/", "cmd/"]), (.devin, ["devin/"]),
        ]
        for (k, prefixes) in table where prefixes.contains(where: { b.hasPrefix($0) }) { return k }
        if hay.contains("claude") || hay.contains("anthropic.com") { return .claude }
        if hay.contains("codex") || hay.contains("openai") { return .codex }
        if hay.contains("cursoragent") || hay.contains("cursor agent") { return .cursor }
        if hay.contains("copilot") { return .copilot }
        if hay.contains("gemini") { return .gemini }
        if hay.contains("aider") { return .aider }
        if hay.contains("command code") || hay.contains("commandcode") { return .commandCode }
        if hay.contains("devin") { return .devin }
        if hay.contains("[bot]") { return .other }
        return .human
    }
}

public struct AgentWorkItem: Identifiable, Sendable {
    public var id: String { branch + (worktree ?? "") }
    public let agent: AgentKind
    public let branch: String
    public let worktree: String?
    public let commits: [Commit]
    public let filesChanged: Int
    public let additions: Int
    public let deletions: Int
    public let lastActivity: Date
    public let dirtyFiles: Int
    public var isLive: Bool { dirtyFiles > 0 && Date().timeIntervalSince(lastActivity) < 15 * 60 }
}

/// Builds the "Lens": a cross-branch/worktree view of everything agents are doing in a repo.
///
/// The scan is batched so its cost does not grow with one process per branch:
/// - one `git log --boundary` over every branch tip (minus the base) gives each branch's commits and, in the common case,
///   its merge base, by walking parents in memory;
/// - one `git diff-tree --stdin` gives the line counts for every branch;
/// - only the leftovers that git cannot batch (merge bases of branches that merged the base back in, and the dirty count of
///   each worktree) run per item, at most `maxConcurrency` at a time.
/// It is `nonisolated` and async, so it never runs on the main actor.
public enum AgentLens {
    public static func scan(_ repo: GitRepository, base baseOverride: String? = nil, limit: Int = 30,
                            maxConcurrency: Int = 4) async -> [AgentWorkItem] {
        let base: String
        if let b = baseOverride { base = b } else { base = await defaultBase(repo) }
        async let wtList = try? repo.worktrees()
        async let branchList = try? repo.branches()
        let worktrees = await wtList ?? []
        var wtByBranch: [String: String] = [:]
        for w in worktrees { if let b = w.branch { wtByBranch[b] = w.path } }
        let branches = Array(((await branchList) ?? []).filter { !$0.isRemote && $0.name != base }
            .sorted { $0.lastCommit > $1.lastCommit }.prefix(limit))
        guard !branches.isEmpty else { return [] }

        // 1. Every commit on any branch that is not on the base, in one process.
        guard let tips = try? await repo.git(["rev-parse"] + branches.map { "refs/heads/" + $0.name })
            .split(separator: "\n").map(String.init), tips.count == branches.count else { return [] }
        let walk = await unionWalk(repo, tips: tips, base: base, cap: max(500, limit * 100))

        // 2. Per-branch commit lists and merge bases from the walk.
        struct Partial { let branch: Branch; let tip: String; let commits: [Commit]; var mergeBase: String? }
        var partials: [Partial] = []
        for (b, tip) in zip(branches, tips) {
            let (reach, outside) = walk.reach(from: tip)
            guard !reach.isEmpty else { continue }
            let commits = Array(walk.ordered.lazy.filter { reach.contains($0.hash) }.prefix(50))
            // A single boundary parent is the merge base; anything else (base merged back in, truncated walk) asks git.
            let mb = outside.count == 1 && walk.boundary.contains(outside[0]) ? outside[0] : nil
            partials.append(Partial(branch: b, tip: tip, commits: commits, mergeBase: mb))
        }
        let unresolved = partials.indices.filter { partials[$0].mergeBase == nil }
        let found = await boundedMap(unresolved.map { partials[$0].tip }, limit: maxConcurrency) { tip -> String? in
            (try? await repo.git(["merge-base", "--end-of-options", base, tip]))?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        for (i, mb) in zip(unresolved, found) { partials[i].mergeBase = mb.flatMap { $0.isEmpty ? nil : $0 } }

        // 3. Line counts for every branch, in one process: `<tip> <merge base>` per line diffs tip against its merge base.
        let pairs = partials.compactMap { p in p.mergeBase.map { "\(p.tip) \($0)" } }
        var stats: [String: (files: Int, adds: Int, dels: Int)] = [:]
        if !pairs.isEmpty, let out = try? await repo.git(["diff-tree", "-r", "--numstat", "--no-renames", "--stdin"], stdin: pairs.joined(separator: "\n") + "\n") {
            var current: String?
            for l in out.split(separator: "\n") {
                let p = l.split(separator: "\t")
                if p.count >= 3, let c = current {
                    var s = stats[c] ?? (0, 0, 0); s.files += 1; s.adds += Int(p[0]) ?? 0; s.dels += Int(p[1]) ?? 0; stats[c] = s
                } else if p.count == 1, l.count >= 40 { current = String(l.prefix(while: { $0 != " " })) }
            }
        }

        // 4. Dirty counts: one status per worktree, bounded.
        let wtPaths = partials.compactMap { wtByBranch[$0.branch.name] }
        let dirtyCounts = await boundedMap(wtPaths, limit: maxConcurrency) { path -> Int in
            (try? await GitRepository(url: URL(fileURLWithPath: path)).status())?.changes.count ?? 0
        }
        let dirtyByPath = Dictionary(zip(wtPaths, dirtyCounts), uniquingKeysWith: { a, _ in a })

        let items = partials.map { p -> AgentWorkItem in
            let b = p.branch
            let agent = p.commits.lazy.map { AgentKind.detect(branch: b.name, author: $0.author, email: $0.email, coAuthors: $0.coAuthors, message: $0.subject) }
                .first { $0 != .human } ?? .human
            let s = stats[p.tip] ?? (0, 0, 0)
            let wt = wtByBranch[b.name]
            return AgentWorkItem(agent: agent, branch: b.name, worktree: wt, commits: p.commits, filesChanged: s.files,
                                 additions: s.adds, deletions: s.dels, lastActivity: b.lastCommit, dirtyFiles: wt.flatMap { dirtyByPath[$0] } ?? 0)
        }
        return items.sorted { ($0.isLive ? 1 : 0, $0.lastActivity) > ($1.isLive ? 1 : 0, $1.lastActivity) }
    }

    /// Commits reachable from any tip but not from `base`, plus the boundary commits (on the base) they hang off.
    struct UnionWalk {
        var ordered: [Commit] = []
        var byHash: [String: Commit] = [:]
        var boundary: Set<String> = []

        /// The commits `base..tip`, and the parents outside the walk where it stopped.
        func reach(from tip: String) -> (Set<String>, [String]) {
            var seen = Set<String>(), outside: [String] = [], stack = [tip]
            while let h = stack.popLast() {
                guard let c = byHash[h] else { if !outside.contains(h) { outside.append(h) }; continue }
                guard seen.insert(h).inserted else { continue }
                stack.append(contentsOf: c.parents)
            }
            return (seen, outside)
        }
    }

    static func unionWalk(_ repo: GitRepository, tips: [String], base: String, cap: Int) async -> UnionWalk {
        var w = UnionWalk()
        let args = ["log", "--topo-order", "--boundary", "-n", "\(cap)", "--format=%m" + GitParse.logFormat, "--end-of-options"]
            + Array(Set(tips)).sorted() + ["^" + base]
        do {
            for try await rec in repo.gitRecords(args, separator: 0x1E) {
                var s = String(decoding: rec, as: UTF8.self).trimmingCharacters(in: .newlines)
                guard let mark = s.first else { continue }
                s.removeFirst()
                guard let c = GitParse.commit(record: s) else { continue }
                if mark == "-" { w.boundary.insert(c.hash) } else { w.ordered.append(c); w.byHash[c.hash] = c }
            }
        } catch {}
        return w
    }

    /// Maps `items` with at most `limit` calls of `body` in flight; results keep the input order.
    static func boundedMap<T: Sendable, R: Sendable>(_ items: [T], limit: Int, _ body: @escaping @Sendable (T) async -> R) async -> [R] {
        guard !items.isEmpty else { return [] }
        return await withTaskGroup(of: (Int, R).self) { g in
            var out = [R?](repeating: nil, count: items.count)
            var next = 0
            for _ in 0..<min(max(1, limit), items.count) { let i = next; g.addTask { (i, await body(items[i])) }; next += 1 }
            while let (i, r) = await g.next() {
                out[i] = r
                if next < items.count { let j = next; g.addTask { (j, await body(items[j])) }; next += 1 }
            }
            return out.map { $0! }
        }
    }

    public static func defaultBase(_ repo: GitRepository) async -> String {
        if let s = try? await Shell.check("git", ["symbolic-ref", "--short", "refs/remotes/origin/HEAD"], cwd: repo.url) {
            return s.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        for c in ["main", "master", "develop"] {
            if (try? await Shell.check("git", ["rev-parse", "--verify", c], cwd: repo.url)) != nil { return c }
        }
        return "HEAD"
    }
}
