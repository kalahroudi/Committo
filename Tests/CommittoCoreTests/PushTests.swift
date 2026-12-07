import XCTest
@testable import CommittoCore

/// Push options and force-with-lease against a local bare remote, plus a second clone playing "someone else".
final class PushTests: XCTestCase {
    var root: URL!, repoDir: URL!, bare: URL!, otherDir: URL!
    var saved: [String: String?] = [:]
    var repo: GitRepository { GitRepository(url: repoDir) }
    var env: [String: String] {
        ["HOME": root.path, "GIT_CONFIG_GLOBAL": root.appendingPathComponent("gitconfig").path, "GIT_CONFIG_NOSYSTEM": "1",
         "GIT_AUTHOR_NAME": "T", "GIT_AUTHOR_EMAIL": "t@example.com", "GIT_COMMITTER_NAME": "T", "GIT_COMMITTER_EMAIL": "t@example.com"]
    }

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("committo-push-\(UUID().uuidString)")
        repoDir = root.appendingPathComponent("repo"); bare = root.appendingPathComponent("origin.git"); otherDir = root.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        for (k, v) in env { saved.updateValue(getenv(k).map { String(cString: $0) }, forKey: k); setenv(k, v, 1) }
        try await Shell.check("git", ["init", "-q", "--bare", "-b", "main", bare.path], env: env)
        try await g(["init", "-q", "-b", "main"])
        try await g(["remote", "add", "origin", bare.path])
        try await commit("a.txt", "a\n", "A")
    }
    override func tearDown() async throws {
        for (k, v) in saved { if let v { setenv(k, v, 1) } else { unsetenv(k) } }
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    @discardableResult func g(_ a: [String], in dir: URL? = nil) async throws -> String { try await Shell.check("git", a, cwd: dir ?? repoDir, env: env) }
    func commit(_ file: String, _ content: String, _ msg: String, in dir: URL? = nil) async throws {
        try content.write(to: (dir ?? repoDir).appendingPathComponent(file), atomically: true, encoding: .utf8)
        try await g(["add", "-A"], in: dir); try await g(["commit", "-q", "-m", msg], in: dir)
    }
    func rev(_ r: String, in dir: URL? = nil) async throws -> String { try await g(["rev-parse", r], in: dir).trimmingCharacters(in: .whitespacesAndNewlines) }
    func remoteTip(_ branch: String = "main") async throws -> String? {
        let r = try await Shell.run("git", ["rev-parse", "--verify", "-q", "refs/heads/\(branch)"], cwd: bare, env: env)
        return r.ok ? r.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : nil
    }
    /// Someone else clones, commits and pushes to main.
    func otherPushes(_ msg: String) async throws {
        if !FileManager.default.fileExists(atPath: otherDir.path) { try await Shell.check("git", ["clone", "-q", bare.path, otherDir.path], env: env) }
        else { try await g(["pull", "-q", "--ff-only"], in: otherDir) }
        try await commit("\(msg).txt", "\(msg)\n", msg, in: otherDir)
        try await g(["push", "-q", "origin", "main"], in: otherDir)
    }

    func testPublishSetsUpstreamAndPushesTags() async throws {
        try await g(["tag", "v1"])
        try await repo.push(remote: "origin", setUpstream: true, tags: true)
        let tip = try await remoteTip(), head = try await rev("HEAD")
        XCTAssertEqual(tip, head)
        let up = await repo.upstream()
        XCTAssertEqual(up?.remote, "origin"); XCTAssertEqual(up?.branch, "main")
        let tags = try await Shell.check("git", ["tag"], cwd: bare, env: env)
        XCTAssertTrue(tags.contains("v1"))
    }

    func testPushToADifferentRemoteBranchName() async throws {
        try await repo.push(remote: "origin", branch: "feature/x", setUpstream: true)
        let tip = try await remoteTip("feature/x"), head = try await rev("HEAD")
        XCTAssertEqual(tip, head)
        let main = try await remoteTip("main"); XCTAssertNil(main)
        let up = await repo.upstream(); XCTAssertEqual(up?.branch, "feature/x")
        let names = try await repo.remoteBranchNames("origin"); XCTAssertEqual(names, ["feature/x"])
    }

    func testPushTargetFollowsUpstreamAndPushRemote() async throws {
        var t = try await repo.pushTarget(); XCTAssertEqual(t.remote, "origin"); XCTAssertEqual(t.branch, "main")
        try await repo.push(remote: "origin", branch: "trunk", setUpstream: true)
        t = try await repo.pushTarget(); XCTAssertEqual(t.branch, "trunk", "pushes to the tracked name")
        try await g(["remote", "add", "fork", bare.path]); try await g(["config", "branch.main.pushRemote", "fork"])
        t = try await repo.pushTarget(); XCTAssertEqual(t.remote, "fork"); XCTAssertEqual(t.branch, "main", "other remote: same name")
    }

    func testPreviewListsOutgoingAndNothingLostForAFastForward() async throws {
        try await repo.push(remote: "origin", setUpstream: true)
        try await commit("b.txt", "b\n", "B"); try await commit("c.txt", "c\n", "C")
        let p = try await repo.pushPreview(remote: "origin")
        XCTAssertEqual(p.outgoing.map(\.subject), ["C", "B"]); XCTAssertTrue(p.lost.isEmpty); XCTAssertFalse(p.needsForce)
    }

    func testPreviewForNewRemoteBranchHasNoRemoteHead() async throws {
        let p = try await repo.pushPreview(remote: "origin", remoteBranch: "new")
        XCTAssertNil(p.remoteHead); XCTAssertEqual(p.outgoing.map(\.subject), ["A"])
    }

    func testAmendedCommitIsRewrittenAndLeasePushReplacesIt() async throws {
        try await commit("b.txt", "b\n", "B")
        try await repo.push(remote: "origin", setUpstream: true)
        let old = try await rev("HEAD")
        try await g(["commit", "-q", "--amend", "-m", "B2"])
        do { try await repo.push(remote: "origin"); XCTFail("non-fast-forward must be refused") } catch is ShellError {}
        let diag = try await repo.diagnoseRejectedPush(remote: "origin")
        XCTAssertEqual(diag, .rewritten(expectedRemote: old, lost: 1))
        let p = try await repo.pushPreview(remote: "origin")
        XCTAssertEqual(p.lost.map(\.subject), ["B"]); XCTAssertEqual(p.outgoing.map(\.subject), ["B2"]); XCTAssertTrue(p.rewrittenLocally)
        let backup = try await repo.push(remote: "origin", leaseOn: old)
        let tip = try await remoteTip(), head = try await rev("HEAD")
        XCTAssertEqual(tip, head)
        let b = try XCTUnwrap(backup); XCTAssertTrue(b.hasPrefix("refs/committo/backup/"))
        let saved = try await rev(b); XCTAssertEqual(saved, old, "the replaced remote tip is kept as a backup")
    }

    func testLeaseFailsWhenTheRemoteMovedAndChangesNothing() async throws {
        try await commit("b.txt", "b\n", "B")
        try await repo.push(remote: "origin", setUpstream: true)
        let seen = try await rev("HEAD")
        try await g(["commit", "-q", "--amend", "-m", "B2"])
        try await otherPushes("X")                         // the remote moves after we looked
        let moved = try await remoteTip()
        do { try await repo.push(remote: "origin", leaseOn: seen); XCTFail("stale lease must be refused") } catch let e as ShellError {
            XCTAssertEqual(GitErrorExplainer.explain(e).title, "The remote branch moved since you last fetched")
        }
        let after = try await remoteTip(); XCTAssertEqual(after, moved, "remote untouched")
        let backups = try await repo.backupRefs(); XCTAssertTrue(backups.isEmpty, "no backup left behind for a push that didn't happen")
    }

    func testLeaseOnMissingBranchRefusesWhenItExists() async throws {
        try await repo.push(remote: "origin")
        try await commit("b.txt", "b\n", "B")
        do { try await repo.push(remote: "origin", leaseOn: ""); XCTFail("\"must not exist\" lease") } catch is ShellError {}
        try await repo.push(remote: "origin", branch: "fresh", leaseOn: "")
        let fresh = try await remoteTip("fresh"); XCTAssertNotNil(fresh)
    }

    func testSomeoneElsesCommitsAreRemoteAheadNotRewritten() async throws {
        try await repo.push(remote: "origin", setUpstream: true)
        try await otherPushes("X")
        try await commit("b.txt", "b\n", "B")
        do { try await repo.push(remote: "origin"); XCTFail("must be refused") } catch let e as ShellError {
            XCTAssertEqual(GitErrorExplainer.explain(e).title, "The remote has commits you don't have")
        }
        let diag = try await repo.diagnoseRejectedPush(remote: "origin")
        XCTAssertEqual(diag, .remoteAhead(1))
    }

    func testPullDefaultRoundTripsInLocalConfigAndStrategiesWork() async throws {
        let initial = await repo.pullDefault(); XCTAssertEqual(initial, .fastForwardOnly)
        for s in PullStrategy.allCases { try await repo.setPullDefault(s); let got = await repo.pullDefault(); XCTAssertEqual(got, s) }
        let global = (try? await g(["config", "--global", "--get", "pull.rebase"])) ?? ""
        XCTAssertTrue(global.isEmpty, "never written globally")

        try await repo.push(remote: "origin", setUpstream: true)
        try await otherPushes("X")
        try await commit("b.txt", "b\n", "B")             // diverged
        do { try await repo.pull(strategy: .fastForwardOnly); XCTFail("ff-only can't join diverged branches") } catch is ShellError {}
        try await repo.pull(strategy: .rebase)
        let parents = try await g(["log", "-1", "--format=%P"]).split(separator: " ")
        XCTAssertEqual(parents.count, 1, "rebased: no merge commit")
        try await otherPushes("Y"); try await commit("c.txt", "c\n", "C")
        try await repo.pull(strategy: .merge)
        let mparents = try await g(["log", "-1", "--format=%P"]).split(separator: " ")
        XCTAssertEqual(mparents.count, 2, "merged")
    }
}
