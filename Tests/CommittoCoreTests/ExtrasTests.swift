import XCTest
@testable import CommittoCore

/// Notes, mailmap, attributes, partial clone on an existing repository, plain force push and exports.
final class ExtrasTests: XCTestCase {
    var root: URL!, repoDir: URL!, bare: URL!
    var saved: [String: String?] = [:]
    var repo: GitRepository { GitRepository(url: repoDir) }

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("committo-extras-\(UUID().uuidString)")
        repoDir = root.appendingPathComponent("repo"); bare = root.appendingPathComponent("origin.git")
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        let env = ["HOME": root.path, "GIT_CONFIG_GLOBAL": root.appendingPathComponent("gitconfig").path, "GIT_CONFIG_NOSYSTEM": "1",
                   "GIT_AUTHOR_NAME": "T", "GIT_AUTHOR_EMAIL": "t@example.com", "GIT_COMMITTER_NAME": "T", "GIT_COMMITTER_EMAIL": "t@example.com"]
        for (k, v) in env { saved.updateValue(getenv(k).map { String(cString: $0) }, forKey: k); setenv(k, v, 1) }
        try await g(["init", "-q", "--bare", "-b", "main", bare.path], in: root)
        try await g(["config", "uploadpack.allowFilter", "true"], in: bare)
        try await g(["init", "-q", "-b", "main"])
        try await g(["remote", "add", "origin", "file://" + bare.path])
        try await commit("a.txt", "a\n", "A")
        try await g(["push", "-q", "-u", "origin", "main"])
    }
    override func tearDown() async throws {
        for (k, v) in saved { if let v { setenv(k, v, 1) } else { unsetenv(k) } }
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    @discardableResult func g(_ a: [String], in dir: URL? = nil) async throws -> String { try await Shell.check("git", a, cwd: dir ?? repoDir) }
    func commit(_ file: String, _ content: String, _ msg: String) async throws {
        try content.write(to: repoDir.appendingPathComponent(file), atomically: true, encoding: .utf8)
        try await g(["add", "-A"]); try await g(["commit", "-q", "-m", msg])
    }
    func rev(_ r: String, in dir: URL? = nil) async throws -> String { try await g(["rev-parse", r], in: dir).trimmingCharacters(in: .whitespacesAndNewlines) }

    func testPlainForceReplacesAnUnprotectedBranchAndBacksUpTheOldTip() async throws {
        try await g(["switch", "-q", "-c", "topic"])
        try await commit("t.txt", "1\n", "T1")
        try await repo.push(branch: "topic")
        let old = try await rev("HEAD")
        try await g(["commit", "-q", "--amend", "-m", "T1 again"])
        let backup = try await repo.push(branch: "topic", plainForce: true)
        let remote = try await rev("refs/heads/topic", in: bare), head = try await rev("HEAD")
        XCTAssertEqual(remote, head)
        let kept = try await rev(XCTUnwrap(backup))
        XCTAssertEqual(kept, old)
    }

    func testPlainForceIsRefusedOnProtectedPatternsAndTheDefaultBranch() async throws {
        let tip = try await rev("refs/heads/main", in: bare)
        try await g(["commit", "-q", "--amend", "-m", "rewritten"])
        // main is both a default pattern and the remote HEAD; an empty pattern list must still refuse it.
        for patterns in [CleanupPolicy.defaultProtected, []] {
            do { try await repo.push(plainForce: true, protectedPatterns: patterns); XCTFail("should refuse") }
            catch ResetFlowError.plainForceRefused {}
        }
        let after = try await rev("refs/heads/main", in: bare)
        XCTAssertEqual(after, tip)
        let release = await repo.isProtectedRemoteBranch("release/2", remote: "origin", patterns: CleanupPolicy.defaultProtected)
        XCTAssertTrue(release)
    }

    func testNotesAddReplaceShareAndRemove() async throws {
        let head = try await rev("HEAD")
        let none = await repo.note(for: head)
        XCTAssertNil(none)
        try await repo.setNote("first", for: head)
        try await repo.setNote("reviewed\nby T", for: head)
        let note = await repo.note(for: head)
        XCTAssertEqual(note, "reviewed\nby T")
        try await repo.pushNotes(remote: "origin")
        try await g(["update-ref", "-d", "refs/notes/commits"])
        try await repo.fetchNotes(remote: "origin")
        let back = await repo.note(for: head)
        XCTAssertEqual(back, "reviewed\nby T")
        try await repo.setNote("  ", for: head)
        let removed = await repo.note(for: head)
        XCTAssertNil(removed)
    }

    func testMailmapRenamesAuthorsAndAttributesAreReported() async throws {
        try await repo.writeRepoFile(.mailmap, "Proper Name <proper@example.com> <t@example.com>")
        let log = try await repo.log(limit: 1)
        XCTAssertEqual(log.first?.author, "Proper Name")
        let text = await repo.readRepoFile(.mailmap)
        XCTAssertTrue(text.hasSuffix("\n"))
        try await repo.writeRepoFile(.attributes, "*.png binary\n*.sh text eol=lf\n")
        let sh = try await repo.attributes(of: "run.sh")
        XCTAssertEqual(Set(sh.map { "\($0.name)=\($0.value)" }), ["text=set", "eol=lf"])
        let none = try await repo.attributes(of: "a.txt")
        XCTAssertEqual(none, [])
    }

    func testPartialCloneFilterTurnsOnAndOffForAnExistingRepository() async throws {
        let before = await repo.partialCloneFilter(remote: "origin")
        XCTAssertNil(before)
        try await repo.setPartialCloneFilter("blob:none", remote: "origin")
        let on = await repo.partialCloneFilter(remote: "origin")
        XCTAssertEqual(on, "blob:none")
        try await repo.setPartialCloneFilter(nil, remote: "origin")
        let off = await repo.partialCloneFilter(remote: "origin")
        XCTAssertNil(off)
        let promisor = try await Shell.run("git", ["config", "--get", "remote.origin.promisor"], cwd: repoDir)
        XCTAssertFalse(promisor.ok)
    }

    func testExportZipAndBundle() async throws {
        try await g(["tag", "v1"])
        let zip = root.appendingPathComponent("out.zip")
        try await repo.exportZip("HEAD", to: zip, prefix: "proj")
        XCTAssertEqual(try Data(contentsOf: zip).prefix(2), Data("PK".utf8))
        let all = root.appendingPathComponent("all.bundle")
        try await repo.exportBundle(to: all)
        let clone = root.appendingPathComponent("from-bundle")
        try await g(["clone", "-q", all.path, clone.path], in: root)
        let cloned = try await rev("v1", in: clone), head = try await rev("HEAD")
        XCTAssertEqual(cloned, head)
        let one = root.appendingPathComponent("main.bundle")
        try await repo.exportBundle(to: one, branch: "main")
        let heads = try await g(["bundle", "list-heads", one.path])
        XCTAssertEqual(heads.split(separator: "\n").count, 1)
    }
}
