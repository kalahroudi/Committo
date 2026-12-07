import Foundation

/// One entry of `git stash list`.
public struct Stash: Identifiable, Hashable, Sendable {
    public var id: String { hash }
    /// `stash@{n}` when listed. Shifts as stashes are pushed or dropped, so writes re-resolve it from `hash`.
    public let ref: String
    /// The stash commit; stable for the stash's whole life.
    public let hash: String
    /// The user's message, or "WIP: <subject of the commit it was made on>" when none was given.
    public let message: String
    /// Branch the stash was made on (nil when HEAD was detached).
    public let branch: String?
    public let date: Date
    /// Has a third parent holding untracked files (`stash push -u`).
    public let hasUntracked: Bool
    /// Changed files, tracked and untracked; nil when not counted.
    public var fileCount: Int?

    public init(ref: String, hash: String, message: String, branch: String?, date: Date, hasUntracked: Bool, fileCount: Int? = nil) {
        self.ref = ref; self.hash = hash; self.message = message; self.branch = branch; self.date = date
        self.hasUntracked = hasUntracked; self.fileCount = fileCount
    }

    public var shortHash: String { String(hash.prefix(7)) }
}

/// What applying a stash did. Conflicts are not an error: the files land in the conflict flow and the stash is kept.
public enum StashApplyResult: Sendable, Equatable {
    case clean
    case conflicts([String])
}

public enum StashError: Error, LocalizedError, Equatable {
    case gone(String)
    case nothingToStash
    public var errorDescription: String? {
        switch self {
        case .gone(let h): "That stash (\(h.prefix(7))) no longer exists. It may have been applied or dropped elsewhere."
        case .nothingToStash: "No local changes to save"
        }
    }
}

enum StashParse {
    static let format = "%gd%x1f%H%x1f%P%x1f%ct%x1f%gs"

    /// Splits a stash reflog subject: "WIP on main: 1a2b3c4 subject" or "On main: my message".
    static func subject(_ s: String) -> (branch: String?, message: String) {
        for (prefix, wip) in [("WIP on ", true), ("On ", false)] where s.hasPrefix(prefix) {
            let rest = s.dropFirst(prefix.count)
            guard let colon = rest.firstIndex(of: ":") else { break }
            let name = String(rest[..<colon])
            var msg = String(rest[rest.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            if wip {
                // Drop the abbreviated hash git puts before the commit subject.
                let parts = msg.split(separator: " ", maxSplits: 1)
                if parts.count == 2, parts[0].allSatisfy(\.isHexDigit) { msg = String(parts[1]) }
                msg = "WIP: " + msg
            }
            return (name == "(no branch)" ? nil : name, msg)
        }
        return (nil, s)
    }

    static func entry(_ line: Substring) -> Stash? {
        let f = line.components(separatedBy: GitParse.us)
        guard f.count == 5, f[1].count >= 40 else { return nil }
        let (branch, message) = subject(f[4])
        return Stash(ref: f[0], hash: f[1], message: message, branch: branch,
                     date: Date(timeIntervalSince1970: TimeInterval(f[3]) ?? 0),
                     hasUntracked: f[2].split(separator: " ").count >= 3)
    }
}

extension FileDiff {
    /// The diff creates the file (e.g. an untracked file saved in a stash).
    public var isNewFile: Bool { header.contains("\nnew file mode") }
    /// The same diff with no hunk patches, for read-only display (nothing can be staged or discarded from it).
    public var readOnly: FileDiff {
        FileDiff(path: path, hunks: hunks.map { DiffHunk(id: $0.id, header: $0.header, lines: $0.lines, patch: "") },
                 isBinary: isBinary, header: header, isTruncated: isTruncated)
    }
}

extension GitRepository {
    /// Stashes, newest first, with the branch each was made on, its date and (for the first `countFilesFor`) its file count.
    public func stashes(countFilesFor: Int = 50) async throws -> [Stash] {
        var list = try await git(["stash", "list", "--format=" + StashParse.format]).split(separator: "\n").compactMap(StashParse.entry)
        for i in list.indices.prefix(countFilesFor) { list[i].fileCount = try? await stashFiles(list[i]).count }
        return list
    }

    /// Paths a stash touches: tracked changes plus untracked files from its third parent.
    public func stashFiles(_ s: Stash) async throws -> [String] {
        var paths = try await git(["diff", "--name-only", "-z", "\(s.hash)^1", s.hash]).split(separator: "\0").map(String.init)
        if s.hasUntracked { paths += try await git(["ls-tree", "-r", "-z", "--name-only", "\(s.hash)^3"]).split(separator: "\0").map(String.init) }
        return paths
    }

    /// The stash's changes as diffs against the commit it was made on, untracked files included (as new files).
    public func stashShow(_ hash: String) async throws -> [FileDiff] {
        var files = try await parseDiff(["diff", "--no-color", "--no-ext-diff", "\(hash)^1", hash])
        if (try? await git(["rev-parse", "-q", "--verify", "\(hash)^3"])) != nil {
            files += try await parseDiff(["diff-tree", "-p", "-r", "--root", "--no-commit-id", "--no-color", "--no-ext-diff", "\(hash)^3"])
        }
        return files
    }

    /// `git stash push`. With `paths`, only those files are stashed (partial stash); untracked paths among them are
    /// included even when `includeUntracked` is off, since git would otherwise refuse them.
    public func stashPush(message: String? = nil, includeUntracked: Bool = true, keepIndex: Bool = false, paths: [String] = []) async throws {
        var a = ["stash", "push"]
        var untracked = includeUntracked
        if !untracked && !paths.isEmpty { untracked = try await hasUntracked(paths) }
        if untracked { a.append("--include-untracked") }
        if keepIndex { a.append("--keep-index") }
        if let m = message?.trimmingCharacters(in: .whitespacesAndNewlines), !m.isEmpty { a += ["-m", m] }
        if !paths.isEmpty { a += ["--"] + paths }
        let before = try? await git(["rev-parse", "-q", "--verify", "refs/stash"])
        try await git(a)
        // git exits 0 with "No local changes to save" when nothing was stashed.
        if (try? await git(["rev-parse", "-q", "--verify", "refs/stash"])) == before { throw StashError.nothingToStash }
    }

    private func hasUntracked(_ paths: [String]) async throws -> Bool {
        !(try await git(["ls-files", "--others", "--exclude-standard", "--"] + paths)).isEmpty
    }

    /// Current `stash@{n}` of the stash commit `hash` (indexes shift as other stashes come and go).
    public func stashRef(for hash: String) async throws -> String {
        let out = try await git(["stash", "list", "--format=%gd%x1f%H"])
        for l in out.split(separator: "\n") {
            let f = l.components(separatedBy: GitParse.us)
            if f.count == 2, f[1] == hash { return f[0] }
        }
        throw StashError.gone(hash)
    }

    /// Applies a stash, keeping it. Conflicts are returned, not thrown.
    public func stashApply(_ hash: String) async throws -> StashApplyResult {
        try await applyStash(["stash", "apply", try await stashRef(for: hash)])
    }
    /// Applies and drops a stash. On conflicts git keeps the stash, so nothing is lost.
    public func stashPop(_ hash: String) async throws -> StashApplyResult {
        try await applyStash(["stash", "pop", try await stashRef(for: hash)])
    }
    public func stashDrop(_ hash: String) async throws { try await git(["stash", "drop", try await stashRef(for: hash)]) }
    /// `git stash branch`: a new branch at the stash's base commit with the stash applied, then dropped. Never conflicts.
    public func stashBranch(_ name: String, hash: String) async throws { try await git(["stash", "branch", name, try await stashRef(for: hash)]) }

    private func applyStash(_ args: [String]) async throws -> StashApplyResult {
        do { try await git(args); return .clean }
        catch let e as ShellError {
            let conflicts = (try? await conflictedFiles()) ?? []
            if !conflicts.isEmpty { return .conflicts(conflicts) }
            throw e
        }
    }
}
