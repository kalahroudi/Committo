import Foundation

/// A multi-step git operation that stopped half way (usually on a conflict) and is waiting for the user.
public enum OperationInProgress: String, Sendable, Equatable {
    case merge, rebase, cherryPick, revert
    /// `git am` stopped on a patch that didn't apply.
    case applyPatches

    public var title: String {
        switch self { case .merge: "Merge"; case .rebase: "Rebase"; case .cherryPick: "Cherry-pick"; case .revert: "Revert"; case .applyPatches: "Apply patches" }
    }
    var verb: String {
        switch self { case .merge: "merge"; case .rebase: "rebase"; case .cherryPick: "cherry-pick"; case .revert: "revert"; case .applyPatches: "am" }
    }
    /// Merge has no `--skip`.
    public var canSkip: Bool { self != .merge }
}

public enum ConflictSide: String, Sendable { case ours, theirs }

extension GitRepository {
    /// What is in progress, if anything. Rebase is checked first: a rebase can leave CHERRY_PICK_HEAD behind.
    public func operationInProgress() async -> OperationInProgress? {
        let fm = FileManager.default
        // `git am` uses rebase-apply too; its "applying" marker tells them apart.
        if let p = try? await gitPath("rebase-apply/applying"), fm.fileExists(atPath: p.path) { return .applyPatches }
        for (name, op) in [("rebase-merge", OperationInProgress.rebase), ("rebase-apply", .rebase), ("MERGE_HEAD", .merge),
                           ("CHERRY_PICK_HEAD", .cherryPick), ("REVERT_HEAD", .revert)] {
            if let p = try? await gitPath(name), fm.fileExists(atPath: p.path) { return op }
        }
        return nil
    }

    /// `git <op> --continue` without opening an editor (the prepared message is kept).
    public func continueOperation(_ op: OperationInProgress) async throws {
        let r = try await Shell.run("git", ["-c", "core.quotepath=off", op.verb, "--continue"], cwd: url, env: ["GIT_EDITOR": "true"])
        guard r.ok else { throw ShellError(command: "git \(op.verb) --continue", result: r) }
    }

    public func skipOperation(_ op: OperationInProgress) async throws {
        guard op.canSkip else { return }
        let r = try await Shell.run("git", [op.verb, "--skip"], cwd: url, env: ["GIT_EDITOR": "true"])
        guard r.ok else { throw ShellError(command: "git \(op.verb) --skip", result: r) }
    }

    /// Returns the branch to where it was before the operation started.
    public func abortOperation(_ op: OperationInProgress) async throws { try await git([op.verb, "--abort"]) }

    /// Resolves a conflicted file by taking one side whole, then stages it.
    /// When the chosen side deleted the file, the deletion is staged instead.
    public func resolve(_ path: String, using side: ConflictSide) async throws {
        try await snapshotConflict(path)
        let r = try await Shell.run("git", ["checkout", "--\(side.rawValue)", "--", path], cwd: url)
        if r.ok { try await git(["add", "--", path]); return }
        if r.stderr.contains("does not have") { try await git(["rm", "-q", "--", path]); return }
        throw ShellError(command: "git checkout --\(side.rawValue) -- \(path)", result: r)
    }

    /// Stages a file the user resolved by hand. Refuses while conflict markers are still in it.
    public func markResolved(_ path: String) async throws {
        let f = url.appendingPathComponent(path)
        if let text = try? String(contentsOf: f, encoding: .utf8), Self.hasConflictMarkers(text) {
            throw EngineError(message: "\(path) still contains conflict markers (<<<<<<< / >>>>>>>). Resolve them first, or take one side.")
        }
        try await snapshotConflict(path)
        try await git(["add", "--", path])
    }

    /// True when the text holds a `<<<<<<< ` line followed later by a `>>>>>>> ` line.
    public static func hasConflictMarkers(_ text: String) -> Bool {
        var sawStart = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("<<<<<<< ") { sawStart = true } else if sawStart && line.hasPrefix(">>>>>>> ") { return true }
        }
        return false
    }

    /// Opens the configured `merge.tool` (if any) for one file. Returns false when no tool is set up.
    public func openMergeTool(_ path: String) async throws -> Bool {
        let tool = (try? await git(["config", "--get", "merge.tool"]))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !tool.isEmpty else { return false }
        try await git(["mergetool", "--no-prompt", "--", path])
        return true
    }
}
