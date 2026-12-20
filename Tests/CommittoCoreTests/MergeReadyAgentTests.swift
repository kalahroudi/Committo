import XCTest
@testable import CommittoCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Provider merge options and ruleset locks (§7.6), the readiness card (§7.2).
final class MergeReadinessTests: XCTestCase {
    override func tearDown() { HTTP.send = { try await URLSession.shared.data(for: $0) } }

    func testGitHubRulesetAndRepositorySettingsLockMethodsWithReasons() throws {
        var r = MergeRules()
        GitHubProvider.apply(repository: ["allow_merge_commit": true, "allow_rebase_merge": false, "allow_auto_merge": true], to: &r)
        GitHubProvider.apply(branchRules: [["type": "required_linear_history"], ["type": "required_signatures"],
                                           ["type": "pull_request", "parameters": ["required_approving_review_count": 2]],
                                           ["type": "required_status_checks", "parameters": ["required_status_checks": [["context": "build"]]]]], to: &r)
        XCTAssertEqual(r.allowed(on: .github), [.squash])
        XCTAssertNotNil(r.locks[.merge]); XCTAssertNotNil(r.locks[.rebase])
        XCTAssertEqual(r.requiredApprovals, 2)
        XCTAssertEqual(r.requiredChecks, ["build"])
        XCTAssertTrue(r.requiresSignatures && r.autoMergeAllowed)
        XCTAssertEqual(r.defaultMethod(on: .github, habit: .merge), .squash)
    }

    func testGitLabProjectSettingsLockSquashAndMergeAutoSendsSHA() throws {
        var r = MergeRules()
        GitLabProvider.apply(project: ["squash_option": "always", "only_allow_merge_if_pipeline_succeeds": true], to: &r)
        XCTAssertEqual(r.allowed(on: .gitlab), [.squash])
        XCTAssertTrue(r.requiresPassingChecks)
        let req = GitLabProvider(token: "t").mergeRequest(repo: "g/p", number: 1, method: "squash", sha: "abc", whenChecksPass: true)
        let body = try JSONDecoder().decode(JSONValue.self, from: req.httpBody!)
        XCTAssertEqual(body["sha"]?.string, "abc")
        XCTAssertEqual(body["auto_merge"]?.bool, true)
    }

    func testGitHubContextKeepsEachReviewersLatestVerdict() async throws {
        HTTP.send = { req in
            let p = req.url!.path
            let json = p.hasSuffix("/reviews") ? #"[{"user":{"login":"a"},"state":"CHANGES_REQUESTED"},{"user":{"login":"a"},"state":"APPROVED"},{"user":{"login":"a"},"state":"COMMENTED"},{"user":{"login":"b"},"state":"CHANGES_REQUESTED"}]"#
                : p.hasSuffix("/pulls/3") ? #"{"mergeable":true,"mergeable_state":"behind","node_id":"N"}"#
                : p.contains("/rules/") ? #"{"message":"Not Found"}"# : "{}"
            return (Data(json.utf8), HTTPURLResponse(url: req.url!, statusCode: p.contains("/rules/") ? 404 : 200, httpVersion: nil, headerFields: nil)!)
        }
        let c = try await GitHubProvider(token: "t").mergeContext(repo: "o/r", number: 3, base: "main")
        XCTAssertEqual(c.approvals, ["a"])
        XCTAssertEqual(c.changesRequested, ["b"])
        XCTAssertTrue(c.behindBase)
        XCTAssertFalse(c.rulesKnown)
    }

    func testHabitComesFromFirstParentHistory() {
        XCTAssertEqual(MergeMethod.habit(log: "a\tOne (#1)\nb\tTwo (#2)\nc d\tMerge pull request\n"), .squash)
        XCTAssertEqual(MergeMethod.habit(log: "a b\tMerge x\n"), .merge)
        XCTAssertNil(MergeMethod.habit(log: "a\tplain commit\n"))
    }

    func testReadinessBlocksOnRequirementsAndOnlyWarnsOnGates() {
        var c = MergeContext(); c.mergeable = true
        c.rules.requiredChecks = ["build"]; c.rules.requiredApprovals = 1
        let lint = CheckRun(name: "lint", status: "completed", conclusion: "failure", url: nil)
        var r = MergeReadiness.evaluate(isDraft: false, checks: [lint], context: c, findings: [])
        XCTAssertEqual(r.blockers.map(\.gate), [.checks, .approvals])   // build never ran, no approval
        c.approvals = ["x"]
        let build = CheckRun(name: "build", status: "completed", conclusion: "success", url: nil)
        r = MergeReadiness.evaluate(isDraft: false, checks: [lint, build], context: c, findings: [], local: .init(testPassed: false))
        XCTAssertTrue(r.blockers.isEmpty)
        XCTAssertEqual(r.warnings.map(\.gate), [.agentTest])
        c.mergeable = false
        XCTAssertEqual(MergeReadiness.evaluate(isDraft: false, checks: [build], context: c, findings: []).blockers.map(\.gate), [.mergeable])
        XCTAssertEqual(MergeReadiness.reviewVerdict("could APPROVE later.\nVerdict: REQUEST_CHANGES"), "REQUEST_CHANGES")
    }
}

/// An agent that is a closure over its scratch folder.
private struct FakeAgent: AgentBackend {
    let id = "fake", displayName = "Fake", kind = AgentKind.other, isAvailable = true
    let act: @Sendable (URL) -> String
    func run(_ task: AgentTask) -> AsyncThrowingStream<AgentEvent, Error> {
        AsyncThrowingStream { c in c.yield(.finished(AgentResult(text: act(task.workingDirectory)))); c.finish() }
    }
}

/// Agent test and agent bisect oracle (§7.3) on real git.
final class AgentTestTests: XCTestCase {
    var root: URL!
    var repo: GitRepository { GitRepository(url: root.appendingPathComponent("repo")) }
    let env = ["GIT_CONFIG_NOSYSTEM": "1", "GIT_AUTHOR_NAME": "T", "GIT_AUTHOR_EMAIL": "t@example.com", "GIT_COMMITTER_NAME": "T", "GIT_COMMITTER_EMAIL": "t@example.com"]

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("committo-agenttest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try await GitRepository.initialize(at: repo.url)
        for (k, v) in [("user.name", "T"), ("user.email", "t@example.com"), ("commit.gpgsign", "false")] { try await g(["config", k, v]) }
        try await commit("a.txt", "ok\n")
        try await g(["init", "-q", "--bare", "-b", "main", root.appendingPathComponent("origin.git").path])
        try await g(["remote", "add", "origin", root.appendingPathComponent("origin.git").path])
        try await g(["push", "-q", "-u", "origin", "main"])
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    @discardableResult func g(_ a: [String]) async throws -> String { try await Shell.check("git", a, cwd: repo.url, env: env) }
    func commit(_ f: String, _ c: String) async throws {
        try c.write(to: repo.url.appendingPathComponent(f), atomically: true, encoding: .utf8)
        try await g(["add", "-A"]); try await g(["commit", "-q", "-m", c])
    }
    func head() async throws -> String { try await g(["rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines) }
    private let writesATest = FakeAgent { dir in
        try? "assert\n".write(to: dir.appendingPathComponent("new_test.txt"), atomically: true, encoding: .utf8)
        return "Looks right.\n**VERDICT: PASS**"
    }

    func testAgentTestsStayInAScratchWorktreeAndCanBeAddedToTheBranch() async throws {
        let sha = try await head()
        let r = try await repo.runAgentTest(writesATest, prompt: "p", headSHA: sha)
        XCTAssertEqual(r.passed, true)
        XCTAssertEqual(r.files, ["new_test.txt"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: repo.url.appendingPathComponent("new_test.txt").path))
        try await repo.addTestsToPullRequest(r, branch: "main", message: "Add tests")
        let pushed = try await g(["ls-tree", "--name-only", "origin/main"])
        XCTAssertTrue(pushed.contains("new_test.txt"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: r.worktree.path))
    }

    func testAddingTestsIsRefusedWhenTheBranchMoved() async throws {
        let sha = try await head()
        let r = try await repo.runAgentTest(writesATest, prompt: "p", headSHA: sha)
        try await commit("b.txt", "b\n"); try await g(["push", "-q", "origin", "main"])
        do { try await repo.addTestsToPullRequest(r, branch: "main", message: "m"); XCTFail() }
        catch { XCTAssertEqual(error as? AgentTestError, .headMoved("main")) }
        await repo.removeScratchWorktree(r.worktree)
        let left = try await repo.worktrees()
        XCTAssertEqual(left.count, 1)
    }

    func testAPIAgentsAreRefused() async throws {
        do { _ = try await repo.runAgentTest(APIAgentBackend.anthropic(), prompt: "p", headSHA: "HEAD"); XCTFail() }
        catch { XCTAssertEqual(error as? AgentTestError, .noTools("Anthropic API")) }
    }

    func testAgentAsTheBisectOracleFindsTheFirstBadCommit() async throws {
        let good = try await head()
        try await commit("b.txt", "fine\n")
        try await commit("a.txt", "broken\n")
        let bad = try await head()
        try await commit("c.txt", "later\n")
        try await repo.startBisect(good: [good])
        let oracle = FakeAgent { dir in
            (try? String(contentsOf: dir.appendingPathComponent("a.txt"), encoding: .utf8)) == "ok\n" ? "VERDICT: GOOD" : "VERDICT: BAD"
        }
        let found = try await repo.runBisect(agent: oracle, symptom: "a.txt is broken")
        XCTAssertEqual(found, bad)
        try await repo.resetBisect()
        let left = try await repo.worktrees()
        XCTAssertEqual(left.count, 1)
    }

    func testBisectStopsWhenTheAgentGivesNoVerdict() async throws {
        let good = try await head()
        try await commit("b.txt", "1\n"); try await commit("c.txt", "2\n")
        try await repo.startBisect(good: [good])
        let current = try await head()
        do { _ = try await repo.runBisect(agent: FakeAgent { _ in "not sure" }, symptom: "x"); XCTFail() }
        catch { XCTAssertEqual(error as? AgentTestError, .noVerdict(current)) }
        try await repo.resetBisect()
    }
}
