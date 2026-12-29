import Foundation

/// Discard, unstage and ignore for any number of files at once (the Changes selection, a folder or a whole section).
extension GitRepository {
    /// Throws away the changes in `changes`: an unstaged row goes back to the index, a staged row back to HEAD
    /// (a new file is removed), an untracked file is deleted. Conflicted rows are left alone.
    /// The files' current content is saved first; nil when there was nothing on disk to save.
    @discardableResult
    public func discardChanges(_ changes: [FileChange]) async throws -> FileSnapshot? {
        let todo = changes.filter { $0.kind != .conflicted }
        guard !todo.isEmpty else { throw WorkingCopyError.nothingSelected }
        let snap = try await snapshotFiles(Array(Set(todo.map(\.path))).sorted(), label: "discard")
        let staged = todo.filter(\.staged)
        let untracked = todo.filter { !$0.staged && $0.kind == .untracked }.map(\.path)
        let stagedPaths = Set(staged.map(\.path))
        // A file picked in both sections is fully reset by the staged step.
        let unstaged = todo.filter { !$0.staged && $0.kind != .untracked && !stagedPaths.contains($0.path) }.map(\.path)
        if !staged.isEmpty {
            let paths = Array(Set(staged.flatMap { [$0.path] + ($0.oldPath.map { [$0] } ?? []) }))
            let inHead = await headHas(paths)
            let back = paths.filter { inHead.contains($0) }, gone = paths.filter { !inHead.contains($0) }
            if !gone.isEmpty { try await onPaths(["rm", "-r", "-f", "-q", "--ignore-unmatch"], gone) }
            if !back.isEmpty { try await onPaths(["restore", "--source=HEAD", "--staged", "--worktree"], back) }
        }
        if !unstaged.isEmpty { try await onPaths(["restore", "--worktree"], unstaged) }
        if !untracked.isEmpty { try await onPaths(["clean", "-f", "-d", "-q"], untracked) }
        return snap
    }

    /// Unstages whole rows; a rename takes both of its names, so no half of it stays staged.
    public func unstageChanges(_ changes: [FileChange]) async throws {
        try await unstage(changes.filter(\.staged).flatMap { [$0.path] + ($0.oldPath.map { [$0] } ?? []) })
    }

    private func headHas(_ paths: [String]) async -> Set<String> {
        var out = Set<String>()
        for batch in paths.batches(500) {
            let got = (try? await gitLiteral(["ls-tree", "-r", "-z", "--name-only", "HEAD", "--"] + batch)) ?? ""
            out.formUnion(got.split(separator: "\0").map(String.init))
        }
        return out
    }

    /// Runs a path command in batches, so a large selection never overflows the argument list.
    func onPaths(_ args: [String], _ paths: [String]) async throws {
        for batch in paths.batches(500) { try await gitLiteral(args + ["--"] + batch) }
    }

    // MARK: Ignore

    /// Appends `patterns` to the root `.gitignore`, skipping lines it already has.
    public func ignore(_ patterns: [String]) throws {
        let file = url.appendingPathComponent(".gitignore")
        let current = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        var have = Set(current.split(separator: "\n").map(String.init))
        let new = patterns.filter { !$0.isEmpty && have.insert($0).inserted }
        guard !new.isEmpty else { return }
        let gap = current.isEmpty || current.hasSuffix("\n") ? "" : "\n"
        try (current + gap + new.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
    }

    /// Removes tracked files from git (they stay on disk) and ignores them, so later edits don't show.
    public func stopTracking(_ paths: [String]) async throws {
        guard !paths.isEmpty else { throw WorkingCopyError.nothingSelected }
        try await onPaths(["rm", "-r", "--cached", "-f", "-q"], paths)
        try ignore(paths.map { IgnorePattern.path($0) })
    }

    // MARK: Refs

    /// Looks at a commit or tag without moving any branch (detached HEAD). Git refuses if local edits are in the way.
    public func checkoutDetached(_ rev: String) async throws { try await git(["switch", "--detach", rev]) }
    public func pushAllTags(remote: String) async throws { try await git(["push", remote, "--tags"]) }
    public func deleteRemoteTag(_ name: String, remote: String) async throws { try await git(["push", remote, ":refs/tags/\(name)"]) }
}

/// `.gitignore` lines that mean exactly what they say.
public enum IgnorePattern {
    static func escape(_ s: String) -> String {
        var out = ""
        for c in s { if "\\*?[".contains(c) { out.append("\\") }; out.append(c) }
        if out.hasSuffix(" ") { out.insert("\\", at: out.index(before: out.endIndex)) }
        return out
    }
    /// This one file, not others of the same name elsewhere.
    public static func path(_ p: String) -> String { "/" + escape(p) }
    public static func folder(_ p: String) -> String { "/" + escape(p.hasSuffix("/") ? String(p.dropLast()) : p) + "/" }
    /// Every file with this file's extension, or nil when it has none.
    public static func sameExtension(_ p: String) -> String? {
        let e = (p as NSString).pathExtension
        return e.isEmpty ? nil : "*." + escape(e)
    }
}

extension Array {
    func batches(_ size: Int) -> [[Element]] { stride(from: 0, to: count, by: size).map { Array(self[$0..<Swift.min($0 + size, count)]) } }
}
