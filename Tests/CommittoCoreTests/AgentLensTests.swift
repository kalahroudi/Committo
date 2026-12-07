import XCTest
@testable import CommittoCore

/// The Lens scan is batched: its git process count must not grow with the number of branches.
final class AgentLensTests: XCTestCase {
    var dir: URL!
    var repo: GitRepository { GitRepository(url: dir) }
    let env = ["GIT_AUTHOR_NAME": "T", "GIT_AUTHOR_EMAIL": "t@example.com", "GIT_COMMITTER_NAME": "T", "GIT_COMMITTER_EMAIL": "t@example.com",
               "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null"]

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("committo-lens-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try await git(["init", "-q", "-b", "main"])
        try await commit("base.txt", "base\n", "base")
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: dir) }

    @discardableResult func git(_ a: [String], cwd: URL? = nil) async throws -> String { try await Shell.check("git", a, cwd: cwd ?? dir, env: env) }
    func commit(_ file: String, _ content: String, _ msg: String, cwd: URL? = nil) async throws {
        try content.write(to: (cwd ?? dir).appendingPathComponent(file), atomically: true, encoding: .utf8)
        try await git(["add", file], cwd: cwd); try await git(["commit", "-q", "-m", msg], cwd: cwd)
    }

    func testManyBranchesScanWithAFixedNumberOfGitCalls() async throws {
        // 60 branches built with plumbing-free porcelain: each adds `n` files of 2 lines on top of main.
        let count = 60
        for i in 0..<count {
            try await git(["checkout", "-q", "-b", i.isMultiple(of: 3) ? "claude/task-\(i)" : "feature-\(i)", "main"])
            for f in 0...(i % 3) { try await commit("f\(i)-\(f).txt", "a\nb\n", "work \(i).\(f)") }
        }
        try await git(["checkout", "-q", "main"])
        try await commit("main2.txt", "x\n", "main moves on")       // base advances; merge bases stay the fork point
        // One branch merges main back in, which needs the per-branch merge-base fallback.
        try await git(["checkout", "-q", "feature-1"]); try await git(["merge", "-q", "--no-edit", "main"]); try await git(["checkout", "-q", "main"])
        // A worktree on one branch with a dirty file.
        let wt = dir.appendingPathComponent("../\(dir.lastPathComponent)-wt").standardizedFileURL
        try await git(["worktree", "add", "-q", wt.path, "feature-2"])
        defer { try? FileManager.default.removeItem(at: wt) }
        try "dirty\n".write(to: wt.appendingPathComponent("dirty.txt"), atomically: true, encoding: .utf8)

        let before = ProcessSupervisor.shared.launchedCount
        let items = await AgentLens.scan(repo, base: "main", limit: 100)
        let calls = ProcessSupervisor.shared.launchedCount - before

        XCTAssertEqual(items.count, count)
        XCTAssertLessThanOrEqual(calls, 10, "scan must batch git calls (got \(calls) for \(count) branches)")
        for i in 0..<count {
            let name = i.isMultiple(of: 3) ? "claude/task-\(i)" : "feature-\(i)"
            guard let it = items.first(where: { $0.branch == name }) else { return XCTFail("missing \(name)") }
            let n = i % 3 + 1
            XCTAssertEqual(it.commits.count, n + (i == 1 ? 1 : 0), name)   // feature-1 also has its merge commit
            XCTAssertEqual(it.filesChanged, n, name)
            XCTAssertEqual(it.additions, n * 2, name)
            XCTAssertEqual(it.deletions, 0, name)
            XCTAssertEqual(it.agent, i.isMultiple(of: 3) ? .claude : .human, name)
        }
        let f2 = try XCTUnwrap(items.first { $0.branch == "feature-2" })
        XCTAssertEqual(f2.dirtyFiles, 1)
        XCTAssertNotNil(f2.worktree)
    }

    func testMatchesPerBranchGitForEachBranch() async throws {
        try await git(["checkout", "-q", "-b", "codex/a"]); try await commit("a.txt", "1\n2\n3\n", "a")
        try await git(["checkout", "-q", "-b", "codex/b"]); try await commit("a.txt", "1\n", "shrink")
        try await git(["checkout", "-q", "main"])
        let items = await AgentLens.scan(repo, base: "main")
        for it in items {
            let commits = try await git(["rev-list", "--count", "main..\(it.branch)"]).trimmingCharacters(in: .whitespacesAndNewlines)
            XCTAssertEqual(it.commits.count, Int(commits))
            let stat = try await git(["diff", "--numstat", "main...\(it.branch)"])
            let rows = stat.split(separator: "\n").map { $0.split(separator: "\t") }
            XCTAssertEqual(it.filesChanged, rows.count)
            XCTAssertEqual(it.additions, rows.reduce(0) { $0 + (Int($1[0]) ?? 0) })
            XCTAssertEqual(it.deletions, rows.reduce(0) { $0 + (Int($1[1]) ?? 0) })
        }
        XCTAssertEqual(Set(items.map(\.branch)), ["codex/a", "codex/b"])
    }

    func testBoundedMapKeepsOrderAndCapsConcurrency() async {
        let inFlight = Locked((now: 0, peak: 0))
        let out = await AgentLens.boundedMap(Array(0..<40), limit: 3) { i -> Int in
            inFlight.withLock { $0.now += 1; $0.peak = max($0.peak, $0.now) }
            try? await Task.sleep(nanoseconds: 2_000_000)
            inFlight.withLock { $0.now -= 1 }
            return i * 2
        }
        XCTAssertEqual(out, (0..<40).map { $0 * 2 })
        XCTAssertLessThanOrEqual(inFlight.value.peak, 3)
    }
}
