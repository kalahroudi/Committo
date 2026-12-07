import XCTest
@testable import CommittoCore

/// Remotes, upstream, annotated and moved tags, and switching through `switchTo` / `switchPreview`.
/// Real git against a local bare `origin`, in a temp HOME with an isolated global config.
final class BranchRemoteTests: XCTestCase {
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
        root = FileManager.default.temporaryDirectory.appendingPathComponent("committo-branchremote-\(UUID().uuidString)")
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
    func write(_ f: String, _ c: String, in d: URL? = nil) throws { try c.write(to: (d ?? dir).appendingPathComponent(f), atomically: true, encoding: .utf8) }
    func commit(_ f: String, _ c: String, _ m: String, in d: URL? = nil) async throws { try write(f, c, in: d); try await g(["add", "-A"], in: d); try await g(["commit", "-q", "-m", m], in: d) }
    func rev(_ r: String, in d: URL? = nil) async throws -> String { try await g(["rev-parse", r], in: d).trimmingCharacters(in: .whitespacesAndNewlines) }
    func current() async throws -> String { try await g(["branch", "--show-current"]).trimmingCharacters(in: .whitespacesAndNewlines) }
    func secondBare(_ name: String) async throws -> URL {
        let b = root.appendingPathComponent("\(name).git"); try await g(["init", "-q", "--bare", "-b", "main", b.path], in: root); return b
    }

    // MARK: Remotes

    func testNameAndURLValidation() {
        XCTAssertNil(GitRepository.remoteNameProblem("upstream"))
        XCTAssertNil(GitRepository.remoteNameProblem("my-fork_2"))
        for bad in ["", "has space", "-x", "a/b", "a..b", "x.lock", "a:b", "@{", ".hidden"] {
            XCTAssertNotNil(GitRepository.remoteNameProblem(bad), bad)
        }
        for good in ["https://github.com/o/r.git", "ssh://git@host:22/o/r", "git@github.com:o/r.git", "/srv/git/r.git", "../r.git", "file:///srv/r.git", "~/r.git"] {
            XCTAssertNil(GitRepository.remoteURLProblem(good), good)
        }
        for bad in ["", "not a url", "github.com/o/r", "gopher://x/y", "https://", "-oProxyCommand=x", "host:"] {
            XCTAssertNotNil(GitRepository.remoteURLProblem(bad), bad)
        }
    }

    func testAddRenameSetURLAndRemove() async throws {
        let other = try await secondBare("other")
        try await repo.addRemote("backup", url: other.path, fetch: true)
        var list = try await repo.remoteList()
        XCTAssertEqual(list.map(\.name), ["backup", "origin"])
        XCTAssertEqual(list.first { $0.name == "backup" }?.fetchURL, other.path)
        XCTAssertEqual(list.first { $0.name == "origin" }?.pushURL, bare.path)

        do { try await repo.addRemote("backup", url: other.path); XCTFail() } catch RemoteError.nameTaken("backup") {}
        do { try await repo.addRemote("bad name", url: other.path); XCTFail() } catch RemoteError.invalidName {}
        do { try await repo.addRemote("x", url: "nonsense url"); XCTFail() } catch RemoteError.invalidURL {}

        // Separate push URL, then removing it again.
        let pushTo = try await secondBare("pushonly")
        try await repo.setRemoteURL("backup", url: pushTo.path, push: true)
        list = try await repo.remoteList()
        let b = try XCTUnwrap(list.first { $0.name == "backup" })
        XCTAssertEqual(b.fetchURL, other.path); XCTAssertEqual(b.pushURL, pushTo.path); XCTAssertTrue(b.hasSeparatePushURL)
        try await g(["push", "-q", "backup", "main"])
        let pushed = try await rev("main", in: pushTo), local = try await rev("main")
        XCTAssertEqual(pushed, local, "push went to the push URL")
        try await repo.setRemoteURL("backup", url: nil, push: true)
        let cleared = try await repo.remoteList().first { $0.name == "backup" }
        XCTAssertEqual(cleared?.pushURL, other.path)

        // Fetch URL change.
        try await repo.setRemoteURL("backup", url: pushTo.path)
        let moved = try await repo.remoteList().first { $0.name == "backup" }
        XCTAssertEqual(moved?.fetchURL, pushTo.path)
        do { try await repo.setRemoteURL("nope", url: other.path); XCTFail() } catch RemoteError.notFound("nope") {}

        // Rename carries remote-tracking refs and upstream settings.
        try await repo.renameRemote("origin", to: "home")
        let up = await repo.upstream()
        XCTAssertEqual(up?.remote, "home"); XCTAssertEqual(up?.branch, "main")
        let refs = try await repo.remoteBranchNames("home")
        XCTAssertEqual(refs, ["main"])
        do { try await repo.renameRemote("home", to: "backup"); XCTFail() } catch RemoteError.nameTaken("backup") {}

        try await repo.removeRemote("backup")
        let names = try await repo.remoteList().map(\.name)
        XCTAssertEqual(names, ["home"])
    }

    func testRemoveImpactNamesTrackingBranchesAndUnsetsThem() async throws {
        try await repo.createBranch("feature"); try await commit("f.txt", "f\n", "f")
        try await g(["push", "-q", "-u", "origin", "feature"])
        try await repo.createBranch("local-only", checkout: false)
        let impact = try await repo.remoteImpact("origin")
        XCTAssertEqual(impact.trackingBranches, ["feature", "main"])
        XCTAssertEqual(impact.remoteTrackingRefs, 2)
        try await repo.removeRemote("origin")
        let up = await repo.upstream(of: "feature")
        XCTAssertNil(up)
        let branches = try await repo.branches().map(\.name)
        XCTAssertEqual(Set(branches), ["feature", "local-only", "main"], "local branches stay")
        do { _ = try await repo.remoteImpact("origin"); XCTFail() } catch RemoteError.notFound {}
    }

    func testPruneOnFetchIsPerRemote() async throws {
        try await g(["push", "-q", "origin", "main:doomed"])
        try await repo.fetch(remote: "origin")
        // Deleted by someone else, so our remote-tracking ref goes stale.
        let other = root.appendingPathComponent("other"); try await g(["clone", "-q", bare.path, other.path], in: root)
        try await g(["push", "-q", "origin", "--delete", "doomed"], in: other)
        try await repo.setPruneOnFetch("origin", false)
        try await repo.fetch(remote: "origin")
        var names = try await repo.remoteBranchNames("origin")
        XCTAssertTrue(names.contains("doomed"), "prune off keeps the stale ref")
        let off = try await repo.remoteList().first?.pruneOnFetch
        XCTAssertEqual(off, false)
        try await repo.setPruneOnFetch("origin", true)
        try await repo.fetch(remote: "origin")
        names = try await repo.remoteBranchNames("origin")
        XCTAssertFalse(names.contains("doomed"), "prune on removes it")
        let on = try await repo.remoteList().first?.pruneOnFetch
        XCTAssertEqual(on, true)
    }

    // MARK: Upstream

    func testSetAndUnsetUpstream() async throws {
        try await repo.createBranch("topic")
        var up = await repo.upstream()
        XCTAssertNil(up)
        do { try await repo.setUpstream("origin/topic"); XCTFail() } catch RemoteError.noSuchRemoteBranch("origin/topic") {}
        try await repo.setUpstream("origin/main")
        up = await repo.upstream()
        XCTAssertEqual(up?.remote, "origin"); XCTAssertEqual(up?.branch, "main")
        let st = try await repo.status().upstream
        XCTAssertEqual(st, "origin/main")
        try await repo.unsetUpstream()
        up = await repo.upstream()
        XCTAssertNil(up)
        try await repo.unsetUpstream()   // no-op when nothing is set
        // For another branch than the current one.
        try await repo.unsetUpstream(for: "main")
        let mainUp = await repo.upstream(of: "main")
        XCTAssertNil(mainUp)
        try await repo.setUpstream("origin/main", for: "main")
        let back = await repo.upstream(of: "main")
        XCTAssertEqual(back?.branch, "main")
    }

    // MARK: Tags

    func testAnnotatedTagKeepsMultilineMessage() async throws {
        let msg = "Release 2.0\n\n- remotes screen\n- \"quoted\" and -dash lines"
        try await repo.createTag("v2.0", message: msg)
        let d = try await repo.tagDetail("v2.0")
        XCTAssertTrue(d.isAnnotated); XCTAssertEqual(d.message, msg)
        let head = try await rev("HEAD")
        XCTAssertEqual(d.commit, head); XCTAssertNotEqual(d.object, head)
        try await repo.createTag("light")
        let l = try await repo.tagDetail("light")
        XCTAssertFalse(l.isAnnotated); XCTAssertNil(l.message); XCTAssertEqual(l.object, head)
        do { try await repo.createTag("v2.0"); XCTFail() } catch TagError.exists("v2.0") {}
        do { try await repo.createTag("bad..name"); XCTFail() } catch TagError.invalidName {}
        do { _ = try await repo.tagDetail("missing"); XCTFail() } catch TagError.notFound {}
    }

    func testSignedTagNeedsAKeyAndVerifiesWithOne() async throws {
        let canSign = await repo.canSignTags()
        XCTAssertFalse(canSign)
        do { try await repo.createTag("s1", message: "signed", sign: true); XCTFail() } catch TagError.signingNotConfigured {}
        try XCTSkipIf(Shell.which("ssh-keygen") == nil, "ssh-keygen not installed")
        let key = try await Signing.generateKey(at: root.appendingPathComponent(".ssh/tagkey"), comment: "tag key")
        try await Signing.configureSSH(key: key, email: "t@example.com", scope: .local(repo), env: env)
        let canSignNow = await repo.canSignTags()
        XCTAssertTrue(canSignNow)
        try await repo.createTag("s1", message: "signed release", sign: true)
        let raw = try await g(["cat-file", "tag", "s1"])
        XCTAssertTrue(raw.contains("-----BEGIN SSH SIGNATURE-----"))
        let d = try await repo.tagDetail("s1")
        XCTAssertEqual(d.message, "signed release", "signature block is not part of the message")
    }

    func testMoveTagKeepsAnnotationAndBacksUpTheOldTag() async throws {
        try await repo.createTag("v1", message: "first release")
        let old = try await repo.tagDetail("v1")
        try await commit("b.txt", "b\n", "second")
        let backup = try await repo.moveTag("v1", to: "HEAD")
        let moved = try await repo.tagDetail("v1")
        let head = try await rev("HEAD")
        XCTAssertEqual(moved.commit, head); XCTAssertTrue(moved.isAnnotated); XCTAssertEqual(moved.message, "first release")
        let kept = try await rev(backup)
        XCTAssertEqual(kept, old.object, "old tag object kept under refs/committo/backup")
        // A lightweight tag stays lightweight.
        try await repo.createTag("light", at: "HEAD~1")
        try await repo.moveTag("light", to: "HEAD")
        let l = try await repo.tagDetail("light")
        XCTAssertFalse(l.isAnnotated); XCTAssertEqual(l.commit, head)
    }

    func testMovingAPushedTagForcePushesWithLeaseAndStopsIfTheRemoteMoved() async throws {
        try await repo.createTag("v1", message: "one")
        try await repo.pushTag("v1")
        var on = await repo.remotesWithTag("v1")
        let before = try await repo.tagDetail("v1")
        XCTAssertEqual(on, [TagOnRemote(remote: "origin", object: before.object)])

        try await commit("b.txt", "b\n", "two")
        try await repo.moveTag("v1", to: "HEAD")
        let after = try await repo.tagDetail("v1")
        // Plain push is refused by git: the tag already exists there.
        do { try await repo.pushTag("v1"); XCTFail("git refuses to replace a tag without force") } catch {}
        try await repo.forcePushTag("v1", remote: "origin", expected: before.object)
        on = await repo.remotesWithTag("v1")
        XCTAssertEqual(on.first?.object, after.object)

        // Someone else moved it on the remote after we looked: the lease stops us and the remote keeps theirs.
        try await commit("c.txt", "c\n", "three")
        try await repo.moveTag("v1", to: "HEAD")
        do { try await repo.forcePushTag("v1", remote: "origin", expected: before.object); XCTFail() }
        catch TagError.remoteMoved(remote: "origin", tag: "v1") {}
        on = await repo.remotesWithTag("v1")
        XCTAssertEqual(on.first?.object, after.object)
        // Not on the remote yet: expected nil publishes it.
        try await repo.createTag("fresh", message: "new")
        try await repo.forcePushTag("fresh", remote: "origin", expected: nil)
        let fresh = await repo.remotesWithTag("fresh")
        XCTAssertEqual(fresh.count, 1)
    }

    // MARK: Switching

    /// main and other both have shared.txt with different content; other also adds theirs.txt.
    func twoBranches() async throws {
        try await commit("shared.txt", "one\n", "one"); try await g(["switch", "-q", "-c", "other"])
        try await commit("shared.txt", "two\n", "two"); try await commit("theirs.txt", "t\n", "theirs")
        try await g(["switch", "-q", "main"])
    }

    func testPreviewSaysWhatConflictsAndWhatCarries() async throws {
        try await twoBranches()
        var p = try await repo.switchPreview(to: .branch("other"))
        XCTAssertTrue(p.isClean); XCTAssertTrue(p.canCarry); XCTAssertEqual(p.from, "main")

        try write("a.txt", "edited\n")           // other has the same a.txt: carries
        try write("shared.txt", "mine\n")        // other changes it: conflicts
        try await g(["add", "shared.txt"])
        try write("theirs.txt", "mine too\n")    // untracked here, tracked there: in the way
        try write("note.txt", "n\n")             // untracked, harmless
        p = try await repo.switchPreview(to: .branch("other"))
        let byPath = Dictionary(uniqueKeysWithValues: p.changes.map { ($0.path, $0) })
        XCTAssertEqual(byPath["a.txt"]?.kind, .unstaged); XCTAssertEqual(byPath["a.txt"]?.conflicts, false)
        XCTAssertEqual(byPath["shared.txt"]?.kind, .staged); XCTAssertEqual(byPath["shared.txt"]?.conflicts, true)
        XCTAssertEqual(byPath["note.txt"]?.kind, .untracked); XCTAssertEqual(byPath["note.txt"]?.conflicts, false)
        XCTAssertEqual(p.conflicting, ["shared.txt"]); XCTAssertEqual(p.untrackedInTheWay, ["theirs.txt"])
        XCTAssertFalse(p.canCarry); XCTAssertFalse(p.canDiscard); XCTAssertTrue(p.canStash); XCTAssertEqual(p.suggested, .stash)
        XCTAssertEqual(p.discarded, 2)

        // The preview agrees with git: carry is refused and nothing changes.
        do { try await repo.switchTo(.branch("other"), policy: .carry); XCTFail() } catch ResetFlowError.needsDecision {}
        let still = try await current()
        XCTAssertEqual(still, "main")
        // Stash takes everything, the untracked file in the way included.
        try await repo.switchTo(.branch("other"), policy: .stash)
        let now = try await current(), status = try await g(["status", "--porcelain"])
        XCTAssertEqual(now, "other"); XCTAssertEqual(status, "")
        let theirs = try String(contentsOf: dir.appendingPathComponent("theirs.txt"), encoding: .utf8)
        XCTAssertEqual(theirs, "t\n")
    }

    func testCarryPreviewMatchesGitWhenNothingConflicts() async throws {
        try await twoBranches()
        try write("a.txt", "edited\n"); try write("note.txt", "n\n")
        let p = try await repo.switchPreview(to: .branch("other"))
        XCTAssertTrue(p.canCarry); XCTAssertEqual(p.suggested, .carry)
        try await repo.switchTo(.branch("other"), policy: .carry)
        let now = try await current(), a = try String(contentsOf: dir.appendingPathComponent("a.txt"), encoding: .utf8)
        XCTAssertEqual(now, "other"); XCTAssertEqual(a, "edited\n")
    }

    func testDiscardThroughSwitchToIsRestorable() async throws {
        try await twoBranches(); try write("shared.txt", "precious\n")
        let p = try await repo.switchPreview(to: .branch("other"))
        XCTAssertTrue(p.canDiscard); XCTAssertEqual(p.discarded, 1)
        let maybeSnap = try await repo.switchTo(.branch("other"), policy: .discard)
        let snap = try XCTUnwrap(maybeSnap)
        let shared = try String(contentsOf: dir.appendingPathComponent("shared.txt"), encoding: .utf8)
        XCTAssertEqual(shared, "two\n")
        try await g(["switch", "-q", "main"])
        try await repo.restore(snap)
        let back = try String(contentsOf: dir.appendingPathComponent("shared.txt"), encoding: .utf8)
        XCTAssertEqual(back, "precious\n")
    }

    func testSwitchToRemoteBranchCreatesTrackingBranchWithPolicy() async throws {
        let other = root.appendingPathComponent("other"); try await g(["clone", "-q", bare.path, other.path], in: root)
        try await g(["switch", "-q", "-c", "remote-work"], in: other); try await commit("a.txt", "remote\n", "r", in: other)
        try await g(["push", "-q", "origin", "remote-work"], in: other)
        try await repo.fetch()
        try write("a.txt", "local edit\n")
        let p = try await repo.switchPreview(to: .remoteBranch("origin/remote-work"))
        XCTAssertEqual(p.conflicting, ["a.txt"]); XCTAssertEqual(p.target.localName, "remote-work")
        try await repo.switchTo(.remoteBranch("origin/remote-work"), policy: .stash)
        let now = try await current()
        XCTAssertEqual(now, "remote-work")
        let up = await repo.upstream()
        XCTAssertEqual(up?.remote, "origin"); XCTAssertEqual(up?.branch, "remote-work")
        let stash = try await g(["stash", "list"])
        XCTAssertTrue(stash.contains("before switching from main to remote-work"))
        // The local branch exists now: switching again goes to it rather than creating another.
        try await g(["switch", "-q", "main"])
        try await repo.switchTo(.remoteBranch("origin/remote-work"), policy: .carry)
        let again = try await current()
        XCTAssertEqual(again, "remote-work")
        do { try await repo.switchTo(.remoteBranch("origin/missing"), policy: .carry); XCTFail() } catch RemoteError.noSuchRemoteBranch {}
    }

    // MARK: Detached HEAD

    func testDetachedHeadKnowsWhereItCameFromAndWhatIsUnsaved() async throws {
        try await commit("b.txt", "b\n", "second")
        try await repo.createBranch("feature")
        let onBranch = await repo.detachedHead()
        XCTAssertNil(onBranch)
        try await g(["switch", "-q", "--detach", "HEAD~1"])
        let d1 = await repo.detachedHead()
        var d = try XCTUnwrap(d1)
        XCTAssertEqual(d.lastBranch, "feature"); XCTAssertTrue(d.unsaved.isEmpty); XCTAssertEqual(d.subject, "first")
        try await commit("c.txt", "c\n", "experiment")
        let d2 = await repo.detachedHead()
        d = try XCTUnwrap(d2)
        XCTAssertEqual(d.unsaved.map(\.subject), ["experiment"])
        // Going back uses the same switch policies.
        try write("c.txt", "dirty\n")
        let p = try await repo.switchPreview(to: .branch(d.lastBranch!))
        XCTAssertEqual(p.conflicting, ["c.txt"], "feature has no c.txt, so an edit to it can't be carried")
        XCTAssertNil(p.from)
        try await repo.switchTo(.branch("feature"), policy: .stash)
        let now = try await current()
        XCTAssertEqual(now, "feature")
        let gone = await repo.detachedHead()
        XCTAssertNil(gone)
        let stash = try await g(["stash", "list"])
        XCTAssertTrue(stash.contains("before switching from detached to feature"))
    }
}
