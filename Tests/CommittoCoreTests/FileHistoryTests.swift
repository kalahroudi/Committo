import XCTest
@testable import CommittoCore

final class FileHistoryTests: XCTestCase {
    var dir: URL!
    var repo: GitRepository!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("committo-fh-\(UUID().uuidString)")
        try await GitRepository.initialize(at: dir)
        repo = GitRepository(url: dir)
        for (k, v) in [("user.name", "Test"), ("user.email", "t@example.com"), ("commit.gpgsign", "false")] { _ = try await Shell.check("git", ["config", k, v], cwd: dir) }
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: dir) }

    func write(_ name: String, _ s: String) throws {
        let u = dir.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try s.write(to: u, atomically: true, encoding: .utf8)
    }
    func git(_ a: String...) async throws { _ = try await Shell.check("git", a, cwd: dir) }
    func commit(_ m: String, author: String = "Test") async throws {
        try await git("add", "-A")
        try await git("-c", "user.name=\(author)", "commit", "-q", "-m", m)
    }

    /// old.txt (alice) → renamed to src/new.txt → edited (bob); plus an unrelated commit.
    func makeRenamedFile() async throws {
        try write("old.txt", "one\ntwo\nthree\nfour\nfive\n")
        try await commit("add old", author: "Alice")
        try write("other.txt", "x\n"); try await commit("unrelated")
        try await git("mv", "old.txt", "new.txt"); try await git("mv", "new.txt", "renamed.txt")
        try await commit("rename")
        try write("renamed.txt", "one\nTWO\nthree\nfour\nfive\nsix\n")
        try await commit("edit renamed", author: "Bob")
    }

    func testFileHistoryFollowsRenames() async throws {
        try await makeRenamedFile()
        let h = try await repo.fileHistory("renamed.txt")
        XCTAssertEqual(h.map(\.commit.subject), ["edit renamed", "rename", "add old"])
        XCTAssertEqual(h[0].path, "renamed.txt"); XCTAssertEqual(h[0].change, .modified)
        XCTAssertEqual(h[1].change, .renamed); XCTAssertEqual(h[1].oldPath, "old.txt"); XCTAssertEqual(h[1].path, "renamed.txt")
        XCTAssertEqual(h[2].path, "old.txt"); XCTAssertEqual(h[2].change, .added)

        // Each commit's diff is just this file, under its name at the time.
        let first = try await repo.fileDiff(h[2])
        XCTAssertEqual(first?.additions, 5)
        let edit = try await repo.fileDiff(h[0])
        XCTAssertEqual(edit?.additions, 2); XCTAssertEqual(edit?.deletions, 1)
        let rename = try await repo.fileDiff(h[1])
        XCTAssertNotNil(rename)
        XCTAssertEqual(rename?.additions, 0)

        let limited = try await repo.fileHistory("renamed.txt", limit: 1)
        XCTAssertEqual(limited.count, 1)
    }

    func testFileHistoryOfUnknownPathIsEmpty() async throws {
        try await makeRenamedFile()
        let h = try await repo.fileHistory("nope.txt")
        XCTAssertTrue(h.isEmpty)
    }

    func testBlameAcrossRenameStoresEachCommitOnce() async throws {
        try await makeRenamedFile()
        let b = try await repo.blame("renamed.txt")
        XCTAssertEqual(b.lines.count, 6)
        XCTAssertEqual(b.lines.map(\.text), ["one", "TWO", "three", "four", "five", "six"])
        XCTAssertEqual(b.commits.count, 2, "one entry per commit, not per line")
        let alice = b.commit(of: b.lines[0]), bob = b.commit(of: b.lines[1])
        XCTAssertEqual(alice.author, "Alice"); XCTAssertEqual(alice.summary, "add old"); XCTAssertEqual(alice.path, "old.txt")
        XCTAssertTrue(alice.isBoundary)
        XCTAssertEqual(bob.author, "Bob"); XCTAssertEqual(bob.summary, "edit renamed"); XCTAssertEqual(bob.path, "renamed.txt")
        XCTAssertEqual(bob.previous?.path, "renamed.txt")
        XCTAssertEqual(bob.email, "t@example.com")
        XCTAssertGreaterThan(bob.date.timeIntervalSince1970, 1_000_000_000)
        XCTAssertEqual(b.lines.map(\.startsRun), [true, true, true, false, false, true])
        XCTAssertEqual(b.lines[5].commit, b.lines[1].commit)

        // Blame before Bob's change: every line is Alice's, read under the old name.
        let before = try await repo.blame(bob.previous!.path, at: bob.previous!.hash)
        XCTAssertEqual(before.lines.map(\.text), ["one", "two", "three", "four", "five"])
        XCTAssertEqual(Set(before.commits.map(\.author)), ["Alice"])
    }

    func testBlameWorkingCopyMarksUncommittedLines() async throws {
        try await makeRenamedFile()
        try write("renamed.txt", "one\nTWO\nthree\nfour\nfive\nsix\nseven\n")
        let b = try await repo.blame("renamed.txt")
        let last = b.commit(of: b.lines[6])
        XCTAssertTrue(last.isUncommitted)
        XCTAssertFalse(b.commit(of: b.lines[0]).isUncommitted)
    }

    func testBlameIsCappedForHugeFiles() async throws {
        try write("big.txt", (1...50_000).map { "line \($0)" }.joined(separator: "\n") + "\n")
        try await commit("big")
        let started = Date()
        let b = try await repo.blame("big.txt", maxLines: 20_000)
        XCTAssertEqual(b.lines.count, 20_000)
        XCTAssertTrue(b.isTruncated)
        XCTAssertEqual(b.commits.count, 1)
        let all = try await repo.blame("big.txt")
        XCTAssertEqual(all.lines.count, 50_000)
        XCTAssertFalse(all.isTruncated)
        XCTAssertEqual(all.lines.last?.text, "line 50000")
        XCTAssertLessThan(Date().timeIntervalSince(started), 30)
    }

    func testPorcelainParserFixture() {
        let a = String(repeating: "a", count: 40), c = String(repeating: "c", count: 40), z = String(repeating: "0", count: 40)
        let text = """
        \(a) 1 1 2
        author Ann Lee
        author-mail <ann@example.com>
        author-time 1700000000
        author-tz +0100
        committer Ann Lee
        summary Add parser
        boundary
        filename lib/old name.swift
        \tlet x = 1
        \(a) 2 2
        \tlet y = 2
        \(c) 3 3 1
        author Carl
        author-mail <carl@example.com>
        author-time 1710000000
        summary Fix: tabs\tand spaces
        previous \(a) lib/old name.swift
        filename lib/new name.swift
        \t\tindented
        \(z) 4 4 1
        author Not Committed Yet
        author-mail <not.committed.yet>
        author-time 1720000000
        summary Version of lib/new name.swift from lib/new name.swift
        filename lib/new name.swift
        \t
        \(a) 5 5 1
        \tlet z = 3
        """
        var p = BlamePorcelainParser()
        for l in text.split(separator: "\n", omittingEmptySubsequences: false) { p.feed(String(l)) }
        let r = p.result
        XCTAssertEqual(r.commits.count, 3)
        XCTAssertEqual(r.lines.map(\.text), ["let x = 1", "let y = 2", "\tindented", "", "let z = 3"])
        XCTAssertEqual(r.lines.map(\.commit), [0, 0, 1, 2, 0])
        XCTAssertEqual(r.lines.map(\.startsRun), [true, false, true, true, true])
        XCTAssertEqual(r.commits[0].author, "Ann Lee"); XCTAssertEqual(r.commits[0].email, "ann@example.com")
        XCTAssertEqual(r.commits[0].date, Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(r.commits[0].path, "lib/old name.swift"); XCTAssertTrue(r.commits[0].isBoundary); XCTAssertNil(r.commits[0].previous)
        XCTAssertEqual(r.commits[1].summary, "Fix: tabs\tand spaces")
        XCTAssertEqual(r.commits[1].previous?.hash, a); XCTAssertEqual(r.commits[1].previous?.path, "lib/old name.swift")
        XCTAssertTrue(r.commits[2].isUncommitted); XCTAssertFalse(r.commits[0].isUncommitted)
        XCTAssertEqual(r.index(of: c), 1)

        var capped = BlamePorcelainParser(); capped.maxLines = 2; capped.maxLineLength = 4
        for l in text.split(separator: "\n", omittingEmptySubsequences: false) { capped.feed(String(l)) }
        XCTAssertEqual(capped.result.lines.map(\.text), ["let …", "let …"])
        XCTAssertTrue(capped.result.isTruncated)
    }

    func testFileLogRecordParsing() {
        let h = String(repeating: "b", count: 40)
        let head = [h, "", "Ann", "a@e", "1700000000", "", "Move it", ""].joined(separator: GitParse.us)
        let renamed = FileLogParse.revision(head + "\0\nR087\0a/old.txt\0b/new.txt\0", fallbackPath: "b/new.txt")
        XCTAssertEqual(renamed?.change, .renamed); XCTAssertEqual(renamed?.oldPath, "a/old.txt"); XCTAssertEqual(renamed?.path, "b/new.txt")
        let merge = FileLogParse.revision(head + "\0", fallbackPath: "b/new.txt")
        XCTAssertEqual(merge?.path, "b/new.txt"); XCTAssertNil(merge?.oldPath)
        XCTAssertNil(FileLogParse.revision("", fallbackPath: "x"))
    }
}
