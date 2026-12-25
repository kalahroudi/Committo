import XCTest
@testable import CommittoCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Bitbucket merge and the Gitea / Forgejo contract (SPEC §7.5), against a mock server.
final class BitbucketGiteaTests: XCTestCase {
    var server: MockServer!
    override func setUp() { server = MockServer.install() }
    override func tearDown() { HTTP.send = { try await HTTP.session.data(for: $0) } }

    private let bbPR = "/2.0/repositories/w/r/pullrequests/4"
    private func bitbucket() -> BitbucketProvider {
        var b = BitbucketProvider(username: "me", token: "t")
        b.mergePoll = .milliseconds(1)
        return b
    }

    func testBitbucketMergeSendsTheStrategyAfterCheckingTheHead() async throws {
        server.route("GET \(bbPR)", #"{"id":4,"source":{"commit":{"hash":"abc123def456"}},"state":"OPEN"}"#)
        server.route("POST \(bbPR)/merge", #"{"state":"MERGED"}"#)
        try await bitbucket().merge(repo: "w/r", number: 4, method: "rebase", sha: "abc123def456", whenChecksPass: false)
        XCTAssertEqual(server.body(server.last("POST", containing: "/merge"))?["merge_strategy"]?.string, "rebase_fast_forward")
    }

    func testBitbucketRefusesToMergeAMovedHeadOrToAutoMerge() async {
        server.route("GET \(bbPR)", #"{"id":4,"source":{"commit":{"hash":"ffff000"}},"state":"OPEN"}"#)
        for auto in [false, true] {
            do { try await bitbucket().merge(repo: "w/r", number: 4, method: "merge", sha: "abc123", whenChecksPass: auto); XCTFail() } catch {}
        }
        XCTAssertNil(server.last("POST", containing: "/merge"))
    }

    func testBitbucketWaitsForASlowMerge() async throws {
        server.route("POST \(bbPR)/merge", "{}", status: 202)
        server.route("GET \(bbPR)", #"{"id":4,"state":"MERGED"}"#)
        try await bitbucket().merge(repo: "w/r", number: 4, method: "squash")
        server.route("GET \(bbPR)", #"{"id":4,"state":"OPEN"}"#)
        do { try await bitbucket().merge(repo: "w/r", number: 4, method: "squash"); XCTFail() }
        catch { XCTAssertTrue(error.localizedDescription.contains("hasn't finished")) }
    }

    func testBitbucketMergeContextReadsStrategiesReviewsAndRestrictions() async throws {
        server.route("GET \(bbPR)", #"{"id":4,"destination":{"branch":{"merge_strategies":["merge_commit","squash"]}},"participants":[{"user":{"nickname":"a"},"approved":true},{"user":{"nickname":"b"},"state":"changes_requested"}]}"#)
        server.route("GET /2.0/repositories/w/r/branch-restrictions", #"{"values":[{"kind":"require_approvals_to_merge","value":2,"pattern":"release/*"},{"kind":"require_passing_builds_to_merge","pattern":"main"}]}"#)
        let c = try await bitbucket().mergeContext(repo: "w/r", number: 4, base: "release/1.0")
        XCTAssertEqual(c.rules.allowed(on: .bitbucket), [.merge, .squash])
        XCTAssertEqual(c.approvals, ["a"]); XCTAssertEqual(c.changesRequested, ["b"])
        XCTAssertEqual(c.rules.requiredApprovals, 2); XCTAssertFalse(c.rules.requiresPassingChecks); XCTAssertTrue(c.rulesKnown)
        server.route("GET /2.0/repositories/w/r/branch-restrictions", "{}", status: 403)
        let unknown = try await bitbucket().mergeContext(repo: "w/r", number: 4, base: "main")
        XCTAssertFalse(unknown.rulesKnown)
    }

    func testGiteaListsPullRequestsFilesAndChecks() async throws {
        let g = GiteaProvider(host: "git.example", token: "tok")
        server.route("GET /api/v1/repos/o/r/pulls", #"[{"number":3,"title":"WIP: x","state":"open","head":{"ref":"f","sha":"abc"},"base":{"ref":"main"},"user":{"login":"u"}},{"number":2,"title":"y","state":"closed","merged":true}]"#)
        let prs = try await g.pullRequests(repo: "o/r", state: "open")
        XCTAssertEqual(prs.map(\.state), ["open", "merged"]); XCTAssertTrue(prs[0].isDraft); XCTAssertEqual(prs[0].headSHA, "abc")
        XCTAssertEqual(server.requests[0].value(forHTTPHeaderField: "Authorization"), "token tok")
        XCTAssertEqual(server.requests[0].url?.host, "git.example")

        server.route("GET /api/v1/repos/o/r/pulls/3/files", #"[{"filename":"a.txt","status":"deleted","deletions":1}]"#)
        server.route("GET /api/v1/repos/o/r/pulls/3.diff", "diff --git a/a.txt b/a.txt\n--- a/a.txt\n+++ /dev/null\n@@ -1 +0,0 @@\n-x")
        let files = try await g.files(repo: "o/r", number: 3)
        XCTAssertEqual(files.map(\.status), ["removed"]); XCTAssertEqual(files[0].patch, "@@ -1 +0,0 @@\n-x")

        server.route("GET /api/v1/repos/o/r/commits/abc/statuses", #"[{"context":"ci","status":"success"},{"context":"ci","status":"failure"},{"context":"lint","status":"pending"}]"#)
        let checks = try await g.checks(repo: "o/r", sha: "abc")
        XCTAssertEqual(checks.map { $0.conclusion ?? "-" }, ["success", "-"])
    }

    func testGiteaMergeContextAndMerge() async throws {
        let g = GiteaProvider(token: "t")
        server.route("GET /api/v1/repos/o/r/pulls/3", #"{"mergeable":true}"#)
        server.route("GET /api/v1/repos/o/r", #"{"allow_merge_commits":false,"allow_squash_merge":true,"allow_rebase":true}"#)
        server.route("GET /api/v1/repos/o/r/branches/main", #"{"required_approvals":1,"enable_status_check":true,"status_check_contexts":["ci"]}"#)
        server.route("GET /api/v1/repos/o/r/pulls/3/reviews", #"[{"user":{"login":"a"},"state":"REQUEST_CHANGES"},{"user":{"login":"a"},"state":"APPROVED"},{"user":{"login":"a"},"state":"COMMENT"}]"#)
        let c = try await g.mergeContext(repo: "o/r", number: 3, base: "main")
        XCTAssertEqual(c.mergeable, true); XCTAssertEqual(c.rules.allowed(on: .gitea), [.squash, .rebase])
        XCTAssertEqual(c.rules.requiredApprovals, 1); XCTAssertEqual(c.rules.requiredChecks, ["ci"])
        XCTAssertEqual(c.approvals, ["a"]); XCTAssertTrue(c.changesRequested.isEmpty)

        server.route("POST /api/v1/repos/o/r/pulls/3/merge", "")
        try await g.merge(repo: "o/r", number: 3, method: "squash", sha: "abc", whenChecksPass: true)
        let body = server.body(server.last("POST", containing: "/merge"))
        XCTAssertEqual(body?["Do"]?.string, "squash"); XCTAssertEqual(body?["head_commit_id"]?.string, "abc"); XCTAssertEqual(body?["merge_when_checks_succeed"]?.bool, true)
    }

    func testGiteaReviewsAndIssues() async throws {
        let g = GiteaProvider(token: "t")
        server.route("POST /api/v1/repos/o/r/pulls/3/reviews", "{}")
        try await g.submitReview(repo: "o/r", number: 3, verdict: .approve, body: "ok")
        XCTAssertEqual(server.body(server.last("POST", containing: "/reviews"))?["event"]?.string, "APPROVED")
        try await g.addReviewComment(repo: "o/r", number: 3, path: "a", line: 7, body: "b", commitSHA: "abc")
        XCTAssertEqual(server.body(server.last("POST", containing: "/reviews"))?["comments"]?.array?.first?["new_position"]?.int, 7)

        server.route("GET /api/v1/repos/o/r/labels", #"[{"id":9,"name":"Bug"}]"#)
        server.route("POST /api/v1/repos/o/r/issues", #"{"number":1,"title":"t"}"#)
        let i = try await g.createIssue(repo: "o/r", title: "t", body: "b", labels: ["bug"])
        XCTAssertEqual(i.number, 1)
        XCTAssertEqual(server.body(server.last("POST", containing: "/issues"))?["labels"]?.array?.compactMap(\.int), [9])
        do { _ = try await g.createIssue(repo: "o/r", title: "t", body: "", labels: ["nope"]); XCTFail() } catch {}
    }

    func testProvidersMakeBuildsGitea() {
        let a = Account(provider: .gitea, host: "codeberg.org", username: "me", method: .token)
        XCTAssertEqual(Providers.make(for: a, token: "t")?.kind, .gitea)
        XCTAssertTrue(ProviderKind.gitea.supportsPullRequests)
    }
}
