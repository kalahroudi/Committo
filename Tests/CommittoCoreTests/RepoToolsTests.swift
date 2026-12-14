import XCTest
@testable import CommittoCore

/// Hunk stash, orphan branch, aliases, submodule add/remove/follow, LFS prune, maintenance, sparse checkout.
/// Real git in a temp HOME with an isolated global config. LFS tests that need git-lfs skip when it isn't installed.
final class RepoToolsTests: XCTestCase {
    var root: URL!
    var saved: [String: String?] = [:]
    var main: URL { root.appendingPathComponent("main") }
    var repo: GitRepository { GitRepository(url: main) }
    var env: [String: String] {
        ["HOME": root.path, "GIT_CONFIG_GLOBAL": root.appendingPathComponent("gitconfig").path, "GIT_CONFIG_NOSYSTEM": "1",
         "GIT_AUTHOR_NAME": "T", "GIT_AUTHOR_EMAIL": "t@example.com", "GIT_COMMITTER_NAME": "T", "GIT_COMMITTER_EMAIL": "t@example.com"]
    }

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("committo-tools-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for (k, v) in env { saved.updateValue(getenv(k).map { String(cString: $0) }, forKey: k); setenv(k, v, 1) }
        try "[protocol \"file\"]\n\tallow = always\n[init]\n\tdefaultBranch = main\n".write(to: root.appendingPathComponent("gitconfig"), atomically: true, encoding: .utf8)
    }
    override func tearDown() async throws {
        for (k, v) in saved { if let v { setenv(k, v, 1) } else { unsetenv(k) } }
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    @discardableResult func g(_ a: [String], in d: URL? = nil) async throws -> String { try await Shell.check("git", a, cwd: d ?? main, env: env) }
    func write(_ f: String, _ c: String, in d: URL? = nil) throws {
        let u = (d ?? main).appendingPathComponent(f)
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try c.write(to: u, atomically: true, encoding: .utf8)
    }
    func read(_ f: String, in d: URL? = nil) -> String { (try? String(contentsOf: (d ?? main).appendingPathComponent(f), encoding: .utf8)) ?? "<missing>" }
    @discardableResult func makeRepo(_ name: String, files: [String: String] = ["a.txt": "a\n"]) async throws -> URL {
        let d = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        try await g(["init", "-q", "-b", "main"], in: d)
        for (f, c) in files { try write(f, c, in: d) }
        try await g(["add", "-A"], in: d); try await g(["commit", "-q", "-m", "init"], in: d)
        return d
    }
    func rev(_ r: String, in d: URL? = nil) async throws -> String { try await g(["rev-parse", r], in: d).trimmingCharacters(in: .whitespacesAndNewlines) }

    // MARK: Stash hunks

    var tenLines: String { (1...30).map { "line \($0)" }.joined(separator: "\n") + "\n" }
    func threeHunkEdit() -> String {
        var l = tenLines.split(separator: "\n").map(String.init)
        l[1] = "EDIT A"; l[14] = "EDIT B"; l[27] = "EDIT C"
        return l.joined(separator: "\n") + "\n"
    }

    func testStashOneHunkLeavesTheOthersAndApplyingBringsItBack() async throws {
        try await makeRepo("main", files: ["f.txt": tenLines])
        try write("f.txt", threeHunkEdit())
        let file = try await repo.diff(path: "f.txt").first!
        XCTAssertEqual(file.hunks.count, 3)

        let s = try await repo.stashHunks([StashHunkSelection(file: file, hunk: file.hunks[1])], message: "just B")
        XCTAssertEqual(s.message, "just B")
        let now = read("f.txt")
        XCTAssertTrue(now.contains("EDIT A") && now.contains("EDIT C"))
        XCTAssertFalse(now.contains("EDIT B"), "the stashed hunk left the working copy")
        XCTAssertTrue(now.contains("line 15"))

        let list = try await repo.stashes()
        XCTAssertEqual(list.count, 1)
        XCTAssertEqual(list[0].message, "just B")
        let shown = try await repo.stashShow(list[0].hash)
        XCTAssertEqual(shown.first?.hunks.count, 1, "the stash holds exactly the chosen hunk")
        XCTAssertTrue(shown.first?.hunks.first?.lines.contains { $0.text == "EDIT B" } ?? false)

        // Back to the full edit when the stash is applied on a clean file (git won't merge into a file with other edits).
        try await g(["restore", "f.txt"])
        let r = try await repo.stashApply(list[0].hash)
        XCTAssertEqual(r, .clean)
        XCTAssertTrue(read("f.txt").contains("EDIT B"))
        XCTAssertFalse(read("f.txt").contains("EDIT A"), "only the stashed hunk comes back")
    }

    func testStashTwoHunksAndASingleLine() async throws {
        try await makeRepo("main", files: ["f.txt": tenLines])
        var l = tenLines.split(separator: "\n").map(String.init)
        l[1] = "EDIT A"; l[2] = "EDIT A2"; l[27] = "EDIT C"
        try write("f.txt", l.joined(separator: "\n") + "\n")
        let file = try await repo.diff(path: "f.txt").first!
        XCTAssertEqual(file.hunks.count, 2)
        // Only the first replaced line of hunk 0 (its removal and addition), plus all of hunk 1.
        let h0 = file.hunks[0]
        let changed = h0.lines.filter { $0.kind != .context }
        let first = Set(changed.filter { $0.text == "line 2" || $0.text == "EDIT A" }.map(\.id))
        XCTAssertEqual(first.count, 2)
        try await repo.stashHunks([StashHunkSelection(file: file, hunk: h0, lines: first), StashHunkSelection(file: file, hunk: file.hunks[1])])
        let now = read("f.txt")
        XCTAssertFalse(now.contains("EDIT A\n"), "chosen line left")
        XCTAssertTrue(now.contains("EDIT A2"), "unchosen line of the same hunk stays")
        XCTAssertFalse(now.contains("EDIT C"))
        let v1 = try await repo.stashes().count
        XCTAssertEqual(v1, 1)
    }

    func testStashHunksRefusesStagedFilesAndChangesNothing() async throws {
        try await makeRepo("main", files: ["f.txt": tenLines])
        try write("f.txt", threeHunkEdit())
        let file = try await repo.diff(path: "f.txt").first!
        try await g(["add", "f.txt"])
        try write("f.txt", threeHunkEdit() + "more\n")
        do { _ = try await repo.stashHunks([StashHunkSelection(file: file, hunk: file.hunks[0])]); XCTFail("expected refusal") }
        catch let e as RepoToolError { XCTAssertEqual(e, .stagedChanges(["f.txt"])) }
        let v2 = try await repo.stashes().count
        XCTAssertEqual(v2, 0)
        XCTAssertEqual(read("f.txt"), threeHunkEdit() + "more\n")
        do { _ = try await repo.stashHunks([]); XCTFail() } catch let e as RepoToolError { XCTAssertEqual(e, .nothingSelected) }
    }

    // MARK: Orphan branch

    func testOrphanKeepsFilesAsUntrackedAndStartsWithNoHistory() async throws {
        try await makeRepo("main")
        try await repo.createOrphanBranch("fresh")
        let v3 = try await g(["symbolic-ref", "--short", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(v3, "fresh")
        XCTAssertEqual(read("a.txt"), "a\n", "files stay in the folder")
        let v4 = try? await g(["rev-parse", "--verify", "-q", "HEAD"])
        XCTAssertNil(v4, "no commits yet")
        let status = try await g(["status", "--porcelain"])
        XCTAssertTrue(status.contains("?? a.txt"), "untracked now: \(status)")
        try await g(["add", "-A"]); try await g(["commit", "-q", "-m", "root"])
        let v5 = try await g(["rev-list", "--count", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(v5, "1")
        let v6 = try await g(["rev-list", "--count", "main"]).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(v6, "1", "main untouched")
    }

    func testOrphanRemovingFilesKeepsASnapshotAndLeavingRestores() async throws {
        try await makeRepo("main")
        try write("a.txt", "edited\n")
        let snap = try await repo.createOrphanBranch("clean", removeFiles: true)
        XCTAssertNotNil(snap)
        XCTAssertFalse(FileManager.default.fileExists(atPath: main.appendingPathComponent("a.txt").path))
        try await repo.leaveOrphan(backTo: "main", snapshot: snap)
        let v7 = try await repo.currentBranch()
        XCTAssertEqual(v7, "main")
        XCTAssertEqual(read("a.txt"), "edited\n", "uncommitted edit came back")
    }

    func testOrphanNameChecks() async throws {
        try await makeRepo("main")
        let a = await repo.newBranchProblem("main"), b = await repo.newBranchProblem("bad name"), c = await repo.newBranchProblem("")
        XCTAssertNotNil(a); XCTAssertNotNil(b); XCTAssertNotNil(c)
        do { try await repo.createOrphanBranch("main"); XCTFail() } catch is RepoToolError {}
        let ok = await repo.newBranchProblem("docs")
        XCTAssertNil(ok)
    }

    // MARK: Aliases

    func testAliasesSetListRemoveInGlobalAndLocalConfig() async throws {
        try await makeRepo("main")
        try await GitAliases.set("st", to: "status -sb", scope: .global)
        try await GitAliases.set("hello", to: "!echo hi", scope: .local, in: main)
        let global = await GitAliases.list(scope: .global)
        XCTAssertEqual(global, [GitAlias(name: "st", command: "status -sb")])
        let local = await GitAliases.list(scope: .local, in: main)
        XCTAssertEqual(local.first?.name, "hello"); XCTAssertTrue(local.first?.isShell ?? false)
        // git really runs it.
        let v8 = try await g(["st"]).contains("main")
        XCTAssertTrue(v8)
        try await GitAliases.remove("st", scope: .global)
        let after = await GitAliases.list(scope: .global)
        XCTAssertTrue(after.isEmpty)
    }

    func testAliasNameAndCommandValidation() async throws {
        let builtins = await GitAliases.builtinCommands()
        XCTAssertTrue(builtins.contains("status"))
        XCTAssertNotNil(GitAliases.problem(name: "status", command: "log", builtins: builtins))
        XCTAssertNotNil(GitAliases.problem(name: "", command: "log"))
        XCTAssertNotNil(GitAliases.problem(name: "a b", command: "log"))
        XCTAssertNotNil(GitAliases.problem(name: "a.b", command: "log"))
        XCTAssertNotNil(GitAliases.problem(name: "-x", command: "log"))
        XCTAssertNotNil(GitAliases.problem(name: "ok", command: "  "))
        XCTAssertNotNil(GitAliases.problem(name: "ok", command: "log\nrm"))
        XCTAssertNil(GitAliases.problem(name: "co-x_1", command: "checkout", builtins: builtins))
        do { try await GitAliases.set("status", to: "log", scope: .global); XCTFail() } catch is RepoToolError {}
    }

    // MARK: Submodules

    func testAddSubmoduleStagesItAndRemoveTakesItOutKeepingHistory() async throws {
        let lib = try await makeRepo("lib")
        try await makeRepo("main")
        try await repo.addSubmodule(url: lib.path, path: "vendor/lib")
        var list = try await repo.submoduleList()
        XCTAssertEqual(list.map(\.path), ["vendor/lib"])
        XCTAssertEqual(list.first?.state, .clean)
        let v9 = try await g(["status", "--porcelain"]).contains("A  vendor/lib")
        XCTAssertTrue(v9)
        try await g(["commit", "-q", "-m", "add lib"])

        let v10 = try await repo.submoduleRemovalRisk("vendor/lib")
        XCTAssertEqual(v10, [])
        try await repo.removeSubmodule("vendor/lib")
        list = try await repo.submoduleList()
        XCTAssertTrue(list.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: main.appendingPathComponent("vendor/lib").path))
        XCTAssertFalse(read(".gitmodules").contains("vendor/lib"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: main.appendingPathComponent(".git/modules/vendor/lib").path), "history kept")
        try await g(["commit", "-q", "-m", "drop lib"])
        let v11 = try await g(["status", "--porcelain"])
        XCTAssertEqual(v11, "")
    }

    func testRemoveSubmoduleRefusesWorkItWouldLoseUnlessForced() async throws {
        let lib = try await makeRepo("lib")
        try await makeRepo("main")
        try await repo.addSubmodule(url: "file://" + lib.path, path: "lib")
        try await g(["commit", "-q", "-m", "add"])
        try write("lib/new.txt", "x", in: main)
        try write("lib/a.txt", "changed\n", in: main)
        let risks = try await repo.submoduleRemovalRisk("lib")
        XCTAssertEqual(risks.count, 2, "\(risks)")
        do { try await repo.removeSubmodule("lib"); XCTFail("refused") } catch let e as RepoToolError { XCTAssertEqual(e, .submoduleHasChanges("lib")) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: main.appendingPathComponent("lib/new.txt").path))
        try await repo.removeSubmodule("lib", force: true)
        let v12 = try await repo.submoduleList().isEmpty
        XCTAssertTrue(v12)
        do { try await repo.removeSubmodule("nope"); XCTFail() } catch let e as RepoToolError { XCTAssertEqual(e, .notASubmodule("nope")) }
    }

    func testAddSubmoduleChecksThePathAndURL() async throws {
        try await makeRepo("main")
        let a = await repo.newSubmodulePathProblem(""), b = await repo.newSubmodulePathProblem("../x"), c = await repo.newSubmodulePathProblem("/abs"), d = await repo.newSubmodulePathProblem("a.txt")
        XCTAssertNotNil(a); XCTAssertNotNil(b); XCTAssertNotNil(c); XCTAssertNotNil(d)
        let ok = await repo.newSubmodulePathProblem("libs/x")
        XCTAssertNil(ok)
        do { try await repo.addSubmodule(url: " ", path: "x"); XCTFail() } catch is RepoToolError {}
        do { try await repo.addSubmodule(url: "-oops", path: "x"); XCTFail() } catch is RepoToolError {}
    }

    func testFollowSettingMakesSwitchMoveSubmodulesToTheRecordedCommit() async throws {
        let lib = try await makeRepo("lib")
        try await makeRepo("main")
        try await repo.addSubmodule(url: lib.path, path: "lib")
        try await g(["commit", "-q", "-m", "add lib"])
        let c1 = try await rev("HEAD", in: lib)
        // A feature branch records a newer submodule commit.
        try await g(["switch", "-q", "-c", "feature"])
        let sub = main.appendingPathComponent("lib")
        try write("b.txt", "b\n", in: sub); try await g(["add", "-A"], in: sub); try await g(["commit", "-q", "-m", "b"], in: sub)
        let c2 = try await rev("HEAD", in: sub)
        XCTAssertNotEqual(c1, c2)
        try await g(["add", "lib"]); try await g(["commit", "-q", "-m", "bump lib"])

        let before = await repo.submodulesFollow()
        XCTAssertFalse(before)
        try await repo.checkout("main")
        let stale = try await rev("HEAD", in: sub)
        XCTAssertEqual(stale, c2, "without the setting the submodule stays where it was")

        try await repo.setSubmodulesFollow(true)
        let on = await repo.submodulesFollow()
        XCTAssertTrue(on)
        try await repo.checkout("feature")
        try await repo.checkout("main")
        let followed = try await rev("HEAD", in: sub)
        XCTAssertEqual(followed, c1, "switching moved the submodule to main's recorded commit")
        try await repo.setSubmodulesFollow(false)
        let off = await repo.submodulesFollow()
        XCTAssertFalse(off)
    }

    // MARK: LFS prune

    func testPruneOutputParsing() {
        let dry = "prune: 7 local object(s), 4 retained\nprune: 3 file(s) would be pruned (12.5 MB)\n"
        let r = GitLFS.parsePrune(dry)
        XCTAssertEqual(r.localObjects, 7); XCTAssertEqual(r.retained, 4); XCTAssertEqual(r.prunable, 3)
        XCTAssertEqual(r.bytes, 12_500_000)
        XCTAssertTrue(r.summary.contains("3 old LFS files"))
        let real = GitLFS.parsePrune("prune: 7 local object(s), 4 retained, done.\nprune: Deleting objects: 100% (3/3), done.\n")
        XCTAssertEqual(real.prunable, 3)
        let none = GitLFS.parsePrune("prune: 2 local object(s), 2 retained, done.\n")
        XCTAssertEqual(none.prunable, 0)
        XCTAssertTrue(none.summary.hasPrefix("Nothing to clean up"))
        XCTAssertEqual(GitLFS.parsePrune("").prunable, 0)
    }

    func testPruneNeedsGitLFS() async throws {
        try await makeRepo("main")
        guard !GitLFS.isInstalled else { throw XCTSkip("git-lfs is installed; the missing-tool path can't be tested") }
        do { _ = try await repo.lfsPrunePreview(); XCTFail() } catch let e as LFSError { XCTAssertEqual(e, .notInstalled) }
        do { try await repo.lfsPrune(); XCTFail() } catch let e as LFSError { XCTAssertEqual(e, .notInstalled) }
    }

    func testPrunePreviewOnARepositoryWithLFSFiles() async throws {
        guard GitLFS.isInstalled else { throw XCTSkip("git-lfs isn't installed") }
        try await makeRepo("main")
        try await repo.lfsSetUp()
        let r = try await repo.lfsPrunePreview(verifyRemote: false)
        XCTAssertEqual(r.prunable, 0)
        let done = try await repo.lfsPrune(verifyRemote: false)
        XCTAssertEqual(done.prunable, 0)
    }

    // MARK: Maintenance

    func testFsckExplainsDanglingObjectsAndRealDamage() {
        let ok = MaintenanceParse.fsck("Checking object directories: 100% (256/256), done.\ndangling commit 1234567890abcdef\ndangling blob abcdef1234567\n")
        XCTAssertEqual(ok.dangling, 2); XCTAssertTrue(ok.problems.isEmpty)
        let bad = MaintenanceParse.fsck("missing blob 0123456789abcdef\nbroken link from    tree aaa\n              to    blob bbb\nerror in tree ccc: bad\n")
        XCTAssertGreaterThanOrEqual(bad.problems.count, 2)
        XCTAssertTrue(bad.problems[0].contains("0123456"))
        XCTAssertEqual(MaintenanceParse.size("count: 1\nsize: 4\nsize-pack: 10\nsize-garbage: 0\n"), 14 * 1024)
    }

    func testGcRepackPruneAndFsckReportInPlainLanguage() async throws {
        try await makeRepo("main", files: ["big.txt": (0..<4000).map { "line \($0) of some repeated text" }.joined(separator: "\n")])
        for i in 0..<5 {
            try write("big.txt", (0..<4000).map { "line \($0) v\(i) of some repeated text" }.joined(separator: "\n"))
            try await g(["commit", "-q", "-am", "v\(i)"])
        }
        let before = await repo.objectStoreSize()
        XCTAssertGreaterThan(before, 0)

        let gc = try await repo.runMaintenance(.gc)
        XCTAssertTrue(gc.healthy)
        XCTAssertLessThan(try XCTUnwrap(gc.sizeAfter), before, "packing loose objects saves space: \(gc.headline)")
        XCTAssertTrue(gc.headline.hasPrefix("Saved"), gc.headline)

        let again = try await repo.runMaintenance(.repack)
        XCTAssertTrue(again.healthy)
        XCTAssertFalse(again.headline.isEmpty)

        let pr = try await repo.runMaintenance(.prune)
        XCTAssertTrue(pr.healthy); XCTAssertEqual(pr.findings.first, "No unreachable objects were old enough to remove.")

        let fsck = try await repo.runMaintenance(.fsck)
        XCTAssertTrue(fsck.healthy); XCTAssertEqual(fsck.headline, "No damage found")
        // History survived all of it.
        let v13 = try await g(["rev-list", "--count", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(v13, "6")
    }

    func testFsckFindsADeletedObject() async throws {
        try await makeRepo("main")
        let blob = try await g(["rev-parse", "HEAD:a.txt"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let path = main.appendingPathComponent(".git/objects/\(blob.prefix(2))/\(blob.dropFirst(2))")
        try FileManager.default.removeItem(at: path)
        let r = try await repo.runMaintenance(.fsck)
        XCTAssertFalse(r.healthy)
        XCTAssertTrue(r.headline.contains("problem"), r.headline)
        XCTAssertTrue(r.findings.joined().contains(String(blob.prefix(7))))
    }

    // MARK: Sparse checkout

    func testSparseLimitsTheFolderAndDisableBringsEverythingBack() async throws {
        try await makeRepo("main", files: ["top.txt": "t\n", "docs/a.md": "a\n", "src/b.swift": "b\n", "src/deep/c.swift": "c\n"])
        let none = await repo.sparseState()
        XCTAssertFalse(none.enabled)
        try await repo.setSparse(directories: ["src/", " docs "])
        let s = await repo.sparseState()
        XCTAssertTrue(s.enabled); XCTAssertEqual(Set(s.directories), ["src", "docs"])
        try await repo.setSparse(directories: ["docs"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: main.appendingPathComponent("src").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: main.appendingPathComponent("docs/a.md").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: main.appendingPathComponent("top.txt").path), "top-level files stay in cone mode")
        try await repo.disableSparse()
        XCTAssertTrue(FileManager.default.fileExists(atPath: main.appendingPathComponent("src/deep/c.swift").path))
        let off = await repo.sparseState()
        XCTAssertFalse(off.enabled)
        do { try await repo.setSparse(directories: [" "]); XCTFail() } catch let e as RepoToolError { XCTAssertEqual(e, .nothingSelected) }
        do { try await repo.setSparse(directories: ["../x"]); XCTFail() } catch is RepoToolError {}
    }
}
