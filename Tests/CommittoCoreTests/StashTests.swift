import XCTest
@testable import CommittoCore

final class StashTests: XCTestCase {
    var dir: URL!
    var repo: GitRepository!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("committo-stash-\(UUID().uuidString)")
        try await GitRepository.initialize(at: dir)
        repo = GitRepository(url: dir)
        for (k, v) in [("user.name", "Test"), ("user.email", "t@example.com"), ("commit.gpgsign", "false")] { _ = try await Shell.check("git", ["config", k, v], cwd: dir) }
        try write("a.txt", "one\ntwo\nthree\n"); try write("b.txt", "b\n")
        try await repo.stageAll(); try await repo.commit("base commit")
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: dir) }

    func write(_ name: String, _ s: String) throws { try s.write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8) }
    func read(_ name: String) throws -> String { try String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8) }
    func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: dir.appendingPathComponent(name).path) }

    func testSubjectParsing() {
        XCTAssertEqual(StashParse.subject("On main: my work").branch, "main")
        XCTAssertEqual(StashParse.subject("On main: my work").message, "my work")
        XCTAssertEqual(StashParse.subject("On feature/x: a: b").message, "a: b")
        let wip = StashParse.subject("WIP on feature/x: 1a2b3c4 Fix the thing")
        XCTAssertEqual(wip.branch, "feature/x"); XCTAssertEqual(wip.message, "WIP: Fix the thing")
        XCTAssertNil(StashParse.subject("WIP on (no branch): 1a2b3c4 detached").branch)
        XCTAssertEqual(StashParse.subject("something else").message, "something else")
    }

    func testListHasDateBranchAndFileCount() async throws {
        try write("a.txt", "changed\n"); try write("new.txt", "n\n")
        let before = Date().addingTimeInterval(-5)
        try await repo.stashPush(message: "with new file")
        try await repo.createBranch("feature")
        try write("b.txt", "bb\n")
        try await repo.stashPush(includeUntracked: false)
        let list = try await repo.stashes()
        XCTAssertEqual(list.count, 2)
        XCTAssertEqual(list[0].ref, "stash@{0}"); XCTAssertEqual(list[0].branch, "feature")
        XCTAssertEqual(list[0].message, "WIP: base commit"); XCTAssertEqual(list[0].fileCount, 1); XCTAssertFalse(list[0].hasUntracked)
        XCTAssertEqual(list[1].branch, "main"); XCTAssertEqual(list[1].message, "with new file")
        XCTAssertEqual(list[1].fileCount, 2); XCTAssertTrue(list[1].hasUntracked)
        XCTAssertGreaterThan(list[1].date, before)
    }

    func testShowIncludesUntrackedFiles() async throws {
        try write("a.txt", "one\nTWO\nthree\n"); try write("new.txt", "fresh\n")
        try await repo.stashPush(message: "m")
        let s = try await repo.stashes()[0]
        let files = try await repo.stashShow(s.hash)
        XCTAssertEqual(Set(files.map(\.path)), ["a.txt", "new.txt"])
        let a = try XCTUnwrap(files.first { $0.path == "a.txt" })
        XCTAssertTrue(a.hunks[0].lines.contains { $0.kind == .added && $0.text == "TWO" }); XCTAssertFalse(a.isNewFile)
        let n = try XCTUnwrap(files.first { $0.path == "new.txt" })
        XCTAssertTrue(n.isNewFile); XCTAssertEqual(n.additions, 1)
    }

    func testPartialPushKeepsOtherFiles() async throws {
        try write("a.txt", "A\n"); try write("b.txt", "B\n"); try write("u.txt", "u\n")
        // Untracked u.txt is named, so it's included even with includeUntracked off.
        try await repo.stashPush(message: "only a", includeUntracked: false, paths: ["a.txt", "u.txt"])
        XCTAssertEqual(try read("a.txt"), "one\ntwo\nthree\n")
        XCTAssertEqual(try read("b.txt"), "B\n")
        XCTAssertFalse(exists("u.txt"))
        let s = try await repo.stashes()[0]
        let files = try await repo.stashFiles(s)
        XCTAssertEqual(Set(files), ["a.txt", "u.txt"])
    }

    func testKeepIndexLeavesStagedChanges() async throws {
        try write("a.txt", "staged\n"); try await repo.stage(["a.txt"]); try write("b.txt", "unstaged\n")
        try await repo.stashPush(includeUntracked: false, keepIndex: true)
        XCTAssertEqual(try read("a.txt"), "staged\n")
        XCTAssertEqual(try read("b.txt"), "b\n")
    }

    func testNothingToStashThrows() async throws {
        do { try await repo.stashPush(); XCTFail("expected an error") }
        catch let e as StashError { XCTAssertEqual(e, .nothingToStash) }
    }

    func testApplyPopDropResolveByHashAfterIndexesShift() async throws {
        try write("a.txt", "first\n"); try await repo.stashPush(message: "first")
        let first = try await repo.stashes()[0]
        try write("b.txt", "second\n"); try await repo.stashPush(message: "second")
        // "first" is now stash@{1}; operations by hash still find it.
        let v1 = try await repo.stashRef(for: first.hash)
        XCTAssertEqual(v1, "stash@{1}")
        let v2 = try await repo.stashApply(first.hash)
        XCTAssertEqual(v2, .clean)
        XCTAssertEqual(try read("a.txt"), "first\n")
        let v3 = try await repo.stashes().count
        XCTAssertEqual(v3, 2)
        try await repo.stashDrop(first.hash)
        let left = try await repo.stashes()
        XCTAssertEqual(left.map(\.message), ["second"])
        try await repo.discard(["a.txt"])
        let v4 = try await repo.stashPop(left[0].hash)
        XCTAssertEqual(v4, .clean)
        XCTAssertEqual(try read("b.txt"), "second\n")
        let v5 = try await repo.stashes().isEmpty
        XCTAssertTrue(v5)
        do { try await repo.stashDrop(first.hash); XCTFail("expected gone") } catch let e as StashError { XCTAssertEqual(e, .gone(first.hash)) }
    }

    func testPopConflictKeepsStashAndReportsFiles() async throws {
        try write("a.txt", "stashed\n"); try await repo.stashPush(message: "s")
        let s = try await repo.stashes()[0]
        try write("a.txt", "committed\n"); try await repo.stageAll(); try await repo.commit("diverge")
        let result = try await repo.stashPop(s.hash)
        XCTAssertEqual(result, .conflicts(["a.txt"]))
        let v6 = try await repo.stashes().count
        XCTAssertEqual(v6, 1, "git keeps the stash when popping conflicts")
        let st = try await repo.status()
        XCTAssertTrue(st.hasConflicts)
        try await repo.resolve("a.txt", using: .theirs)
        XCTAssertEqual(try read("a.txt"), "stashed\n")
    }

    func testStashBranch() async throws {
        try write("a.txt", "wip\n"); try await repo.stashPush(message: "s")
        let s = try await repo.stashes()[0]
        try write("b.txt", "moved on\n"); try await repo.stageAll(); try await repo.commit("later")
        try await repo.stashBranch("from-stash", hash: s.hash)
        let v7 = try await repo.currentBranch()
        XCTAssertEqual(v7, "from-stash")
        XCTAssertEqual(try read("a.txt"), "wip\n")
        XCTAssertEqual(try read("b.txt"), "b\n", "branch starts at the stash's base commit")
        let v8 = try await repo.stashes().isEmpty
        XCTAssertTrue(v8)
    }
}
