import Foundation

/// How `git pull` joins the remote branch into yours. Stored per repository as `pull.rebase` / `pull.ff`.
public enum PullStrategy: String, Sendable, CaseIterable, Identifiable {
    case fastForwardOnly, merge, rebase
    public var id: String { rawValue }
    public var title: String {
        switch self { case .fastForwardOnly: "Fast-forward only"; case .merge: "Merge"; case .rebase: "Rebase" }
    }
}

/// What a push to `remote/branch` would do, read before pushing (the remote-tracking ref is fetched first).
public struct PushPreview: Sendable, Equatable {
    public let remote: String
    public let remoteBranch: String
    public let localBranch: String
    public let localHead: String
    /// Tip of the remote branch as last fetched; nil when the branch doesn't exist on the remote.
    public let remoteHead: String?
    /// Commits the push sends: in local, not on the remote (newest first).
    public let outgoing: [Commit]
    /// Commits on the remote that are not in local: a lease push removes them from the remote branch (newest first).
    public let lost: [Commit]
    /// True when the remote tip was once the tip of the local branch (its reflog has it): the history was rewritten here
    /// (rebase, amend, reset) rather than someone else pushing new work.
    public let rewrittenLocally: Bool

    /// A normal push would be refused.
    public var needsForce: Bool { !lost.isEmpty }
}

/// Why a normal push was refused, decided after fetching.
public enum PushRejection: Sendable, Equatable {
    /// The remote still has history that was rewritten here; a lease push on `expectedRemote` replaces it.
    case rewritten(expectedRemote: String, lost: Int)
    /// Someone else pushed commits you don't have: pull first.
    case remoteAhead(Int)
}

extension GitRepository {
    public func remotes() async throws -> [String] {
        try await git(["remote"]).split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// Upstream of `branch` (default: the current branch) as (remote, branch on the remote), if one is set.
    public func upstream(of branch: String? = nil) async -> (remote: String, branch: String)? {
        guard let b = try? await resolveLocalBranch(branch),
              let remote = try? await git(["config", "--get", "branch.\(b).remote"]).trimmingCharacters(in: .whitespacesAndNewlines),
              let merge = try? await git(["config", "--get", "branch.\(b).merge"]).trimmingCharacters(in: .whitespacesAndNewlines),
              !remote.isEmpty, remote != "." else { return nil }
        return (remote, merge.hasPrefix("refs/heads/") ? String(merge.dropFirst(11)) : merge)
    }

    /// Where a plain push of `branch` goes, the way git decides it: `branch.<b>.pushRemote`, then `remote.pushDefault`,
    /// then the upstream remote, then `origin` (or the only remote). The remote branch is the upstream's name when pushing
    /// to the upstream remote, otherwise the same name (fork setups pull from `upstream` but push to `origin`).
    public func pushTarget(of branch: String? = nil) async throws -> (remote: String, branch: String) {
        let b = try await resolveLocalBranch(branch)
        func cfg(_ k: String) async -> String? {
            let v = (try? await git(["config", "--get", k]))?.trimmingCharacters(in: .whitespacesAndNewlines)
            return v?.isEmpty == false ? v : nil
        }
        let up = await upstream(of: b)
        var remote = await cfg("branch.\(b).pushRemote")
        if remote == nil { remote = await cfg("remote.pushDefault") }
        if remote == nil { remote = up?.remote }
        if remote == nil {
            let all = (try? await remotes()) ?? []
            remote = all.contains("origin") ? "origin" : (all.first ?? "origin")
        }
        let r = remote ?? "origin"
        return (r, up?.remote == r ? up?.branch ?? b : b)
    }

    /// Branch names on `remote` as last fetched (`refs/remotes/<remote>/*`, without `HEAD`).
    public func remoteBranchNames(_ remote: String) async throws -> [String] {
        let prefix = "refs/remotes/\(remote)/"
        return try await git(["for-each-ref", "--format=%(refname)", prefix]).split(separator: "\n")
            .map { String($0.dropFirst(prefix.count)) }.filter { !$0.isEmpty && $0 != "HEAD" }
    }

    func resolveLocalBranch(_ branch: String?) async throws -> String {
        if let branch, !branch.isEmpty { return branch }
        return try await git(["symbolic-ref", "--short", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The commit a ref points at, or nil when it doesn't exist.
    public func revParse(_ ref: String) async -> String? {
        let s = (try? await git(["rev-parse", "--verify", "-q", ref + "^{commit}"]))?.trimmingCharacters(in: .whitespacesAndNewlines)
        return s?.isEmpty == false ? s : nil
    }

    func commits(_ range: String, limit: Int) async throws -> [Commit] {
        try await git(["log", "-n", "\(limit)", "--format=" + GitParse.logFormat, range])
            .split(separator: "\u{1E}").compactMap { GitParse.commit(record: String($0)) }
    }

    /// Reads what pushing `localBranch` (default: current) to `remote/remoteBranch` would send and remove.
    /// `fetch` refreshes the remote-tracking ref first so the comparison is against the remote as it is now.
    /// `expectedRemote` compares against that SHA instead of the fetched tip (the SHA a lease will protect).
    public func pushPreview(remote: String, remoteBranch: String? = nil, localBranch: String? = nil,
                            expectedRemote: String? = nil, fetch: Bool = true, limit: Int = 200) async throws -> PushPreview {
        let local = try await resolveLocalBranch(localBranch)
        let target = (remoteBranch?.isEmpty == false ? remoteBranch : nil) ?? local
        if fetch {
            // Only this branch; a missing remote branch isn't an error (it'll be created).
            _ = try? await git(["fetch", "--no-tags", remote, "+refs/heads/\(target):refs/remotes/\(remote)/\(target)"])
        }
        guard let head = await revParse("refs/heads/\(local)") else { throw EngineError(message: "\(local) has no commits to push.") }
        var tip = expectedRemote.flatMap { $0.isEmpty ? nil : $0 }
        if tip == nil { tip = await revParse("refs/remotes/\(remote)/\(target)") }
        guard let tip else {
            let out = try await commits(head, limit: limit)
            return PushPreview(remote: remote, remoteBranch: target, localBranch: local, localHead: head, remoteHead: nil,
                               outgoing: out, lost: [], rewrittenLocally: false)
        }
        guard await revParse(tip) != nil else {
            throw EngineError(message: "The remote tip \(tip.prefix(7)) isn't in this repository. Fetch \(remote) first.")
        }
        async let out = commits("\(tip)..\(head)", limit: limit)
        async let lost = commits("\(head)..\(tip)", limit: limit)
        let reflog = (try? await git(["reflog", "show", "-n", "1000", "--format=%H", "refs/heads/\(local)"])) ?? ""
        let rewritten = reflog.split(separator: "\n").contains { $0 == tip }
        return PushPreview(remote: remote, remoteBranch: target, localBranch: local, localHead: head, remoteHead: tip,
                           outgoing: try await out, lost: try await lost, rewrittenLocally: rewritten)
    }

    /// Pushes `localBranch` (default: current) to `remote/branch` (default: the same name).
    /// - leaseOn: nil for a normal push (git refuses anything that drops remote commits). Otherwise a force-with-lease that
    ///   succeeds only while the remote branch is still exactly at that SHA; "" means the branch must not exist yet.
    /// - plainForce: advanced, off by default: `--force`, with no check that the remote is where you last saw it.
    ///   Refused when the remote branch matches one of `protectedPatterns` or is the remote's default branch.
    /// - backup: before a lease push, keep the remote tip being replaced as `refs/committo/backup/…` so it can be restored.
    /// - skipHooks: `--no-verify`, so the pre-push hook does not run for this push.
    /// Returns the backup ref, if one was written.
    @discardableResult
    public func push(remote: String = "origin", branch: String? = nil, localBranch: String? = nil, setUpstream: Bool = false,
                     tags: Bool = false, leaseOn: String? = nil, backup: Bool = true, skipHooks: Bool = false, plainForce: Bool = false,
                     protectedPatterns: [String] = CleanupPolicy.defaultProtected) async throws -> String? {
        let local = try await resolveLocalBranch(localBranch)
        let target = (branch?.isEmpty == false ? branch : nil) ?? local
        var a = ["push"]
        var backupRef: String?
        var replaced = leaseOn
        if plainForce {
            if await isProtectedRemoteBranch(target, remote: remote, patterns: protectedPatterns) {
                throw ResetFlowError.plainForceRefused("\(target) is protected")
            }
            // Best effort: keep what is there now. A branch that doesn't exist yet has nothing to keep.
            _ = try? await git(["fetch", "--no-tags", remote, "+refs/heads/\(target):refs/remotes/\(remote)/\(target)"])
            replaced = await revParse("refs/remotes/\(remote)/\(target)")
            a.append("--force")
        } else if let leaseOn {
            a.append("--force-with-lease=refs/heads/\(target):\(leaseOn)")
        }
        if let leaseOn = replaced {
            if backup, !leaseOn.isEmpty, await revParse(leaseOn) != nil {
                let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "")
                let ref = "\(Self.backupPrefix)\(stamp)-\(remote)-\(target.replacingOccurrences(of: "/", with: "-"))"
                try await git(["update-ref", ref, leaseOn])
                backupRef = ref
            }
        }
        if setUpstream { a.append("--set-upstream") }
        if tags { a.append("--tags") }
        if skipHooks { a.append("--no-verify") }
        a += [remote, "refs/heads/\(local):refs/heads/\(target)"]
        do { try await git(a) } catch {
            if let backupRef { _ = try? await git(["update-ref", "-d", backupRef]) }   // nothing was replaced
            throw error
        }
        return backupRef
    }

    /// A branch plain force push refuses: it matches a protected pattern, or the remote's HEAD points at it.
    public func isProtectedRemoteBranch(_ branch: String, remote: String, patterns: [String]) async -> Bool {
        if CleanupPolicy(protectedPatterns: patterns).isProtected(branch) { return true }
        let head = (try? await git(["ls-remote", "--symref", remote, "HEAD"])) ?? ""
        return head.split(separator: "\n").contains { $0 == "ref: refs/heads/\(branch)\tHEAD" }
    }

    /// After a normal push was refused: fetches and says whether the history was rewritten here (offer a lease push)
    /// or the remote simply has new commits (pull first). Nil when nothing is actually in the way any more.
    public func diagnoseRejectedPush(remote: String, remoteBranch: String? = nil) async throws -> PushRejection? {
        let p = try await pushPreview(remote: remote, remoteBranch: remoteBranch)
        guard let tip = p.remoteHead, !p.lost.isEmpty else { return nil }
        return p.rewrittenLocally ? .rewritten(expectedRemote: tip, lost: p.lost.count) : .remoteAhead(p.lost.count)
    }

    // MARK: Pull

    /// The repository's pull default: `pull.rebase=true` → rebase, `false` → merge (unless `pull.ff=only`), unset → fast-forward only.
    public func pullDefault() async -> PullStrategy {
        let rebase = (try? await git(["config", "--get", "pull.rebase"]))?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let ff = (try? await git(["config", "--get", "pull.ff"]))?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch rebase {
        case "true", "merges", "interactive", "i", "m", "yes", "on", "1": return .rebase
        case "false", "no", "off", "0": return ff == "only" ? .fastForwardOnly : .merge
        default: return .fastForwardOnly
        }
    }

    /// Saves the pull default in this repository's own config (never the global one).
    public func setPullDefault(_ s: PullStrategy) async throws {
        func unset(_ k: String) async { _ = try? await git(["config", "--local", "--unset", k]) }
        switch s {
        case .rebase: try await git(["config", "--local", "pull.rebase", "true"]); await unset("pull.ff")
        case .merge: try await git(["config", "--local", "pull.rebase", "false"]); await unset("pull.ff")
        case .fastForwardOnly: await unset("pull.rebase"); try await git(["config", "--local", "pull.ff", "only"])
        }
    }

    /// Pulls with an explicit strategy, overriding whatever the config says. Nil uses the repository default.
    public func pull(strategy: PullStrategy?) async throws {
        let s: PullStrategy
        if let strategy { s = strategy } else { s = await pullDefault() }
        switch s {
        case .rebase: try await git(["pull", "--rebase", "--autostash"])
        case .merge: try await git(["pull", "--no-rebase", "--ff", "--no-edit"])
        case .fastForwardOnly: try await git(["pull", "--ff-only"])
        }
    }
}
