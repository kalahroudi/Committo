import Foundation

// What a branch row offers on right-click (Branches and the History graph), and the operations behind the entries
// that act on a branch without switching to it.

public enum BranchAction: String, Sendable, CaseIterable {
    case checkout, newBranch, newTag
    case merge, rebase, reset, cherryPick, restack
    case push, pull, fetch, setUpstream, unsetUpstream
    case compare, compareUpstream, createPR
    case rename, delete, deleteRemote
    case copyName, copySHA
}

public enum BranchActions {
    /// Menu groups for `branch`, in display order. `current` is the checked-out branch ("" when unknown) and
    /// `localNames` every local branch, so a remote branch can offer what needs its local counterpart.
    public static func groups(for branch: Branch, hasRemote: Bool, localNames: Set<String>) -> [[BranchAction]] {
        let here = branch.isCurrent
        var start: [BranchAction] = here ? [] : [.checkout]
        start += [.newBranch, .newTag]
        let integrate: [BranchAction] = here ? [] : [.merge, .rebase, .reset, .cherryPick]
        var sync: [BranchAction] = []
        var compare: [BranchAction] = here ? [] : [.compare]
        var edit: [BranchAction] = []
        if branch.isRemote {
            sync = [.fetch, .setUpstream]
            if localNames.contains(SwitchTarget.remoteBranch(branch.name).localName) { compare.append(.createPR) }
            edit = [.deleteRemote]
        } else {
            if hasRemote { sync.append(.push) }
            if branch.upstream != nil { sync += [.pull, .fetch] }
            if hasRemote { sync.append(.setUpstream) }
            if branch.upstream != nil {
                sync.append(.unsetUpstream)
                compare.append(.compareUpstream)
            }
            if hasRemote { compare.append(.createPR) }
            edit = here ? [.rename] : [.restack, .rename, .delete]
        }
        return [start, integrate, sync, compare, edit, [.copyName, .copySHA]].filter { !$0.isEmpty }
    }
}

/// A remote branch removed from the server, with what is needed to push it back.
public struct DeletedRemoteBranch: Sendable, Equatable {
    public let remote: String, branch: String
    /// `refs/committo/backup/…`, kept 30 days.
    public let backup: String
}

extension GitRepository {
    /// Splits `origin/feature/x` using the configured remotes (a remote name may itself contain `/`).
    public func splitRemoteBranch(_ name: String) async throws -> (remote: String, branch: String) {
        guard let remote = try await remotes().filter({ name.hasPrefix($0 + "/") }).max(by: { $0.count < $1.count }) else {
            throw EngineError(message: "\(name) doesn't belong to a configured remote.")
        }
        return (remote, String(name.dropFirst(remote.count + 1)))
    }

    /// Fast-forwards a local branch from its upstream without checking it out. Git refuses when the branch has its own
    /// commits (not a fast-forward) or is checked out in any worktree.
    public func fastForwardBranch(_ name: String) async throws {
        func config(_ key: String) async -> String? {
            let v = (try? await git(["config", "--get", "branch.\(name).\(key)"]))?.trimmingCharacters(in: .whitespacesAndNewlines)
            return v?.isEmpty == false ? v : nil
        }
        guard let remote = await config("remote"), let ref = await config("merge") else {
            throw EngineError(message: "\(name) has no upstream to pull from.")
        }
        try await git(["fetch", "--no-tags", "--", remote, "\(ref):refs/heads/\(name)"])
    }

    /// Fetches just this branch: a remote branch itself, or a local branch's upstream.
    public func fetchBranch(_ branch: Branch) async throws {
        guard let tracked = branch.isRemote ? branch.name : branch.upstream else {
            throw EngineError(message: "\(branch.name) has no upstream to fetch.")
        }
        let t = try await splitRemoteBranch(tracked)
        try await git(["fetch", "--no-tags", "--", t.remote, "+refs/heads/\(t.branch):refs/remotes/\(t.remote)/\(t.branch)"])
    }

    /// Pushes a local branch where git would push it, setting the upstream when it has none.
    public func publishBranch(_ name: String) async throws {
        let target = try await pushTarget(of: name)
        let tracked = await upstream(of: name) != nil
        try await push(remote: target.remote, branch: target.branch, localBranch: name, setUpstream: !tracked)
    }

    /// Deletes a branch on its remote after saving the tip locally. The delete is leased on the tip last fetched, so it
    /// is refused when someone pushed since.
    public func deleteRemoteBranchKeepingBackup(_ name: String) async throws -> DeletedRemoteBranch {
        let t = try await splitRemoteBranch(name)
        guard let tip = await revParse("refs/remotes/\(name)") else { throw EngineError(message: "\(name) isn't fetched. Fetch \(t.remote) first.") }
        let backup = try await createBackup(label: "remote-\(t.remote)-\(t.branch)", sha: tip)
        do { try await git(["push", "--force-with-lease=refs/heads/\(t.branch):\(tip)", t.remote, ":refs/heads/\(t.branch)"]) } catch {
            _ = try? await git(["update-ref", "-d", backup])
            throw error
        }
        return DeletedRemoteBranch(remote: t.remote, branch: t.branch, backup: backup)
    }

    /// Pushes a deleted remote branch back. Refused when a branch with that name exists there again.
    public func restoreRemoteBranch(_ deleted: DeletedRemoteBranch) async throws {
        try await git(["push", "--force-with-lease=refs/heads/\(deleted.branch):", deleted.remote, "\(deleted.backup):refs/heads/\(deleted.branch)"])
    }
}
