import XCTest
@testable import CommittoCore

/// Conflict kinds read from index stages, saving and staging a resolution, undo, and preview-equals-reality.
final class ConflictResolutionTests: XCTestCase {
    var root: URL!, dir: URL!
    var saved: [String: String?] = [:]
    var repo: GitRepository { GitRepository(url: dir) }
    var env: [String: String] {
        ["HOME": root.path, "GIT_CONFIG_GLOBAL": root.appendingPathComponent("gitconfig").path, "GIT_CONFIG_NOSYSTEM": "1",
         "GIT_AUTHOR_NAME": "T", "GIT_AUTHOR_EMAIL": "t@example.com", "GIT_COMMITTER_NAME": "T", "GIT_COMMITTER_EMAIL": "t@example.com"]
    }

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("committo-merge-\(UUID().uuidString)")
        dir = root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for (k, v) in env { saved.updateValue(getenv(k).map { String(cString: $0) }, forKey: k); setenv(k, v, 1) }
        try await g(["init", "-q", "-b", "main"])
        try await g(["config", "commit.gpgsign", "false"])
    }
    override func tearDown() async throws {
        for (k, v) in saved { if let v { setenv(k, v, 1) } else { unsetenv(k) } }
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    @discardableResult func g(_ a: [String]) async throws -> String { try await Shell.check("git", a, cwd: dir, env: env) }
    func gr(_ a: [String]) async throws -> ShellResult { try await Shell.run("git", a, cwd: dir, env: env) }
    func write(_ f: String, _ c: String) throws {
        let u = dir.appendingPathComponent(f)
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try c.write(to: u, atomically: true, encoding: .utf8)
    }
    func read(_ f: String) throws -> String { try String(contentsOf: dir.appendingPathComponent(f), encoding: .utf8) }
    func commit(_ files: [String: String?], _ m: String) async throws {
        for (f, c) in files {
            if let c { try write(f, c) } else { try FileManager.default.removeItem(at: dir.appendingPathComponent(f)) }
        }
        try await g(["add", "-A"]); try await g(["commit", "-q", "-m", m])
    }

    /// main and feature each change `files` from a shared base; then merges feature into main (conflicting).
    func conflict(base: [String: String?], ours: [String: String?], theirs: [String: String?]) async throws {
        if !base.isEmpty { try await commit(base, "base") } else { try await commit(["README": "r\n"], "base") }
        try await g(["checkout", "-q", "-b", "feature"])
        try await commit(theirs, "theirs change")
        try await g(["checkout", "-q", "main"])
        try await commit(ours, "ours change")
        let r = try await gr(["merge", "--no-edit", "feature"])
        XCTAssertNotEqual(r.status, 0, "expected a conflict")
    }

    /// Everything about a path's conflict state a user could notice.
    func fingerprint(_ path: String) async throws -> String {
        let work = (try? Data(contentsOf: dir.appendingPathComponent(path))).map { $0.base64EncodedString() } ?? "<none>"
        return [try await g(["ls-files", "-s", "--", path]), try await g(["status", "--porcelain=v1", "--", path]), work].joined(separator: "\u{1}")
    }

    // MARK: Conflict kinds

    func testContentConflictVersionsComeFromStages() async throws {
        try await conflict(base: ["f.txt": "1\n2\n3\n"], ours: ["f.txt": "1\nmine\n3\n"], theirs: ["f.txt": "1\ntheirs\n3\n"])
        let v = try await repo.conflictVersions("f.txt")
        XCTAssertEqual(v.kind, .content)
        XCTAssertEqual(v.base, "1\n2\n3\n"); XCTAssertEqual(v.ours, "1\nmine\n3\n"); XCTAssertEqual(v.theirs, "1\ntheirs\n3\n")
        XCTAssertFalse(v.isBinary)
        XCTAssertEqual(v.document()?.hunks.count, 1)
    }

    func testAddAddConflict() async throws {
        try await conflict(base: [:], ours: ["new.txt": "top\nmine\n"], theirs: ["new.txt": "top\ntheirs\n"])
        let v = try await repo.conflictVersions("new.txt")
        XCTAssertEqual(v.kind, .addAdd)
        XCTAssertNil(v.base)
        let doc = try XCTUnwrap(v.document())
        XCTAssertEqual(doc.hunks.count, 1)
        XCTAssertEqual(doc.hunks[0].ours, ["mine\n"])
    }

    func testDeleteModifyConflicts() async throws {
        try await conflict(base: ["gone.txt": "g\n", "kept.txt": "k\n"],
                           ours: ["gone.txt": nil, "kept.txt": "k mine\n"], theirs: ["gone.txt": "g theirs\n", "kept.txt": nil])
        let us = try await repo.conflictVersions("gone.txt")
        XCTAssertEqual(us.kind, .deletedByUs); XCTAssertNil(us.ours); XCTAssertEqual(us.theirs, "g theirs\n")
        XCTAssertFalse(us.isTextMergeable)
        let them = try await repo.conflictVersions("kept.txt")
        XCTAssertEqual(them.kind, .deletedByThem); XCTAssertNil(them.theirs); XCTAssertEqual(them.ours, "k mine\n")

        // Taking the deleting side stages the deletion; undo brings the conflict back exactly.
        let before = try await fingerprint("gone.txt")
        try await repo.resolve("gone.txt", using: .ours)
        let afterResolve = try await g(["ls-files", "-s", "--", "gone.txt"])
        XCTAssertEqual(afterResolve, "")
        try await repo.undoResolution("gone.txt")
        let restored = try await fingerprint("gone.txt")
        XCTAssertEqual(restored, before)
    }

    func testBinaryConflict() async throws {
        try await conflict(base: ["b.bin": "x\u{0}1"], ours: ["b.bin": "x\u{0}2"], theirs: ["b.bin": "x\u{0}3"])
        let v = try await repo.conflictVersions("b.bin")
        XCTAssertTrue(v.isBinary)
        XCTAssertNil(v.document())
        try await repo.resolve("b.bin", using: .theirs)
        XCTAssertEqual(try read("b.bin"), "x\u{0}3")
    }

    // MARK: Save and undo

    func testSaveWritesStagesAndUndoRestoresExactly() async throws {
        try await conflict(base: ["f.txt": "1\n2\n3\n4\n5\n"], ours: ["f.txt": "1\nA\n3\n4\nX\n"], theirs: ["f.txt": "1\nB\n3\n4\nY\n"])
        let before = try await fingerprint("f.txt")
        let markers = try read("f.txt")
        let versions = try await repo.conflictVersions("f.txt")
        var doc = try XCTUnwrap(versions.document())
        XCTAssertEqual(doc.hunks.count, 2)
        doc.choose(.oursThenTheirs, hunk: 0); doc.choose(.theirs, hunk: 1)
        try await repo.saveResolution("f.txt", text: try XCTUnwrap(doc.result()))
        XCTAssertEqual(try read("f.txt"), "1\nA\nB\n3\n4\nY\n")
        let staged = try await g(["diff", "--cached", "--name-only", "--diff-filter=U"])
        XCTAssertEqual(staged, "")
        let resolutions = await repo.undoableResolutions()
        XCTAssertEqual(resolutions, ["f.txt"])

        try await repo.undoResolution("f.txt")
        let after = try await fingerprint("f.txt")
        XCTAssertEqual(after, before)
        XCTAssertEqual(try read("f.txt"), markers)
        let again = await repo.undoableResolutions()
        XCTAssertEqual(again, [])
        // The editor reads the same versions again after undo.
        let reread = try await repo.conflictVersions("f.txt").document()
        XCTAssertEqual(reread?.hunks.count, 2)
    }

    func testSaveRefusesMarkersAndLeavesConflict() async throws {
        try await conflict(base: ["f.txt": "1\n"], ours: ["f.txt": "a\n"], theirs: ["f.txt": "b\n"])
        let before = try await fingerprint("f.txt")
        do {
            try await repo.saveResolution("f.txt", text: "<<<<<<< HEAD\na\n=======\nb\n>>>>>>> feature\n")
            XCTFail("saved a result with markers")
        } catch {}
        let after = try await fingerprint("f.txt")
        XCTAssertEqual(after, before)
    }

    func testUndoAfterMarkResolvedAndTakeSide() async throws {
        try await conflict(base: ["a.txt": "1\n", "b.txt": "1\n"], ours: ["a.txt": "a\n", "b.txt": "a\n"], theirs: ["a.txt": "b\n", "b.txt": "b\n"])
        let a0 = try await fingerprint("a.txt"), b0 = try await fingerprint("b.txt")
        try write("a.txt", "hand edited\n")
        let aEdited = try await fingerprint("a.txt")
        try await repo.markResolved("a.txt")
        try await repo.resolve("b.txt", using: .theirs)
        try await repo.undoResolution("b.txt")
        let b1 = try await fingerprint("b.txt")
        XCTAssertEqual(b1, b0)
        try await repo.undoResolution("a.txt")
        let a1 = try await fingerprint("a.txt")
        XCTAssertEqual(a1, aEdited)
        XCTAssertNotEqual(a1, a0)
    }

    func testUndoRefusedOnceTheOperationMovedOn() async throws {
        try await conflict(base: ["f.txt": "1\n"], ours: ["f.txt": "a\n"], theirs: ["f.txt": "b\n"])
        let versions = try await repo.conflictVersions("f.txt")
        var doc = try XCTUnwrap(versions.document())
        doc.chooseAll(.ours)
        try await repo.saveResolution("f.txt", text: try XCTUnwrap(doc.result()))
        try await repo.continueOperation(.merge)
        let op = await repo.operationInProgress()
        XCTAssertNil(op)
        let list = await repo.undoableResolutions()
        XCTAssertEqual(list, [])
        do { try await repo.undoResolution("f.txt"); XCTFail("undo after the merge finished") } catch {}
    }

    func testResolveRebaseConflictEndToEnd() async throws {
        try await commit(["f.txt": "1\n2\n3\n"], "base")
        try await g(["checkout", "-q", "-b", "topic"])
        try await commit(["f.txt": "1\ntopic\n3\n"], "topic change")
        try await g(["checkout", "-q", "main"])
        try await commit(["f.txt": "1\nmain\n3\n"], "main change")
        try await g(["checkout", "-q", "topic"])
        let r = try await gr(["rebase", "main"])
        XCTAssertNotEqual(r.status, 0)
        let op = await repo.operationInProgress()
        XCTAssertEqual(op, .rebase)
        let sides = await repo.conflictSides()
        XCTAssertEqual(sides.theirsSubject, "topic change")
        XCTAssertEqual(sides.oursSubject, "main change")
        let versions = try await repo.conflictVersions("f.txt")
        var doc = try XCTUnwrap(versions.document())
        doc.choose(.theirsThenOurs, hunk: 0)
        try await repo.saveResolution("f.txt", text: try XCTUnwrap(doc.result()))
        try await repo.continueOperation(.rebase)
        let done = await repo.operationInProgress()
        XCTAssertNil(done)
        let shown = try await g(["show", "HEAD:f.txt"])
        XCTAssertEqual(shown, "1\ntopic\nmain\n3\n")
    }

    func testMergeSidesNameTheBranch() async throws {
        try await conflict(base: ["f.txt": "1\n"], ours: ["f.txt": "a\n"], theirs: ["f.txt": "b\n"])
        let s = await repo.conflictSides()
        XCTAssertTrue(s.ours.hasPrefix("main"))
        XCTAssertTrue(s.theirs.hasPrefix("feature"))
        XCTAssertEqual(s.theirsSubject, "theirs change")
    }

    func testSaveKeepsExecutableBit() async throws {
        try await conflict(base: ["run.sh": "#!/bin/sh\necho 1\n"], ours: ["run.sh": "#!/bin/sh\necho 2\n"], theirs: ["run.sh": "#!/bin/sh\necho 3\n"])
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.appendingPathComponent("run.sh").path)
        try await repo.saveResolution("run.sh", text: "#!/bin/sh\necho 2\n")
        let perms = try FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent("run.sh").path)[.posixPermissions] as? Int
        XCTAssertEqual(perms, 0o755)
    }

    // MARK: Preview equals reality

    /// Builds main and topic with `mainFiles` / `topicFiles` changes on top of a shared base; returns to main.
    func branches(base: [String: String?], main: [[String: String?]], topic: [[String: String?]]) async throws {
        try await commit(base, "base")
        try await g(["checkout", "-q", "-b", "topic"])
        for (i, c) in topic.enumerated() { try await commit(c, "topic \(i)") }
        try await g(["checkout", "-q", "main"])
        for (i, c) in main.enumerated() { try await commit(c, "main \(i)") }
    }
    func conflicted() async throws -> [String] {
        try await g(["diff", "--name-only", "--diff-filter=U"]).split(separator: "\n").map(String.init).sorted()
    }
    func headTree() async throws -> String { try await g(["rev-parse", "HEAD^{tree}"]).trimmingCharacters(in: .whitespacesAndNewlines) }

    let cleanBase: [String: String?] = ["a.txt": "1\n2\n3\n", "b.txt": "x\n", "c.txt": "c\n"]
    var cleanMain: [[String: String?]] { [["a.txt": "1\n2\n3 main\n"], ["new-main.txt": "m\n"]] }
    var cleanTopic: [[String: String?]] { [["a.txt": "1 topic\n2\n3\n"], ["b.txt": nil], ["d.txt": "d\n"]] }
    var clashTopic: [[String: String?]] { [["d.txt": "d\n"], ["a.txt": "1\n2\n3 topic\n", "c.txt": "c topic\n"], ["e.txt": "e\n"]] }
    var clashMain: [[String: String?]] { [["a.txt": "1\n2\n3 main\n", "c.txt": "c main\n"]] }

    func testPreviewEqualsRealityMerge() async throws {
        try await branches(base: cleanBase, main: cleanMain, topic: cleanTopic)
        let p = try await repo.previewIntegration("topic", strategy: .merge)
        XCTAssertTrue(p.isClean)
        try await g(["merge", "--no-edit", "topic"])
        let tree = try await headTree()
        XCTAssertEqual(p.tree, tree)
    }

    func testPreviewEqualsRealityMergeWithConflicts() async throws {
        try await branches(base: cleanBase, main: clashMain, topic: clashTopic)
        let p = try await repo.previewIntegration("topic", strategy: .merge)
        XCTAssertEqual(p.conflicts, ["a.txt", "c.txt"])
        _ = try await gr(["merge", "--no-edit", "topic"])
        let real = try await conflicted()
        XCTAssertEqual(p.conflicts, real)
    }

    func testPreviewEqualsRealityFastForward() async throws {
        try await branches(base: cleanBase, main: [], topic: cleanTopic)
        let p = try await repo.previewIntegration("topic", strategy: .merge)
        try await g(["merge", "--no-edit", "topic"])
        let tree = try await headTree()
        XCTAssertEqual(p.tree, tree)
    }

    func testPreviewEqualsRealitySquash() async throws {
        try await branches(base: cleanBase, main: cleanMain, topic: cleanTopic)
        let p = try await repo.previewIntegration("topic", strategy: .squash)
        try await g(["merge", "--squash", "topic"])
        try await g(["commit", "-q", "-m", "squashed"])
        let tree = try await headTree()
        XCTAssertEqual(p.tree, tree)
        let parents = try await g(["log", "-1", "--format=%p"])
        XCTAssertFalse(parents.trimmingCharacters(in: .whitespacesAndNewlines).contains(" "))
    }

    func testPreviewEqualsRealitySquashWithConflicts() async throws {
        try await branches(base: cleanBase, main: clashMain, topic: clashTopic)
        let p = try await repo.previewIntegration("topic", strategy: .squash)
        _ = try await gr(["merge", "--squash", "topic"])
        let real = try await conflicted()
        XCTAssertEqual(p.conflicts, real)
        XCTAssertFalse(real.isEmpty)
    }

    func testPreviewEqualsRealityRebase() async throws {
        try await branches(base: cleanBase, main: cleanMain, topic: cleanTopic + [["d.txt": "d again\n"]])
        try await g(["checkout", "-q", "topic"])
        let p = try await repo.previewIntegration("main", strategy: .rebase)
        XCTAssertTrue(p.isClean)
        try await repo.rebase(onto: "main")
        let tree = try await headTree()
        XCTAssertEqual(p.tree, tree)
    }

    func testPreviewEqualsRealityRebaseDropsCommitsAlreadyUpstream() async throws {
        try await branches(base: cleanBase, main: [["d.txt": "d\n"], ["x.txt": "x\n"]], topic: [["d.txt": "d\n"], ["y.txt": "y\n"]])
        try await g(["checkout", "-q", "topic"])
        let p = try await repo.previewIntegration("main", strategy: .rebase)
        try await g(["rebase", "main"])
        let tree = try await headTree()
        XCTAssertEqual(p.tree, tree)
    }

    func testPreviewEqualsRealityRebaseWithConflicts() async throws {
        try await branches(base: cleanBase, main: clashMain, topic: clashTopic)
        try await g(["checkout", "-q", "topic"])
        let p = try await repo.previewIntegration("main", strategy: .rebase)
        XCTAssertFalse(p.isClean)
        _ = try await gr(["rebase", "main"])
        let real = try await conflicted()
        XCTAssertEqual(p.conflicts, real)
        let stopped = try await g(["rev-parse", "REBASE_HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(p.stoppedAt, stopped)
    }

    func testPreviewLeavesTheRepositoryUntouched() async throws {
        try await branches(base: cleanBase, main: clashMain, topic: clashTopic)
        let before = try await g(["status", "--porcelain=v1"]) + (try await g(["rev-parse", "HEAD"])) + (try await g(["for-each-ref"]))
        for s in IntegrationStrategy.allCases { _ = try await repo.previewIntegration(s == .rebase ? "topic" : "topic", strategy: s) }
        let after = try await g(["status", "--porcelain=v1"]) + (try await g(["rev-parse", "HEAD"])) + (try await g(["for-each-ref"]))
        XCTAssertEqual(before, after)
    }
}
