import XCTest
@testable import CommittoCore

/// SPEC §7.12 (merged detection, safe vs needs a look, cleanup with a 30-day log) and Rebase --onto (restack a stack).
final class BranchCleanupTests: XCTestCase {
    var root: URL!
    var saved: [String: String?] = [:]
    var dir: URL { root.appendingPathComponent("repo") }
    var bare: URL { root.appendingPathComponent("remote.git") }
    var repo: GitRepository { GitRepository(url: dir) }
    var env: [String: String] {
        ["HOME": root.path, "GIT_CONFIG_GLOBAL": root.appendingPathComponent("gitconfig").path, "GIT_CONFIG_NOSYSTEM": "1",
         "GIT_AUTHOR_NAME": "T", "GIT_AUTHOR_EMAIL": "t@example.com", "GIT_COMMITTER_NAME": "T", "GIT_COMMITTER_EMAIL": "t@example.com"]
    }
    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("committo-bc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for (k, v) in env { saved.updateValue(getenv(k).map { String(cString: $0) }, forKey: k); setenv(k, v, 1) }
        try await Shell.check("git", ["init", "--bare", "-b", "main", bare.path], cwd: root, env: env)
        try await GitRepository.initialize(at: dir)
        try await g(["checkout", "-B", "main"])
        try await commit("a.txt", "1\n", "first")
        try await g(["remote", "add", "origin", bare.path]); try await g(["push", "-u", "origin", "main"])
        try await g(["remote", "set-head", "origin", "main"])
    }
    override func tearDown() async throws {
        for (k, v) in saved { if let v { setenv(k, v, 1) } else { unsetenv(k) } }
        if let root { try? FileManager.default.removeItem(at: root) }
    }
    @discardableResult func g(_ a: [String]) async throws -> String { try await Shell.check("git", a, cwd: dir, env: env) }
    func commit(_ f: String, _ c: String, _ msg: String) async throws {
        try c.write(to: dir.appendingPathComponent(f), atomically: true, encoding: .utf8)
        try await g(["add", "-A"]); try await g(["commit", "-m", msg])
    }
    func tip(_ b: String) async throws -> String { try await g(["rev-parse", b]).trimmingCharacters(in: .whitespacesAndNewlines) }
    func remoteTip(_ b: String) async throws -> String? {
        let o = (try? await Shell.check("git", ["rev-parse", "--verify", "-q", "refs/heads/\(b)"], cwd: bare, env: env))?.trimmingCharacters(in: .whitespacesAndNewlines)
        return o?.isEmpty == false ? o : nil
    }
    func topic(_ name: String, file: String, from base: String = "main") async throws {
        try await g(["checkout", "-b", name, base]); try await commit(file, "\(name)\n", "work on \(name)")
    }
    /// A squash merge of `name` into main, the way a provider does it.
    func squashMerge(_ name: String) async throws {
        try await g(["checkout", "main"]); try await g(["merge", "--squash", name]); try await g(["commit", "-m", "Squash \(name)"])
    }
    func item(_ plan: BranchCleanupPlan, _ n: String) -> CleanupItem? { plan.items.first { $0.name == n } }

    // MARK: Detection

    func testMergedBranchIsSafeEmptyAndProtectedBranchesAreLeftOut() async throws {
        try await topic("done", file: "d.txt")
        try await g(["checkout", "main"]); try await g(["merge", "--no-ff", "-m", "merge done", "done"])
        try await g(["branch", "fresh"]); try await g(["branch", "develop", "done"])
        let plan = try await repo.branchCleanupPlan()
        XCTAssertEqual(plan.defaultBranch, "main")
        XCTAssertEqual(plan.items.map(\.name), ["done"], "fresh (no commits) and develop (protected) are not candidates")
        XCTAssertEqual(item(plan, "done")?.classification, .safe)
        XCTAssertEqual(item(plan, "done")?.primary, .ancestor)
        XCTAssertEqual(plan.safe.count, 1)
    }

    func testSquashMergeIsOnlyProbableUntilTheProviderConfirmsIt() async throws {
        try await topic("sq", file: "s.txt"); try await commit("s2.txt", "more\n", "second")
        let t = try await tip("sq")
        try await squashMerge("sq")
        let git = try await repo.branchCleanupPlan()
        let probable = try XCTUnwrap(item(git, "sq"))
        XCTAssertEqual(probable.primary, .squashed)
        XCTAssertTrue(probable.isProbable)
        XCTAssertEqual(probable.classification, .needsLook, "git alone never makes a squash safe")
        XCTAssertTrue(probable.reasons.first?.contains("Probably squash-merged") == true)

        let pr = MergedPR(number: 7, headRef: "sq", headSHA: t)
        let withPR = try await repo.branchCleanupPlan(mergedPRs: [pr])
        let sure = try XCTUnwrap(item(withPR, "sq"))
        XCTAssertEqual(sure.primary, .providerPR(number: 7))
        XCTAssertEqual(sure.classification, .safe)
        XCTAssertEqual(sure.prNumber, 7)
    }

    func testRebaseMergeIsPatchEquivalent() async throws {
        try await topic("rb", file: "r.txt"); try await commit("r2.txt", "x\n", "second")
        try await g(["checkout", "main"]); try await commit("m.txt", "m\n", "main moves")
        try await g(["cherry-pick", "rb~1", "rb"])
        let plan = try await repo.branchCleanupPlan()
        XCTAssertEqual(item(plan, "rb")?.primary, .patchEquivalent)
        XCTAssertEqual(item(plan, "rb")?.classification, .safe)
    }

    func testRenamedBranchIsMatchedToItsPullRequestByHeadSHA() async throws {
        try await topic("local-name", file: "n.txt")
        let t = try await tip("local-name")
        try await squashMerge("local-name")
        let plan = try await repo.branchCleanupPlan(mergedPRs: [MergedPR(number: 3, headRef: "remote-name", headSHA: t)])
        XCTAssertEqual(item(plan, "local-name")?.prNumber, 3)
        XCTAssertEqual(item(plan, "local-name")?.classification, .safe)
    }

    func testUpstreamGoneAfterPruneIsProbable() async throws {
        try await topic("gone", file: "g.txt"); try await g(["push", "-u", "origin", "gone"])
        try await g(["checkout", "main"]); try await g(["push", "origin", "--delete", "gone"]); try await g(["fetch", "--prune"])
        let plan = try await repo.branchCleanupPlan()
        let i = try XCTUnwrap(item(plan, "gone"))
        XCTAssertEqual(i.primary, .upstreamGone)
        XCTAssertEqual(i.classification, .needsLook, "unmerged work whose remote vanished must be looked at")
    }

    // MARK: Needs a look

    func testCommitsAddedAfterTheMergeNeedALookAndCanMoveToANewBranch() async throws {
        try await topic("late", file: "l.txt")
        let head = try await tip("late")
        try await squashMerge("late")
        try await g(["checkout", "late"]); try await commit("extra.txt", "extra\n", "added after the merge")
        let plan = try await repo.branchCleanupPlan(mergedPRs: [MergedPR(number: 9, headRef: "late", headSHA: head)])
        let i = try XCTUnwrap(item(plan, "late"))
        XCTAssertEqual(i.classification, .needsLook)
        XCTAssertEqual(i.extraCommits, 1)
        XCTAssertEqual(i.reasons.first, "1 commit added after the merge")
        XCTAssertTrue(i.options.contains(.cherryPickExtras) && i.options.contains(.keepAsNewBranch))

        // Never deleted unless named explicitly.
        let refused = try await repo.applyBranchCleanup(plan: plan, names: ["late"])
        XCTAssertTrue(refused.deleted.isEmpty); XCTAssertEqual(refused.skipped.first?.name, "late")

        try await g(["checkout", "main"])
        try await repo.moveExtraCommits(of: "late", after: head, toNewBranch: "late-followup", onto: "main")
        let files = try await g(["ls-tree", "-r", "--name-only", "late-followup"])
        XCTAssertTrue(files.contains("extra.txt"))
        let count = try await g(["rev-list", "--count", "main..late-followup"]).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(count, "1")
        let wt = try await repo.worktrees().count
        XCTAssertEqual(wt, 1, "the temporary worktree is gone")
    }

    func testKeepAsNewBranchRenamesAndDropsTheUpstream() async throws {
        try await topic("keepme", file: "k.txt"); try await g(["push", "-u", "origin", "keepme"])
        try await g(["checkout", "main"])
        try await repo.keepAsNewBranch("keepme", newName: "keepme-2")
        let names = try await repo.branches().filter { !$0.isRemote }.map(\.name)
        XCTAssertTrue(names.contains("keepme-2")); XCTAssertFalse(names.contains("keepme"))
        let up = await repo.upstream(of: "keepme-2")
        XCTAssertNil(up)
    }

    func testStackedPRAgentStashAndDirtyWorktreeAreReasons() async throws {
        try await topic("base", file: "b.txt"); try await g(["checkout", "main"]); try await g(["merge", "--no-ff", "-m", "m", "base"])
        let open = [OpenPRRef(number: 12, headRef: "child", baseRef: "base")]
        let plan = try await repo.branchCleanupPlan(openPRs: open, busyBranches: ["base"])
        let i = try XCTUnwrap(item(plan, "base"))
        XCTAssertEqual(i.classification, .needsLook)
        XCTAssertTrue(i.reasons.contains { $0.contains("#12") && $0.contains("stacked") })
        XCTAssertTrue(i.reasons.contains("An agent is running on it"))

        try await g(["checkout", "base"]); try "wip\n".write(to: dir.appendingPathComponent("w.txt"), atomically: true, encoding: .utf8)
        try await g(["stash", "push", "-u", "-m", "on base"])
        let wtPath = root.appendingPathComponent("wt").path
        try await g(["checkout", "main"])
        try await g(["worktree", "add", wtPath, "base"])
        try "dirty\n".write(to: URL(fileURLWithPath: wtPath).appendingPathComponent("d.txt"), atomically: true, encoding: .utf8)
        let again = try await repo.branchCleanupPlan()
        let reasons = try XCTUnwrap(item(again, "base")).reasons
        XCTAssertTrue(reasons.contains("A stash was made on it"), "\(reasons)")
        XCTAssertTrue(reasons.contains("Its worktree has uncommitted changes"), "\(reasons)")
    }

    func testWaitingPeriodAfterTheMerge() async throws {
        try await topic("w", file: "w.txt"); let t = try await tip("w"); try await squashMerge("w")
        let merged = Date()
        let pr = MergedPR(number: 1, headRef: "w", headSHA: t, mergedAt: merged)
        let early = try await repo.branchCleanupPlan(mergedPRs: [pr], policy: CleanupPolicy(waitDays: 3), now: merged.addingTimeInterval(86_400))
        XCTAssertEqual(item(early, "w")?.classification, .waiting)
        XCTAssertTrue(early.safe.isEmpty)
        let late = try await repo.branchCleanupPlan(mergedPRs: [pr], policy: CleanupPolicy(waitDays: 3), now: merged.addingTimeInterval(4 * 86_400))
        XCTAssertEqual(item(late, "w")?.classification, .safe)
    }

    func testProtectedPatternsUseGlobs() {
        let p = CleanupPolicy()
        XCTAssertTrue(p.isProtected("main")); XCTAssertTrue(p.isProtected("release/1.2")); XCTAssertTrue(p.isProtected("hotfix/x/y"))
        XCTAssertFalse(p.isProtected("feature/release")); XCTAssertFalse(p.isProtected("mainline"))
    }

    // MARK: Apply, log and restore

    func testApplyDeletesWithBackupAndLogThenRestoresFromTimeMachine() async throws {
        try await topic("ship", file: "s.txt"); try await g(["push", "-u", "origin", "ship"])
        let t = try await tip("ship")
        try await g(["checkout", "main"]); try await g(["merge", "--no-ff", "-m", "m", "ship"]); try await g(["push", "origin", "main"])
        let plan = try await repo.branchCleanupPlan()
        XCTAssertEqual(item(plan, "ship")?.remoteBranch?.branch, "ship")
        let res = try await repo.applyBranchCleanup(plan: plan, names: ["ship"], deleteRemote: true)
        XCTAssertEqual(res.deleted.map(\.name), ["ship"]); XCTAssertTrue(res.deleted[0].remoteDeleted)
        let names = try await repo.branches().filter { !$0.isRemote }.map(\.name)
        XCTAssertFalse(names.contains("ship"))
        let remote = try await remoteTip("ship")
        XCTAssertNil(remote, "remote deleted because it was asked for")
        let backups = try await repo.listBackups()
        XCTAssertTrue(backups.contains { $0.sha == t })

        let log = await repo.deletedBranches()
        XCTAssertEqual(log.count, 1); XCTAssertEqual(log[0].tip, t)
        try await repo.restoreDeletedBranch(log[0])
        let back = try await tip("ship"); XCTAssertEqual(back, t)
        let left = await repo.deletedBranches(); XCTAssertTrue(left.isEmpty, "restored entries leave the log")
    }

    func testRemoteIsKeptUnlessAskedAndRestoreRefusesATakenName() async throws {
        try await topic("keepremote", file: "k.txt"); try await g(["push", "-u", "origin", "keepremote"])
        try await g(["checkout", "main"]); try await g(["merge", "--no-ff", "-m", "m", "keepremote"])
        let res = try await repo.applyBranchCleanup(plan: try await repo.branchCleanupPlan(), names: ["keepremote"])
        XCTAssertFalse(res.deleted[0].remoteDeleted)
        let r = try await remoteTip("keepremote"); XCTAssertNotNil(r)
        try await g(["branch", "keepremote", "main"])
        do { try await repo.restoreDeletedBranch(res.deleted[0]); XCTFail("name is taken") } catch { XCTAssertTrue("\(error)".contains("keepremote")) }
    }

    func testCleaningTheCurrentBranchSwitchesToTheDefaultBranchAndPulls() async throws {
        try await topic("cur", file: "c.txt"); try await g(["push", "-u", "origin", "cur"])
        // Someone else merges it on the remote.
        let other = root.appendingPathComponent("other")
        try await Shell.check("git", ["clone", bare.path, other.path], cwd: root, env: env)
        try await Shell.check("git", ["merge", "--no-ff", "-m", "merge cur", "origin/cur"], cwd: other, env: env)
        try await Shell.check("git", ["push", "origin", "main"], cwd: other, env: env)
        try await g(["fetch", "--prune"])
        let plan = try await repo.branchCleanupPlan()
        let i = try XCTUnwrap(item(plan, "cur")); XCTAssertTrue(i.isCurrent); XCTAssertEqual(i.classification, .safe)
        let res = try await repo.applyBranchCleanup(plan: plan, names: ["cur"])
        XCTAssertEqual(res.switchedTo, "main"); XCTAssertEqual(res.deleted.count, 1)
        let now = try await repo.currentBranch(); XCTAssertEqual(now, "main")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("c.txt").path), "main was fast-forwarded")
    }

    func testPlanThatWentStaleIsNotApplied() async throws {
        try await topic("stale", file: "s.txt"); try await g(["checkout", "main"]); try await g(["merge", "--no-ff", "-m", "m", "stale"])
        let plan = try await repo.branchCleanupPlan()
        try await g(["checkout", "stale"]); try await commit("later.txt", "x\n", "later"); try await g(["checkout", "main"])
        let res = try await repo.applyBranchCleanup(plan: plan, names: ["stale"])
        XCTAssertTrue(res.deleted.isEmpty); XCTAssertEqual(res.skipped.first?.reason, "It changed since the plan was made")
    }

    func testLogDropsEntriesOlderThan30DaysAndTheirBackups() async throws {
        try await topic("old", file: "o.txt"); try await g(["checkout", "main"]); try await g(["merge", "--no-ff", "-m", "m", "old"])
        let res = try await repo.applyBranchCleanup(plan: try await repo.branchCleanupPlan(), names: ["old"], now: Date().addingTimeInterval(-31 * 86_400))
        let ref = try XCTUnwrap(res.deleted.first?.backupRef)
        let live = await repo.deletedBranches()
        XCTAssertTrue(live.isEmpty)
        let gone = (try? await g(["rev-parse", "--verify", "-q", ref])) ?? ""
        XCTAssertTrue(gone.isEmpty, "the backup ref goes with the log entry")
    }
}
