import XCTest
@testable import CommittoCore

final class PullRequestDraftTests: XCTestCase {
    var root: URL!
    var saved: [String: String?] = [:]
    var dir: URL { root.appendingPathComponent("repo") }
    var repo: GitRepository { GitRepository(url: dir) }
    var env: [String: String] {
        ["HOME": root.path, "GIT_CONFIG_GLOBAL": root.appendingPathComponent("gitconfig").path, "GIT_CONFIG_NOSYSTEM": "1",
         "GIT_AUTHOR_NAME": "T", "GIT_AUTHOR_EMAIL": "t@example.com", "GIT_COMMITTER_NAME": "T", "GIT_COMMITTER_EMAIL": "t@example.com"]
    }
    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("committo-prd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for (k, v) in env { saved.updateValue(getenv(k).map { String(cString: $0) }, forKey: k); setenv(k, v, 1) }
        try await GitRepository.initialize(at: dir)
        try await g(["checkout", "-B", "main"])
        try await commit("a.txt", "one\n", "first")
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

    func testSingleCommitUsesItsSubjectAndBody() async throws {
        try await g(["checkout", "-b", "feature/add-login"])
        try await commit("b.txt", "x\n", "Add login\n\nExplains why.")
        let d = try await repo.pullRequestDraft(head: "feature/add-login", base: "main")
        XCTAssertEqual(d.title, "Add login"); XCTAssertEqual(d.body, "Explains why.")
        XCTAssertTrue(d.canCreate); XCTAssertNil(d.blocker)
    }

    func testSeveralCommitsUseBranchNameAndList() async throws {
        try await g(["checkout", "-b", "fix/slow-start"])
        try await commit("b.txt", "1\n", "Cache config"); try await commit("c.txt", "2\n", "Lazy load plugins")
        let d = try await repo.pullRequestDraft(head: "fix/slow-start", base: "main")
        XCTAssertEqual(d.title, "Slow start")
        XCTAssertEqual(d.body, "- Cache config\n- Lazy load plugins", "oldest first")
    }

    func testNothingToProposeAndSameBranchAreBlocked() async throws {
        let same = try await repo.pullRequestDraft(head: "main", base: "main")
        XCTAssertFalse(same.canCreate); XCTAssertNotNil(same.blocker)
        try await g(["checkout", "-b", "empty"])
        let none = try await repo.pullRequestDraft(head: "empty", base: "main")
        XCTAssertTrue(none.blocker?.contains("no commits") == true)
    }

    func testPushStateAndDefaultBase() async throws {
        let bare = root.appendingPathComponent("remote.git")
        try await Shell.check("git", ["init", "--bare", bare.path], cwd: root, env: env)
        try await g(["remote", "add", "origin", bare.path])
        try await g(["push", "origin", "main"]); try await g(["fetch", "origin"])
        try await g(["checkout", "-b", "topic"])
        let s0 = await repo.pushState(of: "topic"); XCTAssertEqual(s0, .noUpstream)
        try await g(["push", "-u", "origin", "topic"])
        let s1 = await repo.pushState(of: "topic"); XCTAssertEqual(s1, .pushed)
        try await commit("b.txt", "x\n", "more")
        let s2 = await repo.pushState(of: "topic"); XCTAssertEqual(s2, .ahead(1))
        let base = await repo.defaultBaseBranch(); XCTAssertEqual(base, "main")
    }

    func testMergeMethodsPerProvider() {
        XCTAssertEqual(MergeMethod.supported(by: .github), [.merge, .squash, .rebase])
        XCTAssertEqual(MergeMethod.supported(by: .gitlab), [.merge, .squash])
        XCTAssertEqual(MergeMethod.supported(by: .bitbucket), [.merge, .squash, .rebase])
        XCTAssertTrue(MergeMethod.supported(by: .azureDevOps).isEmpty)
    }

    func testProviderRequests() {
        let gh = GitHubProvider(token: "t")
        let c = gh.createPullRequestRequest(repo: "o/r", title: "T", body: "B", head: "h", base: "main", draft: true)
        XCTAssertEqual(c.url?.absoluteString, "https://api.github.com/repos/o/r/pulls"); XCTAssertEqual(c.httpMethod, "POST")
        let cb = JSONValue.parse(String(decoding: c.httpBody ?? Data(), as: UTF8.self))
        XCTAssertEqual(cb?["head"]?.string, "h"); XCTAssertEqual(cb?["draft"]?.bool, true)
        let m = gh.mergeRequest(repo: "o/r", number: 7, method: "squash")
        XCTAssertEqual(m.url?.absoluteString, "https://api.github.com/repos/o/r/pulls/7/merge"); XCTAssertEqual(m.httpMethod, "PUT")

        let gl = GitLabProvider(token: "t")
        let gc = gl.createPullRequestRequest(repo: "g/p", title: "T", body: "B", head: "h", base: "main", draft: true)
        XCTAssertEqual(gc.url?.absoluteString, "https://gitlab.com/api/v4/projects/g%2Fp/merge_requests")
        let gb = JSONValue.parse(String(decoding: gc.httpBody ?? Data(), as: UTF8.self))
        XCTAssertEqual(gb?["title"]?.string, "Draft: T"); XCTAssertEqual(gb?["source_branch"]?.string, "h")
        let gm = gl.mergeRequest(repo: "g/p", number: 3, method: "squash")
        XCTAssertEqual(JSONValue.parse(String(decoding: gm.httpBody ?? Data(), as: UTF8.self))?["squash"]?.bool, true)
    }

    func testRetargetRequestShapes() {
        let r = GitHubProvider(token: "t").retargetRequest(repo: "o/r", number: 4, base: "main")
        XCTAssertEqual(r.url?.absoluteString, "https://api.github.com/repos/o/r/pulls/4"); XCTAssertEqual(r.httpMethod, "PATCH")
        XCTAssertEqual(JSONValue.parse(String(decoding: r.httpBody ?? Data(), as: UTF8.self))?["base"]?.string, "main")
        let l = GitLabProvider(token: "t").retargetRequest(repo: "g/p", number: 2, base: "main")
        XCTAssertEqual(l.httpMethod, "PUT")
        XCTAssertEqual(JSONValue.parse(String(decoding: l.httpBody ?? Data(), as: UTF8.self))?["target_branch"]?.string, "main")
    }

    func testGitLabRefusesRebaseMerge() async {
        do { try await GitLabProvider(token: "t").merge(repo: "g/p", number: 1, method: "rebase"); XCTFail("should refuse") }
        catch { XCTAssertTrue(error.localizedDescription.contains("rebase")) }
    }
}
