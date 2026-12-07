import XCTest
@testable import CommittoCore

/// The commit composer against real git: templates, co-author trailers, signoff, message history, checks, fixup/squash, empty commits.
final class CommitComposerTests: XCTestCase {
    var root: URL!
    var saved: [String: String?] = [:]
    var dir: URL { root.appendingPathComponent("repo") }
    var repo: GitRepository { GitRepository(url: dir) }
    var env: [String: String] {
        ["HOME": root.path, "GIT_CONFIG_GLOBAL": root.appendingPathComponent("gitconfig").path, "GIT_CONFIG_NOSYSTEM": "1",
         "GIT_AUTHOR_NAME": "T", "GIT_AUTHOR_EMAIL": "t@example.com", "GIT_COMMITTER_NAME": "T", "GIT_COMMITTER_EMAIL": "t@example.com"]
    }

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("committo-composer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for (k, v) in env { saved.updateValue(getenv(k).map { String(cString: $0) }, forKey: k); setenv(k, v, 1) }
        try await GitRepository.initialize(at: dir)
        try await g(["config", "user.email", "t@example.com"])
        try await commit("a.txt", "one\n", "first")
    }
    override func tearDown() async throws {
        for (k, v) in saved { if let v { setenv(k, v, 1) } else { unsetenv(k) } }
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    @discardableResult func g(_ a: [String], env extra: [String: String] = [:]) async throws -> String {
        try await Shell.check("git", a, cwd: dir, env: env.merging(extra) { _, n in n })
    }
    func write(_ f: String, _ c: String) throws { try c.write(to: dir.appendingPathComponent(f), atomically: true, encoding: .utf8) }
    func commit(_ f: String, _ c: String, _ m: String, author: String? = nil) async throws {
        try write(f, c); try await g(["add", "-A"])
        try await g(["commit", "-q", "-m", m] + (author.map { ["--author", $0] } ?? []))
    }
    func message(_ rev: String = "HEAD") async throws -> String { try await g(["log", "-1", "--format=%B", rev]).trimmingCharacters(in: .whitespacesAndNewlines) }
    func count() async throws -> Int { Int(try await g(["rev-list", "--count", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)) ?? -1 }

    // MARK: Templates

    func testGitTemplateAndRepositoryTemplatesListAndStripComments() async throws {
        let tpl = root.appendingPathComponent("tpl.txt")
        try "feat: \n\n# Why is this change needed?\n# Keep the subject under 50.\n".write(to: tpl, atomically: true, encoding: .utf8)
        try await g(["config", "commit.template", tpl.path])
        try repo.saveCommitTemplate(name: "Bug fix", text: "fix: \n\nRoot cause:\n")
        try repo.saveCommitTemplate(name: "Chore", text: "chore: ")
        XCTAssertThrowsError(try repo.saveCommitTemplate(name: "../evil", text: "x"))

        let list = await repo.commitTemplates()
        XCTAssertEqual(list.map(\.name), ["tpl", "Bug fix", "Chore"])
        XCTAssertEqual(list.map(\.source), [.gitConfig, .repository, .repository])
        XCTAssertTrue(list[0].hasComments)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent(".committo/commit-templates/Bug fix.txt").path))

        try await g(["rm", "-q", "--cached", "-r", "--ignore-unmatch", ".committo"])
        try write("b.txt", "b\n"); try await repo.stage(["b.txt"])
        let typed = list[0].text.replacingOccurrences(of: "feat: ", with: "feat: add b")
        try await repo.commit(typed, options: CommitOptions(stripComments: true))
        let m = try await message()
        XCTAssertEqual(m, "feat: add b", "comment lines from the template are not committed")
        XCTAssertEqual(CommitMessage.strippingComments(typed), m, "history keeps what git kept")

        try repo.deleteCommitTemplate(name: "Chore")
        let names = await repo.commitTemplates().map(\.name)
        XCTAssertEqual(names, ["tpl", "Bug fix"])
    }

    // MARK: Co-authors

    func testCoAuthorCandidatesComeFromHistoryWithoutMe() async throws {
        try await commit("b.txt", "b\n", "by ada", author: "Ada <ada@example.com>")
        try await commit("c.txt", "c\n", "by ada again", author: "Ada <ada@example.com>")
        try await commit("d.txt", "d\n", "pair\n\nCo-authored-by: Linus <linus@example.com>")
        let people = await repo.coAuthorCandidates()
        XCTAssertEqual(people.map(\.email), ["ada@example.com", "linus@example.com"], "most commits first; me (t@example.com) left out")
        XCTAssertEqual(people.first?.commits, 2)
        XCTAssertEqual(people.first?.trailerValue, "Ada <ada@example.com>")
    }

    func testCoAuthorTrailersAppendWithoutDuplicatesAndGitParsesThem() async throws {
        let ada = CommitPerson(name: "Ada", email: "ada@example.com"), lin = CommitPerson(name: "Linus", email: "linus@example.com")
        var m = "feat: pair work\n\nA body line."
        m = CommitMessage.adding([.coAuthor(ada)], to: m)
        XCTAssertEqual(m, "feat: pair work\n\nA body line.\n\nCo-authored-by: Ada <ada@example.com>")
        m = CommitMessage.adding([.coAuthor(CommitPerson(name: "ADA L", email: "ADA@example.com")), .coAuthor(lin)], to: m)
        XCTAssertEqual(CommitMessage.coAuthors(in: m).map(\.email), ["ada@example.com", "linus@example.com"], "same email is a duplicate")

        try write("b.txt", "b\n"); try await repo.stage(["b.txt"])
        try await repo.commit(m, options: CommitOptions(signoff: true))
        let committed = try await message()
        let parsed = try await Shell.check("git", ["interpret-trailers", "--parse"], cwd: dir, env: env, stdin: committed)
            .split(separator: "\n").map(String.init)
        XCTAssertEqual(parsed, ["Co-authored-by: Ada <ada@example.com>", "Co-authored-by: Linus <linus@example.com>", "Signed-off-by: T <t@example.com>"])
        XCTAssertEqual(CommitMessage.trailers(in: committed).map(\.line), parsed, "our parser reads what git reads")
        XCTAssertEqual(CommitMessage.adding([.coAuthor(lin)], to: committed), committed, "already credited")

        let removed = CommitMessage.removing([.coAuthor(ada), .coAuthor(lin)], from: committed)
        XCTAssertEqual(removed, "feat: pair work\n\nA body line.\n\nSigned-off-by: T <t@example.com>")
        XCTAssertEqual(CommitMessage.removing([CommitTrailer("Signed-off-by", "T <t@example.com>")], from: removed), "feat: pair work\n\nA body line.")
    }

    func testTrailersGoAboveTemplateCommentsAndSubjectIsNeverATrailer() {
        let p = CommitPerson(name: "Ada", email: "ada@example.com")
        XCTAssertTrue(CommitMessage.trailers(in: "Fix: crash on launch").isEmpty)
        XCTAssertEqual(CommitMessage.adding([.coAuthor(p)], to: "Fix: crash"), "Fix: crash\n\nCo-authored-by: Ada <ada@example.com>")
        XCTAssertEqual(CommitMessage.adding([.coAuthor(p)], to: "fix: x\n\n# Why?\n# Keep it short\n"),
                       "fix: x\n\nCo-authored-by: Ada <ada@example.com>\n\n# Why?\n# Keep it short")
        XCTAssertEqual(CommitMessage.adding([.coAuthor(p)], to: ""), "\n\nCo-authored-by: Ada <ada@example.com>")
    }

    // MARK: Signoff

    func testSignoffDefaultIsRememberedInTheRepositoryConfig() async throws {
        let off = await repo.signoffDefault(); XCTAssertFalse(off)
        try await repo.setSignoffDefault(true)
        let on = await GitRepository(url: dir).signoffDefault(); XCTAssertTrue(on)
        let local = try await g(["config", "--local", "--get", "committo.signoff"]).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(local, "true")
        try await repo.setSignoffDefault(false)
        let again = await repo.signoffDefault(); XCTAssertFalse(again)
    }

    // MARK: Message history

    func testHistoryKeepsTheLastMessagesIncludingAFailedAttemptAndNoSecrets() async throws {
        let h = CommitMessageHistory(directory: root.appendingPathComponent("support"), limit: 3)
        for i in 1...4 { XCTAssertTrue(h.record("msg \(i)", for: dir, failed: false)) }
        XCTAssertEqual(h.entries(for: dir).map(\.message), ["msg 4", "msg 3", "msg 2"], "newest first, capped")

        // Nothing staged: git refuses, and the attempt is what ↑ recalls.
        let attempt = "feat: the one that failed"
        do { try await repo.commit(attempt, options: CommitOptions()); XCTFail("nothing staged") }
        catch { XCTAssertTrue(h.record(attempt, for: dir, failed: true)) }
        XCTAssertEqual(h.last(for: dir)?.message, attempt)
        XCTAssertEqual(h.last(for: dir)?.failed, true)

        try write("b.txt", "b\n"); try await repo.stage(["b.txt"])
        try await repo.commit(attempt, options: CommitOptions())
        h.record(attempt, for: dir, failed: false)
        XCTAssertEqual(h.entries(for: dir).map(\.message), [attempt, "msg 4", "msg 3"], "the retry replaces the failed entry")
        XCTAssertEqual(h.last(for: dir)?.failed, false)

        XCTAssertFalse(h.record("chore: rotate AKIAABCDEFGHIJKLMNOP", for: dir, failed: true), "secrets are never stored")
        XCTAssertFalse(h.record("  \n", for: dir, failed: false))
        XCTAssertEqual(h.entries(for: dir).count, 3)

        let other = root.appendingPathComponent("other")
        XCTAssertTrue(h.entries(for: other).isEmpty, "per repository")
        let files = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("support").path)
        XCTAssertEqual(files.count, 1, "stored outside the repository")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent(".committo").path))
        h.clear(for: dir); XCTAssertNil(h.last(for: dir))
    }

    // MARK: Checks

    func testSubjectLengthAndBodyHints() {
        XCTAssertTrue(CommitMessage.check("fix: short").hints.isEmpty)
        let fifty = String(repeating: "a", count: 50)
        XCTAssertTrue(CommitMessage.check(fifty).hints.isEmpty)
        let c60 = CommitMessage.check(String(repeating: "a", count: 60))
        XCTAssertEqual(c60.subjectLength, 60)
        XCTAssertEqual(c60.hints.map(\.level), [.info, .warning], "over 50, and no body after a long subject")
        XCTAssertEqual(CommitMessage.check(String(repeating: "a", count: 60) + "\n\nWhy it matters.").hints.map(\.level), [.info])
        XCTAssertEqual(CommitMessage.check(String(repeating: "a", count: 60) + "\n\nCo-authored-by: A <a@x.io>").hints.count, 2, "trailers are not a body")
        let c80 = CommitMessage.check(String(repeating: "b", count: 80) + "\n\nbody")
        XCTAssertEqual(c80.worst, .warning)
        XCTAssertTrue(c80.hints[0].text.contains("80"))
        XCTAssertEqual(CommitMessage.check("subject\nbody right away").hints.map(\.text), ["Leave a blank line after the subject."])
        XCTAssertEqual(CommitMessage.check("# comment\nfix: x").subjectLength, 6, "comments are skipped")
    }

    // MARK: Fixup, squash, empty, amend

    func testFixupAndSquashCommitsAutosquashIntoTheirTarget() async throws {
        try await commit("b.txt", "b\n", "add b")
        let target = try await g(["rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)
        try await commit("c.txt", "c\n", "add c")

        try write("b.txt", "b fixed\n"); try await repo.stage(["b.txt"])
        try await repo.commit("", options: CommitOptions(target: .fixup(target)))
        let fixupMessage = try await message()
        XCTAssertEqual(fixupMessage, "fixup! add b")
        try write("b2.txt", "more\n"); try await repo.stage(["b2.txt"])
        try await repo.commit("Also adds b2.", options: CommitOptions(target: .squash(target)))
        let squashMessage = try await message()
        XCTAssertEqual(squashMessage, "squash! add b\n\nAlso adds b2.")
        do { try await repo.commit("x", options: CommitOptions(amend: true, target: .fixup(target))); XCTFail() }
        catch { XCTAssertEqual(error as? CommitComposerError, .amendWithTarget) }

        try await g(["rebase", "-q", "-i", "--autosquash", "HEAD~4"], env: ["GIT_SEQUENCE_EDITOR": "true", "GIT_EDITOR": "true"])
        let n = try await count(); XCTAssertEqual(n, 3, "first, add b (with fixup and squash), add c")
        let folded = try await message("HEAD~1")
        XCTAssertTrue(folded.hasPrefix("add b") && folded.contains("Also adds b2."), folded)
        let files = try await g(["show", "--name-only", "--format=", "HEAD~1"]).split(separator: "\n").map(String.init)
        XCTAssertEqual(Set(files), ["b.txt", "b2.txt"])
        let b = try await g(["show", "HEAD~1:b.txt"]); XCTAssertEqual(b, "b fixed\n")
    }

    func testEmptyCommitNeedsTheOptionAndEmptyMessagesAreRefused() async throws {
        do { try await repo.commit("nothing", options: CommitOptions()); XCTFail("git refuses an empty commit") } catch {}
        try await repo.commit("ci: trigger", options: CommitOptions(allowEmpty: true))
        let n = try await count(); XCTAssertEqual(n, 2)
        let m = try await message(); XCTAssertEqual(m, "ci: trigger")
        do { try await repo.commit("  \n", options: CommitOptions(allowEmpty: true)); XCTFail() }
        catch { XCTAssertEqual(error as? CommitComposerError, .emptyMessage) }
    }

    func testAmendKeepingTheMessageAddsFiles() async throws {
        try await commit("b.txt", "b\n", "add b\n\nwith a body")
        try write("c.txt", "c\n"); try await repo.stage(["c.txt"])
        try await repo.commit("", options: CommitOptions(amend: true, keepMessage: true))
        let m = try await message(); XCTAssertEqual(m, "add b\n\nwith a body")
        let n = try await count(); XCTAssertEqual(n, 2)
        let files = try await g(["show", "--name-only", "--format=", "HEAD"]).split(separator: "\n").map(String.init)
        XCTAssertEqual(Set(files), ["b.txt", "c.txt"])
        try await repo.commit("-leading dash is fine", options: CommitOptions(amend: true))
        let m2 = try await message(); XCTAssertEqual(m2, "-leading dash is fine")
    }
}
