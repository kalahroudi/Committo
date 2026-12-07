import XCTest
@testable import CommittoCore

/// Clean with a dry run, rename / move / delete, restore a file from a commit, and multi-commit cherry-pick / revert,
/// each with real git, including undo through the snapshots.
final class WorkingCopyTests: XCTestCase {
    var root: URL!
    var saved: [String: String?] = [:]
    var dir: URL { root.appendingPathComponent("repo") }
    var repo: GitRepository { GitRepository(url: dir) }
    var env: [String: String] {
        ["HOME": root.path, "GIT_CONFIG_GLOBAL": root.appendingPathComponent("gitconfig").path, "GIT_CONFIG_NOSYSTEM": "1",
         "GIT_AUTHOR_NAME": "T", "GIT_AUTHOR_EMAIL": "t@example.com", "GIT_COMMITTER_NAME": "T", "GIT_COMMITTER_EMAIL": "t@example.com"]
    }

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("committo-wc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for (k, v) in env { saved.updateValue(getenv(k).map { String(cString: $0) }, forKey: k); setenv(k, v, 1) }
        try await GitRepository.initialize(at: dir)
        try write(".gitignore", "build/\n*.log\n")
        try await commit("a.txt", "one\ntwo\nthree\n", "first")
    }
    override func tearDown() async throws {
        for (k, v) in saved { if let v { setenv(k, v, 1) } else { unsetenv(k) } }
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    @discardableResult func g(_ a: [String]) async throws -> String { try await Shell.check("git", a, cwd: dir, env: env) }
    func write(_ f: String, _ c: String) throws {
        let u = dir.appendingPathComponent(f)
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try c.write(to: u, atomically: true, encoding: .utf8)
    }
    func read(_ f: String) throws -> String { try String(contentsOf: dir.appendingPathComponent(f), encoding: .utf8) }
    func exists(_ f: String) -> Bool { FileManager.default.fileExists(atPath: dir.appendingPathComponent(f).path) }
    func commit(_ f: String, _ c: String, _ m: String) async throws { try write(f, c); try await g(["add", "-A"]); try await g(["commit", "-q", "-m", m]) }
    func head() async throws -> String { try await g(["rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines) }
    func subjects(_ n: Int) async throws -> [String] { try await g(["log", "-n", "\(n)", "--format=%s"]).split(separator: "\n").map(String.init) }

    // MARK: Clean

    func testCleanDryRunListsWithSizesAndOptions() async throws {
        try write("junk.txt", "12345")
        try write("tmp/x.txt", "abc"); try write("tmp/y.txt", "de")
        try write("build/out.o", "0123456789")
        try write("debug.log", "log")
        try write("spa ce\"q.txt", "q")

        let plain = try await repo.cleanPreview(CleanOptions(directories: true))
        XCTAssertEqual(Set(plain.map(\.path)), ["junk.txt", "tmp/", "spa ce\"q.txt"])
        let tmp = try XCTUnwrap(plain.first { $0.path == "tmp/" })
        XCTAssertTrue(tmp.isDirectory); XCTAssertEqual(tmp.size, 5); XCTAssertEqual(tmp.fileCount, 2)
        XCTAssertEqual(plain.first { $0.path == "junk.txt" }?.size, 5)
        XCTAssertFalse(plain.contains { $0.isIgnored })

        let noDirs = try await repo.cleanPreview(CleanOptions(directories: false))
        XCTAssertEqual(Set(noDirs.map(\.path)), ["junk.txt", "spa ce\"q.txt"])

        let all = try await repo.cleanPreview(CleanOptions(directories: true, ignored: true))
        XCTAssertEqual(Set(all.map(\.path)), ["junk.txt", "tmp/", "spa ce\"q.txt", "build/", "debug.log"])
        XCTAssertEqual(Set(all.filter(\.isIgnored).map(\.path)), ["build/", "debug.log"])

        let onlyIgnored = try await repo.cleanPreview(CleanOptions(directories: true, onlyIgnored: true))
        XCTAssertEqual(Set(onlyIgnored.map(\.path)), ["build/", "debug.log"])
        XCTAssertTrue(onlyIgnored.allSatisfy(\.isIgnored))
    }

    func testCleanRemovesOnlyCheckedItemsAndUndoRestoresThemFromTheSnapshot() async throws {
        try write("a.txt", "edited\n")                       // a tracked change must survive clean and undo
        try write("junk.txt", "junk"); try write("keep.txt", "keep")
        try write("tmp/x.txt", "x"); try write("build/out.o", "binary\u{0}\u{1}")
        let opts = CleanOptions(directories: true, ignored: true)
        let result = try await repo.clean(["junk.txt", "tmp/", "build/"], options: opts)

        XCTAssertFalse(exists("junk.txt")); XCTAssertFalse(exists("tmp/x.txt")); XCTAssertFalse(exists("build/out.o"))
        XCTAssertTrue(exists("keep.txt"), "unchecked items stay")
        XCTAssertEqual(try read("a.txt"), "edited\n")
        let snap = try XCTUnwrap(result.snapshot)
        XCTAssertEqual(Set(snap.paths), ["junk.txt", "tmp/x.txt", "build/out.o"])
        let listed = try await repo.fileSnapshots()
        XCTAssertEqual(listed.first?.ref, snap.ref); XCTAssertEqual(listed.first?.label, "clean"); XCTAssertEqual(listed.first?.fileCount, 3)

        // Undo (or Time Machine, by ref) puts them back as untracked files; the index and tracked edits are untouched.
        let before = try await g(["status", "--porcelain"])
        try await repo.restoreFiles(try await repo.fileSnapshot(ref: snap.ref))
        XCTAssertEqual(try read("junk.txt"), "junk"); XCTAssertEqual(try read("tmp/x.txt"), "x")
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("build/out.o")), Data("binary\u{0}\u{1}".utf8))
        XCTAssertEqual(try read("a.txt"), "edited\n")
        let after = try await g(["status", "--porcelain"])
        XCTAssertTrue(after.contains("?? junk.txt") && after.contains("?? tmp/"))
        XCTAssertFalse(before.contains("junk.txt"))
        XCTAssertFalse(after.contains("A "), "restored files are not staged")
    }

    func testRestoreSnapshotSavesFilesItWouldOverwrite() async throws {
        try write("junk.txt", "old")
        let v1 = try await repo.clean(["junk.txt"]).snapshot
        let snap = try XCTUnwrap(v1)
        try write("junk.txt", "new since")
        let v2 = try await repo.restoreFiles(snap)
        let undoOfUndo = try XCTUnwrap(v2)
        XCTAssertEqual(try read("junk.txt"), "old")
        try await repo.restoreFiles(undoOfUndo)
        XCTAssertEqual(try read("junk.txt"), "new since")
    }

    func testCleanRefusesPathsOutsideTheRepository() async throws {
        do { _ = try await repo.clean(["../evil"]); XCTFail("expected refusal") } catch let e as WorkingCopyError {
            XCTAssertEqual(e, .invalidPath("../evil"))
        }
        XCTAssertEqual(GitRepository.unquote("\"a\\tb\\\"c\\303\\251\""), "a\tb\"cé")
        XCTAssertEqual(GitRepository.unquote("plain"), "plain")
    }

    // MARK: Rename, move, delete

    func testMoveRenamesIntoNewFolderAndBack() async throws {
        try write("a.txt", "one\ntwo\nthree\nlocal\n")        // uncommitted edit moves with the file
        try await repo.moveFile("a.txt", to: "docs/b.txt")
        XCTAssertFalse(exists("a.txt")); XCTAssertEqual(try read("docs/b.txt"), "one\ntwo\nthree\nlocal\n")
        let st = try await g(["status", "--porcelain"])
        XCTAssertTrue(st.contains("a.txt -> docs/b.txt"), st)
        try write("c.txt", "c"); try await g(["add", "c.txt"])
        do { try await repo.moveFile("docs/b.txt", to: "c.txt"); XCTFail("expected refusal") } catch let e as WorkingCopyError {
            XCTAssertEqual(e, .destinationExists("c.txt"))
        }
        try await repo.moveFile("docs/b.txt", to: "a.txt")         // undo = move back
        XCTAssertEqual(try read("a.txt"), "one\ntwo\nthree\nlocal\n")
    }

    func testDeleteStagesRemovalAndUndoBringsBackUncommittedEdits() async throws {
        try write("a.txt", "one\ntwo\nthree\nunsaved\n")
        let snap = try await repo.deleteFile("a.txt")
        XCTAssertFalse(exists("a.txt"))
        let v3 = try await g(["status", "--porcelain"]).contains("D  a.txt")
        XCTAssertTrue(v3)
        try await repo.undoDelete("a.txt", snapshot: snap)
        XCTAssertEqual(try read("a.txt"), "one\ntwo\nthree\nunsaved\n")
        let v4 = try await g(["status", "--porcelain"])
        XCTAssertEqual(v4, " M a.txt\n")
    }

    // MARK: Restore a file from a commit

    func testRestoreFileFromCommitSnapshotsLocalChangesAndUndoes() async throws {
        let first = try await head()
        try await commit("a.txt", "one\nTWO\nthree\n", "second")
        try write("a.txt", "local edit\n")
        let snap = try await repo.restoreFile("a.txt", from: first)
        XCTAssertNotNil(snap, "local changes are snapshotted first")
        XCTAssertEqual(try read("a.txt"), "one\ntwo\nthree\n")
        let v5 = try await g(["diff", "--cached", "--name-only"])
        XCTAssertEqual(v5, "", "the index is left alone")
        try await repo.undoRestoreFile("a.txt", snapshot: snap)
        XCTAssertEqual(try read("a.txt"), "local edit\n")

        // A clean file needs no snapshot; undo goes back to the index version.
        try await g(["checkout", "--", "a.txt"])
        let none = try await repo.restoreFile("a.txt", from: first)
        XCTAssertNil(none)
        XCTAssertEqual(try read("a.txt"), "one\ntwo\nthree\n")
        try await repo.undoRestoreFile("a.txt", snapshot: nil)
        XCTAssertEqual(try read("a.txt"), "one\nTWO\nthree\n")
    }

    func testRestoreFileAsNewFileAndDeletedFile() async throws {
        let first = try await head()
        try await commit("bin.dat", "\u{0}\u{1}\u{2}", "binary")
        let withBin = try await head()
        try await g(["rm", "-q", "a.txt", "bin.dat"]); try await g(["commit", "-q", "-m", "drop"])

        let v6 = try await repo.restoreFile("a.txt", from: first, asNewFile: "old/a (\(first.prefix(7))).txt")
        XCTAssertNil(v6)
        XCTAssertEqual(try read("old/a (\(first.prefix(7))).txt"), "one\ntwo\nthree\n")
        XCTAssertFalse(exists("a.txt"), "as a new file leaves the original path alone")
        _ = try await repo.restoreFile("bin.dat", from: withBin, asNewFile: "bin-copy.dat")
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("bin-copy.dat")), Data([0, 1, 2]))
        do { _ = try await repo.restoreFile("a.txt", from: first, asNewFile: "bin-copy.dat"); XCTFail("expected refusal") } catch let e as WorkingCopyError {
            XCTAssertEqual(e, .destinationExists("bin-copy.dat"))
        }

        // In place for a file the branch deleted: it comes back as untracked; undo removes it again.
        _ = try await repo.restoreFile("a.txt", from: first)
        XCTAssertEqual(try read("a.txt"), "one\ntwo\nthree\n")
        try await repo.undoRestoreFile("a.txt", snapshot: nil)
        XCTAssertFalse(exists("a.txt"))
        do { _ = try await repo.restoreFile("nope.txt", from: first); XCTFail("expected refusal") } catch let e as WorkingCopyError {
            guard case .notInCommit = e else { return XCTFail("\(e)") }
        }
    }

    // MARK: Multi-commit cherry-pick and revert

    /// main: base; topic: three commits touching separate files.
    func makeTopic() async throws -> [String] {
        try await g(["switch", "-q", "-c", "topic"])
        var shas: [String] = []
        for i in 1...3 { try await commit("t\(i).txt", "t\(i)\n", "topic \(i)"); shas.append(try await head()) }
        try await g(["switch", "-q", "main"])
        return shas
    }

    func testMultiCherryPickInOrderWithRecordOriginAndUndo() async throws {
        let shas = try await makeTopic()
        let before = try await head()
        let outcome = try await repo.pick([shas[2], shas[0]], kind: .cherryPick, options: PickOptions(recordOrigin: true))
        guard case .finished(let snap) = outcome else { return XCTFail("\(outcome)") }
        let v7 = try await subjects(2)
        XCTAssertEqual(v7, ["topic 1", "topic 3"], "applied in the order given")
        let v8 = try await g(["log", "-1", "--format=%B"]).contains("(cherry picked from commit \(shas[0]))")
        XCTAssertTrue(v8)
        XCTAssertFalse(exists("t2.txt"))
        try await repo.restore(snap)
        let v9 = try await head()
        XCTAssertEqual(v9, before)
    }

    func testMultiPickNoCommitLeavesChangesStaged() async throws {
        let shas = try await makeTopic()
        let before = try await head()
        _ = try await repo.pick(shas, kind: .cherryPick, options: PickOptions(noCommit: true))
        let v10 = try await head()
        XCTAssertEqual(v10, before)
        let v11 = try await g(["diff", "--cached", "--name-only"]).split(separator: "\n").map(String.init)
        XCTAssertEqual(Set(v11), ["t1.txt", "t2.txt", "t3.txt"])
    }

    func testMultiRevertNewestFirst() async throws {
        let shas = try await makeTopic()
        try await g(["merge", "-q", "--ff-only", "topic"])
        guard case .finished = try await repo.pick([shas[2], shas[1]], kind: .revert) else { return XCTFail() }
        let v12 = try await subjects(2)
        XCTAssertEqual(v12, ["Revert \"topic 2\"", "Revert \"topic 3\""])
        XCTAssertTrue(exists("t1.txt")); XCTAssertFalse(exists("t2.txt")); XCTAssertFalse(exists("t3.txt"))
    }

    func testMergeCommitNeedsAParentAndPicksWithMainline() async throws {
        try await g(["switch", "-q", "-c", "side"]); try await commit("s.txt", "s\n", "side")
        try await g(["switch", "-q", "main"]); try await commit("m.txt", "m\n", "main work")
        try await g(["merge", "-q", "--no-ff", "-m", "merge side", "side"])
        let merge = try await head()
        try await g(["switch", "-q", "-c", "other", "HEAD~1"])
        do { _ = try await repo.pick([merge], kind: .cherryPick); XCTFail("expected refusal") } catch let e as WorkingCopyError {
            XCTAssertEqual(e, .mergeNeedsParent(merge))
        }
        guard case .finished = try await repo.pick([merge], kind: .cherryPick, options: PickOptions(mainline: 1)) else { return XCTFail() }
        XCTAssertTrue(exists("s.txt"), "parent 1 as mainline brings the side branch's change")
        try await g(["switch", "-q", "main"])
        guard case .finished = try await repo.pick([merge], kind: .revert, options: PickOptions(mainline: 1)) else { return XCTFail() }
        XCTAssertFalse(exists("s.txt"))
    }

    func testMultiPickStopsOnConflictThenContinueFinishesTheRest() async throws {
        try await g(["switch", "-q", "-c", "topic"])
        try await commit("t1.txt", "t1\n", "topic 1"); let c1 = try await head()
        try await commit("a.txt", "one\ntopic\nthree\n", "topic conflicts"); let c2 = try await head()
        try await commit("t3.txt", "t3\n", "topic 3"); let c3 = try await head()
        try await g(["switch", "-q", "main"])
        try await commit("a.txt", "one\nmain\nthree\n", "main edits a")
        let before = try await head()

        let outcome = try await repo.pick([c1, c2, c3], kind: .cherryPick)
        guard case .stopped(let snap, let conflicts) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(conflicts, ["a.txt"])
        let op = await repo.operationInProgress()
        XCTAssertEqual(op, .cherryPick)
        try await repo.resolve("a.txt", using: .theirs)
        try await repo.continueOperation(.cherryPick)
        let after = await repo.operationInProgress()
        XCTAssertNil(after)
        let v13 = try await subjects(3)
        XCTAssertEqual(v13, ["topic 3", "topic conflicts", "topic 1"])
        XCTAssertEqual(try read("a.txt"), "one\ntopic\nthree\n")

        // The snapshot taken before the sequence undoes all of it.
        try await repo.restore(snap)
        let v14 = try await head()
        XCTAssertEqual(v14, before)
        XCTAssertFalse(exists("t3.txt"))
    }

    func testPickRefusesWhileAnotherOperationIsInProgress() async throws {
        try await g(["switch", "-q", "-c", "topic"]); try await commit("a.txt", "x\n", "topic"); let c = try await head()
        try await g(["switch", "-q", "main"]); try await commit("a.txt", "y\n", "main")
        _ = try await repo.pick([c], kind: .cherryPick)
        do { _ = try await repo.pick([c], kind: .revert); XCTFail("expected refusal") } catch let e as WorkingCopyError {
            XCTAssertEqual(e, .operationInProgress("cherry-pick"))
        }
    }
}
