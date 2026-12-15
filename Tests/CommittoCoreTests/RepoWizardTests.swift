import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import CommittoCore

/// Repo wizard (SPEC §6): generated files, ruleset payloads per provider (mock HTTP contract tests), and the whole run
/// against a local bare repository with failure injection: disk full, network drop, killed git.
final class RepoWizardTests: XCTestCase {
    var root: URL!
    var saved: [String: String?] = [:]
    var bare: URL { root.appendingPathComponent("me/demo.git") }
    var env: [String: String] {
        ["HOME": root.path, "GIT_CONFIG_GLOBAL": root.appendingPathComponent("gitconfig").path, "GIT_CONFIG_NOSYSTEM": "1",
         "GIT_AUTHOR_NAME": "T", "GIT_AUTHOR_EMAIL": "t@example.com", "GIT_COMMITTER_NAME": "T", "GIT_COMMITTER_EMAIL": "t@example.com"]
    }
    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("committo-wizard-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for (k, v) in env { saved.updateValue(getenv(k).map { String(cString: $0) }, forKey: k); setenv(k, v, 1) }
        try "[protocol \"file\"]\n\tallow = always\n[init]\n\tdefaultBranch = main\n".write(to: root.appendingPathComponent("gitconfig"), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: bare.deletingLastPathComponent(), withIntermediateDirectories: true)
        _ = try await Shell.check("git", ["init", "-q", "--bare", "-b", "main", bare.path])
    }
    override func tearDown() async throws {
        HTTP.send = { try await URLSession.shared.data(for: $0) }
        for (k, v) in saved { if let v { setenv(k, v, 1) } else { unsetenv(k) } }
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    func github() -> GitHubProvider { GitHubProvider(token: "t") }
    func plan(_ name: String = "demo") -> RepoWizardPlan { var p = RepoWizardPlan(folder: root.appendingPathComponent(name), name: name); p.stack = .rust; return p }
    func okRepoJSON(_ name: String = "demo") -> String {
        "{\"full_name\":\"me/\(name)\",\"clone_url\":\"file://\(bare.path)\",\"html_url\":\"https://github.com/me/\(name)\",\"private\":true}"
    }
    func bareHas(_ branch: String) async -> Bool { (try? await Shell.check("git", ["rev-parse", "--verify", "-q", "refs/heads/\(branch)"], cwd: bare)) != nil }
    func json(_ r: URLRequest?) -> JSONValue? { r?.httpBody.flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) } }

    // MARK: pure pieces

    func testLicenseSuggestionAndTemplates() {
        XCTAssertNil(LicenseCatalog.suggest(visibility: .private, stack: .node))
        XCTAssertEqual(LicenseCatalog.suggest(visibility: .public, stack: .node), "MIT")
        XCTAssertEqual(LicenseCatalog.suggest(visibility: .public, stack: .swift), "Apache-2.0")
        let mit = LicenseCatalog.text("MIT", holder: "Ada", year: 2026)!
        XCTAssertTrue(mit.contains("Copyright (c) 2026 Ada") && mit.hasPrefix("MIT License"))
        XCTAssertTrue(LicenseCatalog.text("BSD-3-Clause", holder: "A", year: 1)!.contains("3. Neither the name"))
        XCTAssertFalse(LicenseCatalog.text("BSD-2-Clause", holder: "A", year: 1)!.contains("3. Neither"))
        XCTAssertTrue(LicenseCatalog.text("GPL-3.0-only", holder: "A", year: 1)!.contains("gnu.org/licenses/gpl-3.0.txt"))
        XCTAssertNil(LicenseCatalog.text("Nope", holder: "A", year: 1))
        XCTAssertEqual(Set(LicenseCatalog.all.map(\.spdx)).count, LicenseCatalog.all.count)
    }

    func testStackDetectionAndIgnoreTemplates() throws {
        let d = root.appendingPathComponent("s"); try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        XCTAssertEqual(ProjectStack.detect(in: d), .other)
        try "{}".write(to: d.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
        XCTAssertEqual(ProjectStack.detect(in: d), .node)
        XCTAssertTrue(RepoTemplates.ignores(for: .node).contains("node_modules/"))
        XCTAssertTrue(RepoTemplates.ignores(for: .rust).contains("target/"))
    }

    func testStarterCIPerProviderNamesTheJobs() {
        let gh = RepoTemplates.starterCI(stack: .node, provider: .github, branch: "main")!
        XCTAssertEqual(gh.path, ".github/workflows/ci.yml"); XCTAssertEqual(gh.checkNames, ["build"])
        XCTAssertTrue(gh.contents.contains("actions/setup-node@v4") && gh.contents.contains("branches: [main]") && gh.contents.contains("- run: npm ci"))
        XCTAssertTrue(RepoTemplates.starterCI(stack: .swift, provider: .github, branch: "main")!.contents.contains("macos-15"))
        XCTAssertTrue(RepoTemplates.starterCI(stack: .go, provider: .gitlab, branch: "main")!.contents.contains("image: golang"))
        XCTAssertEqual(RepoTemplates.starterCI(stack: .go, provider: .bitbucket, branch: "main")!.path, "bitbucket-pipelines.yml")
        XCTAssertNil(RepoTemplates.starterCI(stack: .go, provider: .gitea, branch: "main"))
    }

    func testValidation() {
        let w = RepoWizard(provider: nil)
        var p = plan("bad name!")
        XCTAssertFalse(w.validate(p).isEmpty)
        p = plan(); p.defaultBranch = "a..b"; XCTAssertTrue(w.validate(p).contains("That isn't a valid branch name."))
        p = plan(); XCTAssertTrue(w.validate(p).contains { $0.contains("Connect an account") })
        p.publish = false; XCTAssertEqual(w.validate(p), [])
        p.ruleset = .team; XCTAssertTrue(w.validate(p).contains { $0.contains("needs the repository to be created") })
        XCTAssertNotNil(NewRemoteRepo.nameProblem("")); XCTAssertNotNil(NewRemoteRepo.nameProblem("x.git")); XCTAssertNotNil(NewRemoteRepo.nameProblem("ünï"))
        XCTAssertNil(NewRemoteRepo.nameProblem("my-repo_1.x"))
    }

    func testFilesSkipWhatIsAlreadyThere() throws {
        var p = plan(); p.license = "MIT"; p.licenseHolder = "Ada"; p.extras = [.contributing, .codeowners, .dependabot, .prTemplate]; p.starterCI = true; p.owner = "me"
        try FileManager.default.createDirectory(at: p.folder, withIntermediateDirectories: true)
        try "mine".write(to: p.folder.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        let paths = RepoWizard(provider: github()).files(for: p).map(\.path)
        XCTAssertFalse(paths.contains("README.md"))
        XCTAssertEqual(Set(paths), [".gitignore", "LICENSE", "CONTRIBUTING.md", ".github/CODEOWNERS", ".github/dependabot.yml", ".github/pull_request_template.md", ".github/workflows/ci.yml"])
        let gl = RepoWizard(provider: GitLabProvider(token: "t")).files(for: p).map(\.path)
        XCTAssertTrue(gl.contains(".gitlab-ci.yml") && gl.contains("CODEOWNERS") && !gl.contains(".github/dependabot.yml"))
    }

    func testPresetsAndPreviewShowSupportPerProvider() {
        let strict = RulesetSpec.preset(.strict, branch: "main", checks: ["build"])
        XCTAssertTrue(strict.rules.contains(.requirePullRequest(approvals: 2)) && strict.rules.contains(.signedCommits) && strict.rules.contains(.requiredChecks(["build"])))
        XCTAssertEqual(strict.adminBypass, .never)
        XCTAssertEqual(RulesetSpec.preset(.solo, branch: "main", checks: []).rules, [.blockForcePush, .blockDeletion])
        let bb = Rulesets.preview(strict, on: BitbucketProvider(username: "u", token: "t"))
        XCTAssertEqual(bb.unavailable.map(\.rule), [.codeOwnerReview, .linearHistory, .signedCommits].sorted { strict.rules.firstIndex(of: $0)! < strict.rules.firstIndex(of: $1)! })
        XCTAssertFalse(Rulesets.preview(strict, on: github()).lines.contains { !$0.support.isAvailable })
        XCTAssertEqual(github().protectionSupport(for: .linearHistory), .full)
    }

    // MARK: provider contracts

    func testGitHubCreatesUserOrOrgRepositoryAndRulesetPayload() async throws {
        let s = MockServer.install()
        s.route("POST /user/repos", okRepoJSON()); s.route("POST /orgs/acme/repos", okRepoJSON()); s.route("POST /repos/me/demo/rulesets", "{\"id\":1}")
        let gh = github()
        let r = try await gh.createRepository(NewRemoteRepo(name: "demo", description: "d", visibility: .public))
        XCTAssertEqual(r.fullName, "me/demo")
        var b = json(s.last("POST", containing: "/user/repos"))
        XCTAssertEqual(b?["private"]?.bool, false); XCTAssertEqual(b?["name"]?.string, "demo"); XCTAssertEqual(b?["auto_init"]?.bool, false)
        _ = try await gh.createRepository(NewRemoteRepo(name: "demo", visibility: .private, owner: "acme"))
        b = json(s.last("POST", containing: "/orgs/acme/repos")); XCTAssertEqual(b?["private"]?.bool, true)

        let spec = RulesetSpec.preset(.team, branch: "main", checks: ["build"])
        let res = try await Rulesets.apply(spec, repo: "me/demo", on: gh)
        XCTAssertTrue(res.allApplied)
        let body = json(s.last("POST", containing: "/rulesets"))!
        XCTAssertEqual(body["enforcement"]?.string, "active")
        XCTAssertEqual(body["conditions"]?["ref_name"]?["include"]?[0]?.string, "refs/heads/main")
        let types = body["rules"]?.array?.compactMap { $0["type"]?.string } ?? []
        XCTAssertEqual(Set(types), ["pull_request", "required_status_checks", "non_fast_forward", "deletion", "required_linear_history"])
        let pr = body["rules"]?.array?.first { $0["type"]?.string == "pull_request" }
        XCTAssertEqual(pr?["parameters"]?["required_approving_review_count"]?.int, 1)
        let sc = body["rules"]?.array?.first { $0["type"]?.string == "required_status_checks" }
        XCTAssertEqual(sc?["parameters"]?["required_status_checks"]?[0]?["context"]?.string, "build")
        XCTAssertEqual(body["bypass_actors"]?[0]?["bypass_mode"]?.string, "pull_request")
    }

    func testCodeOwnerReviewMergesIntoThePullRequestRule() {
        let spec = RulesetSpec.preset(.strict, branch: "dev", checks: [])
        let p = GitHubProvider.rulesetPayload(spec, rules: spec.rules, name: "x")
        let prs = p["rules"]?.array?.filter { $0["type"]?.string == "pull_request" } ?? []
        XCTAssertEqual(prs.count, 1); XCTAssertEqual(prs.first?["parameters"]?["require_code_owner_review"]?.bool, true)
        XCTAssertEqual(p["bypass_actors"]?.array?.count, 0)
        XCTAssertTrue((p["rules"]?.array ?? []).contains { $0["type"]?.string == "required_signatures" })
    }

    func testRejectedRulesetIsRetriedPerRuleAndReportsWhichFailed() async throws {
        // GitHub refuses the combined ruleset and the signed-commits one; everything else is accepted alone.
        let calls = Locked<[Int]>([])
        HTTP.send = { r in
            let j = r.httpBody.flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) }
            let rules = j?["rules"]?.array ?? []
            calls.withLock { $0.append(rules.count) }
            let bad = rules.count > 1 || rules.contains { $0["type"]?.string == "required_signatures" }
            return (Data((bad ? "{\"message\":\"Invalid rules\"}" : "{\"id\":1}").utf8), HTTPURLResponse(url: r.url!, statusCode: bad ? 422 : 201, httpVersion: nil, headerFields: nil)!)
        }
        let spec = RulesetSpec.preset(.strict, branch: "main", checks: [])
        let res = try await Rulesets.apply(spec, repo: "me/demo", on: github())
        XCTAssertFalse(res.allApplied)
        XCTAssertEqual(res.outcomes.map(\.rule), spec.rules, "reported in preview order")
        for o in res.outcomes {
            if o.rule == .signedCommits { XCTAssertEqual(o.outcome, .failed("Invalid rules")) } else { XCTAssertEqual(o.outcome, .applied, "\(o.rule)") }
        }
        XCTAssertEqual(calls.value.first, spec.rules.count - 1, "combined request first (PR and code-owner rules share one rule)")
    }

    func testGitLabCreatesInNamespaceAndProtects() async throws {
        let s = MockServer.install()
        s.route("GET /api/v4/namespaces?search=acme", "[{\"id\":42,\"path\":\"acme\",\"full_path\":\"acme\"}]")
        s.route("POST /api/v4/projects", "{\"path_with_namespace\":\"acme/demo\",\"http_url_to_repo\":\"https://gitlab.com/acme/demo.git\",\"web_url\":\"https://gitlab.com/acme/demo\",\"visibility\":\"internal\"}")
        s.route("POST /api/v4/projects/acme%2Fdemo/protected_branches", "{}"); s.route("POST /api/v4/projects/acme%2Fdemo/approvals", "{}")
        s.route("PUT /api/v4/projects/acme%2Fdemo", "{}")
        let gl = GitLabProvider(token: "t")
        let r = try await gl.createRepository(NewRemoteRepo(name: "demo", visibility: .internal, owner: "acme"))
        XCTAssertEqual(r.fullName, "acme/demo")
        let b = json(s.last("POST", containing: "/api/v4/projects"))
        XCTAssertEqual(b?["namespace_id"]?.int, 42); XCTAssertEqual(b?["visibility"]?.string, "internal")

        let res = try await Rulesets.apply(RulesetSpec.preset(.team, branch: "main", checks: ["build"]), repo: "acme/demo", on: gl)
        XCTAssertTrue(res.allApplied)
        let prot = json(s.last("POST", containing: "protected_branches"))
        XCTAssertEqual(prot?["name"]?.string, "main"); XCTAssertEqual(prot?["push_access_level"]?.int, 0); XCTAssertEqual(prot?["allow_force_push"]?.bool, false)
        XCTAssertEqual(json(s.last("POST", containing: "/approvals"))?["approvals_before_merge"]?.int, 1)
        let puts = s.requests.filter { $0.httpMethod == "PUT" }.compactMap { json($0) }
        XCTAssertTrue(puts.contains { $0["merge_method"]?.string == "ff" } && puts.contains { $0["only_allow_merge_if_pipeline_succeeds"]?.bool == true })
        XCTAssertEqual(gl.protectionSupport(for: .requirePullRequest(approvals: 1)), .partial("Pushes are closed so changes go through merge requests; approval counts need GitLab Premium."))
    }

    func testGitLabUnknownNamespaceIsAClearError() async {
        let s = MockServer.install(); s.route("GET /api/v4/namespaces?search=nobody", "[]")
        do { _ = try await GitLabProvider(token: "t").createRepository(NewRemoteRepo(name: "x", owner: "nobody")); XCTFail() }
        catch { XCTAssertTrue(error.localizedDescription.contains("no group or user called nobody")) }
    }

    func testGitLabAlreadyProtectedBranchIsUpdatedNotFailed() async throws {
        let s = MockServer.install()
        s.route("POST /api/v4/projects/a%2Fb/protected_branches", "{\"message\":\"Protected branch 'main' already exists\"}", status: 409)
        s.route("PATCH /api/v4/projects/a%2Fb/protected_branches/main", "{}")
        let res = try await Rulesets.apply(RulesetSpec.preset(.solo, branch: "main", checks: []), repo: "a/b", on: GitLabProvider(token: "t"))
        XCTAssertTrue(res.allApplied)
        XCTAssertEqual(json(s.last("PATCH", containing: "protected_branches"))?["allow_force_push"]?.bool, false)
    }

    func testBitbucketRestrictionsAndSkippedRules() async throws {
        let s = MockServer.install()
        s.route("POST /2.0/repositories/ws/demo", "{\"full_name\":\"ws/demo\",\"is_private\":true,\"links\":{\"clone\":[{\"name\":\"https\",\"href\":\"https://bitbucket.org/ws/demo.git\"}],\"html\":{\"href\":\"https://bitbucket.org/ws/demo\"}}}")
        s.route("POST /2.0/repositories/ws/demo/branch-restrictions", "{}")
        let bb = BitbucketProvider(username: "u", token: "t")
        let r = try await bb.createRepository(NewRemoteRepo(name: "Demo", owner: "ws"))
        XCTAssertEqual(r.cloneURL, "https://bitbucket.org/ws/demo.git")
        let res = try await Rulesets.apply(RulesetSpec.preset(.strict, branch: "main", checks: ["build"]), repo: "ws/demo", on: bb)
        let kinds = s.requests.filter { $0.url!.path.hasSuffix("branch-restrictions") }.compactMap { json($0)?["kind"]?.string }
        XCTAssertEqual(Set(kinds), ["force", "delete", "push", "require_approvals_to_merge", "require_passing_builds_to_merge"])
        let skipped = res.outcomes.filter { if case .skipped = $0.outcome { true } else { false } }.map(\.rule)
        XCTAssertEqual(Set(skipped), [.linearHistory, .signedCommits, .codeOwnerReview])
        XCTAssertFalse(res.allApplied)
    }

    func testProvidersWithoutRulesetsSayNoForEveryRule() async throws {
        struct Bare: HostingProvider {
            let kind = ProviderKind.gitea
            func currentUser() async throws -> String { "" }
            func repositories(limit: Int) async throws -> [RemoteRepo] { [] }
            func pullRequests(repo: String, state: String) async throws -> [PullRequest] { [] }
            func pullRequest(repo: String, number: Int) async throws -> PullRequest { throw ProviderError(message: "x") }
            func files(repo: String, number: Int) async throws -> [PRFile] { [] }
            func checks(repo: String, sha: String) async throws -> [CheckRun] { [] }
            func comment(repo: String, number: Int, body: String) async throws {}
        }
        let spec = RulesetSpec.preset(.team, branch: "main", checks: [])
        let res = try await Rulesets.apply(spec, repo: "a/b", on: Bare())
        XCTAssertTrue(res.outcomes.allSatisfy { if case .skipped = $0.outcome { true } else { false } })
        do { _ = try await Bare().createRepository(NewRemoteRepo(name: "x")); XCTFail() } catch { XCTAssertTrue(error.localizedDescription.contains("isn't supported")) }
    }

    // MARK: whole run

    func testEndToEndCreatesCommitsPushesAndProtects() async throws {
        let s = MockServer.install()
        s.route("POST /user/repos", okRepoJSON()); s.route("POST /repos/me/demo/rulesets", "{\"id\":1}")
        var p = plan(); p.visibility = .public; p.license = "MIT"; p.licenseHolder = "Ada"; p.description = "A demo"; p.starterCI = true; p.ruleset = .team; p.extras = [.contributing]
        let steps = Locked<[WizardStep]>([])
        let res = try await RepoWizard(provider: github()).run(p) { s in steps.withLock { $0.append(s) } }
        XCTAssertEqual(steps.value, [.prepare, .files, .commit, .createRemote, .push, .protect])
        for f in [".gitignore", "README.md", "LICENSE", "CONTRIBUTING.md", ".github/workflows/ci.yml"] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: p.folder.appendingPathComponent(f).path), f)
        }
        let readme = try String(contentsOf: p.folder.appendingPathComponent("README.md"), encoding: .utf8)
        XCTAssertTrue(readme.hasPrefix("# demo") && readme.contains("A demo") && readme.contains("cargo test") && readme.contains("MIT License"))
        XCTAssertTrue(try String(contentsOf: p.folder.appendingPathComponent(".gitignore"), encoding: .utf8).contains("target/"))
        let log = try await Shell.check("git", ["log", "--format=%s"], cwd: p.folder)
        XCTAssertEqual(log.trimmingCharacters(in: .whitespacesAndNewlines), "Initial commit")
        let branch = try await Shell.check("git", ["rev-parse", "--abbrev-ref", "main@{upstream}"], cwd: p.folder)
        XCTAssertEqual(branch.trimmingCharacters(in: .whitespacesAndNewlines), "origin/main")
        let bareHead = try await Shell.check("git", ["rev-parse", "main"], cwd: bare).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(bareHead, res.headSHA)
        XCTAssertEqual(res.checkNames, ["build"]); XCTAssertEqual(res.remote?.fullName, "me/demo"); XCTAssertEqual(res.rulesets?.allApplied, true)
        let rules = json(s.last("POST", containing: "/rulesets"))?["rules"]?.array ?? []
        XCTAssertTrue(rules.contains { $0["type"]?.string == "required_status_checks" }, "checks come from the generated CI")
        // The ruleset is applied only after the push, so the branch exists.
        let order = s.requests.compactMap { $0.url?.path }
        XCTAssertEqual(order, ["/user/repos", "/repos/me/demo/rulesets"])
    }

    func testLocalOnlyWizardTouchesNoNetwork() async throws {
        let s = MockServer.install()
        var p = plan(); p.publish = false; p.defaultBranch = "trunk"
        let res = try await RepoWizard(provider: nil).run(p)
        XCTAssertNil(res.remote); XCTAssertTrue(s.requests.isEmpty)
        let b = try await Shell.check("git", ["rev-parse", "--abbrev-ref", "HEAD"], cwd: p.folder)
        XCTAssertEqual(b.trimmingCharacters(in: .whitespacesAndNewlines), "trunk")
    }

    func testAddExistingKeepsFilesAndOnlyAddsMissingOnes() async throws {
        var p = plan("existing"); p.publish = false; p.license = "ISC"
        try FileManager.default.createDirectory(at: p.folder, withIntermediateDirectories: true)
        try "mine\n".write(to: p.folder.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try "build/\n".write(to: p.folder.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        p.ignore = ["build/", "extra/"]
        _ = try await RepoWizard(provider: nil).run(p)
        XCTAssertEqual(try String(contentsOf: p.folder.appendingPathComponent("README.md"), encoding: .utf8), "mine\n")
        XCTAssertEqual(try String(contentsOf: p.folder.appendingPathComponent(".gitignore"), encoding: .utf8), "build/\nextra/\n")
        XCTAssertTrue(FileManager.default.fileExists(atPath: p.folder.appendingPathComponent("LICENSE").path))
    }

    // MARK: failure injection

    func testDiskFullWhileWritingRemovesEverythingAndNeverReachesTheNetwork() async throws {
        let s = MockServer.install()
        let n = Locked(0)
        let deps = RepoWizard.Deps(write: { url, text in
            if n.withLock({ $0 += 1; return $0 }) == 3 { throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC), userInfo: [NSLocalizedDescriptionKey: "No space left on device"]) }
            try RepoWizard.defaultWrite(url, text)
        })
        var p = plan(); p.license = "MIT"; p.extras = [.contributing, .security]
        do { _ = try await RepoWizard(provider: github(), deps: deps).run(p); XCTFail("should fail") }
        catch let e as WizardFailure {
            XCTAssertEqual(e.step, .files); XCTAssertEqual(e.completed, [.prepare]); XCTAssertTrue(e.message.contains("No space left"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: p.folder.path), "a folder the wizard created is removed")
        XCTAssertTrue(s.requests.isEmpty)
    }

    func testDiskFullInAnExistingFolderLeavesYourFilesAlone() async throws {
        var p = plan("keep"); p.publish = false
        try FileManager.default.createDirectory(at: p.folder, withIntermediateDirectories: true)
        try "precious".write(to: p.folder.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        let deps = RepoWizard.Deps(write: { _, _ in throw CocoaError(.fileWriteOutOfSpace) })
        do { _ = try await RepoWizard(provider: nil, deps: deps).run(p); XCTFail() } catch is WizardFailure {}
        XCTAssertEqual(try String(contentsOf: p.folder.appendingPathComponent("notes.txt"), encoding: .utf8), "precious")
        XCTAssertFalse(GitRepository.isRepository(p.folder), "the git repository this run created is removed too")
        XCTAssertFalse(FileManager.default.fileExists(atPath: p.folder.appendingPathComponent("README.md").path))
    }

    func testNetworkDropKeepsTheLocalRepoAndRunningAgainResumes() async throws {
        let dropped = Locked(true)
        let s = MockServer()
        s.route("POST /user/repos", okRepoJSON())
        HTTP.send = { r in
            if dropped.value { throw URLError(.notConnectedToInternet) }
            return s.handle(r)
        }
        var p = plan(); p.starterCI = true
        let wizard = RepoWizard(provider: github())
        do { _ = try await wizard.run(p); XCTFail() }
        catch let e as WizardFailure { XCTAssertEqual(e.step, .createRemote); XCTAssertEqual(e.completed, [.prepare, .files, .commit]) }
        XCTAssertTrue(GitRepository.isRepository(p.folder))
        let first = try await Shell.check("git", ["rev-parse", "HEAD"], cwd: p.folder)
        let bareBefore = await bareHas("main"); XCTAssertFalse(bareBefore)

        dropped.withLock { $0 = false }
        let res = try await wizard.run(p)
        let after = try await Shell.check("git", ["rev-parse", "HEAD"], cwd: p.folder)
        XCTAssertEqual(first, after, "no second commit")
        let bareAfter = await bareHas("main"); XCTAssertTrue(bareAfter)
        XCTAssertEqual(res.remote?.fullName, "me/demo")
        XCTAssertEqual(s.requests.filter { $0.httpMethod == "POST" }.count, 1, "one repository created")
    }

    func testDropBetweenCreateAndPushDoesNotCreateASecondRepository() async throws {
        let s = MockServer.install(); s.route("POST /user/repos", okRepoJSON())
        var p = plan()
        // Push fails: origin points at a path that doesn't exist.
        let bad = MockServer(); bad.route("POST /user/repos", "{\"full_name\":\"me/demo\",\"clone_url\":\"file:///nonexistent/x.git\"}")
        HTTP.send = { bad.handle($0) }
        let wizard = RepoWizard(provider: github())
        do { _ = try await wizard.run(p); XCTFail() } catch let e as WizardFailure { XCTAssertEqual(e.step, .push); XCTAssertTrue(e.completed.contains(.createRemote)) }
        // Fix the remote and resume; the provider is not asked to create anything again.
        _ = try await Shell.check("git", ["remote", "set-url", "origin", "file://\(bare.path)"], cwd: p.folder)
        p.ruleset = .solo
        let s2 = MockServer.install(); s2.route("POST /repos/me/demo/rulesets", "{}")
        let res = try await wizard.run(p)
        let pushed = await bareHas("main"); XCTAssertTrue(pushed)
        XCTAssertEqual(res.rulesets?.allApplied, true)
        XCTAssertFalse(s2.requests.contains { $0.url!.path == "/user/repos" })
    }

    func testKilledGitDuringPushStopsPromptlyAndLeavesALocalCommit() async throws {
        let s = MockServer.install(); s.route("POST /user/repos", okRepoJSON())
        var p = plan(); p.publish = true
        // A pre-push hook that never finishes stands in for a hung network.
        let bad = MockServer(); bad.route("POST /user/repos", "{\"full_name\":\"me/demo\",\"clone_url\":\"file:///nonexistent/x.git\"}")
        HTTP.send = { bad.handle($0) }
        do { _ = try await RepoWizard(provider: github()).run(p) } catch is WizardFailure {}
        _ = try await Shell.check("git", ["remote", "set-url", "origin", "file://\(bare.path)"], cwd: p.folder)
        let hook = p.folder.appendingPathComponent(".git/hooks/pre-push")
        try FileManager.default.createDirectory(at: hook.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "#!/bin/sh\necho $$ > \"\(root.path)/hook.pid\"\nsleep 60\n".write(to: hook, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)

        let started = Date()
        let task = Task { try await RepoWizard(provider: self.github()).run(p) }
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: root.appendingPathComponent("hook.pid").path) { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("hook.pid").path), "git reached the hook")
        task.cancel()
        do { _ = try await task.value; XCTFail("cancelled run must not succeed") } catch {}
        XCTAssertLessThan(Date().timeIntervalSince(started), 30, "git and its hook were killed, not waited for")
        let pid = (try? String(contentsOf: root.appendingPathComponent("hook.pid"), encoding: .utf8)).flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        if let pid {
            // A killed process may linger as a zombie when nothing reaps it (containers without init); that is not alive.
            var alive = true
            for _ in 0..<40 where alive {
                let stat = (try? await Shell.run("ps", ["-o", "stat=", "-p", "\(pid)"]))?.stdout.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                alive = !(stat.isEmpty || stat.hasPrefix("Z"))
                if alive { try await Task.sleep(nanoseconds: 50_000_000) }
            }
            XCTAssertFalse(alive, "no orphaned hook process")
        }
        let pushed = await bareHas("main"); XCTAssertFalse(pushed)
        let head = try await Shell.check("git", ["log", "--format=%s"], cwd: p.folder)
        XCTAssertEqual(head.trimmingCharacters(in: .whitespacesAndNewlines), "Initial commit")
        // With the hook gone the same call finishes the job.
        try FileManager.default.removeItem(at: hook)
        _ = try await RepoWizard(provider: github()).run(p)
        let pushedNow = await bareHas("main"); XCTAssertTrue(pushedNow)
    }

    // MARK: first green CI

    func testWaitForFirstCIPollsUntilChecksFinish() async throws {
        let n = Locked(0)
        HTTP.send = { r in
            let i = n.withLock { $0 += 1; return $0 }
            let body = i <= 2 ? "{\"check_runs\":[]}"
                : i == 3 ? "{\"check_runs\":[{\"name\":\"build\",\"status\":\"in_progress\"}]}"
                : "{\"check_runs\":[{\"name\":\"build\",\"status\":\"completed\",\"conclusion\":\"success\"}]}"
            return (Data(body.utf8), HTTPURLResponse(url: r.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let slept = Locked<[TimeInterval]>([])
        let w = RepoWizard(provider: github(), deps: .init(sleep: { d in slept.withLock { $0.append(d) } }))
        let r = try await w.waitForFirstCI(repo: "me/demo", sha: "abc", timeout: 100, interval: 5)
        XCTAssertEqual(r, .passed); XCTAssertEqual(slept.value, [5, 5, 5])
    }

    func testWaitForFirstCIReportsFailuresTimeoutsAndNoChecks() async throws {
        let s = MockServer.install()
        let w = RepoWizard(provider: github(), deps: .init(sleep: { _ in }))
        s.route("GET /repos/o/r/commits/f/check-runs", "{\"check_runs\":[{\"name\":\"build\",\"status\":\"completed\",\"conclusion\":\"failure\"},{\"name\":\"lint\",\"status\":\"completed\",\"conclusion\":\"success\"}]}")
        let failed = try await w.waitForFirstCI(repo: "o/r", sha: "f", timeout: 20, interval: 10)
        XCTAssertEqual(failed, .failed(["build"]))
        s.route("GET /repos/o/r/commits/p/check-runs", "{\"check_runs\":[{\"name\":\"build\",\"status\":\"queued\"}]}")
        let slow = try await w.waitForFirstCI(repo: "o/r", sha: "p", timeout: 20, interval: 10)
        XCTAssertEqual(slow, .timedOut)
        s.route("GET /repos/o/r/commits/n/check-runs", "{\"check_runs\":[]}")
        let none = try await w.waitForFirstCI(repo: "o/r", sha: "n", timeout: 20, interval: 10)
        XCTAssertEqual(none, .noChecks)
    }
}

private extension Locked { var value: State { withLock { $0 } } }
