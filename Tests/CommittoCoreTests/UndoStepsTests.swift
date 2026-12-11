import XCTest
@testable import CommittoCore

final class UndoStepsTests: XCTestCase {
    var root: URL!
    var saved: [String: String?] = [:]
    var dir: URL { root.appendingPathComponent("repo") }
    var repo: GitRepository { GitRepository(url: dir) }
    var env: [String: String] {
        ["HOME": root.path, "GIT_CONFIG_GLOBAL": root.appendingPathComponent("gitconfig").path, "GIT_CONFIG_NOSYSTEM": "1",
         "GIT_AUTHOR_NAME": "T", "GIT_AUTHOR_EMAIL": "t@example.com", "GIT_COMMITTER_NAME": "T", "GIT_COMMITTER_EMAIL": "t@example.com"]
    }
    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("committo-us-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for (k, v) in env { saved.updateValue(getenv(k).map { String(cString: $0) }, forKey: k); setenv(k, v, 1) }
        try await GitRepository.initialize(at: dir)
        try await g(["checkout", "-B", "main"])
        try await commit("a.txt", "1\n", "one")
        try await commit("a.txt", "2\n", "two")
        try await commit("a.txt", "3\n", "three")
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
    func head() async throws -> String { try await g(["log", "-1", "--format=%s"]).trimmingCharacters(in: .whitespacesAndNewlines) }

    func testStepsListEveryHistoryChangeNewestFirst() async throws {
        let steps = try await repo.undoSteps()
        XCTAssertEqual(steps.map(\.resultingSubject), ["three", "two"])
        XCTAssertEqual(steps.first?.action, "commit")
        XCTAssertEqual(steps.first?.returnsToSubject, "two")
    }

    func testUndoSeveralStepsAtOnce() async throws {
        try await repo.undo(steps: 2)
        let h = try await head(); XCTAssertEqual(h, "one")
        let steps = try await repo.undoSteps()
        XCTAssertEqual(steps.first?.action, "reset")
    }

    func testUndoKeepsLocalChangesAndCanBeRedoneFromTheSnapshot() async throws {
        try "dirty\n".write(to: dir.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
        let snap = try await repo.undo(steps: 1)
        var h = try await head(); XCTAssertEqual(h, "two")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("b.txt").path))
        try await repo.restore(snap)
        h = try await head(); XCTAssertEqual(h, "three")
    }

    func testUndoingAnAmend() async throws {
        try await g(["commit", "--amend", "-m", "three, reworded"])
        try await repo.undo(steps: 1)
        let h = try await head(); XCTAssertEqual(h, "three")
    }

    func testTooManyStepsIsRefusedAndChangesNothing() async throws {
        do { try await repo.undo(steps: 9); XCTFail("should refuse") } catch { XCTAssertEqual(error as? ResetFlowError, .nothingToUndo) }
        let h = try await head(); XCTAssertEqual(h, "three")
        let steps = try await repo.undoSteps(); XCTAssertEqual(steps.count, 2)
    }
}
