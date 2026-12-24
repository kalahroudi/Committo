import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import CommittoCore

final class HostedCITests: XCTestCase {
    override func tearDown() { HTTP.send = { try await HTTP.session.data(for: $0) } }

    private func serve(_ routes: [(String, String)], seen: Locked<[String]> = Locked([])) {
        HTTP.send = { req in
            let url = req.url!.absoluteString
            seen.withLock { $0.append("\(req.httpMethod ?? "GET") \(url)") }
            let hit = routes.first { url.contains($0.0) }
            return (Data((hit?.1 ?? "{}").utf8), HTTPURLResponse(url: req.url!, statusCode: hit == nil ? 404 : 200, httpVersion: nil, headerFields: nil)!)
        }
    }

    func testGitHubRunsJobsAndActions() async throws {
        let seen = Locked<[String]>([])
        serve([("/runs/7/jobs", #"{"jobs":[{"id":9,"name":"build","status":"completed","conclusion":"failure","runner_name":"r1","steps":[{"name":"Test","status":"completed","conclusion":"failure"}]}]}"#),
               ("/runs/7/", ""),
               ("/actions/runs?", #"{"workflow_runs":[{"id":7,"name":"CI","head_branch":"main","head_sha":"abc","status":"in_progress","html_url":"u"}]}"#)], seen: seen)
        let gh = GitHubProvider(token: "t")
        let runs = try await gh.runs(repo: "o/r", branch: "feat/a b", limit: 5)
        XCTAssertEqual(runs.first?.id, "7"); XCTAssertEqual(runs.first?.state, .running)
        XCTAssertTrue(seen.value[0].hasSuffix("per_page=5&branch=feat%2Fa%20b"), seen.value[0])
        let jobs = try await gh.jobs(repo: "o/r", runID: "7")
        XCTAssertEqual(jobs.first?.state, .failure); XCTAssertEqual(jobs.first?.steps, [HostedStep(name: "Test", state: .failure)])
        try await gh.rerun(repo: "o/r", runID: "7", failedOnly: true)
        try await gh.cancel(repo: "o/r", runID: "7")
        XCTAssertEqual(seen.value.suffix(2), ["POST https://api.github.com/repos/o/r/actions/runs/7/rerun-failed-jobs", "POST https://api.github.com/repos/o/r/actions/runs/7/cancel"])
    }

    func testGitLabPipelinesJobsAndTrace() async throws {
        serve([("/jobs/3/trace", "section_start:1:x\r\u{1B}[0Khello\n\u{1B}[31mboom\u{1B}[0m\n"),
               ("/pipelines/4/jobs", #"[{"id":3,"stage":"test","name":"unit","status":"failed"},{"id":2,"stage":"build","name":"app","status":"success"}]"#),
               ("/pipelines?", #"[{"id":4,"ref":"main","sha":"abc","status":"manual"}]"#)])
        let gl = GitLabProvider(token: "t")
        let runs = try await gl.runs(repo: "g/p", branch: nil, limit: 5)
        XCTAssertEqual(runs.first?.name, "Pipeline #4"); XCTAssertEqual(runs.first?.state, .skipped)
        let jobs = try await gl.jobs(repo: "g/p", runID: "4")
        XCTAssertEqual(jobs.map(\.name), ["build / app", "test / unit"])
        let log = CILog.tail(try await gl.jobLog(repo: "g/p", jobID: "3"))
        XCTAssertEqual(log, ["hello", "boom"])
        do { try await gl.cancel(repo: "g/p", runID: "../4"); XCTFail("accepted a path as an id") } catch {}
    }

    func testLogTailKeepsTheLastLines() {
        XCTAssertEqual(CILog.tail((1...500).map(String.init).joined(separator: "\n"), lines: 3), ["498", "499", "500"])
        XCTAssertEqual(CILog.tail(""), [])
    }

    func testBackoffDoublesWhileQuietAndResetsOnChange() {
        var b = PollBackoff(base: 5, maximum: 30)
        XCTAssertEqual([b.next(changed: false), b.next(changed: false), b.next(changed: false), b.next(changed: true)], [10, 20, 30, 5])
    }

    func testRedirectKeepsTheTokenOnlyOnTheSameHost() {
        func authorization(to: String) -> String? {
            var r = URLRequest(url: URL(string: to)!); r.setValue("Bearer t", forHTTPHeaderField: "Authorization")
            return RedirectGuard.follow(r, from: URL(string: "https://api.github.com/a")).value(forHTTPHeaderField: "Authorization")
        }
        XCTAssertEqual(authorization(to: "https://api.github.com/b"), "Bearer t")
        XCTAssertNil(authorization(to: "https://logs.example.net/b"))
        XCTAssertNil(authorization(to: "http://api.github.com/b"))
    }

    func testGitHubCounts() async throws {
        serve([("/pulls?", #"[{"requested_reviewers":[{"login":"me"}]},{"requested_reviewers":[]}]"#),
               ("/actions/runs?", #"{"workflow_runs":[{"id":1,"status":"completed","conclusion":"failure"}]}"#),
               ("/repos/o/r", #"{"open_issues_count":5,"default_branch":"main"}"#)])
        let c = try await GitHubProvider(token: "t").counts(repo: "o/r", me: "me")
        XCTAssertEqual([c.openPRs, c.openIssues, c.awaitingReview], [2, 3, 1]); XCTAssertTrue(c.ciFailing)
    }

    func testCounterCacheServesStaleAndPersists() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("counters-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let cache = RepoCounterCache(file: file)
        let first = await cache.refresh("r", maxAge: 300) { RepoCounts(openPRs: 1, openIssues: 2) }
        XCTAssertEqual(first?.openPRs, 1)
        let fresh = await cache.refresh("r", maxAge: 300) { RepoCounts(openPRs: 9, openIssues: 9) }
        XCTAssertEqual(fresh?.openPRs, 1, "a young value is not fetched again")
        let failed = await cache.refresh("r", maxAge: 0) { nil }
        XCTAssertEqual(failed?.openPRs, 1, "a failed fetch keeps the old value")
        XCTAssertEqual(RepoCounterCache.load(file)["r"]?.openIssues, 2)
    }

    func testTreeSummaryCountsFilesWithFindings() {
        func finding(_ file: String) -> Finding { Finding(rule: "secret.x", title: "", severity: .high, file: file, line: 1, snippet: "", advice: "") }
        XCTAssertEqual(SecurityScanner.treeSummary(findings: [finding("a"), finding("a")], total: 2, scanned: 90, skipped: 1), "2 secret findings in 1 file (90 scanned, 1 skipped)")
        XCTAssertEqual(SecurityScanner.treeSummary(findings: [finding("a")], total: 5, scanned: 3, skipped: 0), "first 1 of 5 secret findings in at least 1 file (3 scanned)")
        XCTAssertEqual(SecurityScanner.treeSummary(findings: [], total: 0, scanned: 4, skipped: 0), "0 secret findings (4 scanned)")
    }
}
