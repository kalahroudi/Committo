import XCTest
@testable import CommittoCore

final class BlameOptionsTests: XCTestCase {
    var dir: URL!
    var repo: GitRepository!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("committo-bo-\(UUID().uuidString)")
        try await GitRepository.initialize(at: dir)
        repo = GitRepository(url: dir)
        for (k, v) in [("user.name", "Test"), ("user.email", "t@example.com"), ("commit.gpgsign", "false")] { _ = try await Shell.check("git", ["config", k, v], cwd: dir) }
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: dir) }

    func write(_ name: String, _ s: String) throws { try s.write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8) }
    func git(_ a: String...) async throws { _ = try await Shell.check("git", a, cwd: dir) }
    func commit(_ m: String, author: String) async throws {
        try await git("add", "-A"); try await git("-c", "user.name=\(author)", "commit", "-q", "-m", m)
    }
    func authors(_ r: BlameResult) -> [String] { r.lines.map { r.commit(of: $0).author } }

    func testIgnoringWhitespaceKeepsTheOriginalAuthor() async throws {
        try write("f.txt", "alpha\nbeta\ngamma\n"); try await commit("add", author: "Alice")
        try write("f.txt", "    alpha\n    beta\n    gamma\n"); try await commit("indent", author: "Bob")
        let plain = try await repo.blame("f.txt")
        XCTAssertEqual(authors(plain), ["Bob", "Bob", "Bob"])
        let w = try await repo.blame("f.txt", options: BlameOptions(ignoreWhitespace: true))
        XCTAssertEqual(authors(w), ["Alice", "Alice", "Alice"])
    }

    func testDetectMovesWithinAFile() async throws {
        let block = "the first long line of the block\nthe second long line of the block\nthe third long line of the block\n"
        try write("f.txt", block + "tail line a is also long enough\ntail line b is also long enough\ntail line c is also long enough\n"); try await commit("add", author: "Alice")
        try write("f.txt", "tail line a is also long enough\ntail line b is also long enough\ntail line c is also long enough\n" + block); try await commit("reorder", author: "Bob")
        let plain = try await repo.blame("f.txt")
        XCTAssertTrue(authors(plain).contains("Bob"))
        let m = try await repo.blame("f.txt", options: BlameOptions(detectMoves: true))
        XCTAssertEqual(Set(authors(m)), ["Alice"])
    }

    func testDetectCopiesFromAnotherFile() async throws {
        let body = (1...8).map { "line \($0)" }.joined(separator: "\n") + "\n"
        try write("a.txt", body); try await commit("add a", author: "Alice")
        try write("b.txt", body); try await commit("copy to b", author: "Bob")
        let plain = try await repo.blame("b.txt")
        XCTAssertEqual(Set(authors(plain)), ["Bob"])
        let c = try await repo.blame("b.txt", options: BlameOptions(detectCopies: true))
        XCTAssertEqual(Set(authors(c)), ["Alice"])
    }

    func testIgnoreRevsFileIsUsedOnlyWhenPresent() async throws {
        try write("f.txt", "a\nb\n"); try await commit("add", author: "Alice")
        try write("f.txt", "A\nB\n"); try await commit("format", author: "Bob")
        let opts = BlameOptions(useIgnoreRevsFile: true)
        XCTAssertFalse(repo.hasIgnoreRevsFile)
        let without = try await repo.blame("f.txt", options: opts)
        XCTAssertEqual(Set(authors(without)), ["Bob"])
        let sha = try await Shell.check("git", ["rev-parse", "HEAD"], cwd: dir).trimmingCharacters(in: .whitespacesAndNewlines)
        try write(".git-blame-ignore-revs", sha + "\n")
        XCTAssertTrue(repo.hasIgnoreRevsFile)
        let with = try await repo.blame("f.txt", options: opts)
        XCTAssertEqual(Set(authors(with)), ["Alice"])
    }

    func testDefaultOptions() {
        XCTAssertTrue(BlameOptions().isDefault)
        XCTAssertFalse(BlameOptions(detectMoves: true).isDefault)
    }
}
