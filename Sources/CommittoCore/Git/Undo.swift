import Foundation

/// Undo for working-copy and history operations, built on the snapshots in `ResetFlow.swift`.
///
/// `undoable` saves HEAD, the index and tracked changes under `refs/committo/backup/` before the operation runs;
/// `restore(_:)` puts all three back exactly (`UndoEqualityTests` checks this for commit, amend, reset, cherry-pick and
/// revert). Branch deletion keeps the deleted tip as a backup ref so `restoreBranch` can bring it back.
extension GitRepository {
    /// Snapshot, then run `op`. If `op` throws, the snapshot is dropped and the error is rethrown.
    public func undoable<T>(_ label: String, _ op: (GitRepository) async throws -> T) async throws -> (result: T, snapshot: OperationSnapshot) {
        let snap = try await takeSnapshot(label: "\(await currentBranchName() ?? "detached")-\(label)")
        do { return (try await op(self), snap) } catch { await discardSnapshot(snap); throw error }
    }

    /// Deletes a local branch after saving its tip as a backup ref (kept 30 days, see `pruneBackups`). Returns the backup ref.
    @discardableResult
    public func deleteBranchKeepingBackup(_ name: String, force: Bool = false) async throws -> String {
        let tip = try await git(["rev-parse", "--verify", "--end-of-options", "refs/heads/\(name)"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let backup = try await createBackup(label: "branch-\(name)", sha: tip)
        do { try await deleteBranch(name, force: force) } catch { _ = try? await git(["update-ref", "-d", backup]); throw error }
        return backup
    }

    /// Recreates a branch deleted by `deleteBranchKeepingBackup` at its old tip. Refuses if the name is taken again.
    public func restoreBranch(_ name: String, from backup: String) async throws {
        let sha = try await git(["rev-parse", "--verify", "--end-of-options", backup]).trimmingCharacters(in: .whitespacesAndNewlines)
        try await git(["update-ref", "refs/heads/\(name)", sha, String(repeating: "0", count: sha.count)])
    }
}
