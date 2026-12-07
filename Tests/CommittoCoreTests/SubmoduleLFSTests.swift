import XCTest
@testable import CommittoCore

/// Submodule list, update, sync; LFS patterns, files, download and locks. Real git in a temp HOME with an isolated
/// global config. Tests that need git-lfs skip when it isn't installed; the parsers are tested everywhere.
final class SubmoduleLFSTests: XCTestCase {
    var root: URL!
    var saved: [String: String?] = [:]
    var main: URL { root.appendingPathComponent("main") }
    var repo: GitRepository { GitRepository(url: main) }
    var env: [String: String] {
        ["HOME": root.path, "GIT_CONFIG_GLOBAL": root.appendingPathComponent("gitconfig").path, "GIT_CONFIG_NOSYSTEM": "1",
         "GIT_AUTHOR_NAME": "T", "GIT_AUTHOR_EMAIL": "t@example.com", "GIT_COMMITTER_NAME": "T", "GIT_COMMITTER_EMAIL": "t@example.com"]
    }

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("committo-sublfs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for (k, v) in env { saved.updateValue(getenv(k).map { String(cString: $0) }, forKey: k); setenv(k, v, 1) }
        // Submodules from local paths need the file transport, exactly as a user would enable it for local work.
        try "[protocol \"file\"]\n\tallow = always\n[init]\n\tdefaultBranch = main\n".write(to: root.appendingPathComponent("gitconfig"), atomically: true, encoding: .utf8)
        try await makeRepo("main")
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
    @discardableResult func makeRepo(_ name: String, files: [String: String] = ["a.txt": "a\n"]) async throws -> URL {
        let d = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        try await g(["init", "-q", "-b", "main"], in: d)
        for (f, c) in files { try write(f, c, in: d) }
        try await g(["add", "-A"], in: d); try await g(["commit", "-q", "-m", "init"], in: d)
        return d
    }
    func rev(_ r: String, in d: URL) async throws -> String { try await g(["rev-parse", r], in: d).trimmingCharacters(in: .whitespacesAndNewlines) }
    func addSubmodule(_ src: URL, at path: String) async throws {
        try await g(["submodule", "add", "-q", "file://" + src.path, path]); try await g(["commit", "-q", "-m", "add \(path)"])
    }
    func collect<T>(_ s: AsyncThrowingStream<T, Error>) async throws -> [T] { var out: [T] = []; for try await e in s { out.append(e) }; return out }

    // MARK: Submodules

    func testListShowsURLCommitsAndDirtyState() async throws {
        let lib = try await makeRepo("lib")
        try await addSubmodule(lib, at: "vendor/lib")
        let tip = try await rev("HEAD", in: lib)

        var list = try await repo.submoduleList()
        XCTAssertEqual(list.count, 1)
        var s = try XCTUnwrap(list.first)
        XCTAssertEqual(s.path, "vendor/lib"); XCTAssertEqual(s.name, "vendor/lib")
        XCTAssertEqual(s.url, "file://" + lib.path); XCTAssertEqual(s.activeURL, s.url)
        XCTAssertEqual(s.state, .clean); XCTAssertEqual(s.recorded, tip); XCTAssertEqual(s.checkedOut, tip)
        XCTAssertFalse(s.dirty); XCTAssertFalse(s.needsSync)

        let subDir = main.appendingPathComponent("vendor/lib")
        try write("a.txt", "changed\n", in: subDir)
        try write("new.txt", "n\n", in: subDir)
        list = try await repo.submoduleList()
        s = try XCTUnwrap(list.first)
        XCTAssertTrue(s.modified); XCTAssertTrue(s.untracked); XCTAssertEqual(s.state, .clean)

        // A new commit inside the submodule: checked out differs from what the superproject records.
        try await g(["add", "-A"], in: subDir); try await g(["commit", "-q", "-m", "inside"], in: subDir)
        let inside = try await rev("HEAD", in: subDir)
        list = try await repo.submoduleList()
        s = try XCTUnwrap(list.first)
        XCTAssertEqual(s.state, .outOfDate); XCTAssertEqual(s.recorded, tip); XCTAssertEqual(s.checkedOut, inside)
        XCTAssertFalse(s.dirty)
    }

    func testUpdateInitialisesEachSubmoduleAndOneFailureDoesNotStopTheOthers() async throws {
        let good = try await makeRepo("good"), bad = try await makeRepo("bad")
        try await addSubmodule(bad, at: "a-bad"); try await addSubmodule(good, at: "b-good")
        let clone = root.appendingPathComponent("clone")
        try await g(["clone", "-q", main.path, clone.path], in: root)
        try FileManager.default.removeItem(at: bad)
        let c = GitRepository(url: clone)

        var list = try await c.submoduleList()
        XCTAssertEqual(list.map(\.state), [.uninitialised, .uninitialised])
        XCTAssertEqual(list.map(\.checkedOut), [nil, nil])
        let goodTip = try await rev("HEAD", in: good)
        XCTAssertEqual(list.last?.recorded, goodTip)

        let ev = try await collect(c.updateSubmodules())
        let started = ev.compactMap { if case .started(let p, let i, let n) = $0 { "\(p) \(i)/\(n)" } else { nil } }
        XCTAssertEqual(started, ["a-bad 0/2", "b-good 1/2"])
        let results = ev.compactMap { if case .finished(let r) = $0 { r } else { nil } }
        XCTAssertEqual(results.map(\.path), ["a-bad", "b-good"])
        XCTAssertFalse(results[0].ok); XCTAssertTrue(results[1].ok)

        list = try await c.submoduleList()
        XCTAssertEqual(list.map(\.state), [.uninitialised, .clean])
        XCTAssertEqual(list.last?.checkedOut, goodTip)

        // Update also puts an out-of-date submodule back on the recorded commit.
        let sub = clone.appendingPathComponent("b-good")
        try write("x.txt", "x\n", in: sub); try await g(["add", "-A"], in: sub); try await g(["commit", "-q", "-m", "drift"], in: sub)
        let drifted = try await c.submoduleList().last?.state
        XCTAssertEqual(drifted, .outOfDate)
        _ = try await collect(c.updateSubmodules(paths: ["b-good"]))
        let back = try await c.submoduleList().last
        XCTAssertEqual(back?.state, .clean); XCTAssertEqual(back?.checkedOut, goodTip)
    }

    func testSyncCopiesAChangedURLIntoTheConfig() async throws {
        let lib = try await makeRepo("lib")
        try await addSubmodule(lib, at: "lib")
        let moved = root.appendingPathComponent("moved")
        try FileManager.default.copyItem(at: lib, to: moved)
        try await g(["config", "-f", ".gitmodules", "submodule.lib.url", "file://" + moved.path])
        var list = try await repo.submoduleList()
        var s = try XCTUnwrap(list.first)
        XCTAssertEqual(s.url, "file://" + moved.path); XCTAssertEqual(s.activeURL, "file://" + lib.path)
        XCTAssertTrue(s.needsSync)
        try await repo.syncSubmodules()
        list = try await repo.submoduleList()
        s = try XCTUnwrap(list.first)
        XCTAssertEqual(s.activeURL, "file://" + moved.path); XCTAssertFalse(s.needsSync)
        let inner = try await g(["remote", "get-url", "origin"], in: main.appendingPathComponent("lib")).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(inner, "file://" + moved.path, "sync also repoints the submodule's own origin")
    }

    func testNoSubmodulesIsAnEmptyList() async throws {
        let list = try await repo.submoduleList()
        XCTAssertEqual(list, [])
    }

    func testSubmoduleParsers() {
        let cfg = "submodule.my.lib.path\nvendor/lib\0submodule.my.lib.url\nhttps://x/lib.git\0submodule.my.lib.branch\ndev\0submodule.b.path\nb\0"
        let e = GitRepository.parseGitmodules(cfg)
        XCTAssertEqual(e, [GitmodulesEntry(name: "my.lib", path: "vendor/lib", url: "https://x/lib.git", branch: "dev"), GitmodulesEntry(name: "b", path: "b")])
        let idx = "160000 \(String(repeating: "a", count: 40)) 0\tvendor/lib\0100644 \(String(repeating: "b", count: 40)) 0\tfile.txt\0"
        XCTAssertEqual(GitRepository.parseGitlinks(idx), ["vendor/lib": String(repeating: "a", count: 40)])
        let h = String(repeating: "c", count: 40)
        let st = "1 .M S.MU 160000 160000 160000 \(h) \(h) vendor/lib\01 .M S..U 160000 160000 160000 \(h) \(h) b\01 .M N... 100644 100644 100644 \(h) \(h) f.txt\0"
        let d = GitRepository.parseSubmoduleDirt(st)
        XCTAssertEqual(d["vendor/lib"]?.modified, true); XCTAssertEqual(d["vendor/lib"]?.untracked, true)
        XCTAssertEqual(d["b"]?.modified, false); XCTAssertEqual(d["b"]?.untracked, true)
        XCTAssertNil(d["f.txt"])
    }

    // MARK: LFS (parsers run everywhere)

    func testLFSPatternParsing() {
        let text = "# images\n*.psd filter=lfs diff=lfs merge=lfs -text lockable\n*.txt text\n\"with space/*.bin\" filter=lfs diff=lfs merge=lfs -text\n*.zip -filter\n"
        let p = GitLFS.parsePatterns(text, file: "art/.gitattributes")
        XCTAssertEqual(p, [LFSPattern(pattern: "*.psd", file: "art/.gitattributes", lockable: true),
                           LFSPattern(pattern: "with space/*.bin", file: "art/.gitattributes", lockable: false)])
        XCTAssertNil(GitLFS.patternProblem("*.psd"))
        for bad in ["", "  ", "-x", "!x", "a\nb"] { XCTAssertNotNil(GitLFS.patternProblem(bad), bad) }
    }

    func testLFSFilesLocksAndProgressParsing() {
        let oid = String(repeating: "d", count: 64)
        let files = GitLFS.parseFiles("\(oid) * art/a b.psd (1.5 MB)\n\(oid) - big.bin (2 KB)\n\(oid) - plain.bin\n")
        XCTAssertEqual(files.map(\.path), ["art/a b.psd", "big.bin", "plain.bin"])
        XCTAssertEqual(files.map(\.downloaded), [true, false, false])
        XCTAssertEqual(files.map(\.bytes), [1_500_000, 2_000, nil])
        let o = LFSOverview(installed: true, version: nil, filterConfigured: true, patterns: [], files: files)
        XCTAssertEqual(o.missing.count, 2); XCTAssertEqual(o.missingBytes, 2_000); XCTAssertFalse(o.unused)

        let plain = #"[{"id":"7","path":"b.psd","owner":{"name":"Ann"},"locked_at":"2026-01-02T03:04:05Z"},{"id":"3","path":"a.psd","owner":{"name":"Bo"},"locked_at":"2026-01-02T03:04:05.123Z"}]"#
        let l = GitLFS.parseLocks(plain)
        XCTAssertEqual(l?.map(\.path), ["a.psd", "b.psd"]); XCTAssertEqual(l?.map(\.owner), ["Bo", "Ann"])
        XCTAssertNotNil(l?.first?.lockedAt); XCTAssertNotNil(l?.last?.lockedAt); XCTAssertNil(l?.first?.ours)
        let verify = #"{"ours":[{"id":"1","path":"mine.psd","owner":{"name":"Me"},"locked_at":"2026-01-02T03:04:05Z"}],"theirs":[{"id":"2","path":"x.psd","owner":{"name":"You"}}]}"#
        let v = GitLFS.parseLocks(verify)
        XCTAssertEqual(v?.map(\.ours), [true, false]); XCTAssertEqual(v?.map(\.id), ["1", "2"])
        XCTAssertEqual(GitLFS.parseLocks("[]"), [])
        XCTAssertNil(GitLFS.parseLocks("Locks: none"))

        let p = GitLFS.parseProgress("download 2/4 50/100 art/a b.psd")
        XCTAssertEqual(p?.file, 2); XCTAssertEqual(p?.files, 4); XCTAssertEqual(p?.name, "art/a b.psd")
        XCTAssertEqual(p?.fraction ?? 0, 0.375, accuracy: 0.0001)
        XCTAssertNil(GitLFS.parseProgress("garbage"))
    }

    func testPatternsAreReadWithoutGitLFS() async throws {
        try write(".gitattributes", "*.psd filter=lfs diff=lfs merge=lfs -text\n")
        try write("art/.gitattributes", "*.tif filter=lfs diff=lfs merge=lfs -text lockable\n")
        try await g(["add", "art/.gitattributes"])
        let p = await repo.lfsPatterns()
        XCTAssertEqual(p.map(\.pattern), ["*.psd", "*.tif"]); XCTAssertEqual(p.map(\.file), [".gitattributes", "art/.gitattributes"])
        XCTAssertEqual(p.map(\.lockable), [false, true])
        let o = await repo.lfsOverview()
        XCTAssertEqual(o.installed, GitLFS.isInstalled); XCTAssertEqual(o.patterns, p)
    }

    // MARK: LFS (needs git-lfs)

    func testTrackAndUntrackEditGitattributes() async throws {
        try XCTSkipIf(!GitLFS.isInstalled, "git-lfs not installed")
        try await repo.lfsTrack("*.psd", lockable: true)
        try await repo.lfsTrack("*.bin")
        var p = await repo.lfsPatterns()
        XCTAssertEqual(Set(p.map(\.pattern)), ["*.psd", "*.bin"])
        XCTAssertEqual(p.first { $0.pattern == "*.psd" }?.lockable, true)
        do { try await repo.lfsTrack("-x"); XCTFail("refused") } catch let e as LFSError { XCTAssertEqual(e, .invalidPattern("-x", reason: "it starts with -")) }

        try await repo.lfsUntrack(try XCTUnwrap(p.first { $0.pattern == "*.psd" }))
        p = await repo.lfsPatterns()
        XCTAssertEqual(p.map(\.pattern), ["*.bin"])

        // A nested .gitattributes is edited in place.
        try write("art/.gitattributes", "*.tif filter=lfs diff=lfs merge=lfs -text\n*.txt text\n")
        try await g(["add", "art/.gitattributes"])
        let all = await repo.lfsPatterns()
        let nested = try XCTUnwrap(all.first { $0.file == "art/.gitattributes" })
        try await repo.lfsUntrack(nested)
        let after = await repo.lfsPatterns()
        XCTAssertEqual(after.map(\.pattern), ["*.bin"])
        XCTAssertEqual(try String(contentsOf: main.appendingPathComponent("art/.gitattributes"), encoding: .utf8), "*.txt text\n")
    }

    func testDownloadFetchesMissingObjectsWithProgress() async throws {
        try XCTSkipIf(!GitLFS.isInstalled, "git-lfs not installed")
        try await repo.lfsSetUp()
        try await repo.lfsTrack("*.bin")
        try Data(repeating: 7, count: 8192).write(to: main.appendingPathComponent("big.bin"))
        try Data(repeating: 9, count: 4096).write(to: main.appendingPathComponent("small.bin"))
        try await g(["add", "-A"]); try await g(["commit", "-q", "-m", "bins"])
        let mine = await repo.lfsOverview()
        XCTAssertTrue(mine.filterConfigured)
        XCTAssertEqual(mine.files.map(\.path), ["big.bin", "small.bin"]); XCTAssertEqual(mine.missing.count, 0)

        let clone = root.appendingPathComponent("clone")
        try await Shell.check("git", ["clone", "-q", "file://" + main.path, clone.path], cwd: root, env: env.merging(["GIT_LFS_SKIP_SMUDGE": "1"]) { $1 })
        let c = GitRepository(url: clone)
        try await c.lfsSetUp()
        let before = await c.lfsOverview()
        XCTAssertEqual(before.missing.map(\.path), ["big.bin", "small.bin"])

        let progress = try await collect(c.lfsDownload(include: ["big.bin"]))
        XCTAssertTrue(progress.allSatisfy { (0...1).contains($0.fraction) })
        let mid = await c.lfsOverview()
        XCTAssertEqual(mid.missing.map(\.path), ["small.bin"])

        _ = try await collect(c.lfsDownload())
        let after = await c.lfsOverview()
        XCTAssertEqual(after.missing.count, 0)
        XCTAssertEqual(try Data(contentsOf: clone.appendingPathComponent("small.bin")), Data(repeating: 9, count: 4096))
    }

}
