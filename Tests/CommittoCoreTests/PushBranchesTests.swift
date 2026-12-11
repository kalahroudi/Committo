import XCTest
@testable import CommittoCore

final class PushBranchesTests: XCTestCase {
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
        root = FileManager.default.temporaryDirectory.appendingPathComponent("committo-pb-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for (k, v) in env { saved.updateValue(getenv(k).map { String(cString: $0) }, forKey: k); setenv(k, v, 1) }
        try await Shell.check("git", ["init", "--bare", bare.path], cwd: root, env: env)
        try await GitRepository.initialize(at: dir)
        try await g(["checkout", "-B", "main"])
        try await commit("a.txt", "1\n", "first")
        try await g(["remote", "add", "origin", bare.path]); try await g(["push", "-u", "origin", "main"])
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
    func remoteBranches() async throws -> Set<String> {
        Set(try await Shell.check("git", ["for-each-ref", "--format=%(refname:short)", "refs/heads"], cwd: bare, env: env).split(separator: "\n").map(String.init))
    }

    func testStatesForNewAheadUpToDateBehindAndDiverged() async throws {
        try await g(["checkout", "-b", "fresh"]); try await commit("f.txt", "x\n", "fresh work")
        try await g(["checkout", "main"])
        try await commit("a.txt", "2\n", "ahead on main")
        let c1 = try await repo.pushCandidates()
        XCTAssertEqual(c1.first { $0.name == "fresh" }?.state, .new)
        XCTAssertEqual(c1.first { $0.name == "main" }?.state, .ahead(1))

        try await g(["push", "origin", "main"])
        let c2 = try await repo.pushCandidates()
        XCTAssertEqual(c2.first { $0.name == "main" }?.state, .upToDate)

        try await g(["reset", "--hard", "HEAD~1"])
        let c3 = try await repo.pushCandidates()
        XCTAssertEqual(c3.first { $0.name == "main" }?.state, .behind(1))
        try await commit("a.txt", "other\n", "different")
        let c4 = try await repo.pushCandidates()
        XCTAssertEqual(c4.first { $0.name == "main" }?.state, .diverged(ahead: 1, behind: 1))
    }

    func testPushesNewAndAheadBranchesTogetherAndSkipsTheRest() async throws {
        try await g(["checkout", "-b", "one"]); try await commit("1.txt", "1\n", "one")
        try await g(["checkout", "-b", "two", "main"]); try await commit("2.txt", "2\n", "two")
        try await g(["checkout", "main"]); try await commit("a.txt", "2\n", "main ahead")
        try await g(["checkout", "-b", "stale", "main"]); try await g(["push", "-u", "origin", "stale"])
        try await g(["reset", "--hard", "HEAD~1"]); try await commit("s.txt", "s\n", "diverge")

        let cands = try await repo.pushCandidates()
        let outcomes = await repo.pushBranches(cands)
        XCTAssertEqual(outcomes.first { $0.name == "one" }?.error, nil)
        XCTAssertEqual(outcomes.first { $0.name == "two" }?.error, nil)
        XCTAssertEqual(outcomes.first { $0.name == "main" }?.error, nil)
        XCTAssertNotNil(outcomes.first { $0.name == "stale" }?.error)
        let pushed = try await remoteBranches()
        XCTAssertTrue(pushed.isSuperset(of: ["one", "two", "main", "stale"]))
        let after = try await repo.pushCandidates()
        XCTAssertEqual(after.first { $0.name == "one" }?.state, .upToDate)
        XCTAssertTrue(after.first { $0.name == "one" }?.hasUpstream == true)
        XCTAssertEqual(after.first { $0.name == "stale" }?.state, .diverged(ahead: 1, behind: 1))
    }

    func testNoRemoteMeansNoNewBranchCandidates() async throws {
        try await g(["remote", "remove", "origin"])
        try await g(["checkout", "-b", "local-only"])
        let c = try await repo.pushCandidates()
        XCTAssertTrue(c.filter { $0.state == .new }.isEmpty)
    }

    func testTrackParsing() {
        XCTAssertEqual(GitRepository.parseTrack(""), .upToDate)
        XCTAssertEqual(GitRepository.parseTrack("gone"), .upstreamGone)
        XCTAssertEqual(GitRepository.parseTrack("ahead 3"), .ahead(3))
        XCTAssertEqual(GitRepository.parseTrack("ahead 2, behind 5"), .diverged(ahead: 2, behind: 5))
    }
}
