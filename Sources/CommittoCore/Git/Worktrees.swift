import Foundation

/// Parses `git worktree list --porcelain`.
enum WorktreeParser {
    static func parse(_ out: String) -> [Worktree] {
        var result: [Worktree] = []
        for block in out.components(separatedBy: "\n\n") where !block.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            var path = "", head = "", branch: String?, locked = false, lockReason: String?, prunable: String?, bare = false
            for l in block.split(separator: "\n") {
                if l.hasPrefix("worktree ") { path = String(l.dropFirst(9)) }
                else if l.hasPrefix("HEAD ") { head = String(l.dropFirst(5)) }
                else if l.hasPrefix("branch ") { branch = String(l.dropFirst(7)).replacingOccurrences(of: "refs/heads/", with: "") }
                else if l == "bare" { bare = true }
                else if l == "locked" { locked = true }
                else if l.hasPrefix("locked ") { locked = true; lockReason = String(l.dropFirst(7)) }
                else if l == "prunable" { prunable = "" }
                else if l.hasPrefix("prunable ") { prunable = String(l.dropFirst(9)) }
            }
            guard !path.isEmpty else { continue }
            result.append(Worktree(path: path, head: head, branch: branch, isMain: result.isEmpty, isLocked: locked,
                                   lockReason: lockReason, prunableReason: prunable, isBare: bare))
        }
        return result
    }
}

/// What a new worktree checks out.
public enum WorktreeCheckout: Sendable, Equatable {
    /// `-b <name> [<start>]`: a new branch from `start` (HEAD when nil).
    case newBranch(String, from: String?)
    /// An existing local branch. Git refuses a branch already checked out in another worktree.
    case branch(String)
    /// A commit, tag or remote branch with no branch: a detached HEAD.
    case detached(String)
}

public enum WorktreeError: LocalizedError, Equatable, Sendable {
    case pathExists(String)
    case mainWorktree
    case locked(String, reason: String?)
    case hasChanges(String, count: Int)

    public var errorDescription: String? {
        switch self {
        case .pathExists(let p): "\(p) already exists and is not empty. Pick another folder."
        case .mainWorktree: "The main working copy can't be removed as a worktree."
        case .locked(let p, let r): "\(p) is locked\(r.map { ": \($0)" } ?? ""). Unlock it first."
        case .hasChanges(let p, let n): "\(p) has \(n) uncommitted change\(n == 1 ? "" : "s"). Commit or stash them, or remove it anyway to throw them away."
        }
    }
}

/// A stale worktree entry `git worktree prune` would remove.
public struct PrunableWorktree: Hashable, Sendable {
    public let name: String
    public let reason: String
}

extension GitRepository {
    /// A folder next to the repository for a worktree of `branch`: `<parent>/<repo>.worktrees/<branch with / as ->`.
    public func suggestedWorktreePath(for branch: String) -> URL {
        let safe = branch.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: " ", with: "-")
        return url.deletingLastPathComponent().appendingPathComponent("\(name).worktrees").appendingPathComponent(safe.isEmpty ? "worktree" : safe)
    }

    /// `git worktree add`. Refuses a folder that already has files in it.
    public func addWorktree(at path: URL, checkout: WorktreeCheckout) async throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: path.path), let items = try? fm.contentsOfDirectory(atPath: path.path), !items.isEmpty {
            throw WorktreeError.pathExists(path.path)
        }
        try fm.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        var a = ["worktree", "add"]
        switch checkout {
        case .newBranch(let b, let from): a += ["-b", b, path.path] + (from.map { [$0] } ?? [])
        case .branch(let b): a += [path.path, b]
        case .detached(let rev): a += ["--detach", path.path, rev]
        }
        try await git(a)
    }

    /// Kept for callers that pass a path string: a new branch, or an existing one.
    public func addWorktree(path: String, branch: String, createBranch: Bool = true) async throws {
        try await addWorktree(at: URL(fileURLWithPath: path), checkout: createBranch ? .newBranch(branch, from: nil) : .branch(branch))
    }

    /// Uncommitted changes (tracked and untracked) in another worktree; removing it without `force` keeps them safe.
    public func worktreeChanges(_ path: String) async -> Int {
        guard let r = try? await Shell.run("git", ["status", "--porcelain=v1", "-z", "--untracked-files=normal"], cwd: URL(fileURLWithPath: path)), r.ok else { return 0 }
        return r.stdout.split(separator: "\0").count
    }

    /// `git worktree remove`. Without `force` it refuses a worktree with changes or a lock, so nothing is lost by accident.
    /// The branch stays; only the folder and git's record of it go.
    public func removeWorktree(_ path: String, force: Bool = false) async throws {
        let list = try await worktrees()
        let target = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        let w = list.first { URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().path == target }
        if w?.isMain == true { throw WorktreeError.mainWorktree }
        if !force {
            if let w, w.isLocked { throw WorktreeError.locked(path, reason: w.lockReason) }
            let n = await worktreeChanges(path)
            if n > 0 { throw WorktreeError.hasChanges(path, count: n) }
        }
        // Locked worktrees need --force twice.
        try await git(["worktree", "remove"] + (force ? ["--force", "--force"] : []) + [path])
    }

    public func lockWorktree(_ path: String, reason: String? = nil) async throws {
        let r = reason?.trimmingCharacters(in: .whitespacesAndNewlines)
        try await git(["worktree", "lock"] + (r?.isEmpty == false ? ["--reason", r!] : []) + [path])
    }
    public func unlockWorktree(_ path: String) async throws { try await git(["worktree", "unlock", path]) }

    /// Moves a worktree's folder (not the main one).
    public func moveWorktree(_ path: String, to newPath: URL) async throws {
        if FileManager.default.fileExists(atPath: newPath.path) { throw WorktreeError.pathExists(newPath.path) }
        try FileManager.default.createDirectory(at: newPath.deletingLastPathComponent(), withIntermediateDirectories: true)
        try await git(["worktree", "move", path, newPath.path])
    }

    /// Entries whose folder is gone, as `git worktree prune --dry-run --verbose` lists them.
    public func prunableWorktrees() async throws -> [PrunableWorktree] {
        let r = try await Shell.run("git", ["worktree", "prune", "--dry-run", "--verbose"], cwd: url)
        return (r.stdout + "\n" + r.stderr).split(separator: "\n").compactMap { line in
            // "Removing worktrees/<name>: gitdir file points to non-existent location"
            guard line.hasPrefix("Removing worktrees/"), let colon = line.firstIndex(of: ":") else { return nil }
            let name = String(line[line.index(line.startIndex, offsetBy: "Removing worktrees/".count)..<colon])
            return PrunableWorktree(name: name, reason: line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces))
        }
    }
    public func pruneWorktrees() async throws { try await git(["worktree", "prune"]) }
}
