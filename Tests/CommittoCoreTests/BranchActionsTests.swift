import XCTest
@testable import CommittoCore

/// The branch right-click menu and its no-checkout operations, against a real local bare `origin`.
final class BranchActionsTests: XCTestCase {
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
        root = FileManager.default.temporaryDirectory.appendingPathComponent("committo-branchactions-\(UUID().uuidString)")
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
    func rev(_ r: String, in d: URL? = nil) async throws -> String { try await g(["rev-parse", r], in: d).trimmingCharacters(in: .whitespacesAndNewlines) }
    func branch(_ name: String) async throws -> Branch {
        let all = try await repo.branches()
        return try XCTUnwrap(all.first { $0.name == name })
    }
    /// `feature` with one commit, pushed and tracked, leaving `main` checked out.
    func pushedFeature() async throws {
        try await g(["switch", "-q", "-c", "feature"])
        try await commit("f.txt", "f\n", "feature work")
        try await g(["push", "-q", "-u", "origin", "feature"])
        try await g(["switch", "-q", "main"])
    }

    // MARK: Menu

    private func b(_ name: String, remote: Bool = false, current: Bool = false, upstream: String? = nil) -> Branch {
        Branch(name: name, fullName: (remote ? "refs/remotes/" : "refs/heads/") + name, isRemote: remote, isCurrent: current,
               upstream: upstream, lastCommit: Date(timeIntervalSince1970: 0), subject: "s", ahead: 0, behind: 0)
    }
    private func flat(_ branch: Branch, hasRemote: Bool = true, locals: Set<String> = ["main"]) -> Set<BranchAction> {
        Set(BranchActions.groups(for: branch, hasRemote: hasRemote, localNames: locals).flatMap { $0 })
    }

    func testEveryLocalBranchOffersTheBasics() {
        let other = flat(b("feature", upstream: "origin/feature"))
        for a in [BranchAction.checkout, .newBranch, .newTag, .merge, .rebase, .reset, .cherryPick, .push, .pull, .fetch,
                  .setUpstream, .unsetUpstream, .compare, .createPR, .rename, .delete, .copyName, .copySHA] {
            XCTAssertTrue(other.contains(a), "\(a)")
        }
        XCTAssertFalse(other.contains(.deleteRemote))
    }

    func testCurrentBranchNeverOffersActionsOnItself() {
        let here = flat(b("main", current: true))
        XCTAssertTrue(here.isSuperset(of: [.newBranch, .newTag, .push, .setUpstream, .rename, .copyName, .copySHA]))
        XCTAssertTrue(here.isDisjoint(with: [.checkout, .merge, .rebase, .reset, .cherryPick, .delete, .compare, .pull, .fetch, .unsetUpstream]))
    }

    func testRemoteBranchMenu() {
        let r = flat(b("origin/feature", remote: true))
        XCTAssertTrue(r.isSuperset(of: [.checkout, .newBranch, .newTag, .merge, .rebase, .reset, .cherryPick, .fetch, .compare, .deleteRemote, .copySHA]))
        XCTAssertTrue(r.isDisjoint(with: [.push, .pull, .rename, .delete, .createPR]))
        XCTAssertTrue(flat(b("origin/feature", remote: true), locals: ["feature"]).contains(.createPR))
    }

    func testNoRemoteHidesNetworkActions() {
        XCTAssertTrue(flat(b("feature"), hasRemote: false).isDisjoint(with: [.push, .pull, .fetch, .setUpstream, .createPR]))
    }

    // MARK: Operations

    func testNewBranchFromARemoteBranchDoesNotTrackIt() async throws {
        try await pushedFeature()
        try await repo.createBranch("copy", from: "refs/remotes/origin/feature", checkout: false, track: false)
        let copy = try await branch("copy")
        XCTAssertNil(copy.upstream)
        let tip = try await rev("copy"), from = try await rev("origin/feature")
        XCTAssertEqual(tip, from)
        try await repo.createBranch("copy2", from: "refs/remotes/origin/feature", track: false)
        let copy2 = try await branch("copy2")
        XCTAssertNil(copy2.upstream)
        XCTAssertTrue(copy2.isCurrent)
    }

    func testFastForwardsABranchThatIsNotCheckedOutAndRefusesDivergence() async throws {
        try await pushedFeature()
        let other = root.appendingPathComponent("other")
        try await g(["clone", "-q", bare.path, other.path], in: root)
        try await g(["switch", "-q", "feature"], in: other)
        try await commit("g.txt", "g\n", "more", in: other)
        try await g(["push", "-q"], in: other)
        try await repo.fastForwardBranch("feature")
        let local = try await rev("feature"), theirs = try await rev("HEAD", in: other)
        XCTAssertEqual(local, theirs)
        let checkedOut = try await repo.currentBranch()
        XCTAssertEqual(checkedOut, "main", "fast-forwarding must not switch")

        try await commit("h.txt", "h\n", "theirs", in: other)
        try await g(["push", "-q"], in: other)
        try await g(["switch", "-q", "feature"])
        try await commit("i.txt", "i\n", "mine")
        try await g(["switch", "-q", "main"])
        let mine = try await rev("feature")
        do { try await repo.fastForwardBranch("feature"); XCTFail("diverged branch must not be overwritten") } catch {}
        let after = try await rev("feature")
        XCTAssertEqual(after, mine)
    }

    func testPublishPushesAnotherBranchAndSetsItsUpstream() async throws {
        try await g(["branch", "topic"])
        try await repo.publishBranch("topic")
        let topic = try await branch("topic")
        XCTAssertEqual(topic.upstream, "origin/topic")
        let there = try await rev("refs/heads/topic", in: bare), here = try await rev("topic")
        XCTAssertEqual(there, here)
    }

    func testFetchBranchUpdatesOnlyThatRemoteTrackingBranch() async throws {
        try await pushedFeature()
        let other = root.appendingPathComponent("other")
        try await g(["clone", "-q", bare.path, other.path], in: root)
        try await g(["switch", "-q", "feature"], in: other)
        try await commit("g.txt", "g\n", "more", in: other)
        try await g(["push", "-q"], in: other)
        let local = try await rev("feature")
        try await repo.fetchBranch(try await branch("feature"))
        let tracking = try await rev("origin/feature"), theirs = try await rev("HEAD", in: other), still = try await rev("feature")
        XCTAssertEqual(tracking, theirs)
        XCTAssertEqual(still, local)
    }

    func testDeletedRemoteBranchCanBePushedBack() async throws {
        try await pushedFeature()
        let tip = try await rev("feature")
        let gone = try await repo.deleteRemoteBranchKeepingBackup("origin/feature")
        XCTAssertEqual(gone.remote, "origin")
        XCTAssertEqual(gone.branch, "feature")
        do { _ = try await rev("refs/heads/feature", in: bare); XCTFail("still on the remote") } catch {}
        try await repo.restoreRemoteBranch(gone)
        let back = try await rev("refs/heads/feature", in: bare)
        XCTAssertEqual(back, tip)
    }

    func testRemoteDeleteIsRefusedWhenSomeoneElsePushed() async throws {
        try await pushedFeature()
        let other = root.appendingPathComponent("other")
        try await g(["clone", "-q", bare.path, other.path], in: root)
        try await g(["switch", "-q", "feature"], in: other)
        try await commit("g.txt", "g\n", "more", in: other)
        try await g(["push", "-q"], in: other)
        do { _ = try await repo.deleteRemoteBranchKeepingBackup("origin/feature"); XCTFail("unseen commits must not be deleted") } catch {}
        let there = try await rev("refs/heads/feature", in: bare), theirs = try await rev("HEAD", in: other)
        XCTAssertEqual(there, theirs)
        let backups = try await g(["for-each-ref", "refs/committo/backup"])
        XCTAssertEqual(backups, "")
    }
}
