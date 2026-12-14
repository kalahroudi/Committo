import Foundation

// SPEC §7.12: what to do with branches after their pull request merged.
// Detection (provider PR first, then git facts), a safe / needs-a-look split, an apply step that always keeps a
// backup ref, and a 30-day deletion log for Time Machine.

/// A pull request the provider reports as merged. Built from `PullRequest` (state "merged") by the app.
public struct MergedPR: Sendable, Equatable {
    public let number: Int, headRef: String, headSHA: String, baseRef: String
    public let mergedAt: Date?
    public init(number: Int, headRef: String, headSHA: String, baseRef: String = "", mergedAt: Date? = nil) {
        self.number = number; self.headRef = headRef; self.headSHA = headSHA; self.baseRef = baseRef; self.mergedAt = mergedAt
    }
}

/// An open pull request; one whose base is a candidate branch is stacked on it.
public struct OpenPRRef: Sendable, Equatable {
    public let number: Int, headRef: String, baseRef: String
    public init(number: Int, headRef: String, baseRef: String) { self.number = number; self.headRef = headRef; self.baseRef = baseRef }
}

/// Why a branch counts as merged, strongest first.
public enum MergeEvidence: Sendable, Equatable {
    case providerPR(number: Int)
    case ancestor
    case patchEquivalent
    /// The branch's whole change is already in the default branch (squash merge), by comparing trees. Only "probably".
    case squashed
    /// The upstream was deleted after `fetch --prune`. Only "probably".
    case upstreamGone

    public var isConfirmed: Bool {
        switch self { case .providerPR, .ancestor, .patchEquivalent: true; case .squashed, .upstreamGone: false }
    }
    public var label: String {
        switch self {
        case .providerPR(let n): "Pull request #\(n) merged"
        case .ancestor: "Merged into the default branch"
        case .patchEquivalent: "Every commit is already in the default branch (rebase merge)"
        case .squashed: "Probably squash-merged (its changes are in the default branch)"
        case .upstreamGone: "Probably merged (its remote branch was deleted)"
        }
    }
}

public enum CleanupClass: Sendable, Equatable { case safe, needsLook, waiting }

/// What the user can do with a branch that needs a look.
public enum CleanupOption: String, Sendable, Equatable, CaseIterable {
    case keepAsNewBranch, cherryPickExtras, reviewDiff, keep
    public var label: String {
        switch self {
        case .keepAsNewBranch: "Keep as a new branch"
        case .cherryPickExtras: "Move the extra commits to a new branch"
        case .reviewDiff: "Review the diff"
        case .keep: "Keep it"
        }
    }
}

public struct CleanupItem: Identifiable, Sendable, Equatable {
    public var id: String { name }
    public let name: String
    public let tip: String
    public let evidence: [MergeEvidence]
    public let classification: CleanupClass
    /// Plain reasons the branch is not safe (empty when safe).
    public let reasons: [String]
    public let prNumber: Int?
    /// The pull request's last commit: commits after it were added after the merge.
    public let prHeadSHA: String?
    public let isCurrent: Bool
    /// The remote branch this one tracks, when it still exists on the remote as last fetched.
    public let remoteBranch: (remote: String, branch: String)?
    public let worktreePath: String?
    /// Commits on the branch that the merge did not include.
    public let extraCommits: Int
    public let options: [CleanupOption]
    public var primary: MergeEvidence? { evidence.first }
    public var isProbable: Bool { !(primary?.isConfirmed ?? false) }

    public static func == (a: CleanupItem, b: CleanupItem) -> Bool {
        a.name == b.name && a.tip == b.tip && a.evidence == b.evidence && a.classification == b.classification && a.reasons == b.reasons
    }
}

public struct CleanupPolicy: Sendable, Equatable {
    public var protectedPatterns: [String]
    /// Days to wait after the merge before a branch counts as safe (0 = no wait).
    public var waitDays: Int
    public static let defaultProtected = ["main", "master", "develop", "release/*", "hotfix/*"]
    public init(protectedPatterns: [String] = CleanupPolicy.defaultProtected, waitDays: Int = 0) {
        self.protectedPatterns = protectedPatterns; self.waitDays = waitDays
    }
    public func isProtected(_ name: String) -> Bool { protectedPatterns.contains { fnmatch($0, name, 0) == 0 } }
}

public struct BranchCleanupPlan: Sendable, Equatable {
    public let defaultBranch: String
    public let items: [CleanupItem]
    public var safe: [CleanupItem] { items.filter { $0.classification == .safe } }
    public var needsLook: [CleanupItem] { items.filter { $0.classification == .needsLook } }
    public var waiting: [CleanupItem] { items.filter { $0.classification == .waiting } }
}

public struct DeletionLogEntry: Codable, Sendable, Equatable, Identifiable {
    public var id: String { "\(name)@\(tip)@\(deletedAt.timeIntervalSince1970)" }
    public let name: String, tip: String
    public let prNumber: Int?
    public let deletedAt: Date
    public let backupRef: String?
    public let remoteDeleted: Bool
}

public struct CleanupResult: Sendable, Equatable {
    public var deleted: [DeletionLogEntry] = []
    public var skipped: [(name: String, reason: String)] = []
    public var switchedTo: String?
    public var warnings: [String] = []
    public static func == (a: CleanupResult, b: CleanupResult) -> Bool {
        a.deleted == b.deleted && a.switchedTo == b.switchedTo && a.warnings == b.warnings && a.skipped.map(\.name) == b.skipped.map(\.name)
    }
}

extension GitRepository {
    static let deletionLogDays = 30

    /// The repository's default branch: `origin/HEAD`, else `main`, `master`, `develop`, else the current branch.
    public func defaultBranchName() async -> String {
        if let s = (try? await git(["symbolic-ref", "--short", "-q", "refs/remotes/origin/HEAD"]))?.trimmingCharacters(in: .whitespacesAndNewlines),
           s.hasPrefix("origin/") { return String(s.dropFirst(7)) }
        for c in ["main", "master", "develop"] {
            let local = await revParse("refs/heads/\(c)"), remote = await revParse("refs/remotes/origin/\(c)")
            if local != nil || remote != nil { return c }
        }
        return (try? await currentBranch()) ?? "main"
    }

    // MARK: Plan

    /// Classifies every local branch that looks merged. Reads only; nothing changes.
    /// - mergedPRs / openPRs: from the provider (empty when offline or no account): git facts then decide alone, and the
    ///   squash and "upstream gone" checks are only ever "probably merged".
    /// - busyBranches: branches an agent is running on.
    public func branchCleanupPlan(mergedPRs: [MergedPR] = [], openPRs: [OpenPRRef] = [], policy: CleanupPolicy = CleanupPolicy(),
                                  busyBranches: Set<String> = [], now: Date = Date()) async throws -> BranchCleanupPlan {
        let def = await defaultBranchName()
        // Compare with the default branch as it is locally and on the remote (either one containing the work counts).
        var targets: [String] = []
        for ref in ["refs/heads/\(def)", "refs/remotes/origin/\(def)"] { if await revParse(ref) != nil { targets.append(ref) } }
        guard !targets.isEmpty else { throw EngineError(message: "No default branch found (\(def)).") }
        var targetTips: Set<String> = []
        for t in targets { if let s = await revParse(t) { targetTips.insert(s) } }

        let fmt = "%(refname:short)%1f%(objectname)%1f%(upstream:short)%1f%(upstream:track,nobracket)%1f%(upstream:remotename)%1f%(HEAD)"
        let rows = try await git(["for-each-ref", "--format=\(fmt)", "refs/heads"]).split(separator: "\n").map { $0.components(separatedBy: "\u{1f}") }
        let worktrees = (try? await worktrees()) ?? []
        let stashBranches = Set(((try? await stashes(countFilesFor: 0)) ?? []).compactMap(\.branch))
        let dirtyHere = ((try? await git(["status", "--porcelain"])) ?? "").isEmpty == false

        var items: [CleanupItem] = []
        for f in rows where f.count >= 6 {
            let name = f[0], tip = f[1], upstream = f[2], track = f[3], remote = f[4], isCurrent = f[5] == "*"
            if name == def || policy.isProtected(name) { continue }

            let pr = mergedPRs.first { $0.headRef == name } ?? mergedPRs.first { $0.headSHA == tip }
            var evidence: [MergeEvidence] = []
            if let pr { evidence.append(.providerPR(number: pr.number)) }
            var inTarget = false
            for t in targets where await isAncestor(tip, of: t) { inTarget = true }
            if inTarget { if !targetTips.contains(tip) || pr != nil || track == "gone" { evidence.append(.ancestor) } }
            else {
                var patch = false, squash = false
                for t in targets {
                    if await patchEquivalent(tip, into: t) { patch = true }
                    if await squashEquivalent(tip, into: t) { squash = true }
                }
                if patch { evidence.append(.patchEquivalent) } else if squash { evidence.append(.squashed) }
            }
            if track == "gone" { evidence.append(.upstreamGone) }
            // A brand-new branch with no commits of its own is "merged" to git, but there is nothing to clean up.
            if evidence.isEmpty || (evidence == [.ancestor] && targetTips.contains(tip)) { continue }
            evidence.sort { $0.rank < $1.rank }

            var reasons: [String] = []
            var extra = 0
            let confirmedByGit = evidence.contains { $0 == .ancestor || $0 == .patchEquivalent }
            if let pr, !confirmedByGit {
                if await revParse(pr.headSHA) != nil {
                    extra = await countCommits("\(tip)", excluding: targets + [pr.headSHA])
                    if extra > 0 { reasons.append("\(extra) commit\(extra == 1 ? "" : "s") added after the merge") }
                } else {
                    reasons.append("The pull request's last commit isn't here yet. Fetch, then check again")
                }
            } else if pr == nil, !(evidence.first?.isConfirmed ?? false) {
                reasons.append(evidence.contains(.upstreamGone) && !evidence.contains(.squashed)
                               ? "Probably merged: its remote branch is gone, but no merged pull request was found"
                               : "Probably squash-merged: no merged pull request was found to confirm it")
            }
            let wt = worktrees.first { $0.branch == name }
            if isCurrent, dirtyHere { reasons.append("You have uncommitted changes on it") }
            else if let wt, !wt.isMain, await worktreeChanges(wt.path) > 0 { reasons.append("Its worktree has uncommitted changes") }
            if busyBranches.contains(name) { reasons.append("An agent is running on it") }
            for p in openPRs where p.baseRef == name { reasons.append("Pull request #\(p.number) (\(p.headRef)) is stacked on it. Restack it first") }
            if stashBranches.contains(name) { reasons.append("A stash was made on it") }

            var cls: CleanupClass = reasons.isEmpty ? .safe : .needsLook
            if cls == .safe, policy.waitDays > 0, let at = pr.flatMap(\.mergedAt), now < at.addingTimeInterval(Double(policy.waitDays) * 86_400) {
                cls = .waiting
                reasons.append("Waiting \(policy.waitDays) day\(policy.waitDays == 1 ? "" : "s") after the merge")
            }
            var remoteBranch: (String, String)?
            if !upstream.isEmpty, track != "gone", !remote.isEmpty, remote != "." {
                remoteBranch = (remote, upstream.hasPrefix(remote + "/") ? String(upstream.dropFirst(remote.count + 1)) : upstream)
            }
            var options: [CleanupOption] = [.keepAsNewBranch]
            if extra > 0 { options.append(.cherryPickExtras) }
            options += [.reviewDiff, .keep]
            items.append(CleanupItem(name: name, tip: tip, evidence: evidence, classification: cls, reasons: reasons, prNumber: pr?.number, prHeadSHA: pr?.headSHA,
                                     isCurrent: isCurrent, remoteBranch: remoteBranch, worktreePath: wt.flatMap { $0.isMain ? nil : $0.path },
                                     extraCommits: extra, options: cls == .safe ? [] : options))
        }
        items.sort { ($0.classification == .safe ? 0 : 1, $0.name) < ($1.classification == .safe ? 0 : 1, $1.name) }
        return BranchCleanupPlan(defaultBranch: def, items: items)
    }

    func countCommits(_ tip: String, excluding: [String]) async -> Int {
        var a = ["rev-list", "--count", tip]
        for e in excluding { a += ["--not", e] }
        return Int((try? await git(a))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? 0
    }

    /// Rebase merge: every commit of `tip` has a patch-equivalent commit in `target` (`git cherry` shows only `-`).
    func patchEquivalent(_ tip: String, into target: String) async -> Bool {
        guard let out = try? await git(["cherry", target, tip]) else { return false }
        let lines = out.split(separator: "\n")
        return !lines.isEmpty && lines.allSatisfy { $0.hasPrefix("-") }
    }

    /// Squash merge: the branch's final tree, as one commit on its fork point, is patch-equivalent to a commit in `target`.
    func squashEquivalent(_ tip: String, into target: String) async -> Bool {
        guard let base = (try? await git(["merge-base", target, tip]))?.trimmingCharacters(in: .whitespacesAndNewlines), !base.isEmpty,
              let squashed = (try? await git(["commit-tree", "\(tip)^{tree}", "-p", base, "-m", "squash"]))?.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
        return await patchEquivalent(squashed, into: target)
    }

    // MARK: Apply

    /// Deletes the chosen branches. Safe ones go without asking; a needs-a-look branch is only deleted when its name is in `explicit`.
    /// In order: switch off the branch (stashing changes, fast-forward pull of the default branch), remove its clean worktree,
    /// delete it locally with a backup ref and a log entry, then (only when asked) on the remote. Nothing here uses force on the remote.
    public func applyBranchCleanup(plan: BranchCleanupPlan, names: [String], deleteRemote: Bool = false,
                                   explicit: Set<String> = [], now: Date = Date()) async throws -> CleanupResult {
        var result = CleanupResult()
        for name in names {
            guard let item = plan.items.first(where: { $0.name == name }) else { result.skipped.append((name, "Not in the plan")); continue }
            if item.classification != .safe && !explicit.contains(name) {
                result.skipped.append((name, item.reasons.first ?? "Needs a look first")); continue
            }
            guard await revParse("refs/heads/\(name)") == item.tip else {
                result.skipped.append((name, "It changed since the plan was made")); continue
            }
            let nowOn = try? await currentBranch()
            if item.isCurrent || nowOn == name {
                do { try await leave(branch: name, defaultBranch: plan.defaultBranch, &result) }
                catch { result.skipped.append((name, "Couldn't switch to \(plan.defaultBranch): \(error.localizedDescription)")); continue }
            }
            if let wt = item.worktreePath {
                do { try await removeWorktree(wt) } catch { result.skipped.append((name, "Its worktree couldn't be removed: \(error.localizedDescription)")); continue }
            }
            let backup: String
            do { backup = try await deleteBranchKeepingBackup(name, force: true) }
            catch { result.skipped.append((name, error.localizedDescription)); continue }
            var remoteDeleted = false
            if deleteRemote, let rb = item.remoteBranch, await revParse("refs/remotes/\(rb.remote)/\(rb.branch)") != nil {
                do { try await deleteRemoteBranch("\(rb.remote)/\(rb.branch)"); remoteDeleted = true }
                catch { result.warnings.append("\(name) was deleted here, but not on \(rb.remote): \(error.localizedDescription)") }
            }
            let entry = DeletionLogEntry(name: name, tip: item.tip, prNumber: item.prNumber, deletedAt: now, backupRef: backup, remoteDeleted: remoteDeleted)
            try? await appendDeletion(entry)
            result.deleted.append(entry)
        }
        return result
    }

    private func leave(branch: String, defaultBranch: String, _ result: inout CleanupResult) async throws {
        if !((try? await git(["status", "--porcelain"])) ?? "").isEmpty {
            try await git(["stash", "push", "--include-untracked", "-m", "Committo: before cleaning up \(branch)"])
            result.warnings.append("Your changes are in a stash (Branches → Stashes).")
        }
        if await revParse("refs/heads/\(defaultBranch)") != nil { try await git(["switch", defaultBranch]) }
        else { try await git(["switch", "--track", "origin/\(defaultBranch)"]) }
        result.switchedTo = defaultBranch
        if await upstream(of: defaultBranch) != nil {
            do { try await git(["pull", "--ff-only"]) } catch { result.warnings.append("Couldn't fast-forward \(defaultBranch): \(error.localizedDescription)") }
        }
    }

    // MARK: Keep (needs-a-look options)

    /// Keeps a merged-looking branch's work: renames it and drops its upstream, so it is no longer tied to the merged pull request.
    public func keepAsNewBranch(_ name: String, newName: String) async throws {
        try await renameBranch(name, to: newName)
        _ = try? await git(["branch", "--unset-upstream", newName])
    }

    /// Puts the commits added after the merge (`<pr head>..<branch>`) on a new branch off the default branch, in a temporary
    /// worktree, so the working copy is never touched. A conflict aborts and leaves nothing behind.
    public func moveExtraCommits(of name: String, after prHead: String, toNewBranch newName: String, onto defaultBranch: String) async throws {
        let commits = try await git(["rev-list", "--reverse", "--no-merges", "\(prHead)..refs/heads/\(name)"]).split(separator: "\n").map(String.init)
        guard !commits.isEmpty else { throw EngineError(message: "\(name) has no commits after the merge.") }
        let base = await revParse("refs/remotes/origin/\(defaultBranch)") ?? defaultBranch
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("committo-pick-\(UUID().uuidString)")
        try await git(["worktree", "add", "--detach", tmp.path, base])
        do {
            _ = try await Shell.check("git", ["cherry-pick"] + commits, cwd: tmp)
            let head = try await Shell.check("git", ["rev-parse", "HEAD"], cwd: tmp).trimmingCharacters(in: .whitespacesAndNewlines)
            try await git(["update-ref", "refs/heads/\(newName)", head, String(repeating: "0", count: head.count)])
        } catch {
            _ = try? await Shell.check("git", ["cherry-pick", "--abort"], cwd: tmp)
            _ = try? await git(["worktree", "remove", "--force", tmp.path])
            throw error
        }
        _ = try? await git(["worktree", "remove", "--force", tmp.path])
    }

    // MARK: Deletion log (Time Machine)

    func deletionLogURL() async throws -> URL { try await gitPath("committo-branch-deletions.json") }

    func appendDeletion(_ e: DeletionLogEntry) async throws {
        var all = (try? await readDeletionLog()) ?? []
        all.append(e)
        try await write(log: all)
    }

    private func write(log: [DeletionLogEntry]) async throws {
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .secondsSince1970
        try enc.encode(log).write(to: try await deletionLogURL(), options: .atomic)
    }

    func readDeletionLog() async throws -> [DeletionLogEntry] {
        let u = try await deletionLogURL()
        guard let d = try? Data(contentsOf: u) else { return [] }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .secondsSince1970
        return try dec.decode([DeletionLogEntry].self, from: d)
    }

    /// Branches deleted by cleanup in the last 30 days, newest first. Older entries (and their backup refs) are dropped.
    public func deletedBranches(now: Date = Date()) async -> [DeletionLogEntry] {
        guard let all = try? await readDeletionLog() else { return [] }
        let cutoff = now.addingTimeInterval(-Double(Self.deletionLogDays) * 86_400)
        let keep = all.filter { $0.deletedAt >= cutoff }
        if keep.count != all.count {
            for old in all where old.deletedAt < cutoff { if let r = old.backupRef { _ = try? await git(["update-ref", "-d", r]) } }
            try? await write(log: keep)
        }
        return keep.sorted { $0.deletedAt > $1.deletedAt }
    }

    /// Brings a cleaned-up branch back at its old tip (from the log, so it works even after the backup ref was pruned,
    /// as long as git still has the commit). Refuses when the name is taken again.
    public func restoreDeletedBranch(_ entry: DeletionLogEntry) async throws {
        guard await revParse(entry.tip) != nil else {
            throw EngineError(message: "git no longer has the commits of \(entry.name). Restore it from the pull request head on the provider.")
        }
        do { try await git(["update-ref", "refs/heads/\(entry.name)", entry.tip, String(repeating: "0", count: entry.tip.count)]) }
        catch { throw EngineError(message: "A branch named \(entry.name) exists again. Rename or delete it first.") }
        let rest = ((try? await readDeletionLog()) ?? []).filter { $0.id != entry.id }
        try? await write(log: rest)
    }
}

extension MergeEvidence {
    var rank: Int {
        switch self { case .providerPR: 0; case .ancestor: 1; case .patchEquivalent: 2; case .squashed: 3; case .upstreamGone: 4 }
    }
}
