import XCTest
@testable import CommittoCore

/// Range-diff, history scrub, rerere, word diff across lines and branch drag-and-drop options.
final class HistoryToolsTests: XCTestCase {
    var root: URL!, dir: URL!
    var saved: [String: String?] = [:]
    var repo: GitRepository { GitRepository(url: dir) }
    var env: [String: String] {
        ["HOME": root.path, "GIT_CONFIG_GLOBAL": root.appendingPathComponent("gitconfig").path, "GIT_CONFIG_NOSYSTEM": "1",
         "GIT_AUTHOR_NAME": "T", "GIT_AUTHOR_EMAIL": "t@example.com", "GIT_COMMITTER_NAME": "T", "GIT_COMMITTER_EMAIL": "t@example.com"]
    }

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("committo-history-\(UUID().uuidString)")
        dir = root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for (k, v) in env { saved.updateValue(getenv(k).map { String(cString: $0) }, forKey: k); setenv(k, v, 1) }
        try await g(["init", "-q", "-b", "main"])
        try await commit("base.txt", "base\n", "base")
    }
    override func tearDown() async throws {
        for (k, v) in saved { if let v { setenv(k, v, 1) } else { unsetenv(k) } }
        if let root { try? FileManager.default.removeItem(at: root) }
    }
    @discardableResult func g(_ a: [String]) async throws -> String { try await Shell.check("git", a, cwd: dir, env: env) }
    func commit(_ f: String, _ c: String, _ m: String) async throws {
        try FileManager.default.createDirectory(at: dir.appendingPathComponent(f).deletingLastPathComponent(), withIntermediateDirectories: true)
        try c.write(to: dir.appendingPathComponent(f), atomically: true, encoding: .utf8)
        try await g(["add", "-A"]); try await g(["commit", "-q", "-m", m])
    }
    func rev(_ r: String) async throws -> String { try await g(["rev-parse", r]).trimmingCharacters(in: .whitespacesAndNewlines) }
    func exists(_ f: String) -> Bool { FileManager.default.fileExists(atPath: dir.appendingPathComponent(f).path) }

    // MARK: Range-diff

    func testRangeDiffAfterAnInteractiveRebaseShowsSamePatchesChangedAndDropped() async throws {
        try await g(["tag", "base"])
        for n in ["A", "B", "C"] { try await commit("\(n).txt", "\(n)\n", n) }
        let old = try await rev("HEAD")
        let plan = try await repo.rebasePlan(onto: "base")
        var steps = plan
        steps[1].action = .reword; steps[1].message = "B renamed"
        steps[2].action = .drop
        _ = try await repo.interactiveRebase(onto: "base", plan: steps)
        let r = try await repo.rangeDiff(oldBase: "base", oldTip: old, newBase: "base")
        XCTAssertEqual(r.entries.map(\.kind), [.same, .changed, .removed])
        XCTAssertEqual(r.entries.map(\.subject), ["A", "B", "C"])
        XCTAssertFalse(r.identical)
        XCTAssertTrue(r.entries[1].patchDiff.contains("B renamed"), r.entries[1].patchDiff)
        XCTAssertEqual(r.entries[2].newHash, nil); XCTAssertNotNil(r.entries[2].oldHash)
        XCTAssertEqual(r.summary, "1 changed · 1 only in the old version · 1 unchanged")
    }

    func testRangeDiffOfAPlainRebaseOntoNewBaseIsIdentical() async throws {
        try await g(["tag", "base"])
        try await g(["checkout", "-q", "-b", "topic"])
        try await commit("t1.txt", "1\n", "t1"); try await commit("t2.txt", "2\n", "t2")
        let old = try await rev("topic")
        try await g(["checkout", "-q", "main"]); try await commit("m.txt", "m\n", "main moved")
        try await g(["checkout", "-q", "topic"])
        try await repo.integrate("main", mode: .rebase)
        let r = try await repo.rangeDiff(oldBase: "base", oldTip: old, newBase: "main")
        XCTAssertTrue(r.identical); XCTAssertEqual(r.same, 2)
        XCTAssertTrue(r.summary.hasPrefix("Same 2 patches"))
        // The rebase saved a backup of the old tip.
        let backups = try await repo.backupRefs()
        XCTAssertTrue(backups.contains { $0.contains("topic-rebase") })
    }

    func testRangeDiffParserHandlesPaddedIndexesAndAddedCommits() {
        let text = """
        -:  ------- > 1:  1111111 new one
         9:  aaaaaaa = 2:  2222222 same
        10:  bbbbbbb ! 3:  3333333 edited
            @@ file
            -old
            +new
        4:  ccccccc < -:  ------- gone
        """
        let e = RangeDiffParser.parse(text)
        XCTAssertEqual(e.map(\.kind), [.added, .same, .changed, .removed])
        XCTAssertEqual(e[1].oldIndex, 9); XCTAssertEqual(e[2].oldIndex, 10)
        XCTAssertEqual(e[2].patchDiff, "@@ file\n-old\n+new")
        XCTAssertNil(e[0].oldHash); XCTAssertNil(e[3].newHash)
    }

    func testEarlierTipsListTheOldVersionsOfAForcePushedRef() async throws {
        try await commit("a.txt", "a\n", "a")
        let first = try await rev("HEAD")
        try await g(["commit", "-q", "--amend", "-m", "a again"])
        let tips = await repo.earlierTips(of: "refs/heads/main")
        XCTAssertTrue(tips.contains(first))
        let headNow = try await rev("HEAD"); XCTAssertFalse(tips.contains(headNow))
    }

    // MARK: History scrub

    func seedSecret() async throws {
        try await commit("keep.txt", "keep\n", "keep")
        try await commit("config/secret.env", "TOKEN=abc\n", "add secret")
        try await commit("keep.txt", "keep 2\n", "more")
        try await g(["tag", "v1"])
        try await g(["checkout", "-q", "-b", "feature"])
        try await commit("f.txt", "f\n", "feature work")
        try await g(["checkout", "-q", "main"])
    }

    func testScrubPreviewListsCommitsRefsAndWarningsAndChangesNothing() async throws {
        try await seedSecret()
        let before = try await rev("HEAD")
        let p = try await repo.scrubPreview(paths: ["config/secret.env"])
        XCTAssertEqual(p.commits.map(\.subject), ["add secret"])
        XCTAssertEqual(Set(p.localBranches), ["main", "feature"]); XCTAssertEqual(p.tags, ["v1"])
        XCTAssertEqual(p.inCurrentTree, ["config/secret.env"])
        XCTAssertTrue(p.warnings.contains { $0.contains("revoke") })
        XCTAssertTrue(p.warnings.contains { $0.contains("tag") })
        let after = try await rev("HEAD"); XCTAssertEqual(before, after)
    }

    func testScrubRemovesTheFileFromEveryBranchAndTagKeepsABundleAndRestores() async throws {
        try await seedSecret()
        let oldMain = try await rev("main")
        let r = try await repo.scrubHistory(paths: ["config/secret.env"])
        XCTAssertFalse(exists("config/secret.env")); XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("keep.txt")), "keep 2\n")
        for ref in ["main", "feature", "v1"] {
            let hit = try await g(["log", "--format=%H", ref, "--", "config/secret.env"]); XCTAssertTrue(hit.isEmpty, ref)
        }
        let newMain = try await rev("main"); XCTAssertNotEqual(newMain, oldMain)
        XCTAssertEqual(r.commitsRewritten, 1)
        // The commit that only added the secret is gone; unrelated commits stay.
        let subjects = try await g(["log", "--format=%s", "main"]).split(separator: "\n").map(String.init)
        XCTAssertEqual(subjects, ["more", "keep", "base"])
        let originals = try await g(["for-each-ref", "refs/original"]); XCTAssertTrue(originals.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: r.bundle))
        let backed = try await rev(r.backupRef); XCTAssertEqual(backed, oldMain)
        XCTAssertTrue(r.guidance.contains { $0.contains("Revoke") })
        XCTAssertTrue(r.restoreCommand.contains(r.bundle))
        // Undo from the bundle.
        try await repo.restoreScrubBackup(bundle: r.bundle)
        let restored = try await rev("main"); XCTAssertEqual(restored, oldMain)
        XCTAssertTrue(exists("config/secret.env"))
    }

    func testScrubCanKeepALocalCopyThatStaysOutOfGit() async throws {
        try await seedSecret()
        _ = try await repo.scrubHistory(paths: ["config/secret.env"], keepLocalCopy: true)
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("config/secret.env")), "TOKEN=abc\n")
        let st = try await g(["status", "--porcelain"]); XCTAssertTrue(st.isEmpty, st)
        let tracked = try await g(["ls-files"]); XCTAssertFalse(tracked.contains("secret.env"))
    }

    func testScrubRefusesDirtyTreeBadPathsAndMissingFilesAndPushCommandsUseLease() async throws {
        try await seedSecret()
        try "dirty\n".write(to: dir.appendingPathComponent("keep.txt"), atomically: true, encoding: .utf8)
        do { _ = try await repo.scrubHistory(paths: ["config/secret.env"]); XCTFail() } catch { XCTAssertEqual(error as? ScrubError, .dirtyTree) }
        try await g(["checkout", "--", "keep.txt"])
        for bad in ["", "../x", "/etc/passwd", "-rf", ".git/config"] {
            do { _ = try await repo.scrubPreview(paths: [bad]); XCTFail(bad) } catch { XCTAssertTrue(error is ScrubError, bad) }
        }
        do { _ = try await repo.scrubHistory(paths: ["nope.txt"]); XCTFail() } catch { XCTAssertEqual(error as? ScrubError, .nothingToRemove) }
        // With an upstream, the guidance names the lease push for that branch.
        let bare = root.appendingPathComponent("o.git")
        try await Shell.check("git", ["init", "-q", "--bare", "-b", "main", bare.path], cwd: root, env: env)
        try await g(["remote", "add", "origin", bare.path]); try await g(["push", "-q", "-u", "origin", "main"])
        let p = try await repo.scrubPreview(paths: ["config/secret.env"])
        XCTAssertEqual(p.remoteBranches, ["origin/main"])
        let r = try await repo.scrubHistory(paths: ["config/secret.env"])
        XCTAssertTrue(r.pushCommands.contains("git push --force-with-lease origin main"))
    }

    // MARK: rerere

    func testRerereToggleGlobalAndPerRepositoryAndRecordedResolutions() async throws {
        let off = await Rerere.globalEnabled(); XCTAssertFalse(off)
        try await Rerere.setGlobal(true)
        let on = await Rerere.globalEnabled(); XCTAssertTrue(on)
        let inherited = await repo.rerereEnabled(); XCTAssertTrue(inherited)
        try await repo.setRerere(false)
        let local = await repo.rerereEnabled(); XCTAssertFalse(local)
        try await repo.setRerere(nil)
        let again = await repo.rerereEnabled(); XCTAssertTrue(again)

        // Record a resolution: conflict, resolve, commit; then see it counted and replayed.
        try await commit("c.txt", "line\n", "c")
        try await g(["checkout", "-q", "-b", "left"]); try await commit("c.txt", "left\n", "left")
        try await g(["checkout", "-q", "main"]); try await g(["checkout", "-q", "-b", "right"]); try await commit("c.txt", "right\n", "right")
        _ = try? await Shell.run("git", ["merge", "left"], cwd: dir, env: env)
        try "both\n".write(to: dir.appendingPathComponent("c.txt"), atomically: true, encoding: .utf8)
        try await g(["add", "c.txt"]); try await g(["commit", "-q", "-m", "merge left"])
        let stats = await repo.rerereStats(); XCTAssertEqual(stats, RerereStats(resolved: 1, pending: 0))
        // Same conflict again: git applies the recorded resolution.
        try await g(["reset", "-q", "--hard", "HEAD~1"])
        _ = try? await Shell.run("git", ["merge", "left"], cwd: dir, env: env)
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("c.txt")), "both\n")
        try await g(["merge", "--abort"])
        try await repo.clearRerere()
        let cleared = await repo.rerereStats(); XCTAssertEqual(cleared, RerereStats(resolved: 0, pending: 0))
    }

    // MARK: Word diff across wrapped lines

    func testReflowedParagraphHighlightsOnlyTheChangedWords() {
        let old = ["The quick brown fox jumps", "over the lazy dog today."]
        let new = ["The quick brown fox", "jumps over the sleepy dog", "today."]
        let s = WordDiff.spans(old: old, new: new)!
        XCTAssertTrue(s.old.allSatisfy(\.isEmpty) == false)
        func words(_ lines: [String], _ spans: [[Range<Int>]]) -> [String] {
            zip(lines, spans).flatMap { l, rs in rs.map { r in String(decoding: Array(l.utf16)[r], as: UTF16.self) } }
        }
        XCTAssertEqual(words(old, s.old), ["lazy"])
        XCTAssertEqual(words(new, s.new), ["sleepy"])
    }

    func testWordSpansJoinNeighboursAndIgnoreWhitespaceOnlyChanges() {
        let a = WordDiff.spans(old: ["a   b c"], new: ["a b c"])!
        XCTAssertTrue(a.old[0].isEmpty && a.new[0].isEmpty)
        let b = WordDiff.spans(old: ["x one two y"], new: ["x three four y"])!
        XCTAssertEqual(b.old[0], [2..<9]); XCTAssertEqual(b.new[0], [2..<12])
        XCTAssertNil(WordDiff.spans(old: [String](repeating: "w", count: 2_000), new: ["z"]))
    }

    func testSideBySideRowsCarryWordSpansForRewrappedBlocks() async throws {
        try await commit("p.txt", "alpha beta gamma\ndelta epsilon\n", "p")
        try await commit("p.txt", "alpha beta\ngamma DELTA epsilon\n", "rewrap")
        let diff = try await repo.show("HEAD").first { $0.path == "p.txt" }!
        let rows = SideBySide.rows(diff.hunks[0]).filter(\.isChange)
        let marked = rows.flatMap { r in (r.rightWords.map { (r.right!.text, $0) }) }.map { String(decoding: Array($0.0.utf16)[$0.1], as: UTF16.self) }
        XCTAssertEqual(marked, ["DELTA"])
    }

    // MARK: Drag and drop

    func testDropOptionsSayWhichBranchToSwitchToFirst() {
        let onCurrent = BranchDrop.options(dragged: "feature", target: "main", current: "main")
        XCTAssertEqual(onCurrent.map(\.kind), [.merge, .rebase])
        XCTAssertNil(onCurrent[0].switchFirst); XCTAssertEqual(onCurrent[1].switchFirst, "feature")
        XCTAssertEqual(onCurrent[0].title, "Merge feature into main"); XCTAssertEqual(onCurrent[1].title, "Rebase feature onto main")
        let fromCurrent = BranchDrop.options(dragged: "main", target: "release", current: "main")
        XCTAssertEqual(fromCurrent[0].switchFirst, "release"); XCTAssertNil(fromCurrent[1].switchFirst)
        let other = BranchDrop.options(dragged: "a", target: "b", current: "main")
        XCTAssertEqual(other.map(\.switchFirst), ["b", "a"])
        XCTAssertTrue(other[1].rewritesHistory); XCTAssertFalse(other[0].rewritesHistory)
    }

    func testDropOptionsNeverRewriteRemoteBranchesOrMergeIntoThem() {
        XCTAssertEqual(BranchDrop.options(dragged: "origin/x", target: "main", current: "main", draggedIsRemote: true).map(\.kind), [.merge])
        XCTAssertTrue(BranchDrop.options(dragged: "main", target: "origin/x", current: "main", targetIsRemote: true).isEmpty)
        XCTAssertTrue(BranchDrop.options(dragged: "main", target: "main", current: "main").isEmpty)
    }
}
