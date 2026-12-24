import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import CommittoCore

final class ReleaseNotesTests: XCTestCase {
    func testSemVerParsesOrdersAndBumps() {
        XCTAssertNil(SemVer("latest")); XCTAssertNil(SemVer("v1.2"))
        XCTAssertEqual(SemVer("v1.2.3")?.bumped(.major).description, "v2.0.0")
        XCTAssertEqual(SemVer("1.2.3")?.bumped(.minor).description, "1.3.0")
        XCTAssertEqual(SemVer("v1.2.3-rc.1")?.bumped(.patch).description, "v1.2.3")
        XCTAssertLessThan(SemVer("v1.0.0-rc.2")!, SemVer("v1.0.0-rc.10")!)
        XCTAssertLessThan(SemVer("v1.0.0-rc.10")!, SemVer("v1.0.0")!)
        XCTAssertLessThan(SemVer("v1.9.0")!, SemVer("v1.10.0")!)
    }

    func testBumpAndGroupsFromCommitsAndLabels() {
        let c: (String, [String]) -> ReleaseChange = { ReleaseChange(hash: "h", subject: $0, labels: $1) }
        XCTAssertEqual(c("feat(ui): x", []).group, .features)
        XCTAssertEqual(c("fix: x", []).group, .fixes)
        XCTAssertEqual(c("docs: x", []).group, .docs)
        XCTAssertEqual(c("Tidy up", []).group, .other)
        XCTAssertEqual(c("Tidy up", ["enhancement"]).group, .features)
        XCTAssertEqual(c("refactor!: x", []).group, .breaking)
        XCTAssertEqual(ReleaseChange(hash: "h", subject: "fix: x", body: "BREAKING CHANGE: gone").group, .breaking)
        let one = SemVer("v1.0.0"), zero = SemVer("v0.3.0")
        XCTAssertEqual(ReleaseNotes.suggestedBump([c("fix: a", [])], from: one), .patch)
        XCTAssertEqual(ReleaseNotes.suggestedBump([c("feat: a", []), c("fix: b", [])], from: one), .minor)
        XCTAssertEqual(ReleaseNotes.suggestedBump([c("feat!: a", [])], from: one), .major)
        XCTAssertEqual(ReleaseNotes.suggestedBump([c("feat!: a", [])], from: zero), .minor)
        XCTAssertEqual(ReleaseNotes.suggestedVersion(after: nil, bump: .major).description, "v0.1.0")
    }

    func testMarkdownLinksPullRequestsAndMarksAgents() {
        let changes = [ReleaseChange(hash: "a", subject: "feat(ui): timeline (#7)", pr: 7, prURL: "https://x/pull/7"), ReleaseChange(hash: "b", subject: "fix: crash")]
        let who = ReleaseNotes.contributors([("Ada", "ada@example.com"), ("Claude", "noreply@anthropic.com"), ("Ada", "ada@example.com")])
        let md = ReleaseNotes.markdown(changes, contributors: who)
        XCTAssertTrue(md.contains("## Features\n- **ui:** timeline ([#7](https://x/pull/7))"), md)
        XCTAssertTrue(md.contains("## Fixes\n- crash"))
        XCTAssertEqual(who.count, 2); XCTAssertTrue(who.contains { $0.hasSuffix("(agent)") }, "\(who)")
        XCTAssertEqual(ReleaseNotes.prNumber(subject: "Merge pull request #46 from a/b", body: ""), 46)
        XCTAssertEqual(ReleaseNotes.prNumber(subject: "Merge branch 'x'", body: "See merge request g/p!12"), 12)
        XCTAssertNil(ReleaseNotes.prNumber(subject: "Fixes #3 partly", body: ""))
    }

    func testMergeGateShowsSecurityCageOnlyWhenInstalled() {
        let high = Finding(rule: "securitycage.x", title: "t", severity: .high, file: "f", line: 1, snippet: "", advice: "")
        func gate(_ l: MergeReadiness.Local) -> MergeReadiness.Item? {
            MergeReadiness.evaluate(isDraft: false, checks: [], context: MergeContext(), findings: [], local: l).items.first { $0.gate == .securityCage }
        }
        XCTAssertNil(gate(.init()))
        XCTAssertEqual(gate(.init(cageInstalled: true))?.state, .notRun)
        XCTAssertEqual(gate(.init(cageInstalled: true, cageFindings: []))?.state, .passed)
        XCTAssertEqual(gate(.init(cageInstalled: true, cageFindings: [high]))?.state, .failed)
    }
}

final class ReleaseProviderTests: XCTestCase {
    var server: MockServer!
    override func setUp() { server = MockServer.install() }
    override func tearDown() { HTTP.send = { try await URLSession.shared.data(for: $0) } }

    func testGitHubReleasesLabelsAndCreate() async throws {
        let p = GitHubProvider(token: "t")
        server.route("GET /repos/o/r/releases", #"[{"tag_name":"v1.0.0","name":"One","html_url":"u","draft":false,"assets":[{"download_count":3},{"download_count":4}]}]"#)
        server.route("POST /repos/o/r/releases", #"{"tag_name":"v1.1.0","html_url":"u2","draft":true}"#)
        server.route("GET /repos/o/r/pulls/7", #"{"title":"T","labels":[{"name":"bug"}],"html_url":"p"}"#)
        server.route("GET /repos/o/r/issues", #"[{"number":1,"title":"issue"},{"number":2,"title":"blocker","pull_request":{}}]"#)
        let list = try await p.releases(repo: "o/r")
        XCTAssertEqual(list.first?.downloads, 7); XCTAssertEqual(list.first?.assets, 2)
        let made = try await p.createRelease(repo: "o/r", NewRelease(tag: "v1.1.0", name: "n", notes: "body", draft: true))
        XCTAssertTrue(made.isDraft)
        let body = server.body(server.last("POST", containing: "/releases"))
        XCTAssertEqual(body?["tag_name"]?.string, "v1.1.0"); XCTAssertEqual(body?["body"]?.string, "body"); XCTAssertEqual(body?["draft"]?.bool, true)
        let meta = try await p.changeMeta(repo: "o/r", number: 7)
        XCTAssertEqual(meta.labels, ["bug"])
        let open = try await p.openPullRequests(repo: "o/r", label: "release-blocker")
        XCTAssertEqual(open, ["#2 blocker"])
    }

    func testGitLabReleasesAndNoDrafts() async throws {
        let p = GitLabProvider(token: "t")
        server.route("GET /api/v4/projects/g%2Fp/releases", #"[{"tag_name":"v1.0.0","_links":{"self":"u"}}]"#)
        server.route("POST /api/v4/projects/g%2Fp/releases", #"{"tag_name":"v1.1.0","_links":{"self":"u2"}}"#)
        server.route("GET /api/v4/projects/g%2Fp/merge_requests/3", #"{"title":"T","labels":["feature"],"web_url":"m"}"#)
        let list = try await p.releases(repo: "g/p")
        XCTAssertNil(list.first?.downloads)
        let made = try await p.createRelease(repo: "g/p", NewRelease(tag: "v1.1.0", name: "n", notes: "body"))
        XCTAssertEqual(made.url, "u2")
        XCTAssertEqual(server.body(server.last("POST", containing: "releases"))?["description"]?.string, "body")
        let meta = try await p.changeMeta(repo: "g/p", number: 3)
        XCTAssertEqual(meta.labels, ["feature"])
        do { _ = try await p.createRelease(repo: "g/p", NewRelease(tag: "v2.0.0", name: "n", notes: "", draft: true)); XCTFail("drafts") } catch {}
    }
}

/// Real git: the draft, the timeline, and publishing to a bare `origin` with a mock provider.
final class ReleaseGitTests: XCTestCase {
    var server: MockServer!
    var root: URL!
    var saved: [String: String?] = [:]
    var dir: URL { root.appendingPathComponent("repo") }
    var repo: GitRepository { GitRepository(url: dir) }

    override func setUp() async throws {
        server = MockServer.install()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("committo-release-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let env = ["HOME": root.path, "GIT_CONFIG_GLOBAL": root.appendingPathComponent("gitconfig").path, "GIT_CONFIG_NOSYSTEM": "1",
                   "GIT_AUTHOR_NAME": "T", "GIT_AUTHOR_EMAIL": "t@example.com", "GIT_COMMITTER_NAME": "T", "GIT_COMMITTER_EMAIL": "t@example.com"]
        for (k, v) in env { saved.updateValue(getenv(k).map { String(cString: $0) }, forKey: k); setenv(k, v, 1) }
        try await GitRepository.initialize(at: dir)
        let bare = root.appendingPathComponent("origin.git")
        _ = try await Shell.check("git", ["init", "-q", "--bare", "-b", "main", bare.path], cwd: root)
        try await g("remote", "add", "origin", bare.path)
    }
    override func tearDown() async throws {
        HTTP.send = { try await URLSession.shared.data(for: $0) }
        for (k, v) in saved { if let v { setenv(k, v, 1) } else { unsetenv(k) } }
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    func g(_ a: String...) async throws { _ = try await Shell.check("git", a, cwd: dir) }
    func commit(_ file: String, _ message: String) async throws {
        try message.write(to: dir.appendingPathComponent(file), atomically: true, encoding: .utf8)
        try await g("add", "-A"); try await g("commit", "-q", "-m", message)
    }

    func testDraftFollowsMergesAndTimelineCountsCommits() async throws {
        try await commit("a", "chore: start")
        try await g("tag", "-a", "v1.0.0", "-m", "one")
        try await g("checkout", "-q", "-b", "topic")
        try await commit("b", "feat: inside the pull request")
        try await g("checkout", "-q", "main")
        try await g("merge", "-q", "--no-ff", "topic", "-m", "Merge pull request #5 from o/topic\n\nAdd the thing")
        try await commit("c", "fix: direct")

        server.route("GET /repos/o/r/pulls/5", #"{"title":"Add the thing","labels":[],"html_url":"https://x/5"}"#)
        let d = try await repo.releaseDraft(provider: (GitHubProvider(token: "t"), "o/r"))
        XCTAssertEqual(d.previousTag, "v1.0.0"); XCTAssertEqual(d.version.description, "v1.1.0", "the inner feat: counts")
        XCTAssertEqual(d.changes.map(\.subject), ["fix: direct", "Add the thing"])
        XCTAssertTrue(d.notes.contains("Add the thing ([#5](https://x/5))"), d.notes)
        let overridden = try await repo.releaseDraft(bump: .major)
        XCTAssertEqual(overridden.version.description, "v2.0.0")

        try await g("tag", "v1.1.0")
        let timeline = try await repo.tagTimeline()
        let new = try XCTUnwrap(timeline.first { $0.name == "v1.1.0" }), old = try XCTUnwrap(timeline.first { $0.name == "v1.0.0" })
        XCTAssertEqual(new.previous, "v1.0.0"); XCTAssertEqual(new.commitsSincePrevious, 3); XCTAssertFalse(new.isAnnotated)
        XCTAssertNil(old.previous); XCTAssertTrue(old.isAnnotated); XCTAssertFalse(old.isSigned)
    }

    func testChecksReportUnsignedCommitsBlockersAndSecrets() async throws {
        try await commit("a", "chore: start")
        try await g("tag", "v0.1.0")
        try await commit("k.txt", "-----BEGIN RSA PRIVATE KEY-----")
        server.route("GET /repos/o/r/issues", #"[{"number":9,"title":"do not ship","pull_request":{}}]"#)
        server.route("GET /repos/o/r/commits", "{}")
        let provider: (ReleaseProvider, String) = (GitHubProvider(token: "t"), "o/r")
        let d = try await repo.releaseDraft(provider: provider)
        let checks = await repo.releaseChecks(d, provider: provider)
        let by = Dictionary(uniqueKeysWithValues: checks.map { ($0.title, $0.state) })
        XCTAssertEqual(by["Signed commits"], .failed); XCTAssertEqual(by["Release blockers"], .failed); XCTAssertEqual(by["Security scan"], .failed)
    }

    func testPublishTagsPushesAndCreatesTheReleaseOnce() async throws {
        try await commit("a", "feat: first")
        try await g("push", "-q", "-u", "origin", "main")
        server.route("GET /repos/o/r/releases", "[]")
        server.route("POST /repos/o/r/releases", #"{"tag_name":"v0.1.0","html_url":"u"}"#, status: 500)
        let p = GitHubProvider(token: "t"), release = NewRelease(tag: "v0.1.0", name: "v0.1.0", notes: "## Features")
        do { _ = try await repo.publishRelease(release, target: "HEAD", provider: p, slug: "o/r"); XCTFail("provider failed") } catch {}
        // The tag is already there and on the same commit, so trying again finishes the job.
        server.route("POST /repos/o/r/releases", #"{"tag_name":"v0.1.0","html_url":"u"}"#)
        let done = try await repo.publishRelease(release, target: "HEAD", provider: p, slug: "o/r")
        XCTAssertEqual(done.release.url, "u"); XCTAssertFalse(done.signed)
        let remote = await repo.remotesWithTag("v0.1.0")
        XCTAssertEqual(remote.map(\.remote), ["origin"])

        server.route("GET /repos/o/r/releases", #"[{"tag_name":"v0.1.0"}]"#)
        do { _ = try await repo.publishRelease(release, target: "HEAD", provider: p, slug: "o/r"); XCTFail("twice") } catch {}
        try await commit("b", "fix: later")
        server.route("GET /repos/o/r/releases", "[]")
        do { _ = try await repo.publishRelease(release, target: "HEAD", provider: p, slug: "o/r"); XCTFail("tag elsewhere") }
        catch { XCTAssertEqual(error as? TagError, .exists("v0.1.0")) }
    }

    func testReleaseActionsWorkWithoutAnAccount() async throws {
        try await commit("a", "feat: first")
        let args: JSONValue = ["repo": .string(dir.path)]
        let draft = try await ActionRegistry.standard.action("release_draft")!.handler(ActionArgs(args))
        XCTAssertTrue(draft.contains("version v0.1.0"), draft)
        let list = try await ActionRegistry.standard.action("release_list")!.handler(ActionArgs(args))
        XCTAssertEqual(list, "No tags.")
        XCTAssertEqual(ActionRegistry.standard.action("release_publish")?.tier, .destructive)
        XCTAssertEqual(ActionRegistry.standard.action("securitycage_rollback")?.tier, .write)
    }
}
