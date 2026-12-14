import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import CommittoCore

/// A mock HTTP server: routes are `"METHOD /path?query"` → (status, body). Every request is recorded.
final class MockServer: @unchecked Sendable {
    private let lock = NSLock()
    private var routes: [String: (Int, String)] = [:]
    private(set) var requests: [URLRequest] = []
    func route(_ key: String, _ body: String, status: Int = 200) { lock.lock(); routes[key] = (status, body); lock.unlock() }
    func handle(_ r: URLRequest) -> (Data, URLResponse) {
        lock.lock(); defer { lock.unlock() }
        requests.append(r)
        let url = r.url!; let epath = URLComponents(url: url, resolvingAgainstBaseURL: false)!.percentEncodedPath
        let key = "\(r.httpMethod ?? "GET") \(epath)" + (url.query.map { "?\($0)" } ?? "")
        let hit = routes[key] ?? routes["\(r.httpMethod ?? "GET") \(epath)"] ?? (404, "{\"message\":\"no route \(key)\"}")
        return (Data(hit.1.utf8), HTTPURLResponse(url: url, statusCode: hit.0, httpVersion: nil, headerFields: nil)!)
    }
    func last(_ method: String, containing path: String) -> URLRequest? { requests.last { $0.httpMethod == method && $0.url!.path.contains(path) } }
    func body(_ r: URLRequest?) -> JSONValue? { r?.httpBody.flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) } }
    static func install() -> MockServer {
        let s = MockServer()
        HTTP.send = { s.handle($0) }
        return s
    }
}

final class IssuesReviewsTests: XCTestCase {
    var server: MockServer!
    override func setUp() { server = MockServer.install() }
    override func tearDown() { HTTP.send = { try await URLSession.shared.data(for: $0) } }

    // MARK: pure logic

    func testBranchNameIsAgentNumberSlug() {
        XCTAssertEqual(IssueWork.branchName(number: 12, title: "Crash on launch when the repo has no commits!"), "agent/12-crash-on-launch-when-the-repo-has-no-com")
        XCTAssertEqual(IssueWork.branchName(number: 7, title: "  Ünïcode — only?? "), "agent/7-n-code-only")
        XCTAssertEqual(IssueWork.branchName(number: 3, title: "!!!"), "agent/3")
        XCTAssertFalse(IssueWork.branchName(number: 1, title: String(repeating: "a-", count: 60)).hasSuffix("-"))
    }

    func testPromptCarriesTheIssueAndItsDiscussion() {
        let i = Issue(repo: "o/r", number: 5, title: "Fix it", body: "Steps to reproduce", author: "a", state: "open", labels: ["bug"], assignees: [], url: "", comments: 1, updatedAt: Date())
        let p = IssueWork.prompt(issue: i, comments: [IssueComment(id: "1", author: "bob", body: "same here\nplease", createdAt: Date())])
        XCTAssertTrue(p.contains("#5: Fix it") && p.contains("Steps to reproduce") && p.contains("Labels: bug") && p.contains("@bob: same here please") && p.contains("#5"))
    }

    func testLinkingAddsClosesOnceAndRecognisesKeywords() {
        XCTAssertEqual(IssueWork.linking(body: "", issue: 4), "Closes #4")
        XCTAssertEqual(IssueWork.linking(body: "Adds x.\n", issue: 4), "Adds x.\n\nCloses #4")
        XCTAssertEqual(IssueWork.linking(body: "Adds x.\n\nFixes #4", issue: 4), "Adds x.\n\nFixes #4")
        XCTAssertFalse(IssueWork.isLinked(body: "Closes #41", issue: 4))
        XCTAssertTrue(IssueWork.isLinked(body: "resolved: #4", issue: 4))
        let once = IssueWork.linking(body: "x", issue: 9)
        XCTAssertEqual(IssueWork.linking(body: once, issue: 9), once)
    }

    func testFilterByStateLabelsAndText() {
        func mk(_ n: Int, _ t: String, _ st: String, _ l: [String], body: String = "") -> Issue {
            Issue(repo: "o/r", number: n, title: t, body: body, author: "ann", state: st, labels: l, assignees: [], url: "", comments: 0, updatedAt: Date())
        }
        let all = [mk(1, "Crash on start", "open", ["bug"]), mk(2, "Add dark mode", "open", ["feature", "ui"]), mk(3, "Old crash", "closed", ["bug"]), mk(4, "Docs", "open", [], body: "mentions crash")]
        XCTAssertEqual(IssueFilter().apply(all).map(\.number), [1, 2, 4])
        XCTAssertEqual(IssueFilter(state: .all).apply(all).count, 4)
        XCTAssertEqual(IssueFilter(state: .closed).apply(all).map(\.number), [3])
        XCTAssertEqual(IssueFilter(labels: ["BUG"]).apply(all).map(\.number), [1])
        XCTAssertEqual(IssueFilter(query: "crash").apply(all).map(\.number), [1, 4])
        XCTAssertEqual(IssueFilter(query: "#2").apply(all).map(\.number), [2])
        XCTAssertEqual(IssueFilter.allLabels(all), ["bug", "feature", "ui"])
    }

    func testPatchLinesNumberTheNewFile() {
        let patch = "@@ -1,3 +1,4 @@\n a\n-b\n+B\n+B2\n c\n@@ -10,2 +11,2 @@\n x\n-y\n+z\n\\ No newline at end of file\n"
        let ls = PatchLines.parse(patch)
        XCTAssertEqual(ls.map(\.kind), [.hunk, .context, .removed, .added, .added, .context, .hunk, .context, .removed, .added])
        XCTAssertEqual(ls.map(\.newLine), [nil, 1, nil, 2, 3, 4, nil, 11, nil, 12])
        XCTAssertEqual(ls.map(\.oldLine), [nil, 1, 2, nil, nil, 3, nil, 10, 11, nil])
        XCTAssertEqual(ls.filter(\.isCommentable).count, 6)
        XCTAssertEqual(ls[3].text, "B")
    }

    func testReviewVerdictsFollowCapabilities() {
        let gh = GitHubProvider(token: "t"), gl = GitLabProvider(token: "t"), bb = BitbucketProvider(username: "u", token: "t")
        XCTAssertEqual(ReviewVerdict.allCases.filter { $0.isSupported(by: gh.capabilities) }.count, 3)
        XCTAssertEqual(ReviewVerdict.allCases.filter { $0.isSupported(by: gl.capabilities) }, [.approve, .comment])
        XCTAssertEqual(ReviewVerdict.allCases.filter { $0.isSupported(by: bb.capabilities) }, [.comment])
        XCTAssertTrue(gh.capabilities.contains(.issues) && gl.capabilities.contains(.issues))
        XCTAssertFalse(bb.capabilities.contains(.issues) || bb.capabilities.contains(.merge) || bb.capabilities.contains(.createPullRequest) || bb.capabilities.contains(.inlineComments))
        XCTAssertTrue(MergeMethod.supported(by: .bitbucket).isEmpty)
    }

    // MARK: GitHub contract

    func testGitHubIssuesListSkipsPullRequestsAndSendsFilters() async throws {
        server.route("GET /repos/o/r/issues", """
        [{"number":1,"title":"Crash","body":"b","user":{"login":"ann"},"state":"open","labels":[{"name":"bug"},{"name":"help wanted"}],"assignees":[{"login":"bob"}],"html_url":"u1","comments":2,"updated_at":"2026-01-02T03:04:05Z"},
         {"number":2,"title":"A PR","user":{"login":"x"},"state":"open","pull_request":{"url":"p"}}]
        """)
        let issues = try await GitHubProvider(token: "tok").issues(repo: "o/r", filter: IssueFilter(state: .open, labels: ["bug", "help wanted"]))
        XCTAssertEqual(issues.map(\.number), [1])
        XCTAssertEqual(issues[0].labels, ["bug", "help wanted"]); XCTAssertEqual(issues[0].assignees, ["bob"]); XCTAssertEqual(issues[0].comments, 2)
        let r = try XCTUnwrap(server.requests.first)
        XCTAssertEqual(r.value(forHTTPHeaderField: "Authorization"), "Bearer tok")
        XCTAssertEqual(r.url?.query, "state=open&per_page=100&labels=bug,help%20wanted")
    }

    func testGitHubCreateIssueAndComments() async throws {
        server.route("POST /repos/o/r/issues", #"{"number":9,"title":"T","body":"B","user":{"login":"me"},"state":"open","labels":[{"name":"bug"}],"html_url":"u"}"#)
        let gh = GitHubProvider(token: "t")
        let i = try await gh.createIssue(repo: "o/r", title: "T", body: "B", labels: ["bug"])
        XCTAssertEqual(i.number, 9)
        let b = server.body(server.last("POST", containing: "/issues"))
        XCTAssertEqual(b?["title"]?.string, "T"); XCTAssertEqual(b?["labels"]?.array?.first?.string, "bug")

        server.route("POST /repos/o/r/issues/9/comments", "{}")
        try await gh.commentOnIssue(repo: "o/r", number: 9, body: "hi")
        XCTAssertEqual(server.body(server.last("POST", containing: "/issues/9/comments"))?["body"]?.string, "hi")

        server.route("GET /repos/o/r/issues/9/comments", #"[{"id":1,"user":{"login":"bob"},"body":"yo","created_at":"2026-01-02T03:04:05Z"}]"#)
        let cs = try await gh.issueComments(repo: "o/r", number: 9)
        XCTAssertEqual(cs.map(\.author), ["bob"]); XCTAssertEqual(cs.first?.body, "yo")
    }

    func testGitHubInlineCommentAndReviewVerdicts() async throws {
        let gh = GitHubProvider(token: "t")
        server.route("POST /repos/o/r/pulls/3/comments", "{}")
        try await gh.addReviewComment(repo: "o/r", number: 3, path: "a/b.swift", line: 12, body: "nit", commitSHA: "abc")
        let c = server.body(server.last("POST", containing: "/pulls/3/comments"))
        XCTAssertEqual(c?["path"]?.string, "a/b.swift"); XCTAssertEqual(c?["line"]?.int, 12); XCTAssertEqual(c?["commit_id"]?.string, "abc"); XCTAssertEqual(c?["side"]?.string, "RIGHT")

        server.route("POST /repos/o/r/pulls/3/reviews", "{}")
        try await gh.submitReview(repo: "o/r", number: 3, verdict: .approve, body: "")
        XCTAssertEqual(server.body(server.last("POST", containing: "/reviews"))?["event"]?.string, "APPROVE")
        try await gh.submitReview(repo: "o/r", number: 3, verdict: .requestChanges, body: "please fix")
        XCTAssertEqual(server.body(server.last("POST", containing: "/reviews"))?["event"]?.string, "REQUEST_CHANGES")
        let before = server.requests.count
        do { try await gh.submitReview(repo: "o/r", number: 3, verdict: .requestChanges, body: "  "); XCTFail("needs a message") } catch {}
        XCTAssertEqual(server.requests.count, before, "nothing is sent without a message")

        server.route("GET /repos/o/r/pulls/3/comments", #"[{"id":5,"path":"a.swift","line":4,"body":"why?","user":{"login":"ann"},"created_at":"2026-01-02T03:04:05Z"}]"#)
        let rc = try await gh.reviewComments(repo: "o/r", number: 3)
        XCTAssertEqual(rc.first?.path, "a.swift"); XCTAssertEqual(rc.first?.line, 4); XCTAssertEqual(rc.first?.author, "ann")
    }

    func testGitHubLinkPullRequestToIssueEditsTheDescription() async throws {
        server.route("PATCH /repos/o/r/pulls/3", "{}")
        try await GitHubProvider(token: "t").updatePullRequestBody(repo: "o/r", number: 3, body: IssueWork.linking(body: "Does x", issue: 12))
        XCTAssertEqual(server.body(server.last("PATCH", containing: "/pulls/3"))?["body"]?.string, "Does x\n\nCloses #12")
    }

    func testErrorsKeepTheProvidersMessageAndStatus() async {
        server.route("GET /repos/o/r/issues", #"{"message":"Not Found"}"#, status: 404)
        do { _ = try await GitHubProvider(token: "t").issues(repo: "o/r", filter: IssueFilter()); XCTFail() }
        catch let e as ProviderError { XCTAssertEqual(e.status, 404); XCTAssertEqual(e.message, "Not Found") } catch { XCTFail("\(error)") }
    }

    // MARK: GitLab contract

    func testGitLabIssuesMapStatesLabelsAndSkipSystemNotes() async throws {
        server.route("GET /api/v4/projects/g%2Fp/issues", #"[{"iid":3,"title":"T","description":"D","author":{"username":"ann"},"state":"opened","labels":["bug"],"assignees":[],"web_url":"u","user_notes_count":1,"updated_at":"2026-01-02T03:04:05Z"}]"#)
        let gl = GitLabProvider(token: "t")
        let issues = try await gl.issues(repo: "g/p", filter: IssueFilter(state: .open, labels: ["bug"]))
        XCTAssertEqual(issues.first?.state, "open"); XCTAssertEqual(issues.first?.number, 3)
        XCTAssertTrue(server.requests[0].url!.query!.contains("state=opened") && server.requests[0].url!.query!.contains("labels=bug"))

        server.route("GET /api/v4/projects/g%2Fp/issues/3/notes", #"[{"id":1,"system":true,"body":"changed label","author":{"username":"x"}},{"id":2,"body":"real","author":{"username":"bob"},"created_at":"2026-01-02T03:04:05Z"}]"#)
        let cs = try await gl.issueComments(repo: "g/p", number: 3)
        XCTAssertEqual(cs.map(\.body), ["real"])
        server.route("POST /api/v4/projects/g%2Fp/issues", #"{"iid":4,"title":"N","state":"opened","labels":["x"]}"#)
        let n = try await gl.createIssue(repo: "g/p", title: "N", body: "B", labels: ["x", "y"])
        XCTAssertEqual(n.number, 4)
        XCTAssertEqual(server.body(server.last("POST", containing: "/issues"))?["labels"]?.string, "x,y")
        XCTAssertEqual(server.body(server.last("POST", containing: "/issues"))?["description"]?.string, "B")
    }

    func testGitLabInlineCommentUsesTheMergeRequestDiffRefs() async throws {
        let gl = GitLabProvider(token: "t")
        server.route("GET /api/v4/projects/g%2Fp/merge_requests/2", #"{"iid":2,"diff_refs":{"base_sha":"B","start_sha":"S","head_sha":"H"}}"#)
        server.route("POST /api/v4/projects/g%2Fp/merge_requests/2/discussions", "{}")
        try await gl.addReviewComment(repo: "g/p", number: 2, path: "src/a.rs", line: 7, body: "hmm", commitSHA: "ignored")
        let pos = server.body(server.last("POST", containing: "/discussions"))?["position"]
        XCTAssertEqual(pos?["head_sha"]?.string, "H"); XCTAssertEqual(pos?["base_sha"]?.string, "B"); XCTAssertEqual(pos?["start_sha"]?.string, "S")
        XCTAssertEqual(pos?["new_line"]?.int, 7); XCTAssertEqual(pos?["new_path"]?.string, "src/a.rs")

        server.route("GET /api/v4/projects/g%2Fp/merge_requests/2/discussions", #"[{"notes":[{"id":1,"body":"on a line","author":{"username":"ann"},"position":{"new_path":"a.rs","new_line":3}}]},{"notes":[{"id":2,"body":"general","author":{"username":"bob"}}]},{"notes":[{"id":3,"system":true,"body":"x","position":{"new_path":"a.rs"}}]}]"#)
        let rc = try await gl.reviewComments(repo: "g/p", number: 2)
        XCTAssertEqual(rc.map(\.body), ["on a line"]); XCTAssertEqual(rc.first?.line, 3)
    }

    func testGitLabApprovesButCannotRequestChanges() async throws {
        let gl = GitLabProvider(token: "t")
        server.route("POST /api/v4/projects/g%2Fp/merge_requests/2/approve", "{}")
        server.route("POST /api/v4/projects/g%2Fp/merge_requests/2/notes", "{}")
        try await gl.submitReview(repo: "g/p", number: 2, verdict: .approve, body: "LGTM")
        XCTAssertNotNil(server.last("POST", containing: "/approve")); XCTAssertEqual(server.body(server.last("POST", containing: "/notes"))?["body"]?.string, "LGTM")
        let n = server.requests.count
        do { try await gl.submitReview(repo: "g/p", number: 2, verdict: .requestChanges, body: "no"); XCTFail("unsupported") } catch { XCTAssertTrue("\(error.localizedDescription)".contains("GitLab")) }
        XCTAssertEqual(server.requests.count, n)
        server.route("PUT /api/v4/projects/g%2Fp/merge_requests/2", "{}")
        try await gl.updatePullRequestBody(repo: "g/p", number: 2, body: "d\n\nCloses #1")
        XCTAssertEqual(server.body(server.last("PUT", containing: "/merge_requests/2"))?["description"]?.string, "d\n\nCloses #1")
    }

    // MARK: Bitbucket contract

    func testBitbucketListsAndReadsPullRequests() async throws {
        let bb = BitbucketProvider(username: "me", token: "app-pw")
        server.route("GET /2.0/repositories/ws/repo/pullrequests", """
        {"values":[{"id":4,"title":"Add x","description":"d","author":{"nickname":"ann","display_name":"Ann A"},"source":{"branch":{"name":"feat"},"commit":{"hash":"abc123"}},
        "destination":{"branch":{"name":"main"}},"links":{"html":{"href":"https://bitbucket.org/ws/repo/pull-requests/4"}},"updated_on":"2026-01-02T03:04:05.123456+00:00","state":"OPEN","comment_count":3},
        {"id":5,"title":"Done","state":"MERGED","author":{"display_name":"Zed"},"source":{"branch":{"name":"f"},"commit":{"hash":"d"}},"destination":{"branch":{"name":"main"}}}]}
        """)
        let prs = try await bb.pullRequests(repo: "ws/repo", state: "open")
        XCTAssertEqual(prs.map(\.number), [4, 5])
        XCTAssertEqual(prs[0].headRef, "feat"); XCTAssertEqual(prs[0].baseRef, "main"); XCTAssertEqual(prs[0].headSHA, "abc123"); XCTAssertEqual(prs[0].comments, 3); XCTAssertEqual(prs[0].state, "open")
        XCTAssertEqual(prs[1].state, "merged"); XCTAssertEqual(prs[1].author, "Zed")
        let r = server.requests[0]
        XCTAssertEqual(r.value(forHTTPHeaderField: "Authorization"), "Basic " + Data("me:app-pw".utf8).base64EncodedString())
        XCTAssertEqual(r.url?.query, "pagelen=50&state=OPEN")
    }

    func testBitbucketFilesJoinDiffstatToPatches() async throws {
        let bb = BitbucketProvider(username: "me", token: "t")
        server.route("GET /2.0/repositories/ws/repo/pullrequests/4/diffstat", #"{"values":[{"status":"modified","new":{"path":"a.txt"},"old":{"path":"a.txt"},"lines_added":1,"lines_removed":1},{"status":"added","new":{"path":"dir/b.txt"},"old":null,"lines_added":2,"lines_removed":0}]}"#)
        server.route("GET /2.0/repositories/ws/repo/pullrequests/4/diff", """
        diff --git a/a.txt b/a.txt
        index 1..2 100644
        --- a/a.txt
        +++ b/a.txt
        @@ -1 +1 @@
        -old
        +new
        diff --git a/dir/b.txt b/dir/b.txt
        new file mode 100644
        --- /dev/null
        +++ b/dir/b.txt
        @@ -0,0 +1,2 @@
        +x
        +y

        """.replacingOccurrences(of: "        ", with: ""))
        let files = try await bb.files(repo: "ws/repo", number: 4)
        XCTAssertEqual(files.map(\.filename), ["a.txt", "dir/b.txt"])
        XCTAssertEqual(files[0].patch, "@@ -1 +1 @@\n-old\n+new")
        XCTAssertEqual(files[1].additions, 2); XCTAssertEqual(files[1].patch, "@@ -0,0 +1,2 @@\n+x\n+y\n")
        XCTAssertEqual(PatchLines.parse(files[0].patch!).compactMap(\.newLine), [1])
    }

    func testBitbucketChecksCommentAndInlineReading() async throws {
        let bb = BitbucketProvider(username: "me", token: "t")
        server.route("GET /2.0/repositories/ws/repo/commit/abc/statuses", #"{"values":[{"name":"build","state":"SUCCESSFUL","url":"u"},{"name":"lint","state":"FAILED"},{"name":"e2e","state":"INPROGRESS"}]}"#)
        let cs = try await bb.checks(repo: "ws/repo", sha: "abc")
        XCTAssertEqual(cs.map { $0.conclusion ?? "-" }, ["success", "failure", "-"]); XCTAssertEqual(cs[2].status, "in_progress")

        server.route("POST /2.0/repositories/ws/repo/pullrequests/4/comments", "{}")
        try await bb.comment(repo: "ws/repo", number: 4, body: "looks good")
        XCTAssertEqual(server.body(server.last("POST", containing: "/comments"))?["content"]?["raw"]?.string, "looks good")

        server.route("GET /2.0/repositories/ws/repo/pullrequests/4/comments", #"{"values":[{"id":1,"content":{"raw":"top level"},"user":{"nickname":"a"}},{"id":2,"content":{"raw":"inline"},"inline":{"path":"a.txt","to":3},"user":{"nickname":"b"}},{"id":3,"deleted":true,"content":{"raw":"gone"},"inline":{"path":"a.txt","to":1}}]}"#)
        let rc = try await bb.reviewComments(repo: "ws/repo", number: 4)
        XCTAssertEqual(rc.map(\.body), ["inline"]); XCTAssertEqual(rc.first?.line, 3)
    }

    func testBitbucketRefusesWhatItDoesNotOfferWithoutCallingTheNetwork() async {
        let bb = BitbucketProvider(username: "me", token: "t")
        do { _ = try await bb.issues(repo: "w/r", filter: IssueFilter()); XCTFail() } catch { XCTAssertTrue("\(error.localizedDescription)".contains("Bitbucket")) }
        do { try await bb.merge(repo: "w/r", number: 1, method: "merge"); XCTFail() } catch {}
        do { try await bb.submitReview(repo: "w/r", number: 1, verdict: .approve, body: ""); XCTFail() } catch {}
        do { try await bb.addReviewComment(repo: "w/r", number: 1, path: "a", line: 1, body: "x", commitSHA: "s"); XCTFail() } catch {}
        XCTAssertTrue(server.requests.isEmpty)
    }

    func testProvidersMakeBuildsBitbucketFromAnAccount() {
        let a = Account(provider: .bitbucket, host: "bitbucket.org", username: "me", method: .token)
        XCTAssertEqual(Providers.make(for: a, token: "t")?.kind, .bitbucket)
        XCTAssertTrue(ProviderKind.bitbucket.supportsPullRequests)
    }
}
