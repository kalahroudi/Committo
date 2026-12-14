import XCTest
@testable import CommittoCore

/// Rebase --onto: restacking a branch stack after its base was squash-merged.
final class RestackTests: XCTestCase {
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
        root = FileManager.default.temporaryDirectory.appendingPathComponent("committo-rs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for (k, v) in env { saved.updateValue(getenv(k).map { String(cString: $0) }, forKey: k); setenv(k, v, 1) }
        try await Shell.check("git", ["init", "--bare", "-b", "main", bare.path], cwd: root, env: env)
        try await GitRepository.initialize(at: dir)
        try await g(["checkout", "-B", "main"])
        try await commit("base.txt", "base\n", "first")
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
    func remoteTip(_ b: String) async throws -> String {
        try await Shell.check("git", ["rev-parse", "refs/heads/\(b)"], cwd: bare, env: env).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    func count(_ range: String) async throws -> Int { Int(try await g(["rev-list", "--count", range]).trimmingCharacters(in: .whitespacesAndNewlines)) ?? -1 }

    /// main ← a ← b ← c, each with its own file, all pushed.
    func buildStack(conflictingB: Bool = false) async throws {
        try await g(["checkout", "-b", "a", "main"]); try await commit("a.txt", "a\n", "a work"); try await commit("a2.txt", "a2\n", "a more")
        try await g(["checkout", "-b", "b", "a"]); try await commit(conflictingB ? "base.txt" : "b.txt", conflictingB ? "from b\n" : "b\n", "b work")
        try await g(["checkout", "-b", "c", "b"]); try await commit("c.txt", "c\n", "c work")
        for b in ["a", "b", "c"] { try await g(["push", "-u", "origin", b]) }
    }
    func squashMergeA(touching file: String? = nil, _ content: String = "") async throws {
        try await g(["checkout", "main"]); try await g(["merge", "--squash", "a"])
        if let file { try content.write(to: dir.appendingPathComponent(file), atomically: true, encoding: .utf8); try await g(["add", "-A"]) }
        try await g(["commit", "-m", "Squash a"]); try await g(["push", "origin", "main"])
    }

    func testFindsTheStackParentAndChildren() async throws {
        try await buildStack()
        let aTip = try await tip("a"), bTip = try await tip("b")
        let p = await repo.stackParent(of: "c"); XCTAssertEqual(p?.name, "b"); XCTAssertEqual(p?.tip, bTip)
        let pb = await repo.stackParent(of: "b"); XCTAssertEqual(pb?.name, "a")
        let pa = await repo.stackParent(of: "a"); XCTAssertNil(pa, "built on the default branch")
        let kids = await repo.stackChildren(ofTip: aTip); XCTAssertEqual(kids, ["b"], "c is b's child, not a's")
    }

    func testRestackAfterSquashMergeMovesOnlyEachBranchesOwnCommitsAndPushesWithLease() async throws {
        try await buildStack()
        let aTip = try await tip("a"), bOld = try await tip("b"), cOld = try await tip("c")
        try await squashMergeA()
        // Without --onto b still carries a's two commits.
        let before = try await count("main..b"); XCTAssertEqual(before, 3)

        let plan = try await repo.restackPlan(afterMerging: "a", mergedTip: aTip, onto: "main")
        XCTAssertEqual(plan.steps.map(\.branch), ["b", "c"])
        XCTAssertEqual(plan.steps.map(\.commits), [1, 1])
        XCTAssertEqual(plan.steps[0].newBase, "main"); XCTAssertEqual(plan.steps[1].newBase, "b")
        XCTAssertEqual(plan.steps[0].expectedRemote, bOld)
        try await g(["checkout", "c"])
        let out = try await repo.restack(plan)
        guard case .completed(let results) = out else { return XCTFail("\(out)") }
        let b1 = try await count("main..b"), c1 = try await count("b..c"), cm = try await count("main..c")
        XCTAssertEqual(b1, 1); XCTAssertEqual(c1, 1); XCTAssertEqual(cm, 2)
        let files = try await g(["ls-tree", "-r", "--name-only", "c"])
        XCTAssertTrue(files.contains("a2.txt") && files.contains("b.txt") && files.contains("c.txt"))
        let now = try await repo.currentBranch(); XCTAssertEqual(now, "c", "back where the user was")
        // Backup refs hold the old tips; the pushes replaced the remote branches.
        let backups = try await repo.listBackups().map(\.sha)
        XCTAssertTrue(backups.contains(bOld) && backups.contains(cOld))
        XCTAssertTrue(results.allSatisfy(\.pushed), "\(results)")
        let rb = try await remoteTip("b"), rc = try await remoteTip("c"), lb = try await tip("b"), lc = try await tip("c")
        XCTAssertEqual(rb, lb); XCTAssertEqual(rc, lc)
        let pending = await repo.pendingRestack(); XCTAssertNil(pending)
    }

    func testLeasePushIsRefusedWhenSomeoneElsePushedAfterThePlan() async throws {
        try await buildStack()
        let aTip = try await tip("a"); try await squashMergeA()
        let plan = try await repo.restackPlan(afterMerging: "a", mergedTip: aTip, onto: "main")
        // A teammate pushes to b after the plan was made.
        let other = root.appendingPathComponent("other")
        try await Shell.check("git", ["clone", bare.path, other.path], cwd: root, env: env)
        try await Shell.check("git", ["checkout", "b"], cwd: other, env: env)
        try "t\n".write(to: other.appendingPathComponent("theirs.txt"), atomically: true, encoding: .utf8)
        try await Shell.check("git", ["add", "-A"], cwd: other, env: env); try await Shell.check("git", ["commit", "-m", "theirs"], cwd: other, env: env)
        try await Shell.check("git", ["push", "origin", "b"], cwd: other, env: env)
        let theirTip = try await remoteTip("b")
        guard case .completed(let results) = try await repo.restack(plan) else { return XCTFail() }
        XCTAssertFalse(results.first { $0.branch == "b" }!.pushed)
        XCTAssertNotNil(results.first { $0.branch == "b" }!.pushError)
        let still = try await remoteTip("b"); XCTAssertEqual(still, theirTip, "their commit is not overwritten")
    }

    func testConflictStopsThenResumeFinishesTheRestOfTheStack() async throws {
        try await buildStack(conflictingB: true)
        let aTip = try await tip("a")
        try await squashMergeA(touching: "base.txt", "from main\n")
        let plan = try await repo.restackPlan(afterMerging: "a", mergedTip: aTip, onto: "main")
        guard case .stopped(let branch, let state, _, let remaining) = try await repo.restack(plan, push: false) else { return XCTFail("expected a conflict") }
        XCTAssertEqual(branch, "b"); XCTAssertEqual(remaining, ["c"]); XCTAssertEqual(state.conflictedFiles, ["base.txt"])
        let pending = await repo.pendingRestack(); XCTAssertEqual(pending?.steps.map(\.branch), ["b", "c"])
        do { _ = try await repo.restack(plan); XCTFail("one at a time") } catch { XCTAssertEqual(error as? RestackError, .alreadyInProgress) }

        try "resolved\n".write(to: dir.appendingPathComponent("base.txt"), atomically: true, encoding: .utf8)
        try await g(["add", "base.txt"])
        guard case .completed = try await repo.continueRebase() else { return XCTFail() }
        guard case .completed(let results) = try await repo.resumeRestack() else { return XCTFail("c should follow") }
        XCTAssertEqual(results.map(\.branch), ["b", "c"])
        let cm = try await count("main..c"); XCTAssertEqual(cm, 2)
        let after = await repo.pendingRestack(); XCTAssertNil(after)
    }

    func testAbortLeavesTheBranchWhereItWas() async throws {
        try await buildStack(conflictingB: true)
        let aTip = try await tip("a"), bOld = try await tip("b")
        try await squashMergeA(touching: "base.txt", "from main\n")
        let plan = try await repo.restackPlan(afterMerging: "a", mergedTip: aTip, onto: "main")
        guard case .stopped = try await repo.restack(plan, push: false) else { return XCTFail() }
        try await repo.abortRestack()
        let b = try await tip("b"); XCTAssertEqual(b, bOld)
        let pending = await repo.pendingRestack(); XCTAssertNil(pending)
        let st = await repo.rebaseState(); XCTAssertFalse(st.inProgress)
    }

    func testRestackOneBranchOntoAnotherAndRefusesWhenNothingMoves() async throws {
        try await buildStack()
        // Move b (and c) from a onto main by hand: the old base defaults to the stack parent a.
        let plan = try await repo.restackPlan(branch: "b", onto: "main")
        XCTAssertEqual(plan.steps.map(\.branch), ["b", "c"]); XCTAssertEqual(plan.totalCommits, 2)
        guard case .completed = try await repo.restack(plan, push: false) else { return XCTFail() }
        let bm = try await count("main..b"); XCTAssertEqual(bm, 1)
        let aLeft = try await count("main..a"); XCTAssertEqual(aLeft, 2, "a is untouched")
        do { _ = try await repo.restackPlan(branch: "c", onto: "b"); XCTFail("c is already on b") } catch { XCTAssertEqual(error as? RestackError, .nothingToDo) }
    }
}
