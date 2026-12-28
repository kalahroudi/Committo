import XCTest
@testable import CommittoCore

final class FileOpsTests: XCTestCase {
    var dir: URL!
    var repo: GitRepository!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("committo-fileops-\(UUID().uuidString)")
        try await GitRepository.initialize(at: dir)
        repo = GitRepository(url: dir)
        for (k, v) in [("user.name", "Test"), ("user.email", "t@example.com"), ("commit.gpgsign", "false")] { _ = try await Shell.check("git", ["config", k, v], cwd: dir) }
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: dir) }

    func write(_ name: String, _ s: String) throws {
        let f = dir.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
        try s.write(to: f, atomically: true, encoding: .utf8)
    }
    func read(_ name: String) -> String? { try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8) }
    func commitAll(_ m: String) async throws { try await repo.stageAll(); try await repo.commit(m) }
    func changes() async throws -> [FileChange] { try await repo.status().changes }

    func testDiscardManyRestoresEverySectionAndCanBeUndone() async throws {
        try write("a.txt", "a\n"); try write("b.txt", "b\n"); try write("old.txt", "old contents that stay the same\n")
        try await commitAll("base")
        try write("a.txt", "a changed\n")                                   // unstaged
        try write("b.txt", "b staged\n"); try await repo.stage(["b.txt"])   // staged
        try write("new.txt", "new\n"); try await repo.stage(["new.txt"])    // staged, not in HEAD
        _ = try await Shell.check("git", ["mv", "old.txt", "renamed.txt"], cwd: dir)
        try write("sub/untracked.txt", "u\n")                               // untracked
        let snap = try await repo.discardChanges(try await changes())
        let left = try await changes()
        XCTAssertEqual(left, [])
        XCTAssertEqual(read("a.txt"), "a\n"); XCTAssertEqual(read("b.txt"), "b\n")
        XCTAssertEqual(read("old.txt"), "old contents that stay the same\n")
        XCTAssertNil(read("new.txt")); XCTAssertNil(read("renamed.txt")); XCTAssertNil(read("sub/untracked.txt"))
        _ = try await repo.restoreFiles(try XCTUnwrap(snap))
        XCTAssertEqual(read("a.txt"), "a changed\n"); XCTAssertEqual(read("new.txt"), "new\n"); XCTAssertEqual(read("sub/untracked.txt"), "u\n")
    }

    func testDiscardingUnstagedKeepsWhatIsStaged() async throws {
        try write("a.txt", "one\n"); try await commitAll("base")
        try write("a.txt", "two\n"); try await repo.stage(["a.txt"]); try write("a.txt", "three\n")
        try await repo.discardChanges(try await changes().filter { !$0.staged })
        XCTAssertEqual(read("a.txt"), "two\n")
        let left = try await changes()
        XCTAssertEqual(left.map(\.staged), [true])
    }

    func testGlobCharactersNameOneFile() async throws {
        try write("x.txt", "x\n"); try write("*.txt", "star\n"); try await commitAll("base")
        try write("x.txt", "x2\n"); try write("*.txt", "star2\n")
        try await repo.discardChanges(try await changes().filter { $0.path == "*.txt" })
        XCTAssertEqual(read("x.txt"), "x2\n"); XCTAssertEqual(read("*.txt"), "star\n")
    }

    func testStageAndUnstageInARepositoryWithNoCommits() async throws {
        try write("a.txt", "a\n"); try write("b.txt", "b\n")
        try await repo.stage(["a.txt", "b.txt"])
        try await repo.unstageChanges(try await changes())
        let left = try await changes()
        XCTAssertEqual(left.map(\.kind), [.untracked, .untracked])
    }

    func testUnstagingARenameTakesBothNames() async throws {
        try write("old.txt", "the same contents in both places\n"); try await commitAll("base")
        _ = try await Shell.check("git", ["mv", "old.txt", "new.txt"], cwd: dir)
        try await repo.unstageChanges(try await changes())
        let left = try await changes()
        XCTAssertFalse(left.contains(where: \.staged))
    }

    func testIgnorePatternsAreLiteralAndNotRepeated() async throws {
        try write("keep.log", "k\n"); try write("a[1].log", "1\n"); try write("a1.log", "2\n")
        try repo.ignore([IgnorePattern.path("a[1].log")])
        try repo.ignore([IgnorePattern.path("a[1].log")])
        XCTAssertEqual(read(".gitignore"), "/a\\[1].log\n")
        let paths = try await changes().map(\.path)
        XCTAssertEqual(Set(paths), [".gitignore", "a1.log", "keep.log"])
        XCTAssertEqual(IgnorePattern.sameExtension("x/y.log"), "*.log")
        XCTAssertNil(IgnorePattern.sameExtension("Makefile"))
        XCTAssertEqual(IgnorePattern.folder("build/out"), "/build/out/")
    }

    func testStopTrackingKeepsTheFile() async throws {
        try write("secret.env", "s\n"); try await commitAll("base")
        try await repo.stopTracking(["secret.env"])
        XCTAssertEqual(read("secret.env"), "s\n")
        let c = try await changes()
        XCTAssertEqual(c.first { $0.path == "secret.env" }?.kind, .deleted)
        XCTAssertFalse(c.contains { $0.path == "secret.env" && !$0.staged })
    }

    func testCheckoutDetachedAndRemoteTags() async throws {
        try write("a.txt", "1\n"); try await commitAll("one")
        try await repo.tag("v1")
        try write("a.txt", "2\n"); try await commitAll("two")
        let bare = dir.appendingPathComponent("../\(dir.lastPathComponent)-origin.git").standardizedFileURL
        defer { try? FileManager.default.removeItem(at: bare) }
        _ = try await Shell.check("git", ["init", "--bare", "-q", bare.path], cwd: dir)
        _ = try await Shell.check("git", ["remote", "add", "origin", bare.path], cwd: dir)
        try await repo.pushAllTags(remote: "origin")
        let pushed = await repo.remotesWithTag("v1")
        XCTAssertEqual(pushed.map(\.remote), ["origin"])
        try await repo.deleteRemoteTag("v1", remote: "origin")
        let after = await repo.remotesWithTag("v1")
        XCTAssertTrue(after.isEmpty)
        try await repo.checkoutDetached("refs/tags/v1")
        XCTAssertEqual(read("a.txt"), "1\n")
        let branch = try await repo.currentBranch()
        XCTAssertEqual(branch, "HEAD")
    }

    func testSquashAndDropPlans() {
        let steps = ["a", "b", "c", "d"].map { RebaseStep(hash: $0, subject: $0) }
        let squashed = InteractiveRebase.squashing(["a", "c"], in: steps)
        XCTAssertEqual(squashed.map(\.hash), ["a", "c", "b", "d"])
        XCTAssertEqual(squashed.map(\.action), [.pick, .squash, .pick, .pick])
        XCTAssertEqual(InteractiveRebase.setting(.drop, on: ["b"], in: steps).map(\.action), [.pick, .drop, .pick, .pick])
        XCTAssertEqual(InteractiveRebase.setting(.reword, on: ["b"], in: steps)[1].message, "b")
    }
}
