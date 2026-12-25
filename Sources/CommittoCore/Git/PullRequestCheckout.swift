import Foundation

public struct PullRequestCheckout: Equatable, Sendable {
    public enum Outcome: Equatable, Sendable {
        case created, updated, current
        /// The branch has commits or changes of yours, so it was left where it is.
        case keptLocalWork
    }
    public let path: URL
    public let branch: String
    public let outcome: Outcome
}

public struct PullRequestNotSynced: LocalizedError, Sendable {
    public let number: Int
    public var errorDescription: String? { "Pull request #\(number) hasn't been synced yet. Connect once and open it, then it works offline." }
}

/// Local copies of pull requests (SPEC §7.1): a ref per pull request keeps the commits, and a managed worktree holds the files.
extension GitRepository {
    public static func pullRequestRef(_ number: Int) -> String { "refs/committo/pr/\(number)" }

    /// Fetches the head and keeps it under a ref of ours, so it stays available offline and survives `git gc`.
    public func syncPullRequest(_ pr: PullRequest, kind: ProviderKind, remote: String = "origin") async throws {
        guard pr.headSHA.count >= 7, pr.headSHA.allSatisfy(\.isHexDigit) else { throw AgentTestError.headUnavailable(pr.headSHA) }
        try await fetchPullRequestHead(number: pr.number, headRef: pr.headRef, sha: pr.headSHA, kind: kind,
                                       base: pr.baseRef.hasPrefix("-") ? nil : pr.baseRef, remote: remote)
        try await git(["update-ref", Self.pullRequestRef(pr.number), "\(pr.headSHA)^{commit}"])
    }

    public func syncedPullRequestHead(_ number: Int) async -> String? { await revision(Self.pullRequestRef(number)) }

    private func revision(_ rev: String) async -> String? {
        (try? await git(["rev-parse", "--verify", "-q", "\(rev)^{commit}"]))?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Checks the synced head out on `pr/<n>` in a worktree next to the repository. Needs no network.
    /// An existing checkout is moved forward only while it holds nothing of yours.
    public func checkOutPullRequest(_ number: Int) async throws -> PullRequestCheckout {
        guard let head = await syncedPullRequestHead(number) else { throw PullRequestNotSynced(number: number) }
        let branch = "pr/\(number)", key = "branch.\(branch).committohead"
        _ = try? await git(["worktree", "prune"])
        let recorded = (try? await git(["config", "--get", key]))?.trimmingCharacters(in: .whitespacesAndNewlines)
        let tip = await revision("refs/heads/\(branch)")
        let untouched = tip != nil && tip == recorded

        func record() async throws { try await git(["config", key, head]) }

        if let existing = try await worktrees().first(where: { $0.branch == branch }) {
            let path = URL(fileURLWithPath: existing.path)
            if tip == head { try await record(); return PullRequestCheckout(path: path, branch: branch, outcome: .current) }
            guard untouched, await worktreeChanges(existing.path) == 0 else { return PullRequestCheckout(path: path, branch: branch, outcome: .keptLocalWork) }
            // `--keep` refuses rather than overwrite anything that changed since the check above.
            try await GitRepository(url: path).git(["reset", "--keep", head])
            try await record()
            return PullRequestCheckout(path: path, branch: branch, outcome: .updated)
        }

        let path = suggestedWorktreePath(for: branch)
        let outcome: PullRequestCheckout.Outcome
        if tip == nil {
            try await addWorktree(at: path, checkout: .newBranch(branch, from: head))
            outcome = .created
        } else {
            if untouched { try await git(["branch", "-f", branch, head]) }
            try await addWorktree(at: path, checkout: .branch(branch))
            outcome = untouched || tip == head ? .created : .keptLocalWork
        }
        if outcome != .keptLocalWork { try await record() }
        return PullRequestCheckout(path: path, branch: branch, outcome: outcome)
    }

    /// How `method` would land the synced pull request on its base, for the graph in the merge card.
    /// Merge and squash bring the head into the base; rebase replays the head's commits on the base.
    public func previewPullRequestMerge(_ pr: PullRequest, method: MergeMethod, remote: String = "origin") async throws -> IntegrationPreview {
        guard let head = await syncedPullRequestHead(pr.number) else { throw PullRequestNotSynced(number: pr.number) }
        var base: String?
        for candidate in ["refs/remotes/\(remote)/\(pr.baseRef)", "refs/heads/\(pr.baseRef)"] where base == nil { base = await revision(candidate) }
        guard let base else { throw ProviderError(message: "The base branch “\(pr.baseRef)” isn't available locally.") }
        if method == .rebase { return try await previewIntegration(base, mode: .rebase, into: head) }
        return try await previewIntegration(head, mode: method == .squash ? .squash : .mergeCommit, into: base)
    }

    /// The files of a synced pull request worked out from git alone, for when the provider can't be reached.
    public func pullRequestFiles(_ pr: PullRequest, remote: String = "origin") async throws -> [PRFile] {
        guard let head = await syncedPullRequestHead(pr.number) else { throw PullRequestNotSynced(number: pr.number) }
        var base: String?
        for candidate in ["refs/remotes/\(remote)/\(pr.baseRef)", "refs/heads/\(pr.baseRef)"] where base == nil { base = await revision(candidate) }
        guard let base else { throw ProviderError(message: "The base branch “\(pr.baseRef)” isn't available locally.") }
        let range = "\(base)...\(head)"
        let patches = BitbucketProvider.splitDiff(try await git(["diff", "--no-color", "--no-ext-diff", "--no-renames", range, "--"]))
        let status = try await git(["diff", "--name-status", "--no-renames", "-z", range, "--"]).split(separator: "\0").map(String.init)
        var counts: [String: (Int, Int)] = [:]
        for row in try await git(["diff", "--numstat", "--no-renames", "-z", range, "--"]).split(separator: "\0") {
            let f = row.split(separator: "\t", maxSplits: 2).map(String.init)
            if f.count == 3 { counts[f[2]] = (Int(f[0]) ?? 0, Int(f[1]) ?? 0) }
        }
        return stride(from: 0, to: status.count - 1, by: 2).map { i in
            let path = status[i + 1]
            let kind = status[i] == "A" ? "added" : status[i] == "D" ? "removed" : "modified"
            return PRFile(filename: path, status: kind, additions: counts[path]?.0 ?? 0, deletions: counts[path]?.1 ?? 0, patch: patches[path])
        }
    }
}
