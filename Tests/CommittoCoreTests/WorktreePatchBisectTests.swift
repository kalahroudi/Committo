import XCTest
@testable import CommittoCore

/// Worktrees (add, lock, move, remove safely, prune), patch preview/apply/export and bisect, in temp repos.
final class WorktreePatchBisectTests: XCTestCase {
    var root: URL!, dir: URL!
    var saved: [String: String?] = [:]
    var repo: GitRepository { GitRepository(url: dir) }
    var env: [String: String] {
        ["HOME": root.path, "GIT_CONFIG_GLOBAL": root.appendingPathComponent("gitconfig").path, "GIT_CONFIG_NOSYSTEM": "1",
         "GIT_AUTHOR_NAME": "T", "GIT_AUTHOR_EMAIL": "t@example.com", "GIT_COMMITTER_NAME": "T", "GIT_COMMITTER_EMAIL": "t@example.com"]
    }

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("committo-wpb-\(UUID().uuidString)")
        dir = root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for (k, v) in env { saved.updateValue(getenv(k).map { String(cString: $0) }, forKey: k); setenv(k, v, 1) }
        try await g(["init", "-q", "-b", "main"])
        try await commit("a.txt", "one\n", "A")
    }
    override func tearDown() async throws {
        for (k, v) in saved { if let v { setenv(k, v, 1) } else { unsetenv(k) } }
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    @discardableResult func g(_ a: [String], in d: URL? = nil) async throws -> String { try await Shell.check("git", a, cwd: d ?? dir, env: env) }
    func write(_ f: String, _ c: String, in d: URL? = nil) throws {
        let u = (d ?? dir).appendingPathComponent(f)
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try c.write(to: u, atomically: true, encoding: .utf8)
    }
    func commit(_ f: String, _ c: String, _ m: String, in d: URL? = nil) async throws {
        try write(f, c, in: d); try await g(["add", "-A"], in: d); try await g(["commit", "-q", "-m", m], in: d)
    }
    func rev(_ r: String = "HEAD") async throws -> String { try await g(["rev-parse", r]).trimmingCharacters(in: .whitespacesAndNewlines) }

    // MARK: Worktrees

    func testWorktreeAddKindsLockMoveAndSafeRemove() async throws {
        try await g(["branch", "feature"])
        let suggested = repo.suggestedWorktreePath(for: "fix/login bug")
        XCTAssertEqual(suggested.lastPathComponent, "fix-login-bug")
        XCTAssertEqual(suggested.deletingLastPathComponent().lastPathComponent, "repo.worktrees")

        let a = root.appendingPathComponent("wt/new"), b = root.appendingPathComponent("wt/existing"), c = root.appendingPathComponent("wt/detached")
        try await repo.addWorktree(at: a, checkout: .newBranch("topic", from: "main"))
        try await repo.addWorktree(at: b, checkout: .branch("feature"))
        try await repo.addWorktree(at: c, checkout: .detached("main"))
        var list = try await repo.worktrees()
        XCTAssertEqual(list.count, 4)
        XCTAssertTrue(list[0].isMain)
        XCTAssertEqual(Set(list.compactMap(\.branch)), ["main", "topic", "feature"])
        XCTAssertEqual(list.filter(\.isDetached).count, 1)

        // A folder with files in it is refused; git refuses a branch checked out elsewhere.
        try write("keep.txt", "x", in: root.appendingPathComponent("wt/full"))
        do { try await repo.addWorktree(at: root.appendingPathComponent("wt/full"), checkout: .newBranch("x", from: nil)); XCTFail() }
        catch let e as WorktreeError { XCTAssertEqual(e, .pathExists(root.appendingPathComponent("wt/full").path)) }
        do { try await repo.addWorktree(at: root.appendingPathComponent("wt/again"), checkout: .branch("feature")); XCTFail("already checked out") } catch {}

        // Changes are protected unless forced; the branch survives removal.
        try write("dirty.txt", "new", in: a)
        do { try await repo.removeWorktree(a.path); XCTFail("must refuse") }
        catch let e as WorktreeError { XCTAssertEqual(e, .hasChanges(a.path, count: 1)) }
        let changes = await repo.worktreeChanges(a.path)
        XCTAssertEqual(changes, 1)

        try await repo.lockWorktree(b.path, reason: "on a USB drive")
        list = try await repo.worktrees()
        let locked = try XCTUnwrap(list.first { $0.branch == "feature" })
        XCTAssertTrue(locked.isLocked); XCTAssertEqual(locked.lockReason, "on a USB drive")
        do { try await repo.removeWorktree(b.path); XCTFail("locked") }
        catch let e as WorktreeError { XCTAssertEqual(e, .locked(b.path, reason: "on a USB drive")) }
        try await repo.unlockWorktree(b.path)

        let moved = root.appendingPathComponent("wt/moved")
        try await repo.moveWorktree(b.path, to: moved)
        list = try await repo.worktrees()
        XCTAssertTrue(list.contains { $0.path.hasSuffix("wt/moved") && $0.branch == "feature" })

        try await repo.removeWorktree(a.path, force: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: a.path))
        let branches = try await g(["branch", "--list", "topic"])
        XCTAssertTrue(branches.contains("topic"), "removing a worktree keeps its branch")
        do { try await repo.removeWorktree(dir.path); XCTFail() } catch let e as WorktreeError { XCTAssertEqual(e, .mainWorktree) }

        // A worktree whose folder was deleted by hand is listed as prunable and pruned.
        try FileManager.default.removeItem(at: c)
        let prunable = try await repo.prunableWorktrees()
        XCTAssertEqual(prunable.map(\.name), ["detached"])
        let listed = try await repo.worktrees()
        XCTAssertTrue(listed.contains { $0.prunableReason != nil })
        try await repo.pruneWorktrees()
        let after = try await repo.worktrees()
        XCTAssertEqual(after.count, 2)
    }

    // MARK: Patches

    func testPatchPreviewApplyModesAndConflicts() async throws {
        try await commit("a.txt", "one\ntwo\n", "B")
        try await commit("b.txt", "bee\n", "C: add b")
        let plain = try await g(["diff", "HEAD~2", "HEAD"])
        let mails = try await g(["format-patch", "--stdout", "HEAD~2..HEAD"])
        try await g(["reset", "-q", "--hard", "HEAD~2"])

        let p = try await repo.previewPatch(plain)
        XCTAssertFalse(p.isMailbox)
        XCTAssertEqual(Set(p.files.map(\.path)), ["a.txt", "b.txt"])
        XCTAssertEqual(p.added, 2); XCTAssertEqual(p.removed, 0)
        XCTAssertTrue(p.appliesCleanly)
        do { try await repo.applyPatchFile(plain, mode: .commits); XCTFail() } catch let e as PatchFileError { XCTAssertEqual(e, .notAMailbox) }

        try await repo.applyPatchFile(plain, mode: .workTree)
        var st = try await repo.status()
        XCTAssertEqual(st.stagedTotal, 0, "work tree only")
        try await g(["checkout", "--", "."]); try await g(["clean", "-fdq"])

        try await repo.applyPatchFile(plain, mode: .stage)
        st = try await repo.status()
        XCTAssertEqual(st.stagedTotal, 2)
        try await g(["reset", "-q", "--hard"]); try await g(["clean", "-fdq"])

        let m = try await repo.previewPatch(mails)
        XCTAssertTrue(m.isMailbox)
        XCTAssertEqual(m.subjects, ["B", "C: add b"])
        try await repo.applyPatchFile(mails, mode: .commits)
        let subjects = try await g(["log", "-2", "--format=%s"])
        XCTAssertEqual(subjects.split(separator: "\n"), ["C: add b", "B"])

        // A patch that no longer applies: reported, and with 3-way it stops as "Apply patches" in progress.
        try await g(["reset", "-q", "--hard", "HEAD~2"])
        try await commit("a.txt", "one\nTWO\n", "other change")
        let q = try await repo.previewPatch(mails)
        XCTAssertFalse(q.appliesCleanly); XCTAssertNotNil(q.problem)
        do { try await repo.applyPatchFile(mails, mode: .commits); XCTFail("conflict expected") } catch {}
        let op = await repo.operationInProgress()
        XCTAssertEqual(op, .applyPatches)
        let sides = await repo.conflictSides()
        XCTAssertEqual(sides.theirs, "patch"); XCTAssertEqual(sides.theirsSubject, "B")
        try await repo.abortOperation(.applyPatches)
        let none = await repo.operationInProgress()
        XCTAssertNil(none)

        do { _ = try await repo.previewPatch("hello"); XCTFail() } catch let e as PatchFileError { XCTAssertEqual(e, .empty) }
    }

    func testExportPatchesWritesNumberedFilesOldestFirst() async throws {
        try await commit("a.txt", "two\n", "Second: fix the / thing")
        try await commit("a.txt", "three\n", "Third")
        let h2 = try await rev("HEAD~1"), h3 = try await rev()
        let out = root.appendingPathComponent("patches")
        let files = try await repo.exportPatches([h3, h2], to: out)
        XCTAssertEqual(files.map(\.lastPathComponent), ["0001-second-fix-the-thing.patch", "0002-third.patch"])
        let first = try String(contentsOf: files[0], encoding: .utf8)
        XCTAssertTrue(first.contains("Subject: [PATCH 1/1] Second: fix the / thing") || first.contains("Second: fix the / thing"))
        XCTAssertEqual(GitRepository.mailSubjects(first), ["Second: fix the / thing"])
    }

    // MARK: Bisect

    func testBisectManualStepsFindTheFirstBadCommitAndResetReturns() async throws {
        // Commits 1…8; "bug" appears in commit 6.
        for i in 1...8 { try await commit("v.txt", i >= 6 ? "bug \(i)\n" : "ok \(i)\n", "step \(i)") }
        let good = try await rev("HEAD~8"), firstBad = try await rev("HEAD~2")
        let noneYet = await repo.bisectState()
        XCTAssertNil(noneYet)

        do { try await repo.startBisect(bad: good, good: ["HEAD"]); XCTFail("swapped") } catch let e as BisectError { XCTAssertEqual(e, .badIsAncestorOfGood) }
        try await repo.startBisect(good: [good])
        do { try await repo.startBisect(good: [good]); XCTFail() } catch let e as BisectError { XCTAssertEqual(e, .alreadyRunning) }
        let s0 = await repo.bisectState()
        var s = try XCTUnwrap(s0)
        XCTAssertEqual(s.startedFrom, "main")
        XCTAssertEqual(s.good, [good]); XCTAssertNotNil(s.bad)
        XCTAssertGreaterThan(s.remaining, 1)
        let steps = s.stepsLeft

        var found: String?
        for _ in 0..<10 where found == nil {
            let text = try String(contentsOf: dir.appendingPathComponent("v.txt"), encoding: .utf8)
            found = try await repo.markBisect(text.hasPrefix("bug") ? .bad : .good)
        }
        XCTAssertEqual(found.map { String(firstBad.prefix($0.count)) }, found)
        let s1 = await repo.bisectState()
        s = try XCTUnwrap(s1)
        XCTAssertEqual(s.firstBad.map { firstBad.hasPrefix($0) }, true)
        XCTAssertLessThanOrEqual(s.log.filter { $0.hasPrefix("git bisect good") || $0.hasPrefix("git bisect bad") }.count, steps + 3)

        try await repo.resetBisect()
        let ended = await repo.isBisecting()
        XCTAssertFalse(ended)
        let branch = try await g(["branch", "--show-current"])
        XCTAssertEqual(branch.trimmingCharacters(in: .whitespacesAndNewlines), "main")
        do { try await repo.markBisect(.good); XCTFail() } catch let e as BisectError { XCTAssertEqual(e, .notRunning) }
    }

    func testBisectRunUsesTheCommandsExitCode() async throws {
        for i in 1...6 { try await commit("v.txt", i >= 4 ? "bug \(i)\n" : "ok \(i)\n", "step \(i)") }
        let good = try await rev("HEAD~6"), firstBad = try await rev("HEAD~2")
        try await repo.startBisect(good: [good])
        do { _ = try await repo.runBisect(command: "  "); XCTFail() } catch let e as BisectError { XCTAssertEqual(e, .emptyCommand) }
        let r = try await repo.runBisect(command: "! grep -q bug v.txt")
        XCTAssertEqual(r.firstBad.map { firstBad.hasPrefix($0) }, true)
        XCTAssertTrue(r.output.contains("is the first bad commit"))
        try await repo.resetBisect()
    }
}
