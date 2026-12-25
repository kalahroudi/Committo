import XCTest
@testable import CommittoCore

/// Offline pull request checkouts (SPEC §7.1): real git against a local bare `origin` with `refs/pull/*`.
final class PullRequestCheckoutTests: XCTestCase {
    var root: URL!
    var saved: [String: String?] = [:]
    var dir: URL { root.appendingPathComponent("repo") }
    var bare: URL { root.appendingPathComponent("origin.git") }
    var repo: GitRepository { GitRepository(url: dir) }
    var env: [String: String] {
        ["HOME": root.path, "GIT_CONFIG_GLOBAL": root.appendingPathComponent("gitconfig").path, "GIT_CONFIG_NOSYSTEM": "1",
         "GIT_AUTHOR_NAME": "T", "GIT_AUTHOR_EMAIL": "t@example.com", "GIT_COMMITTER_NAME": "T", "GIT_COMMITTER_EMAIL": "t@example.com"]
    }

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("committo-prco-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for (k, v) in env { saved.updateValue(getenv(k).map { String(cString: $0) }, forKey: k); setenv(k, v, 1) }
        try await GitRepository.initialize(at: dir)
        try await commit("a.txt", "one\n", "first")
        try await g(["init", "-q", "--bare", "-b", "main", bare.path], in: root)
        try await g(["remote", "add", "origin", bare.path])
        try await g(["push", "-q", "-u", "origin", "main"])
    }
    override func tearDown() async throws {
        for (k, v) in saved { if let v { setenv(k, v, 1) } else { unsetenv(k) } }
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    @discardableResult func g(_ a: [String], in d: URL? = nil) async throws -> String { try await Shell.check("git", a, cwd: d ?? dir, env: env) }
    func commit(_ f: String, _ c: String, _ m: String, in d: URL? = nil) async throws {
        try c.write(to: (d ?? dir).appendingPathComponent(f), atomically: true, encoding: .utf8)
        try await g(["add", "-A"], in: d); try await g(["commit", "-q", "-m", m], in: d)
    }

    /// Publishes a commit on `refs/pull/1/head` without keeping it in this clone.
    func publish(_ content: String) async throws -> PullRequest {
        let other = root.appendingPathComponent("author-\(UUID().uuidString)")
        try await g(["clone", "-q", bare.path, other.path], in: root)
        try await commit("b.txt", content, "change", in: other)
        try await g(["push", "-qf", "origin", "HEAD:refs/pull/1/head"], in: other)
        let sha = try await g(["rev-parse", "HEAD"], in: other).trimmingCharacters(in: .whitespacesAndNewlines)
        return PullRequest(repo: "o/r", number: 1, title: "t", body: "", author: "a", headRef: "feature", baseRef: "main", headSHA: sha,
                           url: "", isDraft: false, updatedAt: Date(timeIntervalSince1970: 0), additions: 0, deletions: 0, changedFiles: 1, comments: 0, state: "open")
    }
    func text(_ c: PullRequestCheckout) throws -> String { try String(contentsOf: c.path.appendingPathComponent("b.txt"), encoding: .utf8) }

    func testSyncedPullRequestChecksOutAndDiffsWithoutTheRemote() async throws {
        let pr = try await publish("v1\n")
        try await repo.syncPullRequest(pr, kind: .gitea)
        try FileManager.default.removeItem(at: bare)
        let c = try await repo.checkOutPullRequest(1)
        XCTAssertEqual(c.outcome, .created); XCTAssertEqual(c.branch, "pr/1")
        XCTAssertEqual(try text(c), "v1\n")
        let files = try await repo.pullRequestFiles(pr)
        XCTAssertEqual(files.map(\.filename), ["b.txt"]); XCTAssertEqual(files[0].status, "added"); XCTAssertEqual(files[0].additions, 1)
        XCTAssertEqual(files[0].patch?.contains("+v1"), true)
        let again = try await repo.checkOutPullRequest(1)
        XCTAssertEqual(again.outcome, .current)
    }

    func testMergeGraphPreviewsEachMethodAgainstTheBase() async throws {
        let pr = try await publish("v1\n")
        try await repo.syncPullRequest(pr, kind: .github)
        try await commit("c.txt", "x\n", "base moves")
        try await g(["push", "-q", "origin", "main"])
        let merge = try await repo.previewPullRequestMerge(pr, method: .merge)
        let tip = try await repo.git(["rev-parse", "origin/main"]).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(merge.head, tip)
        XCTAssertEqual(merge.behindCount, 1); XCTAssertEqual(merge.aheadCount, 1); XCTAssertTrue(merge.canRun)
        let squash = try await repo.previewPullRequestMerge(pr, method: .squash)
        XCTAssertEqual(squash.mode, .squash); XCTAssertTrue(squash.conflicts.isEmpty)
        let rebase = try await repo.previewPullRequestMerge(pr, method: .rebase)
        XCTAssertEqual(rebase.ours.map(\.subject), ["change"]); XCTAssertEqual(rebase.theirs.map(\.subject), ["base moves"])
    }

    func testCleanCheckoutFollowsNewCommits() async throws {
        try await repo.syncPullRequest(try await publish("v1\n"), kind: .github)
        _ = try await repo.checkOutPullRequest(1)
        try await repo.syncPullRequest(try await publish("v2\n"), kind: .github)
        let c = try await repo.checkOutPullRequest(1)
        XCTAssertEqual(c.outcome, .updated); XCTAssertEqual(try text(c), "v2\n")
    }

    func testLocalWorkIsNeverMoved() async throws {
        try await repo.syncPullRequest(try await publish("v1\n"), kind: .github)
        let first = try await repo.checkOutPullRequest(1)
        try "mine\n".write(to: first.path.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
        try await repo.syncPullRequest(try await publish("v2\n"), kind: .github)
        let dirty = try await repo.checkOutPullRequest(1)
        XCTAssertEqual(dirty.outcome, .keptLocalWork); XCTAssertEqual(try text(dirty), "mine\n")

        try await commit("b.txt", "mine\n", "my commit", in: first.path)
        let committed = try await repo.checkOutPullRequest(1)
        XCTAssertEqual(committed.outcome, .keptLocalWork)
        // The folder being deleted doesn't lose the commit either.
        try FileManager.default.removeItem(at: first.path)
        let back = try await repo.checkOutPullRequest(1)
        XCTAssertEqual(back.outcome, .keptLocalWork); XCTAssertEqual(try text(back), "mine\n")
    }

    func testUnsyncedAndBogusPullRequestsAreRefused() async throws {
        do { _ = try await repo.checkOutPullRequest(9); XCTFail() } catch is PullRequestNotSynced {}
        var pr = try await publish("v1\n")
        pr = PullRequest(repo: pr.repo, number: 1, title: "", body: "", author: "", headRef: "f", baseRef: "main", headSHA: "--all",
                         url: "", isDraft: false, updatedAt: Date(), additions: 0, deletions: 0, changedFiles: 0, comments: 0, state: "open")
        do { try await repo.syncPullRequest(pr, kind: .github); XCTFail() } catch {}
    }

    func testCacheRoundTripsPerRepository() async throws {
        let cache = PullRequestCache(directory: root.appendingPathComponent("cache"))
        let pr = try await publish("v1\n")
        cache.save([pr], host: "h", slug: "o/r")
        cache.save([PRFile(filename: "b.txt", status: "added", additions: 1, deletions: 0, patch: "@@")], number: 1, host: "h", slug: "o/r")
        XCTAssertEqual(cache.pullRequests(host: "h", slug: "o/r"), [pr])
        XCTAssertEqual(cache.files(number: 1, host: "h", slug: "o/r")?.count, 1)
        XCTAssertTrue(cache.pullRequests(host: "h", slug: "o/other").isEmpty)
        XCTAssertNil(cache.files(number: 2, host: "h", slug: "o/r"))
    }
}
