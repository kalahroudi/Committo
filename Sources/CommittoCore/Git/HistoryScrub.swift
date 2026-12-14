import Foundation

// Remove a file or secret from all history (`git filter-branch`, which ships with every git).
// Always: a clean tree, a dry run first, a backup bundle and backup ref, and push guidance afterwards.

public enum ScrubError: LocalizedError, Equatable, Sendable {
    case noPaths
    case badPath(String)
    case dirtyTree
    case operationInProgress
    case nothingToRemove
    public var errorDescription: String? {
        switch self {
        case .noPaths: "Name at least one file or folder to remove."
        case .badPath(let p): "“\(p)” isn't a path inside the repository."
        case .dirtyTree: "Commit, stash or discard your changes first: rewriting history needs a clean working tree."
        case .operationInProgress: "Finish or abort the merge, rebase or cherry-pick in progress first."
        case .nothingToRemove: "None of these paths appear in any commit, so there is nothing to remove."
        }
    }
}

public struct ScrubPreview: Sendable, Equatable {
    public let paths: [String]
    /// Commits (on branches and tags) that touch the paths.
    public let commits: [ScrubCommit]
    public let localBranches: [String], tags: [String]
    /// Remote-tracking branches that contain such commits: the remote keeps the files until it is force-pushed.
    public let remoteBranches: [String]
    /// Paths in the current tree (they will leave the working tree unless kept).
    public let inCurrentTree: [String]
    public let hasUncommittedChanges: Bool
    public let warnings: [String]
    public var nothingToDo: Bool { commits.isEmpty }
}

public struct ScrubCommit: Sendable, Equatable, Identifiable {
    public var id: String { hash }
    public let hash: String
    public let subject: String
}

public struct ScrubResult: Sendable, Equatable {
    public let bundle: String
    public let backupRef: String
    public let commitsRewritten: Int
    public let refsRewritten: [String]
    public let pushCommands: [String]
    public let guidance: [String]
    /// How to put everything back as it was.
    public let restoreCommand: String
}

public enum HistoryScrub {
    /// Normalises a typed path: trims, drops a leading `./`, refuses empty, absolute, `..` and option-looking names.
    public static func clean(_ raw: String) throws -> String {
        var p = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while p.hasPrefix("./") { p = String(p.dropFirst(2)) }
        while p.hasSuffix("/") && p.count > 1 { p.removeLast() }
        if p.isEmpty || p == "." || p.hasPrefix("/") || p.hasPrefix("-") || p.contains("\n") || p.split(separator: "/").contains("..") || p == ".git" || p.hasPrefix(".git/") {
            throw ScrubError.badPath(raw.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return p
    }
}

extension GitRepository {
    private func gitLiteral(_ args: [String]) async throws -> String {
        try await Shell.check("git", ["-c", "core.quotepath=off"] + args, cwd: url, env: ["GIT_LITERAL_PATHSPECS": "1"])
    }

    /// The dry run: what would be rewritten. Changes nothing.
    public func scrubPreview(paths rawPaths: [String]) async throws -> ScrubPreview {
        let paths = try Self.scrubPaths(rawPaths)
        let log = try await gitLiteral(["log", "--branches", "--tags", "--format=%H%x1f%s", "--"] + paths)
        let commits = log.split(separator: "\n").compactMap { l -> ScrubCommit? in
            let f = l.components(separatedBy: "\u{1f}"); return f.count >= 2 ? ScrubCommit(hash: f[0], subject: f[1]) : nil
        }
        var local: [String] = [], tags: [String] = [], remote: [String] = []
        let refs = try await git(["for-each-ref", "--format=%(refname)", "refs/heads", "refs/tags", "refs/remotes"]).split(separator: "\n").map(String.init)
        for ref in refs where !ref.hasSuffix("/HEAD") {
            let hit = try await gitLiteral(["rev-list", "-1", ref, "--"] + paths).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !hit.isEmpty else { continue }
            if ref.hasPrefix("refs/heads/") { local.append(String(ref.dropFirst(11))) }
            else if ref.hasPrefix("refs/tags/") { tags.append(String(ref.dropFirst(10))) }
            else { remote.append(String(ref.dropFirst(13))) }
        }
        let inTree = (try? await gitLiteral(["ls-files", "--"] + paths))?.split(separator: "\n").map(String.init) ?? []
        let dirty = !(try await git(["status", "--porcelain", "--untracked-files=no"])).isEmpty
        var warnings = ["This rewrites \(commits.count) commit\(commits.count == 1 ? "" : "s") and gives every commit after the first change a new hash. Anyone who has this history must re-clone or reset to the rewritten branches."]
        if !remote.isEmpty { warnings.append("\(remote.count) remote-tracking branch\(remote.count == 1 ? "" : "es") (\(remote.prefix(3).joined(separator: ", "))\(remote.count > 3 ? ", …" : "")) contain these files. The remote keeps them until you force-push, and so do forks, clones and pull requests.") }
        if !tags.isEmpty { warnings.append("\(tags.count) tag\(tags.count == 1 ? "" : "s") will move to the rewritten commits (signed tags lose their signature).") }
        warnings.append("If this is a secret, treat it as leaked: revoke it. Removing it from history does not undo that.")
        if dirty { warnings.append(ScrubError.dirtyTree.errorDescription!) }
        return ScrubPreview(paths: paths, commits: commits, localBranches: local, tags: tags, remoteBranches: remote,
                            inCurrentTree: inTree, hasUncommittedChanges: dirty, warnings: warnings)
    }

    /// Rewrites every branch and tag without `paths`. Saves a bundle of everything and a backup ref first.
    /// `keepLocalCopy` leaves the files in the working tree, untracked and excluded through `.git/info/exclude`.
    public func scrubHistory(paths rawPaths: [String], keepLocalCopy: Bool = false) async throws -> ScrubResult {
        let paths = try Self.scrubPaths(rawPaths)
        guard await operationInProgress() == nil, await !rebaseState().inProgress else { throw ScrubError.operationInProgress }
        let preview = try await scrubPreview(paths: paths)
        if preview.hasUncommittedChanges { throw ScrubError.dirtyTree }
        if preview.nothingToDo { throw ScrubError.nothingToRemove }

        let head = try await git(["rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let branch = await currentBranchName() ?? "detached"
        let dir = try await gitPath("committo-backups")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "")
        let bundle = dir.appendingPathComponent("scrub-\(stamp).bundle")
        try await git(["bundle", "create", bundle.path, "--branches", "--tags"])
        let backup = try await createBackup(label: "\(branch)-scrub", sha: head)

        var kept: [String: Data] = [:]
        if keepLocalCopy {
            for f in preview.inCurrentTree { if let d = FileManager.default.contents(atPath: url.appendingPathComponent(f).path) { kept[f] = d } }
        }
        let rm = "git rm -r -q --cached --ignore-unmatch -- " + paths.map(InteractiveRebase.shellQuote).joined(separator: " ")
        let r = try await Shell.run("git", ["filter-branch", "-f", "--index-filter", rm, "--prune-empty", "--tag-name-filter", "cat", "--", "--branches", "--tags"],
                                    cwd: url, env: ["FILTER_BRANCH_SQUELCH_WARNING": "1", "GIT_LITERAL_PATHSPECS": "1"])
        guard r.ok else { throw ShellError(command: "git filter-branch", result: r) }
        // filter-branch keeps its own copy of every old ref under refs/original; the bundle and backup ref are ours.
        for ref in (try await git(["for-each-ref", "--format=%(refname)", "refs/original"])).split(separator: "\n") { try await git(["update-ref", "-d", String(ref)]) }

        if keepLocalCopy {
            for (f, d) in kept {
                let dest = url.appendingPathComponent(f)
                try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                try d.write(to: dest)
            }
            let exclude = try await gitPath("info/exclude")
            try FileManager.default.createDirectory(at: exclude.deletingLastPathComponent(), withIntermediateDirectories: true)
            var text = (try? String(contentsOf: exclude, encoding: .utf8)) ?? ""
            for p in paths where !text.split(separator: "\n").contains(Substring("/" + p)) { text += (text.hasSuffix("\n") || text.isEmpty ? "" : "\n") + "/" + p + "\n" }
            try text.write(to: exclude, atomically: true, encoding: .utf8)
        }

        var pushes: [String] = []
        for b in preview.localBranches {
            if let up = (try? await git(["rev-parse", "--abbrev-ref", "\(b)@{upstream}"]))?.trimmingCharacters(in: .whitespacesAndNewlines), let slash = up.firstIndex(of: "/") {
                pushes.append("git push --force-with-lease \(up[..<slash]) \(b)")
            }
        }
        let remoteName = (try? await git(["remote"]))?.split(separator: "\n").first.map(String.init) ?? "origin"
        for t in preview.tags { pushes.append("git push --force \(remoteName) refs/tags/\(t)") }
        let restore = "git fetch --update-head-ok '\(bundle.path)' '+refs/heads/*:refs/heads/*' '+refs/tags/*:refs/tags/*' && git reset --hard HEAD"
        var guidance = [
            "Push the rewritten branches with a lease (below). Force-pushing replaces history on the remote; people who share it must re-clone or reset.",
            "Revoke any secret that was in these files: the old commits live on in clones, forks and the host's caches until it purges them.",
            "Your old history is still here, in the backup ref and the bundle, so the files can still be recovered locally. Once you're sure, delete them and run `git reflog expire --expire=now --all && git gc --prune=now` to drop the old objects.",
        ]
        if preview.remoteBranches.isEmpty && pushes.isEmpty { guidance.removeFirst() }
        return ScrubResult(bundle: bundle.path, backupRef: backup, commitsRewritten: preview.commits.count,
                           refsRewritten: preview.localBranches.map { "refs/heads/" + $0 } + preview.tags.map { "refs/tags/" + $0 },
                           pushCommands: pushes, guidance: guidance, restoreCommand: restore)
    }

    /// Puts the branches and tags back from a backup bundle. Needs a clean working tree.
    public func restoreScrubBackup(bundle: String) async throws {
        guard (try await git(["status", "--porcelain", "--untracked-files=no"])).isEmpty else { throw ScrubError.dirtyTree }
        try await git(["fetch", "--update-head-ok", bundle, "+refs/heads/*:refs/heads/*", "+refs/tags/*:refs/tags/*"])
        try await git(["reset", "--hard", "HEAD"])
    }

    static func scrubPaths(_ raw: [String]) throws -> [String] {
        let cleaned = try raw.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.map(HistoryScrub.clean)
        guard !cleaned.isEmpty else { throw ScrubError.noPaths }
        var seen = Set<String>(); return cleaned.filter { seen.insert($0).inserted }
    }
}
