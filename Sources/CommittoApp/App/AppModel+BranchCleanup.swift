import SwiftUI
import CommittoCore

/// A restack the user is about to confirm: the plan, and the open pull requests to point at their new base afterwards.
struct RestackRequest: Identifiable {
    let id = UUID()
    let plan: RestackPlan
    let title: String
    var push = true
}

extension AppModel {
    // MARK: Provider

    /// The hosting provider and `owner/repo` for the open repository, when an account for its remote exists.
    func hostingContext() async -> (provider: HostingProvider, slug: String)? {
        guard let repo = current, let remote = await repo.remoteURL(), let (kind, host, path) = PullRequestsView.parse(remote),
              let acct = accounts.first(where: { $0.provider == kind && $0.host == host }),
              let token = await AccountStore.shared.resolveToken(for: acct), let p = Providers.make(for: acct, token: token) else { return nil }
        return (p, path)
    }

    // MARK: Plan

    /// Reads merged and open pull requests (when there is an account) and classifies the local branches.
    func loadCleanupPlan() async -> BranchCleanupPlan? {
        guard let r = current else { return nil }
        var merged: [MergedPR] = [], open: [OpenPRRef] = []
        if let (p, slug) = await hostingContext() {
            if let prs = try? await p.pullRequests(repo: slug, state: "closed") {
                merged = prs.filter { $0.state == "merged" }.map { MergedPR(number: $0.number, headRef: $0.headRef, headSHA: $0.headSHA, baseRef: $0.baseRef, mergedAt: $0.updatedAt) }
            }
            if let prs = try? await p.pullRequests(repo: slug, state: "open") { open = prs.map { OpenPRRef(number: $0.number, headRef: $0.headRef, baseRef: $0.baseRef) } }
        }
        let busy = Set(lens.filter(\.isLive).map(\.branch))
        let plan = try? await r.branchCleanupPlan(mergedPRs: merged, openPRs: open, policy: cleanupPolicy, busyBranches: busy)
        guard current?.url == r.url else { return nil }
        cleanupPlan = plan
        deletedBranches = await r.deletedBranches()
        pendingRestack = await r.pendingRestack()
        return plan
    }

    var cleanupPolicy: CleanupPolicy {
        let d = UserDefaults.standard
        let pats = (d.string(forKey: "cleanupProtected") ?? CleanupPolicy.defaultProtected.joined(separator: ","))
            .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return CleanupPolicy(protectedPatterns: pats, waitDays: max(d.integer(forKey: "cleanupWaitDays"), 0))
    }

    // MARK: Apply

    func cleanUp(_ plan: BranchCleanupPlan, names: [String], deleteRemote: Bool, explicit: Set<String> = []) {
        let n = names.count
        perform("Cleaning up \(n) branch\(n == 1 ? "" : "es")", key: "cleanup") { [weak self] r in
            let res = try await r.applyBranchCleanup(plan: plan, names: names, deleteRemote: deleteRemote, explicit: explicit)
            await MainActor.run { self?.postCleanupNotice(res, repo: r) }
            _ = await self?.loadCleanupPlan()
        }
    }

    private func postCleanupNotice(_ res: CleanupResult, repo r: GitRepository) {
        var lines: [String] = []
        if let s = res.switchedTo { lines.append("Switched to \(s) and pulled it.") }
        lines += res.warnings
        lines += res.skipped.map { "Kept \($0.name): \($0.reason)" }
        let entries = res.deleted
        let title = entries.isEmpty ? "Nothing was deleted" : "Deleted \(entries.count) branch\(entries.count == 1 ? "" : "es")"
        let actions = entries.isEmpty ? [] : [NoticeAction(title: "Undo") { [weak self] in
            self?.perform("Restoring branches", key: "cleanup-undo", success: "Restored \(entries.count) branch\(entries.count == 1 ? "" : "es")") { r in
                for e in entries { try await r.restoreDeletedBranch(e) }
            }
        }]
        ops.post(Notice(kind: entries.isEmpty ? .info : .success, title: title,
                        suggestion: entries.isEmpty ? nil : "Time Machine keeps them 30 days. Remote branches deleted by the provider stay on the pull request.",
                        details: lines.isEmpty ? nil : lines.joined(separator: "\n"), actions: actions))
    }

    func restoreDeleted(_ e: DeletionLogEntry) {
        perform("Restoring \(e.name)", key: "restore-branch:\(e.id)", success: "Restored \(e.name)") { try await $0.restoreDeletedBranch(e) }
    }

    func keepAsNewBranch(_ name: String, newName: String) {
        perform("Keeping \(name)", key: "keep:\(name)", success: "Kept as \(newName); it is no longer tied to the merged pull request") { try await $0.keepAsNewBranch(name, newName: newName) }
    }

    func moveExtraCommits(_ item: CleanupItem, newName: String, defaultBranch: String) {
        perform("Moving commits", key: "keep:\(item.name)", success: "Created \(newName) from \(defaultBranch) with the commits added after the merge") { r in
            guard let head = item.prHeadSHA else { throw EngineError(message: "Can't find where the merged pull request ended on \(item.name).") }
            try await r.moveExtraCommits(of: item.name, after: head, toNewBranch: newName, onto: defaultBranch)
        }
    }

    // MARK: After an in-app merge

    /// After a pull request merged here: fetch, look at its branch, and offer to switch, pull and delete it.
    func offerCleanupAfterMerge(headRef: String) {
        guard let r = current else { return }
        ops.run("cleanup-offer", "Checking \(headRef) after the merge", serial: false, quiet: true) { [weak self] _ in
            try? await r.fetch()
            guard let self else { return }
            // The provider may take a moment to report the merge; the PR is merged by now, so ask again once.
            var plan = await self.loadCleanupPlan()
            if plan?.items.contains(where: { $0.name == headRef }) != true { try? await Task.sleep(for: .seconds(2)); plan = await self.loadCleanupPlan() }
            guard let plan, let item = plan.items.first(where: { $0.name == headRef }) else { return }
            await MainActor.run {
                if item.classification == .safe {
                    self.ops.post(Notice(kind: .info, title: "\(headRef) is merged",
                                         suggestion: "Switch to \(plan.defaultBranch), pull, and delete the branch? Time Machine keeps it 30 days.",
                                         actions: [NoticeAction(title: "Clean up") { [weak self] in self?.cleanUp(plan, names: [headRef], deleteRemote: false) },
                                                   NoticeAction(title: "Review…") { [weak self] in self?.showCleanup = true }]))
                } else {
                    self.ops.post(Notice(kind: .info, title: "\(headRef) is merged, but needs a look",
                                         suggestion: item.reasons.first, actions: [NoticeAction(title: "Review…") { [weak self] in self?.showCleanup = true }]))
                }
            }
        }
    }

    // MARK: Restack

    func requestRestack(after merged: CleanupItem, plan: BranchCleanupPlan) {
        guard let r = current else { return }
        ops.run("restack-plan", "Planning the restack", serial: false, quiet: true) { [weak self] _ in
            let p = try await r.restackPlan(afterMerging: merged.name, mergedTip: merged.tip, onto: plan.defaultBranch)
            await MainActor.run { self?.restackRequest = RestackRequest(plan: p, title: "Restack onto \(plan.defaultBranch) after \(merged.name) merged") }
        }
    }

    func requestRestack(branch: String, onto base: String) {
        guard let r = current else { return }
        ops.run("restack-plan", "Planning the restack", serial: false, quiet: true) { [weak self] _ in
            let p = try await r.restackPlan(branch: branch, onto: base)
            await MainActor.run { self?.restackRequest = RestackRequest(plan: p, title: "Move \(branch) onto \(base)") }
        }
    }

    func runRestack(_ req: RestackRequest) {
        perform("Restacking", key: "restack") { [weak self] r in
            let out = try await r.restack(req.plan, push: req.push)
            await self?.finishRestack(out, plan: req.plan, repo: r)
        }
    }

    func resumeRestack(_ r: GitRepository) async {
        ops.run("restack", "Continuing the restack") { [weak self] _ in
            do {
                let plan = await r.pendingRestack() ?? RestackPlan(steps: [])
                await self?.finishRestack(try await r.resumeRestack(), plan: plan, repo: r)
            } catch RestackError.aborted { await MainActor.run { self?.ops.post(Notice(kind: .info, title: "Restack aborted", suggestion: "The branches done so far were moved; the others are untouched.")) } }
        }
    }

    func abortRestack() {
        perform("Aborting the restack", key: "restack-abort", success: "Restack aborted. Branches done so far stay moved; backup refs are in Time Machine.") { try await $0.abortRestack() }
    }

    func continueRestack() {
        guard let r = current else { return }
        Task { await resumeRestack(r) }
    }

    private func finishRestack(_ out: RestackOutcome, plan: RestackPlan, repo r: GitRepository) async {
        switch out {
        case .stopped(let branch, let state, _, let remaining):
            await MainActor.run {
                ops.post(Notice(kind: .info, title: "Restack stopped on a conflict in \(branch)",
                                suggestion: "Resolve \(state.conflictedFiles.count) file\(state.conflictedFiles.count == 1 ? "" : "s") in the merge tool and Continue in the banner. \(remaining.count) more branch\(remaining.count == 1 ? "" : "es") follow\(remaining.count == 1 ? "s" : "").",
                                actions: []))
            }
        case .completed(let results):
            let retargeted = await retargetPullRequests(for: results.filter(\.pushed).map(\.branch), plan: plan, repo: r)
            let failed = results.filter { $0.pushError != nil }
            await MainActor.run {
                var details = results.map { "\($0.branch): backup \($0.backupRef)" }
                details += failed.map { "\($0.branch) wasn't pushed: \($0.pushError ?? "")" }
                details += retargeted
                ops.post(Notice(kind: failed.isEmpty ? .success : .info, title: "Restacked \(results.count) branch\(results.count == 1 ? "" : "es")",
                                suggestion: failed.isEmpty ? "Old tips are kept 30 days in Time Machine." : "Someone pushed to \(failed.map(\.branch).joined(separator: ", ")) meanwhile, so it was left alone. Pull it, then push again.",
                                details: details.joined(separator: "\n")))
            }
            _ = await loadCleanupPlan()
        }
    }

    /// Points the open pull request of each pushed bottom-of-stack branch at its new base. Failures are listed, never thrown.
    private func retargetPullRequests(for pushed: [String], plan: RestackPlan, repo r: GitRepository) async -> [String] {
        guard !pushed.isEmpty, let (p, slug) = await hostingContext(), let open = try? await p.pullRequests(repo: slug, state: "open") else { return [] }
        var notes: [String] = []
        for s in plan.steps where pushed.contains(s.branch) {
            guard let pr = open.first(where: { $0.headRef == s.branch }) else { continue }
            let base = s.newBase
            // Only bottom-of-stack steps change base: the rest still sit on their parent branch.
            guard !plan.steps.contains(where: { $0.branch == base }), pr.baseRef != base else { continue }
            do { try await p.updatePullRequestBase(repo: slug, number: pr.number, base: base); notes.append("PR #\(pr.number) now targets \(base)") }
            catch { notes.append("PR #\(pr.number) still targets \(pr.baseRef): \(error.localizedDescription)") }
        }
        return notes
    }
}
