import XCTest
@testable import CommittoCore

/// git-flow start / finish / undo without the git-flow tool, and external diff tool files and launching.
final class GitFlowDiffToolTests: XCTestCase {
    var root: URL!, dir: URL!
    var saved: [String: String?] = [:]
    var repo: GitRepository { GitRepository(url: dir) }
    var env: [String: String] {
        ["HOME": root.path, "GIT_CONFIG_GLOBAL": root.appendingPathComponent("gitconfig").path, "GIT_CONFIG_NOSYSTEM": "1",
         "GIT_AUTHOR_NAME": "T", "GIT_AUTHOR_EMAIL": "t@example.com", "GIT_COMMITTER_NAME": "T", "GIT_COMMITTER_EMAIL": "t@example.com"]
    }

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("committo-flow-\(UUID().uuidString)")
        dir = root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for (k, v) in env { saved.updateValue(getenv(k).map { String(cString: $0) }, forKey: k); setenv(k, v, 1) }
        try await g(["init", "-q", "-b", "main"])
        try await commit("a.txt", "one\ntwo\nthree\n", "A")
    }
    override func tearDown() async throws {
        for (k, v) in saved { if let v { setenv(k, v, 1) } else { unsetenv(k) } }
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    @discardableResult func g(_ a: [String]) async throws -> String { try await Shell.check("git", a, cwd: dir, env: env) }
    func commit(_ f: String, _ c: String, _ m: String) async throws {
        try c.write(to: dir.appendingPathComponent(f), atomically: true, encoding: .utf8)
        try await g(["add", "-A"]); try await g(["commit", "-q", "-m", m])
    }
    func rev(_ r: String) async throws -> String { try await g(["rev-parse", r]).trimmingCharacters(in: .whitespacesAndNewlines) }
    func current() async throws -> String { try await g(["branch", "--show-current"]).trimmingCharacters(in: .whitespacesAndNewlines) }
    func exists(_ b: String) async -> Bool { await repo.branchExists(b) }

    // MARK: git-flow

    func testInitWritesGitFlowKeysAndCreatesDevelop() async throws {
        let none = await repo.gitFlowConfig()
        XCTAssertNil(none)
        do { try await repo.startGitFlow(.feature, name: "x"); XCTFail() } catch let e as GitFlowError { XCTAssertEqual(e, .notInitialized) }
        var c = GitFlowConfig(); c.feature = "feat/"
        try await repo.initGitFlow(c)
        let read = await repo.gitFlowConfig()
        XCTAssertEqual(read, c)
        let raw = try await g(["config", "--get", "gitflow.prefix.feature"])
        XCTAssertEqual(raw.trimmingCharacters(in: .whitespacesAndNewlines), "feat/", "the keys git-flow (AVH) uses")
        let hasDevelop = await exists("develop")
        XCTAssertTrue(hasDevelop)
        XCTAssertEqual(c.classify("feat/login").map { "\($0.0.rawValue) \($0.1)" }, "feature login")
        XCTAssertEqual(c.classify("release/2.0").map { "\($0.0.rawValue) \($0.1)" }, "release 2.0")
        XCTAssertNil(c.classify("main")); XCTAssertNil(c.classify("feat/"))
        var bad = c; bad.develop = "dev..elop"
        do { try await repo.initGitFlow(bad); XCTFail() } catch let e as GitFlowError { XCTAssertEqual(e, .badName("dev..elop")) }
        do { try await repo.startGitFlow(.feature, name: "a b"); XCTFail() } catch let e as GitFlowError { XCTAssertEqual(e, .badName("feat/a b")) }
    }

    func testFeatureStartFinishAndUndo() async throws {
        try await repo.initGitFlow(GitFlowConfig())
        try await repo.startGitFlow(.feature, name: "login")
        let onFeature = try await current()
        XCTAssertEqual(onFeature, "feature/login")
        try await commit("login.txt", "form\n", "Login form")
        let featureTip = try await rev("HEAD"), developBefore = try await rev("develop")

        let plan = try await repo.gitFlowFinishPlan("feature/login")
        XCTAssertEqual(plan.map(\.action), [.merge(source: "feature/login", into: "develop"), .deleteBranch("feature/login"), .switchTo("develop")])

        let record = try await repo.finishGitFlow("feature/login")
        let onDevelop = try await current()
        XCTAssertEqual(onDevelop, "develop")
        let parents = try await g(["log", "-1", "--format=%P", "develop"]).split(separator: " ").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        XCTAssertEqual(parents, [developBefore, featureTip], "a merge commit even though it could fast-forward")
        let featureGone = await exists("feature/login")
        XCTAssertFalse(featureGone)
        let mainTip = try await rev("main")
        XCTAssertEqual(mainTip, developBefore, "features don't touch main")

        try await repo.undoGitFlowFinish(record)
        let restored = try await rev("develop"), back = try await rev("feature/login")
        XCTAssertEqual(restored, developBefore); XCTAssertEqual(back, featureTip)
        let onFeatureAgain = try await current()
        XCTAssertEqual(onFeatureAgain, "feature/login")
    }

    func testReleaseFinishTagsMainAndMergesBackAndUndoRemovesTheTag() async throws {
        try await repo.initGitFlow(GitFlowConfig())
        try await repo.startGitFlow(.release, name: "1.0")
        try await commit("VERSION", "1.0\n", "Bump to 1.0")
        let record = try await repo.finishGitFlow("release/1.0", tagMessage: "First release")
        XCTAssertEqual(record.tag, "v1.0")
        let tagged = try await rev("v1.0^{commit}"), mainTip = try await rev("main")
        XCTAssertEqual(tagged, mainTip)
        let kind = try await g(["cat-file", "-t", "v1.0"]).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(kind, "tag", "annotated")
        let msg = try await g(["tag", "-l", "--format=%(contents)", "v1.0"]).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(msg, "First release")
        let developHas = try await g(["show", "develop:VERSION"])
        XCTAssertEqual(developHas, "1.0\n")

        do { try await repo.startGitFlow(.hotfix, name: "1.0"); XCTFail() } catch let e as GitFlowError { XCTAssertEqual(e, .tagExists("v1.0")) }

        // Something new on develop: undo must not throw it away.
        try await g(["switch", "-q", "develop"]); try await commit("later.txt", "x\n", "Later")
        do { try await repo.undoGitFlowFinish(record); XCTFail() } catch let e as GitFlowError { XCTAssertEqual(e, .moved("develop")) }
        try await g(["reset", "-q", "--hard", "HEAD~1"])
        try await repo.undoGitFlowFinish(record)
        let tags = try await g(["tag", "-l"])
        XCTAssertTrue(tags.isEmpty)
        let releaseBack = await exists("release/1.0")
        XCTAssertTrue(releaseBack)
    }

    func testFinishRefusesConflictsAndDirtyTreesWithoutChangingAnything() async throws {
        try await repo.initGitFlow(GitFlowConfig())
        try await repo.startGitFlow(.feature, name: "edit")
        try await commit("a.txt", "one\nTWO feature\nthree\n", "feature edit")
        try await g(["switch", "-q", "develop"])
        try await commit("a.txt", "one\nTWO develop\nthree\n", "develop edit")
        try await g(["switch", "-q", "feature/edit"])
        let developTip = try await rev("develop"), featureTip = try await rev("feature/edit")

        do { _ = try await repo.finishGitFlow("feature/edit"); XCTFail("conflict") }
        catch let e as GitFlowError { XCTAssertEqual(e, .wouldConflict(source: "feature/edit", into: "develop", files: ["a.txt"])) }
        let d = try await rev("develop"), f = try await rev("feature/edit"), b = try await current()
        XCTAssertEqual(d, developTip); XCTAssertEqual(f, featureTip); XCTAssertEqual(b, "feature/edit")
        let op = await repo.operationInProgress()
        XCTAssertNil(op)

        try "dirty".write(to: dir.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        do { _ = try await repo.finishGitFlow("feature/edit"); XCTFail() } catch let e as GitFlowError { XCTAssertEqual(e, .uncommittedChanges) }
        do { _ = try await repo.finishGitFlow("main"); XCTFail() } catch let e as GitFlowError { XCTAssertEqual(e, .notAFlowBranch("main")) }
    }

    // MARK: External diff tool

    func testDiffToolFilesAndLaunchPassPathsSafely() async throws {
        try await commit("a.txt", "one\nTWO\nthree\n", "B")
        let h = try await rev("HEAD"), parent = try await rev("HEAD~1")
        let diffs = try await repo.diff(base: parent, head: h)
        let d = try XCTUnwrap(diffs.first { $0.path == "a.txt" })
        let (old, new) = try await repo.diffToolFiles(d, in: .commit(h, parent: parent), root: root)
        XCTAssertEqual(try String(contentsOf: old, encoding: .utf8), "one\ntwo\nthree\n")
        XCTAssertEqual(try String(contentsOf: new, encoding: .utf8), "one\nTWO\nthree\n")
        XCTAssertEqual(old.lastPathComponent, "a.txt", "named after the file so tools pick the right syntax")
        // Check the mode bits: root (Linux CI containers) can write any file, so isWritableFile says nothing there.
        let mode = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: old.path)[.posixPermissions] as? Int)
        XCTAssertEqual(mode & 0o222, 0, "the old side is read-only")

        // A custom template gets the paths as variables; spaces and quotes in names are safe.
        let out = root.appendingPathComponent("out dir")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let tool = DiffTool.custom(#"cat "$LOCAL" > "$OUT/l"; cat "$REMOTE" > "$OUT/r"; printf %s "$MERGED" > "$OUT/m""#)
        XCTAssertEqual(tool.templateProblems, [])
        XCTAssertFalse(DiffTool.custom("mytool").templateProblems.isEmpty)
        setenv("OUT", out.path, 1); defer { unsetenv("OUT") }
        let weird = root.appendingPathComponent("it's \"odd\".txt")
        try "x\n".write(to: weird, atomically: true, encoding: .utf8)
        let p = try tool.launch(local: weird, remote: new, merged: "dir/it's.txt")
        p.waitUntilExit()
        XCTAssertEqual(try String(contentsOf: out.appendingPathComponent("l"), encoding: .utf8), "x\n")
        XCTAssertEqual(try String(contentsOf: out.appendingPathComponent("r"), encoding: .utf8), "one\nTWO\nthree\n")
        XCTAssertEqual(try String(contentsOf: out.appendingPathComponent("m"), encoding: .utf8), "dir/it's.txt")

        // Unstaged: the right side is the real file; a new file's left side is empty.
        try "draft\n".write(to: dir.appendingPathComponent("new.txt"), atomically: true, encoding: .utf8)
        try await g(["add", "-N", "new.txt"])
        let unstaged = try await repo.diff(staged: false)
        let nf = try XCTUnwrap(unstaged.first { $0.path == "new.txt" })
        let q = try await repo.openInDiffTool(nf, in: .unstaged, tool: tool)
        q.waitUntilExit()
        XCTAssertEqual(try String(contentsOf: out.appendingPathComponent("l"), encoding: .utf8), "")
        XCTAssertEqual(try String(contentsOf: out.appendingPathComponent("r"), encoding: .utf8), "draft\n")
        XCTAssertFalse(DiffTool.presets.isEmpty)
        XCTAssertTrue(DiffTool.presets.allSatisfy { $0.template.contains("$LOCAL") && $0.template.contains("$REMOTE") })
    }
}
