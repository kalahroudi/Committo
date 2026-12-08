import XCTest
@testable import CommittoCore

/// Side-by-side rows, image sides, branch comparison, content (pickaxe) search and remembered History filters.
final class DiffUpgradeTests: XCTestCase {
    var root: URL!
    var saved: [String: String?] = [:]
    var dir: URL { root.appendingPathComponent("repo") }
    var repo: GitRepository { GitRepository(url: dir) }
    var env: [String: String] {
        ["HOME": root.path, "GIT_CONFIG_GLOBAL": root.appendingPathComponent("gitconfig").path, "GIT_CONFIG_NOSYSTEM": "1",
         "GIT_AUTHOR_NAME": "T", "GIT_AUTHOR_EMAIL": "t@example.com", "GIT_COMMITTER_NAME": "T", "GIT_COMMITTER_EMAIL": "t@example.com"]
    }

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("committo-diffupgrade-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for (k, v) in env { saved.updateValue(getenv(k).map { String(cString: $0) }, forKey: k); setenv(k, v, 1) }
        try await GitRepository.initialize(at: dir)
        try await commit("a.txt", "one\n", "first")
    }
    override func tearDown() async throws {
        for (k, v) in saved { if let v { setenv(k, v, 1) } else { unsetenv(k) } }
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    @discardableResult func g(_ a: [String]) async throws -> String { try await Shell.check("git", a, cwd: dir, env: env) }
    func write(_ f: String, _ c: String) throws { try c.write(to: dir.appendingPathComponent(f), atomically: true, encoding: .utf8) }
    func commit(_ f: String, _ c: String, _ m: String) async throws { try write(f, c); try await g(["add", "-A"]); try await g(["commit", "-q", "-m", m]) }
    func rev(_ r: String) async throws -> String { try await g(["rev-parse", r]).trimmingCharacters(in: .whitespacesAndNewlines) }

    // MARK: Side by side

    func testSideBySidePairsRemovalsWithTheAdditionsAfterThem() {
        let diff = GitParse.diff("""
        diff --git a/f b/f
        --- a/f
        +++ b/f
        @@ -1,6 +1,6 @@
         keep
        -old one
        -old two
        -old three
        +new one
        +new two
         middle
        +only added
         end
        """)
        let rows = SideBySide.rows(diff[0].hunks[0])
        let pairs = rows.map { ($0.left?.text ?? "∅", $0.right?.text ?? "∅") }
        XCTAssertEqual(pairs.map(\.0), ["keep", "old one", "old two", "old three", "middle", "∅", "end"])
        XCTAssertEqual(pairs.map(\.1), ["keep", "new one", "new two", "∅", "middle", "only added", "end"])
        XCTAssertEqual(rows.map(\.isChange), [false, true, true, true, false, true, false])
        // Line numbers stay with their side.
        XCTAssertEqual(rows[1].left?.oldLine, 2); XCTAssertEqual(rows[1].right?.newLine, 2)
        XCTAssertEqual(rows[5].right?.newLine, 5); XCTAssertNil(rows[5].left)
        XCTAssertEqual(Set(rows.map(\.id)).count, rows.count, "row ids are unique")
    }

    func testChangedSpanIsTheMiddleBetweenCommonPrefixAndSuffix() throws {
        let (l, r) = try XCTUnwrap(SideBySide.changedSpan("let x = 1;", "let x = 42;"))
        XCTAssertEqual(l, 8..<9); XCTAssertEqual(r, 8..<10)
        XCTAssertNil(SideBySide.changedSpan("abc", "xyz"), "nothing in common: no span")
        let (al, ar) = try XCTUnwrap(SideBySide.changedSpan("abc", "abXc"))
        XCTAssertEqual(al, 2..<2); XCTAssertEqual(ar, 2..<3)
        // Two emoji sharing a lead surrogate: the change must start on the lead, not split the pair.
        let (el, er) = try XCTUnwrap(SideBySide.changedSpan("a😀b", "a😃b"))
        XCTAssertEqual(el, 1..<3); XCTAssertEqual(er, 1..<3)
    }

    // MARK: Content search

    func testContentSearchFindsCommitsThatAddOrRemoveTextAndRegexLines() async throws {
        try await commit("code.swift", "let answer = 41\n", "add code")
        try await commit("code.swift", "let answer = 42\n", "tweak number")
        try await commit("other.txt", "unrelated\n", "other file")
        try await commit("code.swift", "", "remove code")

        var f = HistoryFilter(scope: .current, content: "answer")
        var page = try await repo.history(f)
        XCTAssertEqual(page.commits.map(\.subject), ["remove code", "add code"], "-S: only where the count of “answer” changed")
        XCTAssertFalse(f.showsGraph)

        f.contentMode = .regex
        f.content = "answer = 4[12]"
        page = try await repo.history(f)
        XCTAssertEqual(page.commits.map(\.subject), ["remove code", "tweak number", "add code"], "-G: every commit touching a matching line")

        f.content = "answer = ("
        XCTAssertNotNil(f.contentProblem)
        f.content = "  "
        XCTAssertNil(f.contentProblem)
        XCTAssertTrue(f.showsGraph, "blank content search does not filter")
    }

    // MARK: Remembered filters

    func testFilterMemoryRoundTripsPerRepositoryAndForgetsTheOldest() throws {
        var m = HistoryFilterMemory()
        let a = HistoryFilter(scope: .ref("main"), author: "ann", content: "TODO", contentMode: .regex)
        m.remember(a, for: "/r/a", now: Date(timeIntervalSince1970: 1))
        m.remember(HistoryFilter(scope: .current), for: "/r/b", now: Date(timeIntervalSince1970: 2))
        m.remember(HistoryFilter(), for: "/r/c")
        XCTAssertEqual(m.count, 2, "the default filter is not stored")

        let back = HistoryFilterMemory(data: m.encoded())
        XCTAssertEqual(back, m)
        XCTAssertEqual(back.filter(for: "/r/a"), a)
        XCTAssertEqual(back.filter(for: "/r/b").scope, .current)
        XCTAssertEqual(back.filter(for: "/nowhere"), HistoryFilter())

        var small = back
        small.limit = 1
        small.remember(HistoryFilter(path: "src"), for: "/r/d", now: Date(timeIntervalSince1970: 3))
        XCTAssertEqual(small.count, 1)
        XCTAssertEqual(small.filter(for: "/r/d").path, "src")
        small.remember(HistoryFilter(), for: "/r/d")
        XCTAssertEqual(small.count, 0, "clearing the filter forgets the repository")

        XCTAssertEqual(HistoryFilterMemory(data: Data("garbage".utf8)).count, 0)
        // A filter saved before content search existed still decodes.
        let old = try JSONDecoder().decode(HistoryFilter.self, from: Data(#"{"scope":{"current":{}},"search":"fix","author":"","path":""}"#.utf8))
        XCTAssertEqual(old, HistoryFilter(scope: .current, search: "fix"))
    }

    func testResolvedDropsADeletedBranchScope() {
        let f = HistoryFilter(scope: .ref("gone"), author: "x")
        XCTAssertEqual(f.resolved(knownRefs: ["main"]), HistoryFilter(scope: .all, author: "x"))
        XCTAssertEqual(f.resolved(knownRefs: ["gone"]), f)
        XCTAssertEqual(HistoryFilter(scope: .current).resolved(knownRefs: []).scope, .current)
    }

    // MARK: Compare branches

    func testCompareSinceForkPointShowsOnlyTheBranchesOwnChanges() async throws {
        try await g(["switch", "-q", "-c", "feature"])
        try await commit("f.txt", "feature\n", "feature work")
        try await commit("a.txt", "one\nfeature line\n", "feature edits a")
        try await g(["switch", "-q", "main"])
        try await commit("m.txt", "main\n", "main moves on")

        let c = try await repo.compare(base: "main", head: "feature")
        XCTAssertEqual(c.ahead.map(\.subject), ["feature edits a", "feature work"])
        XCTAssertEqual(c.behind.map(\.subject), ["main moves on"])
        XCTAssertEqual(c.aheadCount, 2); XCTAssertEqual(c.behindCount, 1)
        XCTAssertEqual(c.files.map(\.path).sorted(), ["a.txt", "f.txt"], "m.txt only changed on main, so it is not part of feature's changes")
        let mergeBase = try await rev("main~1")
        XCTAssertEqual(c.mergeBase, mergeBase); XCTAssertEqual(c.oldSide, mergeBase)

        let tips = try await repo.compare(base: "main", head: "feature", mode: .tips)
        XCTAssertEqual(tips.files.map(\.path).sorted(), ["a.txt", "f.txt", "m.txt"], "tips: m.txt shows as removed on feature")
        XCTAssertTrue(tips.files.first { $0.path == "m.txt" }!.isDeletedFile)
        XCTAssertEqual(tips.oldSide, "main")

        let same = try await repo.compare(base: "main", head: "main")
        XCTAssertTrue(same.isIdentical)
    }

    func testCompareRefusesUnknownRefsAndUnrelatedHistoriesSinceForkPoint() async throws {
        do { _ = try await repo.compare(base: "main", head: "nope"); XCTFail("expected an error") }
        catch let e as GitRepository.CompareError { XCTAssertEqual(e, .unknownRevision("nope")) }

        try await g(["switch", "-q", "--orphan", "island"])
        try await commit("i.txt", "i\n", "island root")
        do { _ = try await repo.compare(base: "main", head: "island"); XCTFail("expected an error") }
        catch let e as GitRepository.CompareError { XCTAssertEqual(e, .unrelated("main", "island")) }
        let tips = try await repo.compare(base: "main", head: "island", mode: .tips)
        XCTAssertNil(tips.mergeBase)
        XCTAssertEqual(tips.aheadCount, 1); XCTAssertEqual(tips.behindCount, 1)
    }

    // MARK: Images

    func testImagePairsForCommitStagedUnstagedRenameAndNewFile() async throws {
        let v1 = Data([0x89, 0x50, 0x4E, 0x47, 0x00, 0x01, 0xFF, 0x0A, 0x00])
        let v2 = Data([0x89, 0x50, 0x4E, 0x47, 0x00, 0x02, 0xFE, 0x0D, 0x0A])
        let v3 = Data([0x89, 0x50, 0x4E, 0x47, 0x03])
        let file = dir.appendingPathComponent("logo.png")
        try v1.write(to: file); try await g(["add", "-A"]); try await g(["commit", "-q", "-m", "logo"])

        let added = try await repo.show("HEAD")
        let addedLogo = try XCTUnwrap(added.first { $0.path == "logo.png" })
        XCTAssertTrue(addedLogo.isImage); XCTAssertTrue(addedLogo.isBinary); XCTAssertTrue(addedLogo.isNewFile)
        let parent = try await rev("HEAD~1")
        let head = try await rev("HEAD")
        var pair = try await repo.imagePair(addedLogo, in: .commit(head, parent: parent))
        XCTAssertNil(pair.old); XCTAssertEqual(pair.new, v1)

        try v2.write(to: file); try await g(["add", "logo.png"])
        try v3.write(to: file)
        let stagedList = try await repo.diff(staged: true)
        let staged = try XCTUnwrap(stagedList.first)
        pair = try await repo.imagePair(staged, in: .staged)
        XCTAssertEqual(pair.old, v1); XCTAssertEqual(pair.new, v2)
        let unstagedList = try await repo.diff()
        let unstaged = try XCTUnwrap(unstagedList.first)
        pair = try await repo.imagePair(unstaged, in: .unstaged)
        XCTAssertEqual(pair.old, v2); XCTAssertEqual(pair.new, v3)

        try await g(["add", "-A"]); try await g(["commit", "-q", "-m", "v3"])
        try await g(["mv", "logo.png", "brand.png"]); try await g(["commit", "-q", "-m", "rename"])
        let renamedList = try await repo.parseDiff(["show", "--no-color", "-M", "--format=", "HEAD"])
        let renamed = try XCTUnwrap(renamedList.first)
        XCTAssertEqual(renamed.path, "brand.png"); XCTAssertEqual(renamed.oldPath, "logo.png")
        let (h2, p2) = (try await rev("HEAD"), try await rev("HEAD~1"))
        pair = try await repo.imagePair(renamed, in: .commit(h2, parent: p2))
        XCTAssertEqual(pair.old, v3); XCTAssertEqual(pair.new, v3)

        try v1.write(to: dir.appendingPathComponent("new.png"))
        let untracked = try XCTUnwrap(repo.untrackedContent("new.png"))
        XCTAssertTrue(untracked.isImage && untracked.isNewFile && untracked.hunks.isEmpty)
        pair = try await repo.imagePair(untracked, in: .unstaged)
        XCTAssertNil(pair.old); XCTAssertEqual(pair.new, v1)

        let missing = try await repo.blob("nope.png", at: .revision("HEAD"))
        XCTAssertNil(missing)
        do { _ = try await repo.blob("brand.png", at: .revision("HEAD"), maxBytes: 2); XCTFail("expected the size cap") }
        catch ShellFailure.outputLimit {}
        XCTAssertFalse(ImageDiff.isImage("notes.txt")); XCTAssertTrue(ImageDiff.isImage("A/B.JPEG"))
    }
}
