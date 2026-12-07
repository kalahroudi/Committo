import XCTest
@testable import CommittoCore

final class HistoryLayoutTests: XCTestCase {
    /// A deterministic history with long-lived branches, merges and octopus merges, newest first.
    static func syntheticHistory(_ n: Int) -> [Commit] {
        var rng = SplitMix(seed: 42)
        var commits: [Commit] = []
        // Build oldest first: each commit picks parents among recent ones, then reverse (a valid topo order).
        for i in 0..<n {
            var parents: [String] = []
            if i > 0 {
                parents.append("c\(i - 1 - Int(rng.next() % UInt64(min(i, 6))))")
                if i > 3, rng.next() % 5 == 0 { parents.append("c\(i - 2 - Int(rng.next() % UInt64(min(i - 2, 30))))") }
                if i > 10, rng.next() % 40 == 0 { parents.append("c\(i - 3 - Int(rng.next() % 8))") }
            }
            commits.append(Commit(hash: "c\(i)", parents: parents.enumerated().filter { !parents[..<$0.offset].contains($0.element) }.map(\.element), author: "a", email: "a@x",
                                  date: Date(timeIntervalSince1970: TimeInterval(i)), refs: [], subject: "s\(i)", coAuthors: []))
        }
        return commits.reversed()
    }

    func testPagedLayoutEqualsWholeLayout() {
        let all = Self.syntheticHistory(2_000)
        let whole = CommitGraph.layout(all)
        XCTAssertGreaterThan(whole.map(\.laneCount).max() ?? 0, 2, "fixture should branch")
        for pageSize in [1, 7, 400, 1_999] {
            var layout = CommitGraph.Layout()
            var paged: [GraphRow] = []
            var i = 0
            while i < all.count {
                let page = Array(all[i..<min(i + pageSize, all.count)])
                paged += layout.append(page)
                // Page k's rows equal the same rows of the whole layout.
                XCTAssertEqual(Array(paged[i...]), Array(whole[i..<i + page.count]), "page at \(i), size \(pageSize)")
                i += pageSize
            }
            XCTAssertEqual(paged, whole)
            XCTAssertEqual(layout.rowCount, all.count)
        }
    }

    func testPagerSkipsCommitsAlreadyShownAndFlattensFilteredLists() {
        let all = Self.syntheticHistory(30)
        var pager = HistoryPager(filter: HistoryFilter())
        var rows = pager.append(HistoryPage(commits: Array(all[0..<20]), nextSkip: 20, isEnd: false))
        // History moved: the next page overlaps by two commits.
        rows += pager.append(HistoryPage(commits: Array(all[18..<30]), nextSkip: 32, isEnd: true))
        XCTAssertEqual(rows, CommitGraph.layout(all))
        XCTAssertTrue(pager.isEnd)
        XCTAssertEqual(pager.nextSkip, 32)

        var filtered = HistoryPager(filter: HistoryFilter(author: "a"))
        let flat = filtered.append(HistoryPage(commits: Array(all[0..<5]), nextSkip: 5, isEnd: true))
        XCTAssertEqual(flat.map(\.nodeLane), [0, 0, 0, 0, 0])
        XCTAssertTrue(flat.allSatisfy { $0.before.isEmpty && $0.after.isEmpty })
    }

    func testFilterFlags() {
        XCTAssertTrue(HistoryFilter().showsGraph)
        XCTAssertTrue(HistoryFilter(scope: .ref("main"), search: "  ").showsGraph)
        XCTAssertFalse(HistoryFilter(path: "src").showsGraph)
        XCTAssertEqual(HistoryFilter(search: "AbC1234").hashCandidate, "abc1234")
        XCTAssertNil(HistoryFilter(search: "fix bug").hashCandidate)
        XCTAssertNil(HistoryFilter(search: "abc").hashCandidate)
    }
}

struct SplitMix {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}

final class HistoryFilterTests: XCTestCase {
    var dir: URL!
    var repo: GitRepository!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("committo-history-\(UUID().uuidString)")
        try await GitRepository.initialize(at: dir)
        repo = GitRepository(url: dir)
        for (k, v) in [("user.name", "Ann"), ("user.email", "ann@example.com"), ("commit.gpgsign", "false")] {
            _ = try await Shell.check("git", ["config", k, v], cwd: dir)
        }
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: dir) }

    func commit(_ file: String, _ msg: String, author: String? = nil) async throws {
        let f = dir.appendingPathComponent(file)
        try FileManager.default.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (msg + "\n").write(to: f, atomically: true, encoding: .utf8)
        _ = try await Shell.check("git", ["add", "-A"], cwd: dir)
        var args = ["commit", "-q", "-m", msg]
        if let author { args += ["--author", author] }
        _ = try await Shell.check("git", args, cwd: dir)
    }

    /// main: 12 commits; feature (from main~6): 8 commits with Bob as author; then merged.
    func makeHistory() async throws {
        for i in 0..<6 { try await commit("a.txt", "main \(i)") }
        _ = try await Shell.check("git", ["checkout", "-q", "-b", "feature"], cwd: dir)
        for i in 0..<8 { try await commit("src/f\(i).txt", "feature \(i)", author: "Bob <bob@example.com>") }
        _ = try await Shell.check("git", ["checkout", "-q", "main"], cwd: dir)
        for i in 6..<12 { try await commit("a.txt", "main \(i)") }
        _ = try await Shell.check("git", ["merge", "-q", "--no-ff", "feature", "-m", "Merge feature"], cwd: dir)
        _ = try await Shell.check("git", ["checkout", "-q", "-b", "side", "HEAD~3"], cwd: dir)
        try await commit("side.txt", "side work")
        _ = try await Shell.check("git", ["checkout", "-q", "main"], cwd: dir)
    }

    func testPagesMatchOneLongLogAndLayout() async throws {
        try await makeHistory()
        let whole = try await repo.log(limit: 1_000)
        XCTAssertEqual(whole.count, 22)
        var pager = HistoryPager(filter: HistoryFilter())
        var rows: [GraphRow] = []
        while !pager.isEnd {
            rows += pager.append(try await repo.history(pager.filter, skip: pager.nextSkip, limit: 5))
        }
        XCTAssertEqual(rows.map(\.commit.hash), whole.map(\.hash))
        XCTAssertEqual(rows, CommitGraph.layout(whole))
    }

    func testScopeFilters() async throws {
        try await makeHistory()
        let all = try await repo.history(HistoryFilter(scope: .all), limit: 100)
        let current = try await repo.history(HistoryFilter(scope: .current), limit: 100)
        let side = try await repo.history(HistoryFilter(scope: .ref("side")), limit: 100)
        let feature = try await repo.history(HistoryFilter(scope: .ref("feature")), limit: 100)
        XCTAssertEqual(all.commits.count, 22)
        XCTAssertEqual(current.commits.count, 21)
        XCTAssertFalse(current.commits.contains { $0.subject == "side work" })
        XCTAssertEqual(side.commits.first?.subject, "side work")
        XCTAssertEqual(feature.commits.count, 14)
        XCTAssertTrue(all.isEnd)
    }

    func testAuthorPathAndMessageFilters() async throws {
        try await makeHistory()
        let bob = try await repo.history(HistoryFilter(author: "BOB"), limit: 100)
        XCTAssertEqual(bob.commits.count, 8)
        XCTAssertTrue(bob.commits.allSatisfy { $0.author == "Bob" })

        let folder = try await repo.history(HistoryFilter(path: "src"), limit: 100)
        XCTAssertEqual(folder.commits.count, 8)
        let file = try await repo.history(HistoryFilter(path: "src/f3.txt"), limit: 100)
        XCTAssertEqual(file.commits.map(\.subject), ["feature 3"])

        let msg = try await repo.history(HistoryFilter(search: "FEATURE 1"), limit: 100)
        XCTAssertEqual(msg.commits.map(\.subject), ["feature 1"])

        // Filters page too.
        let p1 = try await repo.history(HistoryFilter(author: "bob"), limit: 3)
        let p2 = try await repo.history(HistoryFilter(author: "bob"), skip: p1.nextSkip, limit: 3)
        XCTAssertFalse(p1.isEnd)
        XCTAssertEqual(Set(p1.commits.map(\.hash)).intersection(p2.commits.map(\.hash)).count, 0)
        XCTAssertEqual(p2.nextSkip, 6)

        // Combined filters narrow each other.
        let both = try await repo.history(HistoryFilter(scope: .ref("feature"), search: "feature", author: "ann"), limit: 100)
        XCTAssertTrue(both.commits.isEmpty)
    }

    func testHashSearchFindsTheCommit() async throws {
        try await makeHistory()
        let target = try await repo.log(limit: 100).first { $0.subject == "main 2" }!
        let page = try await repo.history(HistoryFilter(search: String(target.hash.prefix(8))), limit: 100)
        XCTAssertEqual(page.commits.first?.hash, target.hash)
        // The hash match is extra: it does not shift paging of message matches.
        XCTAssertEqual(page.nextSkip, page.commits.count - 1)
        let none = try await repo.history(HistoryFilter(search: "deadbeef"), limit: 100)
        XCTAssertTrue(none.commits.isEmpty)
    }
}
