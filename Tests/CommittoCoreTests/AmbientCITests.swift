#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import CommittoCore

final class AmbientCITests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000_000_000)

    private func hosted(_ id: String, _ state: CIState, ago: TimeInterval, name: String = "CI", ref: String = "main") -> HostedRun {
        HostedRun(id: id, name: name, title: "", ref: ref, sha: "abc", state: state, url: "", updatedAt: now.addingTimeInterval(-ago))
    }

    func testBoardKeepsActiveRunsAndTheNewestRecentFailurePerWorkflowAndBranch() {
        let runs = [
            hosted("1", .failure, ago: 100),                       // newest finished on main: shown
            hosted("2", .success, ago: 200),
            hosted("3", .success, ago: 100, ref: "fixed"),         // a later pass hides the failure below
            hosted("4", .failure, ago: 200, ref: "fixed"),
            hosted("5", .cancelled, ago: 10, ref: "cancelled"),    // says nothing: the failure still counts
            hosted("6", .failure, ago: 20, ref: "cancelled"),
            hosted("7", .failure, ago: 90_000, ref: "old"),        // older than a day
            hosted("8", .queued, ago: 5, ref: "next"),
            hosted("9", .running, ago: 50, ref: "now"),
        ]
        let items = CIBoard.items(local: [], hosted: ["/r/app": runs], providers: ["/r/app": "GitHub Actions"], now: now)
        XCTAssertEqual(items.map(\.hostedRunID), ["9", "8", "6", "1"])
        XCTAssertEqual(items.first?.repoName, "app"); XCTAssertEqual(items.first?.runner, "GitHub Actions")
        let summary = CISummary(items)
        XCTAssertEqual(summary, CISummary(items.reversed()))
        XCTAssertEqual(summary.text, "1 running · 1 queued · 2 failed")
        XCTAssertFalse(summary.isIdle)
        XCTAssertTrue(CISummary([]).isIdle)
    }

    func testAPassingLocalRunClearsTheEarlierFailure() {
        func local(_ id: String, _ state: CIState, ago: TimeInterval) -> CIActivity {
            CIActivity(id: id, repoPath: "/r/app", title: "test", ref: "main", runner: "This Mac", state: state, date: now.addingTimeInterval(-ago))
        }
        XCTAssertEqual(CIBoard.items(local: [local("a", .failure, ago: 60)], hosted: [:], providers: [:], now: now).count, 1)
        XCTAssertEqual(CIBoard.items(local: [local("a", .failure, ago: 60), local("b", .success, ago: 1)], hosted: [:], providers: [:], now: now), [])
    }

    func testMonitorRecordsRunsAndTellsItsObserver() async throws {
        let monitor = CIRunMonitor()
        let changes = Locked(0)
        monitor.observe { changes.withLock { $0 += 1 } }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ambient-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let repo = dir.appendingPathComponent("app"), tree = dir.appendingPathComponent("scratch")
        _ = try await Shell.check("git", ["init", "-q", "-b", "main", repo.path], cwd: dir)
        _ = try await Shell.check("git", ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "one"], cwd: repo)
        _ = try await Shell.check("git", ["worktree", "add", "-q", "--detach", tree.path], cwd: repo)

        let id = await monitor.begin(CIRunRequest(repoPath: tree.path, job: "test"), runner: "This Mac")
        let run = try XCTUnwrap(monitor.all.first)
        XCTAssertEqual(run.repoName, "app", "a scratch worktree's run belongs to its repository")
        XCTAssertEqual([run.title, run.ref, run.runner], ["test", "", "This Mac"])
        XCTAssertEqual(run.state, .running)
        monitor.finish(id, .failure)
        XCTAssertEqual(monitor.all.first?.state, .failure)
        XCTAssertEqual(changes.value, 2)

        for i in 0..<40 { monitor.add(CIActivity(id: "\(i)", repoPath: "/r", title: "t", ref: "", runner: "This Mac", state: .success)) }
        XCTAssertEqual(monitor.all.count, 30)
    }

    func testRunsReportHowTheyEnded() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fake-act-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let act = dir.appendingPathComponent("act")
        try "#!/bin/sh\ncase \" $* \" in *\" -j bad \"*) exit 1;; *) echo 'Job succeeded';; esac\n".write(to: act, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: act.path)
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        setenv("PATH", "\(dir.path):\(path)", 1)
        defer { setenv("PATH", path, 1) }
        for (job, expected) in [("good", CIState.success), ("bad", CIState.failure)] {
            for try await _ in ActRunner().run(CIRunRequest(repoPath: dir.path, job: job)) {}
            XCTAssertEqual(CIRunMonitor.shared.all.last { $0.repoPath == dir.path && $0.title == job }?.state, expected, job)
        }
    }

    func testWatchPollsBusyRepositoriesOftenAndKeepsTheLastResult() async {
        let calls = Locked<[String]>([])
        let answers = Locked<[String: CIState?]>(["busy": .running, "quiet": .success])
        let watch = HostedCIWatch { path in
            calls.withLock { $0.append(path) }
            guard let state = answers.value[path] ?? nil else { return nil }
            return .init(runs: [HostedRun(id: "1", name: "CI", title: "", ref: "main", sha: "", state: state, url: "", updatedAt: Date())], provider: "GitHub Actions")
        }
        let start = now
        var out = await watch.refresh(["busy", "quiet"], now: start)
        XCTAssertEqual(out.count, 2)
        _ = await watch.refresh(["busy", "quiet"], now: start + 10)
        XCTAssertEqual(calls.value.count, 2, "nothing is due yet")
        _ = await watch.refresh(["busy", "quiet"], now: start + 31)
        XCTAssertEqual(calls.value.suffix(1), ["busy"])
        _ = await watch.refresh(["busy", "quiet"], eager: true, now: start + 62)
        XCTAssertEqual(calls.value.suffix(2).sorted(), ["busy", "quiet"])
        answers.withLock { $0["busy"] = .some(nil) }
        out = await watch.refresh(["busy", "quiet"], now: start + 200)
        XCTAssertEqual(out["busy"]?.runs.first?.state, .running, "a failed request keeps the old runs")
        out = await watch.refresh(["quiet"], now: start + 201)
        XCTAssertEqual(Array(out.keys), ["quiet"], "repositories no longer watched are dropped")
    }

    func testActivityBucketsAndRanking() {
        let day: TimeInterval = 86_400
        XCTAssertEqual(RepoActivity.buckets([now, now - day, now - 6 * day, now - 29 * day, now - 31 * day, now + 5], now: now), [1, 0, 0, 0, 1, 3])
        func summary(_ name: String, last: TimeInterval) -> RepoSummary {
            RepoSummary(repo: GitRepository(url: URL(fileURLWithPath: "/r/\(name)")), branch: "main", dirty: 0, ahead: 0, behind: 0, lastActivity: now - last)
        }
        let repos = [summary("newest", last: 1), summary("busy", last: 100), summary("idle", last: 50)]
        XCTAssertEqual(RepoActivity.ranked(repos, dates: ["/r/busy": [now, now], "/r/newest": [now]], now: now).map(\.repo.name), ["busy", "newest", "idle"])
        XCTAssertEqual(RepoActivity.ranked(repos, dates: [:], now: now).map(\.repo.name), ["newest", "idle", "busy"])
    }

    func testCommitDatesAndProviderEvents() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("activity-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        _ = try await Shell.check("git", ["init", "-q", "-b", "main"], cwd: dir)
        _ = try await Shell.check("git", ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "one"], cwd: dir)
        let dates = await RepoActivity.commitDates(GitRepository(url: dir))
        XCTAssertEqual(dates.count, 1)

        defer { HTTP.send = { try await HTTP.session.data(for: $0) } }
        HTTP.send = { req in
            let url = req.url!.absoluteString
            let body = url.contains("/issues?state=all") ? #"[{"updated_at":"2001-09-09T00:00:00Z"}]"#
                : url.contains("/merge_requests?per_page=100&updated_after") || url.contains("/issues?per_page=100&updated_after") ? #"[{"updated_at":"2001-09-08T00:00:00Z"}]"#
                : url.contains("?") ? "[]" : #"{"open_issues_count":0}"#
            return (Data(body.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let github = try await GitHubProvider(token: "t").counts(repo: "o/r", me: "me")
        XCTAssertEqual(github.events?.count, 1)
        let gitlab = try await GitLabProvider(token: "t").counts(repo: "o/r", me: "me")
        XCTAssertEqual(gitlab.events?.count, 2)
        let old = try JSONDecoder().decode(RepoCounts.self, from: Data(#"{"openPRs":1,"openIssues":2,"awaitingReview":0,"ciFailing":false,"fetchedAt":0}"#.utf8))
        XCTAssertNil(old.events, "a cache written before events existed still loads")
    }
}
