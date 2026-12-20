import XCTest
@testable import CommittoCore

/// One real-git test per `design/GIT-OPERATIONS.md` row that had none. `origin` is a local bare repo.
final class CatalogTests: XCTestCase {
    var root: URL!
    var saved: [String: String?] = [:]
    var dir: URL { root.appendingPathComponent("repo") }
    var bare: URL { root.appendingPathComponent("origin.git") }
    var repo: GitRepository { GitRepository(url: dir) }
    var env: [String: String] {
        ["HOME": root.path, "GIT_CONFIG_GLOBAL": root.appendingPathComponent("gitconfig").path, "GIT_CONFIG_NOSYSTEM": "1",
         "GIT_AUTHOR_NAME": "T", "GIT_AUTHOR_EMAIL": "t@example.com", "GIT_COMMITTER_NAME": "T", "GIT_COMMITTER_EMAIL": "t@example.com"]
    }

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("committo-catalog-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for (k, v) in env { saved.updateValue(getenv(k).map { String(cString: $0) }, forKey: k); setenv(k, v, 1) }
        try await GitRepository.initialize(at: dir)
        try await commit("a.txt", "one\ntwo\nthree\n", "first")
        try await g(["init", "-q", "--bare", "-b", "main", bare.path], in: root)
        try await g(["remote", "add", "origin", bare.path])
        try await g(["push", "-q", "-u", "origin", "main"])
    }
    override func tearDown() async throws {
        for (k, v) in saved { if let v { setenv(k, v, 1) } else { unsetenv(k) } }
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    @discardableResult func g(_ a: [String], in d: URL? = nil) async throws -> String { try await Shell.check("git", a, cwd: d ?? dir, env: env) }
    func write(_ f: String, _ c: String, in d: URL? = nil) throws { try c.write(to: (d ?? dir).appendingPathComponent(f), atomically: true, encoding: .utf8) }
    func read(_ f: String) throws -> String { try String(contentsOf: dir.appendingPathComponent(f), encoding: .utf8) }
    func exists(_ f: String) -> Bool { FileManager.default.fileExists(atPath: dir.appendingPathComponent(f).path) }
    func commit(_ f: String, _ c: String, _ m: String, in d: URL? = nil) async throws { try write(f, c, in: d); try await g(["add", "-A"], in: d); try await g(["commit", "-q", "-m", m], in: d) }
    func rev(_ r: String, in d: URL? = nil) async throws -> String { try await g(["rev-parse", r], in: d).trimmingCharacters(in: .whitespacesAndNewlines) }
    /// A second clone of origin, for "someone else pushed" cases.
    func otherClone() async throws -> URL {
        let o = root.appendingPathComponent("other"); try await g(["clone", "-q", bare.path, o.path], in: root); return o
    }

    // MARK: Repository

    func testInitCreatesRepositoryOnMain() async throws {
        let fresh = root.appendingPathComponent("fresh")
        try await GitRepository.initialize(at: fresh)
        XCTAssertTrue(GitRepository.isRepository(fresh))
        let head = try await g(["symbolic-ref", "HEAD"], in: fresh).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(head, "refs/heads/main")
    }

    // MARK: Working copy

    func testDiscardFileAndUntracked() async throws {
        try write("a.txt", "changed\n"); try write("junk.txt", "x\n")
        try await repo.discard(["a.txt"])
        try await repo.discard(["junk.txt"], untracked: true)
        XCTAssertEqual(try read("a.txt"), "one\ntwo\nthree\n")
        XCTAssertFalse(exists("junk.txt"))
        let st = try await repo.status(); XCTAssertTrue(st.changes.isEmpty)
    }

    func testIgnorePatternHidesFilesFromStatus() async throws {
        try write("build.log", "x\n")
        try repo.gitignoreAdd("*.log")
        try repo.gitignoreAdd("*.log2")
        XCTAssertEqual(try read(".gitignore"), "*.log\n*.log2\n")
        let st = try await repo.status()
        XCTAssertFalse(st.changes.contains { $0.path == "build.log" })
    }

    func testPatchCreateAndApply() async throws {
        try await commit("a.txt", "one\nTWO\nthree\n", "shout")
        let patch = try await repo.exportPatch("HEAD")
        XCTAssertTrue(patch.contains("Subject: [PATCH] shout"))
        try await g(["reset", "-q", "--hard", "HEAD~1"])
        try await repo.applyPatch(patch, toWorkTree: true)
        XCTAssertEqual(try read("a.txt"), "one\nTWO\nthree\n")
        try await repo.applyPatch(patch, reverse: true, toWorkTree: true)
        XCTAssertEqual(try read("a.txt"), "one\ntwo\nthree\n")
    }

    // MARK: Commit

    func testCommitWithSignoff() async throws {
        try write("b.txt", "b\n"); try await repo.stage(["b.txt"])
        try await repo.commit("add b", signoff: true)
        let body = try await g(["log", "-1", "--format=%B"])
        XCTAssertTrue(body.hasPrefix("add b"))
        XCTAssertTrue(body.contains("Signed-off-by: T <t@example.com>"))
    }

    func testAmendReplacesTipKeepsParentAndAddsFiles() async throws {
        let parent = try await rev("HEAD~0")
        try await commit("b.txt", "b\n", "add b")
        try write("c.txt", "c\n"); try await repo.stage(["c.txt"])
        try await repo.commit("add b and c", amend: true)
        let v1 = try await rev("HEAD~1")
        XCTAssertEqual(v1, parent)
        let v2 = try await g(["log", "-1", "--format=%s"]).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(v2, "add b and c")
        let files = try await g(["show", "--name-only", "--format=", "HEAD"]).split(separator: "\n").map(String.init)
        XCTAssertEqual(Set(files), ["b.txt", "c.txt"])
    }

    // MARK: Branches

    func testBranchCreateFromCommitAndTagWithoutSwitching() async throws {
        let first = try await rev("HEAD")
        try await commit("b.txt", "b\n", "second")
        try await repo.tag("v1", at: first)
        try await repo.createBranch("from-commit", from: first, checkout: false)
        try await repo.createBranch("from-tag", from: "v1", checkout: false)
        let v3 = try await rev("from-commit")
        XCTAssertEqual(v3, first)
        let v4 = try await rev("from-tag")
        XCTAssertEqual(v4, first)
        let v5 = try await repo.currentBranch()
        XCTAssertEqual(v5, "main")
        try await repo.createBranch("switched")
        let v6 = try await repo.currentBranch()
        XCTAssertEqual(v6, "switched")
    }

    func testBranchRename() async throws {
        try await repo.createBranch("old", checkout: false)
        let tip = try await rev("old")
        try await repo.renameBranch("old", to: "new")
        let v7 = try await rev("new")
        XCTAssertEqual(v7, tip)
        let names = try await repo.branches().map(\.name)
        XCTAssertFalse(names.contains("old"))
    }

    func testDeleteLocalBranchRefusesUnmergedUnlessForcedAndKeepsABackup() async throws {
        try await repo.createBranch("topic"); try await commit("t.txt", "t\n", "topic work"); try await repo.checkout("main")
        do { try await repo.deleteBranch("topic"); XCTFail("unmerged branch must not be deleted without force") } catch {}
        let backup = try await repo.deleteBranchKeepingBackup("topic", force: true)
        let v8 = try await repo.branches().contains { $0.name == "topic" }
        XCTAssertFalse(v8)
        let v9 = try await repo.listBackups().contains { $0.ref == backup }
        XCTAssertTrue(v9)
    }

    func testDeleteRemoteBranchAndRemoteTag() async throws {
        try await repo.createBranch("gone"); try await g(["push", "-q", "origin", "gone"]); try await repo.checkout("main")
        try await repo.tag("v-del"); try await repo.pushTag("v-del")
        try await repo.deleteRemoteBranch("origin/gone")
        try await g(["push", "-q", "origin", "--delete", "refs/tags/v-del"])
        try await repo.deleteTag("v-del")
        let remoteRefs = try await g(["ls-remote", "origin"])
        XCTAssertFalse(remoteRefs.contains("refs/heads/gone"))
        XCTAssertFalse(remoteRefs.contains("refs/tags/v-del"))
        let v10 = try await repo.tags().isEmpty
        XCTAssertTrue(v10)
    }

    func testCheckoutTrackingSetsUpstream() async throws {
        let other = try await otherClone()
        try await g(["switch", "-q", "-c", "feature"], in: other)
        try await commit("f.txt", "f\n", "feature", in: other)
        try await g(["push", "-q", "origin", "feature"], in: other)
        try await repo.fetch()
        try await repo.checkoutTracking("origin/feature")
        let up = try await g(["rev-parse", "--abbrev-ref", "@{upstream}"]).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(up, "origin/feature")
        let v11 = try await repo.status().upstream
        XCTAssertEqual(v11, "origin/feature")
    }

    // MARK: History rewrite

    func testMergeFastForwardAndMergeCommit() async throws {
        try await repo.createBranch("ff"); try await commit("ff.txt", "x\n", "ff work"); try await repo.checkout("main")
        try await repo.merge("ff")
        let v12 = try await rev("main")
        let v13 = try await rev("ff")
        XCTAssertEqual(v12, v13, "fast-forward")
        try await repo.createBranch("side"); try await commit("s.txt", "s\n", "side"); try await repo.checkout("main")
        try await commit("m.txt", "m\n", "main moves")
        try await repo.merge("side")
        let parents = try await g(["log", "-1", "--format=%P"]).split(separator: " ")
        XCTAssertEqual(parents.count, 2, "a merge commit")
        XCTAssertTrue(exists("s.txt") && exists("m.txt"))
    }

    func testRebaseOntoBranchWithAutostash() async throws {
        try await repo.createBranch("topic"); try await commit("t.txt", "t\n", "topic"); try await repo.checkout("main")
        try await commit("m.txt", "m\n", "main moves")
        try await repo.checkout("topic")
        try write("a.txt", "dirty\n")
        try await repo.rebase(onto: "main")
        let v14 = try await rev("HEAD~1")
        let v15 = try await rev("main")
        XCTAssertEqual(v14, v15)
        XCTAssertEqual(try read("a.txt"), "dirty\n", "autostash puts local changes back")
    }

    func testCherryPickBringsOneCommit() async throws {
        try await repo.createBranch("donor"); try await commit("d1.txt", "1\n", "d1"); try await commit("d2.txt", "2\n", "d2")
        let d2 = try await rev("HEAD"); try await repo.checkout("main")
        try await repo.cherryPick(d2)
        XCTAssertTrue(exists("d2.txt")); XCTAssertFalse(exists("d1.txt"))
        let v16 = try await g(["log", "-1", "--format=%s"]).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(v16, "d2")
    }

    func testRevertUndoesACommitWithANewOne() async throws {
        try await commit("a.txt", "changed\n", "change a")
        let before = try await rev("HEAD")
        try await repo.revert("HEAD")
        XCTAssertEqual(try read("a.txt"), "one\ntwo\nthree\n")
        let v17 = try await rev("HEAD~1")
        XCTAssertEqual(v17, before, "revert adds a commit, it does not rewrite")
    }

    func testReflogFindsALostCommitAndItCanBeRestored() async throws {
        try await commit("lost.txt", "x\n", "will be lost")
        let lost = try await rev("HEAD")
        try await repo.reset("HEAD~1", hard: true)
        let entry = try await repo.reflog().first { $0.hash == lost }
        XCTAssertNotNil(entry)
        try await repo.createBranch("rescued", from: entry!.hash, checkout: false)
        let v18 = try await rev("rescued")
        XCTAssertEqual(v18, lost)
    }

    func testUndoLastMovesBackToThePreviousTip() async throws {
        let before = try await rev("HEAD")
        try await commit("b.txt", "b\n", "oops")
        try await repo.undoLast()
        let v19 = try await rev("HEAD")
        XCTAssertEqual(v19, before)
        XCTAssertFalse(exists("b.txt"), "the undone commit's file goes with it (it had no local edits)")
    }

    func testAbortOperationEndsAConflictedMerge() async throws {
        try await repo.createBranch("x"); try await commit("a.txt", "x\n", "x"); try await repo.checkout("main")
        try await commit("a.txt", "y\n", "y")
        do { try await repo.merge("x"); XCTFail("expected conflict") } catch {}
        let op = await repo.operationInProgress()
        XCTAssertNotNil(op)
        try await repo.abortOperation()
        let after = await repo.operationInProgress()
        XCTAssertNil(after)
        XCTAssertEqual(try read("a.txt"), "y\n")
    }

    // MARK: Remotes

    func testFetchPrunesAndPullFastForwards() async throws {
        let other = try await otherClone()
        try await commit("o.txt", "o\n", "from other", in: other)
        try await g(["push", "-q", "origin", "main"], in: other)
        try await g(["push", "-q", "origin", "main:doomed"], in: other)
        try await repo.fetch()
        let v20 = try await repo.branches().contains { $0.name == "origin/doomed" }
        XCTAssertTrue(v20)
        try await g(["push", "-q", "origin", "--delete", "doomed"], in: other)
        try await repo.fetch(prune: true)
        let v21 = try await repo.branches().contains { $0.name == "origin/doomed" }
        XCTAssertFalse(v21)
        try await repo.pull()
        XCTAssertTrue(exists("o.txt"))
        let v22 = try await rev("HEAD")
        let v23 = try await rev("HEAD", in: other)
        XCTAssertEqual(v22, v23)
    }

    func testPullWithRebaseKeepsLocalCommitsOnTop() async throws {
        let other = try await otherClone()
        try await commit("o.txt", "o\n", "remote work", in: other); try await g(["push", "-q", "origin", "main"], in: other)
        try await commit("l.txt", "l\n", "local work")
        try await repo.pull(rebase: true)
        let v24 = try await g(["log", "-2", "--format=%s"]).split(separator: "\n")
        XCTAssertEqual(v24, ["local work", "remote work"])
    }

    func testPushSetsUpstreamForANewBranch() async throws {
        try await repo.createBranch("pushed"); try await commit("p.txt", "p\n", "p")
        try await repo.push(setUpstream: true)
        let v25 = try await rev("pushed", in: bare)
        let v26 = try await rev("HEAD")
        XCTAssertEqual(v25, v26)
        let up = try await g(["rev-parse", "--abbrev-ref", "@{upstream}"]).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(up, "origin/pushed")
    }

    // MARK: Inspect

    func testLogSearchAndAuthorFilters() async throws {
        try await commit("b.txt", "b\n", "fix: the bug")
        try await commit("c.txt", "c\n", "feat: a thing")
        let fixes = try await repo.log(all: false, search: "FIX")
        XCTAssertEqual(fixes.map(\.subject), ["fix: the bug"])
        let byT = try await repo.log(all: false, author: "T")
        XCTAssertEqual(byT.count, 3)
        let byNobody = try await repo.log(all: false, author: "nobody")
        XCTAssertTrue(byNobody.isEmpty)
        let path = try await repo.log(all: false, path: "c.txt")
        XCTAssertEqual(path.map(\.subject), ["feat: a thing"])
    }

    func testBlameAttributesEachLine() async throws {
        let first = String(try await rev("HEAD").prefix(7))
        try await commit("a.txt", "one\nTWO\nthree\n", "shout")
        let second = String(try await rev("HEAD").prefix(7))
        let blame = try await repo.blame("a.txt")
        XCTAssertEqual(blame.lines.map(\.text), ["one", "TWO", "three"])
        XCTAssertEqual(blame.lines.map { String(blame.commit(of: $0).hash.prefix(7)) }, [first, second, first])
    }

    func testDiffWorkingStagedCommitAndBranches() async throws {
        try write("a.txt", "one\ntwo\nthree\nfour\n")
        let working = try await repo.diff()
        XCTAssertEqual(working.map(\.path), ["a.txt"])
        try await repo.stage(["a.txt"])
        let v27 = try await repo.diff().isEmpty
        XCTAssertTrue(v27)
        let v28 = try await repo.diff(staged: true).map(\.path)
        XCTAssertEqual(v28, ["a.txt"])
        try await repo.commit("four")
        let v29 = try await repo.show("HEAD").map(\.path)
        XCTAssertEqual(v29, ["a.txt"])
        try await repo.createBranch("other", from: "HEAD~1", checkout: false)
        let between = try await repo.rawDiff(base: "other", head: "main")
        XCTAssertTrue(between.contains("+four"))
    }

    func testStatsCountContributorsAndDays() async throws {
        try await commit("b.txt", "b\n", "second")
        let people = try await repo.contributors()
        XCTAssertEqual(people.first?.name, "T"); XCTAssertEqual(people.first?.commits, 2)
        let days = try await repo.commitCountsByDay(days: 2)
        XCTAssertEqual(days.values.reduce(0, +), 2)
    }

    // MARK: Tags

    func testTagsLightweightAndAnnotated() async throws {
        try await repo.tag("light")
        try await repo.tag("annotated", message: "Release 1")
        let v30 = try await Set(repo.tags().map(\.name))
        XCTAssertEqual(v30, ["light", "annotated"])
        let v31 = try await g(["cat-file", "-t", "annotated"]).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(v31, "tag")
        let v32 = try await g(["cat-file", "-t", "light"]).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(v32, "commit")
    }

    func testTagPushAndDelete() async throws {
        try await repo.tag("v2", message: "two")
        try await repo.pushTag("v2")
        let v33 = try await g(["ls-remote", "--tags", "origin"]).contains("refs/tags/v2")
        XCTAssertTrue(v33)
        try await repo.deleteTag("v2")
        let v34 = try await repo.tags().isEmpty
        XCTAssertTrue(v34)
    }

    // MARK: Extras

    func testWorktreeAddListAndRemove() async throws {
        let wt = root.appendingPathComponent("wt")
        try await repo.addWorktree(path: wt.path, branch: "wt-branch")
        let list = try await repo.worktrees()
        XCTAssertEqual(list.count, 2)
        XCTAssertEqual(list.first { !$0.isMain }?.branch, "wt-branch")
        try await repo.removeWorktree(wt.path)
        let v35 = try await repo.worktrees().count
        XCTAssertEqual(v35, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: wt.path))
    }
}

/// Every row of `design/GIT-OPERATIONS.md` maps to the tests that cover it. Rows whose engine is done or partial must
/// have at least one test that exists; rows not built yet are listed (printed) so the gap stays visible.
final class CatalogCoverageTests: XCTestCase {
    /// Operation column text → `Suite.testName` entries.
    static let coverage: [String: [String]] = [
        "Init, with main branch": ["CatalogTests.testInitCreatesRepositoryOnMain"],
        "Clone: URL or provider picker, shallow, partial, sparse": ["CloneTests.testPlainCloneWithBranchAndDepth", "CloneTests.testSparseCheckoutLimitsWorkingTree"],
        "Clone with LFS: detect, install git-lfs, download now, on demand or chosen paths, size shown first": ["CloneTests.testLFSDetectionFromGitattributesAndEventOrdering", "CloneTests.testOnDemandKeepsPointerFilesWhenGitLFSIsInstalled", "CloneTests.testLFSSizeParsing"],
        "Clone with submodules: init and update recursively, parallel, shallow, HTTPS rewrite, retry failed": ["CloneTests.testSubmodulesAreInitialisedAndReportedClean", "CloneTests.testOneFailingSubmoduleDoesNotStopOthersAndRetryReRunsOnlyFailed", "CloneTests.testSSHToHTTPSRewriteIsAPerCommandConfigNotGlobal"],
        "Fork on the provider, clone it, add `upstream`": ["ForkTests.testConfigureForkAddsUpstreamTracksItAndPushesToOrigin", "ForkTests.testForkRequestShapes", "ForkTests.testWaitUntilReadyPollsThenSucceeds"],
        "Sync fork with upstream (fast-forward, or rebase/merge with preview)": ["ForkTests.testFastForwardUpdatesLocalAndPushesToOrigin", "ForkTests.testRebaseKeepsLocalCommitsOnTopForceWithLeaseAndBacksUp", "ForkTests.testMergeCreatesMergeCommitAndPushesWithoutForce"],
        "Stage and unstage file": ["GitIntegrationTests.testStatusStageCommitLogAndGraph"],
        "Stage hunk or single lines": ["GitIntegrationTests.testHunkStaging", "LineStagingIntegrationTests.testRandomStagingMatchesModelAndUndoRestoresTree"],
        "Discard changes (file, hunk, all)": ["CatalogTests.testDiscardFileAndUntracked", "LineStagingIntegrationTests.testRandomPartialUnstageAndDiscardMatchModel"],
        "Clean untracked files, with a dry-run list": ["WorkingCopyTests.testCleanDryRunListsWithSizesAndOptions", "WorkingCopyTests.testCleanRemovesOnlyCheckedItemsAndUndoRestoresThemFromTheSnapshot", "WorkingCopyTests.testRestoreSnapshotSavesFilesItWouldOverwrite"],
        "Rename, move, delete tracked file": ["WorkingCopyTests.testMoveRenamesIntoNewFolderAndBack", "WorkingCopyTests.testDeleteStagesRemovalAndUndoBringsBackUncommittedEdits"],
        "Restore file from a commit": ["WorkingCopyTests.testRestoreFileFromCommitSnapshotsLocalChangesAndUndoes", "WorkingCopyTests.testRestoreFileAsNewFileAndDeletedFile"],
        "Ignore file or pattern": ["CatalogTests.testIgnorePatternHidesFilesFromStatus"],
        "Create and apply patch": ["CatalogTests.testPatchCreateAndApply", "WorktreePatchBisectTests.testPatchPreviewApplyModesAndConflicts", "WorktreePatchBisectTests.testExportPatchesWritesNumberedFilesOldestFirst"],
        "Bisect, guided, optionally with an agent test": ["WorktreePatchBisectTests.testBisectManualStepsFindTheFirstBadCommitAndResetReturns", "WorktreePatchBisectTests.testBisectRunUsesTheCommandsExitCode", "AgentTestTests.testAgentAsTheBisectOracleFindsTheFirstBadCommit"],
        "Stash": ["GitIntegrationTests.testStashAndLensAttribution", "RepoToolsTests.testStashOneHunkLeavesTheOthersAndApplyingBringsItBack", "RepoToolsTests.testStashTwoHunksAndASingleLine", "RepoToolsTests.testStashHunksRefusesStagedFilesAndChangesNothing"],
        "Commit (template, co-authors, signoff, sign, empty)": ["CatalogTests.testCommitWithSignoff", "SigningTests.testConfigureLocalThenSignedCommitVerifies", "UndoEqualityTests.testCommitUndo", "CommitComposerTests.testGitTemplateAndRepositoryTemplatesListAndStripComments", "CommitComposerTests.testCoAuthorTrailersAppendWithoutDuplicatesAndGitParsesThem", "CommitComposerTests.testSignoffDefaultIsRememberedInTheRepositoryConfig", "CommitComposerTests.testEmptyCommitNeedsTheOptionAndEmptyMessagesAreRefused", "CommitComposerTests.testHistoryKeepsTheLastMessagesIncludingAFailedAttemptAndNoSecrets"],
        "Amend (message, add files, keep message)": ["CatalogTests.testAmendReplacesTipKeepsParentAndAddsFiles", "UndoEqualityTests.testAmendUndo", "CommitComposerTests.testAmendKeepingTheMessageAddsFiles"],
        "Fixup / squash commit for autosquash": ["CommitComposerTests.testFixupAndSquashCommitsAutosquashIntoTheirTarget"],
        "Create from commit, tag or remote": ["CatalogTests.testBranchCreateFromCommitAndTagWithoutSwitching", "CatalogTests.testCheckoutTrackingSetsUpstream"],
        "Rename": ["CatalogTests.testBranchRename"],
        "Delete local": ["CatalogTests.testDeleteLocalBranchRefusesUnmergedUnlessForcedAndKeepsABackup", "UndoEqualityTests.testBranchDeleteUndo"],
        "Delete remote branch or tag": ["CatalogTests.testDeleteRemoteBranchAndRemoteTag"],
        "Set or unset upstream": ["CatalogTests.testCheckoutTrackingSetsUpstream", "CatalogTests.testPushSetsUpstreamForANewBranch", "BranchRemoteTests.testSetAndUnsetUpstream"],
        "Switch, carrying, stashing or discarding changes": ["ResetFlowTests.testCarryWorksWhenNothingConflictsAndAsksForADecisionWhenItDoes", "ResetFlowTests.testStashPolicyKeepsEverythingIncludingUntracked", "ResetFlowTests.testDiscardPolicyCanBeUndoneFromItsSnapshot", "BranchRemoteTests.testPreviewSaysWhatConflictsAndWhatCarries", "BranchRemoteTests.testCarryPreviewMatchesGitWhenNothingConflicts", "BranchRemoteTests.testDiscardThroughSwitchToIsRestorable", "BranchRemoteTests.testSwitchToRemoteBranchCreatesTrackingBranchWithPolicy"],
        "Detached HEAD: save to branch, go back": ["ResetFlowTests.testDetachedHeadCanBeSavedToABranch", "BranchRemoteTests.testDetachedHeadKnowsWhereItCameFromAndWhatIsUnsaved"],
        "Merge: fast-forward, merge commit, squash": ["HistoryToolsTests.testDropOptionsSayWhichBranchToSwitchToFirst", "CatalogTests.testMergeFastForwardAndMergeCommit", "LargeProjectTests.testMergeConflictResolveAndContinue", "ConflictResolutionTests.testPreviewFastForward", "ConflictResolutionTests.testPreviewMergeCommitEqualsReality", "ConflictResolutionTests.testPreviewSquashEqualsRealityAndPreparesMessage"],
        "Continue, skip, abort any operation in progress": ["LargeProjectTests.testMergeConflictResolveAndContinue", "LargeProjectTests.testCherryPickConflictAbortRestores", "CatalogTests.testAbortOperationEndsAConflictedMerge", "InteractiveRebaseTests.testSkipDropsTheConflictingCommitAndFinishes"],
        "Rebase onto a branch (autostash)": ["CatalogTests.testRebaseOntoBranchWithAutostash"],
        "Rebase --onto (restack a branch stack)": ["RestackTests.testRestackAfterSquashMergeMovesOnlyEachBranchesOwnCommitsAndPushesWithLease", "RestackTests.testLeasePushIsRefusedWhenSomeoneElsePushedAfterThePlan", "RestackTests.testConflictStopsThenResumeFinishesTheRestOfTheStack", "RestackTests.testAbortLeavesTheBranchWhereItWas", "RestackTests.testRestackOneBranchOntoAnotherAndRefusesWhenNothingMoves"],
        "Clean up merged branches: detect (PR, then git), safe vs needs a look, 30-day log and restore": ["BranchCleanupTests.testMergedBranchIsSafeEmptyAndProtectedBranchesAreLeftOut", "BranchCleanupTests.testSquashMergeIsOnlyProbableUntilTheProviderConfirmsIt", "BranchCleanupTests.testRebaseMergeIsPatchEquivalent", "BranchCleanupTests.testCommitsAddedAfterTheMergeNeedALookAndCanMoveToANewBranch", "BranchCleanupTests.testApplyDeletesWithBackupAndLogThenRestoresFromTimeMachine", "BranchCleanupTests.testLogDropsEntriesOlderThan30DaysAndTheirBackups"],
        "Interactive rebase: pick, reword, edit, squash, fixup, drop, reorder": ["InteractiveRebaseTests.testRandomPlansOverIndependentCommitsMatchTheModel", "InteractiveRebaseTests.testEditStopsThenContinueFinishesWithTheAmendment"],
        "Cherry-pick: one, range, -x, no-commit, merge parent": ["CatalogTests.testCherryPickBringsOneCommit", "UndoEqualityTests.testCherryPickUndo", "WorkingCopyTests.testMultiCherryPickInOrderWithRecordOriginAndUndo", "WorkingCopyTests.testMultiPickNoCommitLeavesChangesStaged", "WorkingCopyTests.testMergeCommitNeedsAParentAndPicksWithMainline", "WorkingCopyTests.testMultiPickStopsOnConflictThenContinueFinishesTheRest"],
        "Revert: one, range, merge parent, no-commit": ["CatalogTests.testRevertUndoesACommitWithANewOne", "UndoEqualityTests.testRevertUndo", "WorkingCopyTests.testMultiRevertNewestFirst", "WorkingCopyTests.testMergeCommitNeedsAParentAndPicksWithMainline"],
        "Reset: soft, mixed, hard, keep": ["ResetFlowTests.testModesMoveTheRightThings", "ResetFlowTests.testRandomResetsAlwaysRestoreExactly", "UndoEqualityTests.testResetUndoForEveryMode"],
        "Restore a lost commit or branch from the reflog": ["CatalogTests.testReflogFindsALostCommitAndItCanBeRestored"],
        "Undo last history change": ["CatalogTests.testUndoLastMovesBackToThePreviousTip", "ResetFlowTests.testRestoreIsItselfUndoableAndRefusesOnTheWrongBranch"],
        "Fetch (all, prune, tags)": ["CatalogTests.testFetchPrunesAndPullFastForwards", "BranchRemoteTests.testPruneOnFetchIsPerRemote"],
        "Pull: fast-forward only, rebase, merge": ["CatalogTests.testFetchPrunesAndPullFastForwards", "CatalogTests.testPullWithRebaseKeepsLocalCommitsOnTop"],
        "Push, set upstream, push tags": ["CatalogTests.testPushSetsUpstreamForANewBranch", "CatalogTests.testTagPushAndDelete"],
        "Force push with lease (and force-if-includes)": ["ResetFlowTests.testLeasedForcePushOverwritesOnlyWhatYouReviewedAndKeepsTheOldTip", "ResetFlowTests.testForcePushIsBlockedWhenTheRemoteMovedAfterYouLookedAndNothingIsOverwritten"],
        "Plain force push (advanced, blocked on protected)": ["ResetFlowTests.testPlainForceIsRefusedByDefaultAndOnProtectedBranches", "ExtrasTests.testPlainForceReplacesAnUnprotectedBranchAndBacksUpTheOldTip", "ExtrasTests.testPlainForceIsRefusedOnProtectedPatternsAndTheDefaultBranch"],
        "History graph, filter, search; filters remembered per repository": ["GitIntegrationTests.testStatusStageCommitLogAndGraph", "GitStreamingIntegrationTests.testLogStopsAtLimitAndPagesCorrectly", "CatalogTests.testLogSearchAndAuthorFilters", "DiffUpgradeTests.testFilterMemoryRoundTripsPerRepositoryAndForgetsTheOldest", "DiffUpgradeTests.testResolvedDropsADeletedBranchScope"],
        "git-flow: set up, start and finish feature / release / hotfix, undo a finish": ["GitFlowDiffToolTests.testInitWritesGitFlowKeysAndCreatesDevelop", "GitFlowDiffToolTests.testFeatureStartFinishAndUndo", "GitFlowDiffToolTests.testReleaseFinishTagsMainAndMergesBackAndUndoRemovesTheTag", "GitFlowDiffToolTests.testFinishRefusesConflictsAndDirtyTreesWithoutChangingAnything"],
        "Open a diff in an external tool (FileMerge, Kaleidoscope, Beyond Compare, VS Code, custom command)": ["GitFlowDiffToolTests.testDiffToolFilesAndLaunchPassPathsSafely"],
        "Search content (pickaxe -S, -G, grep)": ["DiffUpgradeTests.testContentSearchFindsCommitsThatAddOrRemoveTextAndRegexLines"],
        "Side-by-side and image diff (side by side, swipe, onion skin)": ["DiffUpgradeTests.testSideBySidePairsRemovalsWithTheAdditionsAfterThem", "DiffUpgradeTests.testChangedSpanIsTheMiddleBetweenCommonPrefixAndSuffix", "DiffUpgradeTests.testImagePairsForCommitStagedUnstagedRenameAndNewFile"],
        "Compare two branches: commits each lacks, files since the fork point or tip to tip": ["DiffUpgradeTests.testCompareSinceForkPointShowsOnlyTheBranchesOwnChanges", "DiffUpgradeTests.testCompareRefusesUnknownRefsAndUnrelatedHistoriesSinceForkPoint"],
        "Blame and file history": ["CatalogTests.testBlameAttributesEachLine", "CatalogTests.testLogSearchAndAuthorFilters"],
        "Diff: working, staged, commit, branches, word-level": ["CatalogTests.testDiffWorkingStagedCommitAndBranches", "DiffParserTests.testFilesHunksAndBinary", "HistoryToolsTests.testReflowedParagraphHighlightsOnlyTheChangedWords", "HistoryToolsTests.testSideBySideRowsCarryWordSpansForRewrappedBlocks"],
        "Stats, contributors, describe": ["CatalogTests.testStatsCountContributorsAndDays"],
        "Create: lightweight, annotated, signed": ["CatalogTests.testTagsLightweightAndAnnotated", "BranchRemoteTests.testAnnotatedTagKeepsMultilineMessage", "BranchRemoteTests.testSignedTagNeedsAKeyAndVerifiesWithOne"],
        "Push, delete, move": ["CatalogTests.testTagPushAndDelete", "BranchRemoteTests.testMoveTagKeepsAnnotationAndBacksUpTheOldTag", "BranchRemoteTests.testMovingAPushedTagForcePushesWithLeaseAndStopsIfTheRemoteMoved"],
        "Submodules: add, update, sync, remove": ["CloneTests.testSubmodulesAreInitialisedAndReportedClean", "CloneTests.testSubmoduleStatusParsing", "SubmoduleLFSTests.testUpdateInitialisesEachSubmoduleAndOneFailureDoesNotStopTheOthers", "SubmoduleLFSTests.testSyncCopiesAChangedURLIntoTheConfig", "RepoToolsTests.testAddSubmoduleStagesItAndRemoveTakesItOutKeepingHistory", "RepoToolsTests.testRemoveSubmoduleRefusesWorkItWouldLoseUnlessForced", "RepoToolsTests.testAddSubmoduleChecksThePathAndURL"],
        "Submodule list: URL, recorded vs checked-out commit, dirty or uninitialised, open in Committo, reveal in Finder": ["SubmoduleLFSTests.testListShowsURLCommitsAndDirtyState", "SubmoduleLFSTests.testNoSubmodulesIsAnEmptyList", "SubmoduleLFSTests.testSubmoduleParsers"],
        "Initialise submodules in an existing clone; keep them in step on pull and switch": ["SubmoduleLFSTests.testUpdateInitialisesEachSubmoduleAndOneFailureDoesNotStopTheOthers", "RepoToolsTests.testFollowSettingMakesSwitchMoveSubmodulesToTheRecordedCommit"],
        "Worktrees: add, remove, lock, prune": ["CatalogTests.testWorktreeAddListAndRemove", "WorktreePatchBisectTests.testWorktreeAddKindsLockMoveAndSafeRemove"],
        "Signing: SSH, GPG, 1Password": ["SigningTests.testConfigureLocalThenSignedCommitVerifies", "SigningTests.testUnsignedAndUnknownKeyAreDistinguished", "IdentityHooksTests.testGPGSigningWithARealKeyVerifiesAndExportsThePublicKey", "IdentityHooksTests.testAgentKeySigningGoesThroughTheAgent", "IdentityHooksTests.testGPGColonListingParsesKeysUserIdsAndState", "IdentityHooksTests.testAgentListingAndSigningMethodDetection", "IdentityHooksTests.testProviderGPGKeyRequests"],
        "Hooks: view, turn off and on, skip once for a commit or push": ["IdentityHooksTests.testHooksListDisableEnableAndSkipOnce", "IdentityHooksTests.testSharedHooksFolderIsDetectedAndNotChangedAndPushCanSkipPrePush"],
        "Identity profiles per repository: name, email, signing; suggested by remote or folder": ["IdentityHooksTests.testProfilesApplyPerRepositoryAndClearBackToGlobal"],
        "Remove a file or secret from all history": ["HistoryToolsTests.testScrubPreviewListsCommitsRefsAndWarningsAndChangesNothing", "HistoryToolsTests.testScrubRemovesTheFileFromEveryBranchAndTagKeepsABundleAndRestores", "HistoryToolsTests.testScrubCanKeepALocalCopyThatStaysOutOfGit", "HistoryToolsTests.testScrubRefusesDirtyTreeBadPathsAndMissingFilesAndPushCommandsUseLease"],
        "Reuse recorded conflict resolutions (rerere)": ["HistoryToolsTests.testRerereToggleGlobalAndPerRepositoryAndRecordedResolutions"],
        "Range-diff (compare before and after a rebase)": ["HistoryToolsTests.testRangeDiffAfterAnInteractiveRebaseShowsSamePatchesChangedAndDropped", "HistoryToolsTests.testRangeDiffOfAPlainRebaseOntoNewBaseIsIdentical", "HistoryToolsTests.testRangeDiffParserHandlesPaddedIndexesAndAddedCommits", "HistoryToolsTests.testEarlierTipsListTheOldVersionsOfAForcePushedRef"],
        "Export: ZIP, patch, bundle": ["CatalogTests.testPatchCreateAndApply", "ExtrasTests.testExportZipAndBundle"],
        "Notes (git notes), mailmap, attributes": ["ExtrasTests.testNotesAddReplaceShareAndRemove", "ExtrasTests.testMailmapRenamesAuthorsAndAttributesAreReported"],
        "Import existing": ["LargeProjectTests.testPrepareProjectWritesIgnoresOnceAndOptimizes", "LargeProjectTests.testEngineStagesEverythingWithProgress"],
        "Add, rename, remove, change URL": ["ForkTests.testConfigureForkAddsUpstreamTracksItAndPushesToOrigin", "BranchRemoteTests.testAddRenameSetURLAndRemove", "BranchRemoteTests.testRemoveImpactNamesTrackingBranchesAndUnsetsThem", "BranchRemoteTests.testNameAndURLValidation"],
        "Push rejected: pull with rebase, or merge": ["PushTests.testSomeoneElsesCommitsAreRemoteAheadNotRewritten", "PushTests.testAmendedCommitIsRewrittenAndLeasePushReplacesIt"],
        "LFS: track, pull, lock": ["LargeProjectTests.testPrepareProjectTracksLFSPatternsOrRefusesClearly", "SubmoduleLFSTests.testTrackAndUntrackEditGitattributes", "SubmoduleLFSTests.testPatternsAreReadWithoutGitLFS", "SubmoduleLFSTests.testLFSPatternParsing", "SubmoduleLFSTests.testDownloadFetchesMissingObjectsWithProgress", "SubmoduleLFSTests.testLFSFilesLocksAndProgressParsing"],
        "LFS in an existing repo: fetch missing files, prune old ones, list locks": ["SubmoduleLFSTests.testDownloadFetchesMissingObjectsWithProgress", "SubmoduleLFSTests.testLFSFilesLocksAndProgressParsing", "RepoToolsTests.testPruneOutputParsing", "RepoToolsTests.testPruneNeedsGitLFS", "RepoToolsTests.testPrunePreviewOnARepositoryWithLFSFiles"],
        "Orphan branch": ["RepoToolsTests.testOrphanKeepsFilesAsUntrackedAndStartsWithNoHistory", "RepoToolsTests.testOrphanRemovingFilesKeepsASnapshotAndLeavingRestores", "RepoToolsTests.testOrphanNameChecks"],
        "Sparse checkout, partial clone": ["ExtrasTests.testPartialCloneFilterTurnsOnAndOffForAnExistingRepository", "RepoToolsTests.testSparseLimitsTheFolderAndDisableBringsEverythingBack", "CloneTests.testSparseCheckoutLimitsWorkingTree"],
        "Config: aliases": ["RepoToolsTests.testAliasesSetListRemoveInGlobalAndLocalConfig", "RepoToolsTests.testAliasNameAndCommandValidation"],
        "Maintenance: gc, repack, prune, fsck": ["RepoToolsTests.testGcRepackPruneAndFsckReportInPlainLanguage", "RepoToolsTests.testFsckFindsADeletedObject", "RepoToolsTests.testFsckExplainsDanglingObjectsAndRealDamage"],
    ]

    struct Row { let area: String, operation: String, engine: String }

    static var repoRoot: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }

    static func catalogRows() throws -> [Row] {
        let text = try String(contentsOf: repoRoot.appendingPathComponent("design/GIT-OPERATIONS.md"), encoding: .utf8)
        return text.split(separator: "\n").compactMap { line -> Row? in
            let cells = line.split(separator: "|", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
            // | Area | Operation | Where | Tier | Undo | MCP tool | Mock | Engine | App |
            guard cells.count == 11, cells[1] != "Area", !cells[1].hasPrefix("---") else { return nil }
            return Row(area: cells[1], operation: cells[2], engine: cells[8])
        }
    }

    /// The key for a row: its operation text, except rows like "Push, apply, pop, drop" that are only unique with the area.
    static func key(_ r: Row) -> String { r.area == "Stash" ? "Stash" : r.operation }

    static func testSources() throws -> String {
        let dir = repoRoot.appendingPathComponent("Tests/CommittoCoreTests")
        return try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
            .map { try String(contentsOf: $0, encoding: .utf8) }.joined(separator: "\n")
    }

    func testEveryImplementedCatalogRowHasATest() throws {
        let rows = try Self.catalogRows()
        XCTAssertGreaterThan(rows.count, 60, "catalog table parsed")
        let sources = try Self.testSources()
        var missing: [String] = []
        for r in rows {
            let tests = Self.coverage[Self.key(r)] ?? []
            for t in tests {
                let parts = t.split(separator: ".")
                XCTAssertEqual(parts.count, 2, t)
                XCTAssertTrue(sources.contains("class \(parts[0])"), "\(t): no suite \(parts[0])")
                XCTAssertTrue(sources.contains("func \(parts[1])("), "\(t): no such test")
            }
            if tests.isEmpty {
                if r.engine != "no" { XCTFail("catalog row with engine '\(r.engine)' has no test: \(r.area) / \(r.operation)") }
                missing.append("\(r.area) / \(r.operation)")
            }
        }
        // Rows not built yet: no test possible until the engine exists. Printed so the gap stays visible in CI logs.
        print("Catalog rows without a test (\(missing.count), all not built yet):\n  " + missing.joined(separator: "\n  "))
    }

    func testCoverageKeysMatchCatalogRows() throws {
        let keys = Set(try Self.catalogRows().map(Self.key))
        for k in Self.coverage.keys { XCTAssertTrue(keys.contains(k), "coverage entry for a row not in the catalog: \(k)") }
    }

    func testCatalogHeaderCountsMatchTheTable() throws {
        let rows = try Self.catalogRows()
        let text = try String(contentsOf: Self.repoRoot.appendingPathComponent("design/GIT-OPERATIONS.md"), encoding: .utf8)
        let done = rows.filter { $0.engine == "yes" }.count, partial = rows.filter { $0.engine == "partial" }.count
        let none = rows.filter { $0.engine == "no" }.count
        XCTAssertTrue(text.contains("**\(rows.count) operations.**"), "header operation count")
        XCTAssertTrue(text.contains("Engine (`CommittoCore`): \(done) done, \(partial) basic, \(none) not started."), "header engine counts: \(done)/\(partial)/\(none)")
    }
}
