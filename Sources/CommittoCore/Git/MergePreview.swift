import Foundation

public enum IntegrationStrategy: String, Sendable, CaseIterable { case merge, squash, rebase }

/// What merging, squash-merging or rebasing would produce, computed with `git merge-tree` without touching
/// HEAD, the index or the working tree.
public struct MergePreview: Sendable, Equatable {
    /// Tree of the result when it is clean (for rebase: of the last replayed commit).
    public let tree: String?
    /// Conflicted paths, sorted. For rebase: those of the first commit that stops.
    public let conflicts: [String]
    /// Rebase only: the commit that would stop on a conflict.
    public let stoppedAt: String?
    /// The tree the working copy would hold afterwards: the clean result, or, on a conflict, the files with conflict
    /// markers written in (for rebase: at the commit that stops).
    public let workTree: String
    public var isClean: Bool { conflicts.isEmpty }
}

/// How a branch is brought into the current one.
public enum MergeMode: String, Sendable, CaseIterable, Identifiable {
    /// `git merge --no-ff`: always a merge commit with both parents.
    case mergeCommit
    /// `git merge --ff-only`: move the branch pointer; refuses when the histories have diverged.
    case fastForward
    /// `git merge --squash`: the changes staged as one new commit; the branch's commits are not joined.
    case squash
    /// `git rebase`: replay the current branch's own commits on top of the other branch (new hashes).
    case rebase

    public var id: String { rawValue }
    public var strategy: IntegrationStrategy { switch self { case .mergeCommit, .fastForward: .merge; case .squash: .squash; case .rebase: .rebase } }
    public var title: String {
        switch self { case .mergeCommit: "Merge commit"; case .fastForward: "Fast-forward only"; case .squash: "Squash"; case .rebase: "Rebase" }
    }
}

/// A file the integration changes, against the current HEAD.
public struct PreviewFile: Identifiable, Hashable, Sendable {
    public var id: String { path }
    public let path: String
    public let oldPath: String?
    public let kind: ChangeKind
    /// Nil for binary files.
    public let additions: Int?
    public let deletions: Int?
    public init(path: String, oldPath: String?, kind: ChangeKind, additions: Int?, deletions: Int?) {
        self.path = path; self.oldPath = oldPath; self.kind = kind; self.additions = additions; self.deletions = deletions
    }
}

/// A conflicted file and how many conflict regions it would hold (0: a whole-file conflict such as modify/delete).
public struct PreviewConflict: Identifiable, Hashable, Sendable {
    public var id: String { path }
    public let path: String
    public let regions: Int
    public init(path: String, regions: Int) { self.path = path; self.regions = regions }
}

/// Everything the merge sheet shows before running: which commits land, whether it is a fast-forward, which commits
/// get new hashes, the files the result changes and the conflicts. Computed without touching refs or the work tree.
public struct IntegrationPreview: Sendable, Equatable {
    public let mode: MergeMode
    /// The branch merged in (or, for rebase, the branch rebased onto).
    public let source: String
    /// The current branch.
    public let target: String
    /// HEAD and the source tip when the preview was computed.
    public let head: String
    public let sourceHead: String
    public let mergeBase: String?
    /// Commits on HEAD that the source lacks (newest first, at most `listLimit`); `aheadCount` is exact.
    public let ours: [Commit]
    /// Commits on the source that HEAD lacks (newest first, at most `listLimit`); `behindCount` is exact.
    public let theirs: [Commit]
    public let aheadCount: Int
    public let behindCount: Int
    /// Rebase: the commits replayed with new hashes, oldest first.
    public let rewritten: [Commit]
    /// Rebase: commits whose change is already upstream; rebase drops them.
    public let skipped: [Commit]
    /// HEAD is an ancestor of the source: the branch pointer can simply move forward.
    public let isFastForward: Bool
    /// The source is already contained in HEAD: nothing to do.
    public let isUpToDate: Bool
    /// Why this mode can't run (fast-forward only on diverged histories).
    public let blocked: String?
    public let result: MergePreview
    /// Files the result changes against HEAD (conflicted files hold conflict markers).
    public let files: [PreviewFile]
    public let conflicts: [PreviewConflict]

    public static let listLimit = 100

    /// One plain line: "Fast-forward: 3 commits", "Merge commit: 5 commits, 2 conflicts", "Rebase: 4 commits rewritten".
    public var summary: String {
        if isUpToDate { return "Already up to date" }
        if let blocked { return blocked }
        let c = conflicts.isEmpty ? "" : ", \(plural(conflicts.count, "conflict"))"
        switch mode {
        case .fastForward: return "Fast-forward: \(plural(behindCount, "commit"))"
        case .mergeCommit: return "Merge commit: \(plural(behindCount, "commit"))\(c)"
        case .squash: return "Squash: \(plural(behindCount, "commit")) into 1\(c)"
        case .rebase:
            if isFastForward { return "Fast-forward: \(plural(behindCount, "commit"))" }
            if rewritten.isEmpty { return "Rebase: \(plural(skipped.count, "commit")) dropped, already upstream" }
            return "Rebase: \(plural(rewritten.count, "commit")) rewritten\(c)"
        }
    }

    /// The prepared message for a squash commit: the source's subjects, oldest first.
    public var squashMessage: String {
        let subjects = theirs.reversed().filter { !$0.isMerge }.map { "* \($0.subject)" }
        return "Squash \(source) into \(target)\n\n" + subjects.joined(separator: "\n") + (behindCount > theirs.count ? "\n* …" : "")
    }

    /// Whether running it would do anything at all.
    public var canRun: Bool { !isUpToDate && blocked == nil }
}

func plural(_ n: Int, _ word: String) -> String { "\(n) \(word)\(n == 1 ? "" : "s")" }

extension GitRepository {
    /// Previews integrating `ref` into the current branch (merge / squash), or rebasing the current branch onto `ref`.
    /// May write unreachable objects (trees, preview commits) to the object store; refs and the work tree are untouched.
    public func previewIntegration(_ ref: String, strategy: IntegrationStrategy) async throws -> MergePreview {
        try await previewIntegration(from: "HEAD", ref, strategy: strategy)
    }

    func previewIntegration(from head: String, _ ref: String, strategy: IntegrationStrategy) async throws -> MergePreview {
        switch strategy {
        case .merge, .squash:
            let (tree, conflicts) = try await mergeTree([head, ref])
            return MergePreview(tree: conflicts.isEmpty ? tree : nil, conflicts: conflicts, stoppedAt: nil, workTree: tree)
        case .rebase:
            let upstream = try await git(["rev-parse", "\(ref)^{commit}"]).trimmingCharacters(in: .whitespacesAndNewlines)
            var current = upstream
            var tree = try await git(["rev-parse", "\(upstream)^{tree}"]).trimmingCharacters(in: .whitespacesAndNewlines)
            for c in try await rebaseList(upstream: upstream, head: head) where !c.skipped {
                let (t, conflicts) = try await mergeTree(["--merge-base=\(c.hash)^", current, c.hash])
                if !conflicts.isEmpty { return MergePreview(tree: nil, conflicts: conflicts, stoppedAt: c.hash, workTree: t) }
                if t == tree { continue }   // became empty: rebase drops it
                current = try await git(["commit-tree", t, "-p", current, "-m", "committo rebase preview"]).trimmingCharacters(in: .whitespacesAndNewlines)
                tree = t
            }
            return MergePreview(tree: tree, conflicts: [], stoppedAt: nil, workTree: tree)
        }
    }

    /// Same commit selection as `git rebase`: no merges, oldest first; `skipped` marks commits whose patch is already upstream.
    private func rebaseList(upstream: String, head: String) async throws -> [(hash: String, skipped: Bool)] {
        try await git(["rev-list", "--reverse", "--no-merges", "--right-only", "--cherry-mark", "\(upstream)...\(head)"])
            .split(separator: "\n").compactMap { line in
                guard let mark = line.first, line.count > 1 else { return nil }
                return (String(line.dropFirst()), mark == "=")
            }
    }

    /// The full preview for the merge sheet: integrating `ref` into the current branch with `mode`
    /// (for `.rebase`: rebasing the current branch onto `ref`).
    /// `into` previews bringing `ref` into another revision than the current one (a pull request's base).
    public func previewIntegration(_ ref: String, mode: MergeMode, into: String? = nil) async throws -> IntegrationPreview {
        let head = try await git(["rev-parse", "--verify", "\(into ?? "HEAD")^{commit}"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let src = try await git(["rev-parse", "--verify", "\(ref)^{commit}"]).trimmingCharacters(in: .whitespacesAndNewlines)
        var target = into ?? "HEAD"
        if into == nil, let current = try? await currentBranch() { target = current }
        let base = (try? await git(["merge-base", head, src]))?.trimmingCharacters(in: .whitespacesAndNewlines)
        let counts = try await git(["rev-list", "--count", "--left-right", "\(head)...\(src)"]).split(whereSeparator: { $0 == "\t" || $0.isWhitespace })
        let ahead = counts.first.flatMap { Int($0) } ?? 0, behind = counts.dropFirst().first.flatMap { Int($0) } ?? 0
        try Task.checkCancellation()
        let limit = IntegrationPreview.listLimit
        async let oursList = ahead > 0 ? commits("\(src)..\(head)", limit: limit) : []
        async let theirsList = behind > 0 ? commits("\(head)..\(src)", limit: limit) : []
        let ours = try await oursList, theirs = try await theirsList
        let isFF = ahead == 0 && behind > 0, upToDate = behind == 0

        var rewritten: [Commit] = [], skipped: [Commit] = []
        if mode == .rebase && !upToDate && !isFF {
            let list = try await rebaseList(upstream: src, head: head)
            let byHash = try await commitsByHash(list.map(\.hash))
            rewritten = list.filter { !$0.skipped }.compactMap { byHash[$0.hash] }
            skipped = list.filter(\.skipped).compactMap { byHash[$0.hash] }
        }
        var blocked: String?
        if mode == .fastForward && !isFF && !upToDate {
            blocked = "Not a fast-forward: \(target) has \(plural(ahead, "commit")) \(ref) doesn't"
        }
        try Task.checkCancellation()

        // The result tree. A fast-forward lands exactly on the source; up to date changes nothing.
        let result: MergePreview
        if upToDate {
            let t = try await git(["rev-parse", "\(head)^{tree}"]).trimmingCharacters(in: .whitespacesAndNewlines)
            result = MergePreview(tree: t, conflicts: [], stoppedAt: nil, workTree: t)
        } else if isFF || mode == .fastForward {
            let t = try await git(["rev-parse", "\(src)^{tree}"]).trimmingCharacters(in: .whitespacesAndNewlines)
            result = MergePreview(tree: t, conflicts: [], stoppedAt: nil, workTree: t)
        } else {
            result = try await previewIntegration(from: head, src, strategy: mode.strategy)
        }
        try Task.checkCancellation()
        let files = blocked == nil && !upToDate ? try await changedFiles(from: head, to: result.workTree) : []
        let conflicts = try await conflictRegions(result.conflicts, in: result.workTree)
        return IntegrationPreview(mode: mode, source: ref, target: target, head: head, sourceHead: src, mergeBase: base?.isEmpty == false ? base : nil,
                                  ours: ours, theirs: theirs, aheadCount: ahead, behindCount: behind, rewritten: rewritten, skipped: skipped,
                                  isFastForward: isFF, isUpToDate: upToDate, blocked: blocked, result: result, files: files, conflicts: conflicts)
    }

    /// The diff of one file of the preview's result against HEAD.
    public func previewDiff(_ preview: IntegrationPreview, file: PreviewFile) async throws -> FileDiff? {
        var paths = [file.path]
        if let old = file.oldPath { paths.insert(old, at: 0) }
        return try await parseDiff(["diff", "--no-color", "--no-ext-diff", "-M", "-U3", preview.head, preview.result.workTree, "--"] + paths).last
    }

    /// Runs the integration the preview describes. Conflicts leave the operation in progress (merge or rebase banner);
    /// squash leaves the changes staged for a commit (no merge state).
    public func integrate(_ ref: String, mode: MergeMode) async throws {
        switch mode {
        case .mergeCommit: try await git(["merge", "--no-ff", "--no-edit", "--end-of-options", ref])
        case .fastForward: try await git(["merge", "--ff-only", "--end-of-options", ref])
        case .squash: try await git(["merge", "--squash", "--end-of-options", ref])
        case .rebase:
            if let head = try? await git(["rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines) {
                let branch = await currentBranchName() ?? "detached"
                _ = try? await createBackup(label: "\(branch)-rebase", sha: head)
            }
            try await git(["rebase", "--autostash", "--end-of-options", ref])
        }
    }

    private func commitsByHash(_ hashes: [String]) async throws -> [String: Commit] {
        guard !hashes.isEmpty else { return [:] }
        var out: [String: Commit] = [:]
        for chunk in stride(from: 0, to: hashes.count, by: 200).map({ Array(hashes[$0..<min($0 + 200, hashes.count)]) }) {
            let text = try await git(["log", "--no-walk=unsorted", "--format=" + GitParse.logFormat] + chunk)
            for c in GitParse.commits(text) { out[c.hash] = c }
        }
        return out
    }

    /// `git diff --name-status` and `--numstat` of two trees, joined per path.
    func changedFiles(from a: String, to b: String, limit: Int = 2_000) async throws -> [PreviewFile] {
        async let ns = git(["diff", "--no-ext-diff", "-M", "--name-status", "-z", a, b])
        async let num = git(["diff", "--no-ext-diff", "-M", "--numstat", "-z", a, b])
        var stats: [String: (Int?, Int?)] = [:]
        var it = try await num.split(separator: "\0", omittingEmptySubsequences: false).map(String.init).makeIterator()
        while let rec = it.next(), !rec.isEmpty {
            let f = rec.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
            guard f.count == 3 else { continue }
            var path = f[2]
            if path.isEmpty { _ = it.next(); path = it.next() ?? "" }   // rename: "a\td\t\0old\0new"
            stats[path] = (Int(f[0]), Int(f[1]))
        }
        var files: [PreviewFile] = []
        var parts = try await ns.split(separator: "\0", omittingEmptySubsequences: true).map(String.init).makeIterator()
        while let status = parts.next(), let first = parts.next(), files.count < limit {
            let kind = ChangeKind(rawValue: String(status.prefix(1))) ?? .modified
            var path = first, old: String?
            if kind == .renamed || kind == .copied { old = first; path = parts.next() ?? first }
            let s = stats[path]
            files.append(PreviewFile(path: path, oldPath: old, kind: kind, additions: s?.0, deletions: s?.1))
        }
        return files
    }

    /// Counts `<<<<<<<` markers per conflicted file in a merge-tree result, with one `git grep` over the tree.
    func conflictRegions(_ paths: [String], in tree: String) async throws -> [PreviewConflict] {
        guard !paths.isEmpty else { return [] }
        var counts: [String: Int] = [:]
        let capped = Array(paths.prefix(500))
        let r = try await Shell.run("git", ["-c", "core.quotepath=off", "--literal-pathspecs", "grep", "-I", "-z", "-c", "-e", "^<<<<<<< ", tree, "--"] + capped, cwd: url)
        if r.status == 0 {
            for line in r.stdout.split(separator: "\n") {
                // "<tree>:<path>\0<count>"
                let f = line.split(separator: "\0", maxSplits: 1).map(String.init)
                guard f.count == 2, let n = Int(f[1]) else { continue }
                counts[String(f[0].dropFirst(tree.count + 1))] = n
            }
        }
        return paths.map { PreviewConflict(path: $0, regions: counts[$0] ?? 0) }
    }

    /// `git merge-tree --write-tree`: the result tree and the conflicted paths (exit status 1 means conflicts).
    private func mergeTree(_ args: [String]) async throws -> (String, [String]) {
        let full = ["-c", "core.quotepath=off", "merge-tree", "--write-tree", "--name-only", "--no-messages", "-z"] + args
        let r = try await Shell.run("git", full, cwd: url)
        guard r.status == 0 || r.status == 1 else { throw ShellError(command: "git merge-tree", result: r) }
        let parts = r.stdout.split(separator: "\0", omittingEmptySubsequences: true).map(String.init)
        guard let tree = parts.first?.trimmingCharacters(in: .whitespacesAndNewlines) else { throw ShellError(command: "git merge-tree", result: r) }
        let conflicts = r.status == 1 ? Array(Set(parts.dropFirst())).sorted() : []
        return (tree, conflicts)
    }
}
