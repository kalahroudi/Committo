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
    public var isClean: Bool { conflicts.isEmpty }
}

extension GitRepository {
    /// Previews integrating `ref` into the current branch (merge / squash), or rebasing the current branch onto `ref`.
    /// May write unreachable objects (trees, preview commits) to the object store; refs and the work tree are untouched.
    public func previewIntegration(_ ref: String, strategy: IntegrationStrategy) async throws -> MergePreview {
        switch strategy {
        case .merge, .squash:
            let (tree, conflicts) = try await mergeTree(["HEAD", ref])
            return MergePreview(tree: conflicts.isEmpty ? tree : nil, conflicts: conflicts, stoppedAt: nil)
        case .rebase:
            let upstream = try await git(["rev-parse", "\(ref)^{commit}"]).trimmingCharacters(in: .whitespacesAndNewlines)
            // Same commit selection as `git rebase`: no merges, and commits already upstream (same patch) are dropped.
            let list = try await git(["rev-list", "--reverse", "--no-merges", "--right-only", "--cherry-pick", "\(upstream)...HEAD"])
            var current = upstream
            var tree = try await git(["rev-parse", "\(upstream)^{tree}"]).trimmingCharacters(in: .whitespacesAndNewlines)
            for c in list.split(separator: "\n").map(String.init) {
                let (t, conflicts) = try await mergeTree(["--merge-base=\(c)^", current, c])
                if !conflicts.isEmpty { return MergePreview(tree: nil, conflicts: conflicts, stoppedAt: c) }
                if t == tree { continue }   // became empty: rebase drops it
                current = try await git(["commit-tree", t, "-p", current, "-m", "committo rebase preview"]).trimmingCharacters(in: .whitespacesAndNewlines)
                tree = t
            }
            return MergePreview(tree: tree, conflicts: [], stoppedAt: nil)
        }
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
