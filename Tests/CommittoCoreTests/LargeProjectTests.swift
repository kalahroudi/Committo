import XCTest
@testable import CommittoCore

/// Engine (Rust worker and its Foundation fallback), capped status, project setup, and the
/// merge / cherry-pick in-progress flow.
final class LargeProjectTests: XCTestCase {
    var dir: URL!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("committo-lp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: dir) }

    func write(_ path: String, _ s: String = "x\n") throws {
        let f = dir.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
        try s.write(to: f, atomically: true, encoding: .utf8)
    }
    func git(_ args: String...) async throws { _ = try await Shell.check("git", args, cwd: dir) }
    func configure() async throws {
        for (k, v) in [("user.name", "Test"), ("user.email", "t@example.com"), ("commit.gpgsign", "false")] { try await git("config", k, v) }
    }
    func makeProject(files: Int) throws {
        try write("package.json", "{}")
        try write("node_modules/dep/index.js")
        for i in 0..<files { try write("src/f\(i).txt", "\(i)\n") }
    }

    func report(_ stream: AsyncThrowingStream<ScanEvent, Error>) async throws -> ScanReport {
        for try await e in stream { if case .done(let r) = e { return r } }
        throw EngineError(message: "no report")
    }
    func stageAll(_ stream: AsyncThrowingStream<StageEvent, Error>) async throws -> [StageEvent] {
        var out: [StageEvent] = []; for try await e in stream { out.append(e) }; return out
    }

    func testScanSkipsHeavyFoldersAndSuggestsThem() async throws {
        try makeProject(files: 30)
        for r in [try await report(Engine.scan(dir)), try await report(Engine.fallbackScan(dir, largeFileMB: 50))] {
            XCTAssertEqual(r.files, 31, "30 sources + package.json; node_modules is skipped")
            XCTAssertTrue(r.suggestedIgnores.contains { $0.pattern == "node_modules/" })
            XCTAssertFalse(r.isRepo)
        }
    }

    func testEngineStagesEverythingWithProgress() async throws {
        try XCTSkipUnless(Engine.isAvailable, "committo-engine not built (cargo build --release in engine/)")
        try await git("init", "-q", "-b", "main")
        try makeProject(files: 3000)
        let repo = GitRepository(url: dir)
        try repo.appendIgnores(["node_modules/"])
        let events = try await stageAll(Engine.stage(repo))
        XCTAssertEqual(events.first, .listing)
        XCTAssertTrue(events.contains(.started(total: 3002)), "\(events.prefix(3))")
        XCTAssertEqual(events.last, .done(staged: 3002))
        let st = try await repo.status()
        XCTAssertEqual(st.stagedTotal, 3002)
        XCTAssertEqual(st.unstagedTotal, 0)
    }

    func testFallbackStageMatchesGitAdd() async throws {
        try await git("init", "-q", "-b", "main")
        try makeProject(files: 5)
        let repo = GitRepository(url: dir)
        _ = try await stageAll(Engine.fallbackStage(repo, paths: ["src/f1.txt"]))
        var st = try await repo.status()
        XCTAssertEqual(st.stagedTotal, 1)
        _ = try await stageAll(Engine.fallbackStage(repo, paths: nil))
        st = try await repo.status()
        XCTAssertEqual(st.unstagedTotal, 0)
    }

    func testStatusKeepsTotalsButCapsRows() async throws {
        try await git("init", "-q", "-b", "main")
        for i in 0..<40 { try write("f\(i)") }
        let st = try await GitRepository(url: dir).status(maxEntries: 10)
        XCTAssertEqual(st.changes.count, 10)
        XCTAssertEqual(st.totalCount, 40)
        XCTAssertTrue(st.isTruncated)
        XCTAssertFalse(st.isClean)
    }

    func testPrepareProjectWritesIgnoresOnceAndOptimizes() async throws {
        try makeProject(files: 2)
        var plan = ProjectSetupPlan(); plan.ignore = ["node_modules/", ".DS_Store"]; plan.optimize = true
        let repo = try await GitRepository.prepareProject(at: dir, plan: plan)
        _ = try await GitRepository.prepareProject(at: dir, plan: plan)
        let ignore = try String(contentsOf: dir.appendingPathComponent(".gitignore"), encoding: .utf8)
        XCTAssertEqual(ignore, "node_modules/\n.DS_Store\n")
        let optimized = await repo.isOptimizedForLargeRepo()
        let hasCommits = await repo.hasCommits()
        XCTAssertTrue(optimized)
        XCTAssertFalse(hasCommits)
    }

    /// With git-lfs: patterns land in .gitattributes. Without it: a clear refusal instead of committing large files whole.
    func testPrepareProjectTracksLFSPatternsOrRefusesClearly() async throws {
        try makeProject(files: 1)
        var plan = ProjectSetupPlan(); plan.lfsTrack = ["*.psd"]
        if Shell.which("git-lfs") != nil {
            _ = try await GitRepository.prepareProject(at: dir, plan: plan)
            let attrs = try String(contentsOf: dir.appendingPathComponent(".gitattributes"), encoding: .utf8)
            XCTAssertTrue(attrs.contains("*.psd filter=lfs"), attrs)
        } else {
            do { _ = try await GitRepository.prepareProject(at: dir, plan: plan); XCTFail("must refuse without git-lfs") }
            catch let e as EngineError { XCTAssertTrue(e.message.contains("Git LFS is not installed"), e.message) }
        }
    }

    func testMergeConflictResolveAndContinue() async throws {
        try await git("init", "-q", "-b", "main"); try await configure()
        let repo = GitRepository(url: dir)
        try write("a.txt", "base\n"); try write("b.txt", "base\n"); try await repo.stageAll(); try await repo.commit("base")
        try await repo.createBranch("feature")
        try write("a.txt", "theirs\n"); try write("b.txt", "theirs\n"); try await repo.stageAll(); try await repo.commit("feature")
        try await repo.checkout("main")
        try write("a.txt", "ours\n"); try write("b.txt", "ours\n"); try await repo.stageAll(); try await repo.commit("main")

        do { try await repo.merge("feature"); XCTFail("expected a conflict") } catch {}
        let op = await repo.operationInProgress()
        XCTAssertEqual(op, .merge)
        var st = try await repo.status()
        XCTAssertEqual(st.conflictedTotal, 2)

        try await repo.resolve("a.txt", using: .theirs)
        do { try await repo.markResolved("b.txt"); XCTFail("markers still present") } catch {}
        try write("b.txt", "hand merged\n")
        try await repo.markResolved("b.txt")
        try await repo.continueOperation(.merge)

        let after = await repo.operationInProgress()
        XCTAssertNil(after)
        st = try await repo.status()
        XCTAssertTrue(st.isClean)
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("a.txt"), encoding: .utf8), "theirs\n")
    }

    func testCherryPickConflictAbortRestores() async throws {
        try await git("init", "-q", "-b", "main"); try await configure()
        let repo = GitRepository(url: dir)
        try write("a.txt", "base\n"); try await repo.stageAll(); try await repo.commit("base")
        try await repo.createBranch("feature")
        try write("a.txt", "feature\n"); try await repo.stageAll(); try await repo.commit("feature change")
        let pick = try await Shell.check("git", ["rev-parse", "HEAD"], cwd: dir).trimmingCharacters(in: .whitespacesAndNewlines)
        try await repo.checkout("main")
        try write("a.txt", "main\n"); try await repo.stageAll(); try await repo.commit("main change")

        do { try await repo.cherryPick(pick); XCTFail("expected a conflict") } catch {}
        let op = await repo.operationInProgress()
        XCTAssertEqual(op, .cherryPick)
        try await repo.abortOperation(.cherryPick)
        let after = await repo.operationInProgress()
        XCTAssertNil(after)
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("a.txt"), encoding: .utf8), "main\n")
    }

    func testConflictMarkerDetection() {
        XCTAssertTrue(GitRepository.hasConflictMarkers("a\n<<<<<<< HEAD\nx\n=======\ny\n>>>>>>> b\n"))
        XCTAssertFalse(GitRepository.hasConflictMarkers("<<<<<<< only an opener\n"))
        XCTAssertFalse(GitRepository.hasConflictMarkers("plain\n"))
    }
}
