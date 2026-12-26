import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import CommittoCore

private struct FakeAgent: AgentBackend {
    let id = "fake", displayName = "Fake", kind = AgentKind.other, isAvailable = true
    let answer: Result<String, ProviderError>
    var seen = Locked<[AgentTask]>([])
    func run(_ task: AgentTask) -> AsyncThrowingStream<AgentEvent, Error> {
        seen.withLock { $0.append(task) }
        return AsyncThrowingStream { c in
            switch answer {
            case .success(let t): c.yield(.finished(AgentResult(text: t))); c.finish()
            case .failure(let e): c.finish(throwing: e)
            }
        }
    }
}

private struct FakeRunner: CIRunner {
    let name = "fake"
    let lines: [String], success: Bool
    var seen = Locked<[CIRunRequest]>([])
    func workflows(in repo: URL) async throws -> [Workflow] { [] }
    func run(_ req: CIRunRequest) -> AsyncThrowingStream<CIEvent, Error> {
        seen.withLock { $0.append(req) }
        return AsyncThrowingStream { c in lines.forEach { c.yield(.log($0)) }; c.yield(.finished(success: success)); c.finish() }
    }
}

/// Renovate, the AI-drafted README and the local `act` run of the generated CI (SPEC §6.4, §6.6).
final class RepoWizardChecksTests: XCTestCase {
    var root: URL!
    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("committo-checks-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".github/workflows"), withIntermediateDirectories: true)
    }
    override func tearDown() async throws { if let root { try? FileManager.default.removeItem(at: root) } }

    func plan() -> RepoWizardPlan {
        var p = RepoWizardPlan(folder: root.appendingPathComponent("demo"), name: "demo"); p.stack = .rust; p.publish = false; return p
    }

    // MARK: Renovate

    func testRenovateIsWrittenForEveryProviderAndNotBesideAnExistingConfig() throws {
        var p = plan(); p.extras = [.renovate]; p.stack = .other
        for provider in [GitHubProvider(token: "t") as any HostingProvider, GitLabProvider(token: "t"), BitbucketProvider(username: "u", token: "t")] {
            let f = RepoWizard(provider: provider).files(for: p).first { $0.path == "renovate.json" }
            let json = try JSONDecoder().decode(JSONValue.self, from: Data(XCTUnwrap(f).contents.utf8))
            XCTAssertEqual(json["extends"]?[0]?.string, "config:recommended")
        }
        try FileManager.default.createDirectory(at: p.folder, withIntermediateDirectories: true)
        try "{}".write(to: p.folder.appendingPathComponent(".renovaterc.json"), atomically: true, encoding: .utf8)
        XCTAssertFalse(RepoWizard(provider: nil).files(for: p).contains { $0.path == "renovate.json" })
    }

    func testDependabotAndRenovateTogetherIsRefused() {
        var p = plan(); p.extras = [.dependabot, .renovate]
        XCTAssertTrue(RepoWizard(provider: nil).validate(p).contains { $0.contains("not both") })
    }

    // MARK: README draft

    func testReviewedReadmeReplacesTheTemplateAndBlankFallsBack() {
        var p = plan(); p.readmeText = "# Mine\n\nReviewed."
        let w = RepoWizard(provider: nil)
        XCTAssertEqual(w.files(for: p).first { $0.path == "README.md" }?.contents, "# Mine\n\nReviewed.\n")
        p.readmeText = "  \n"
        XCTAssertTrue(w.files(for: p).first { $0.path == "README.md" }?.contents.contains("cargo test") == true)
        p.readme = false; p.readmeText = "# Mine"
        XCTAssertFalse(w.files(for: p).contains { $0.path == "README.md" })
    }

    func testDraftSendsOnlyTheShownPromptFromAnEmptyFolder() async throws {
        var p = plan(); p.description = "Counts things"; p.license = "MIT"; p.owner = "secret-org"; p.licenseHolder = "Ada"
        let agent = FakeAgent(answer: .success("```markdown\n# demo\n\n```sh\ncargo test\n```\n```\n"))
        let text = try await ReadmeDraft.draft(agent, plan: p)
        XCTAssertEqual(text, "# demo\n\n```sh\ncargo test\n```", "only the wrapping fence is dropped")
        let task = try XCTUnwrap(agent.seen.value.first)
        XCTAssertEqual(task.prompt, ReadmeDraft.prompt(for: p))
        XCTAssertTrue(task.readOnly && !task.runCommands)
        XCTAssertTrue(task.prompt.contains("Counts things") && task.prompt.contains("Rust") && task.prompt.contains("MIT"))
        XCTAssertFalse(task.prompt.contains("secret-org") || task.prompt.contains("Ada") || task.prompt.contains(root.path), "no owner, holder or paths")
        XCTAssertNotEqual(task.workingDirectory, p.folder)
        XCTAssertFalse(FileManager.default.fileExists(atPath: task.workingDirectory.path), "the scratch folder is removed")
    }

    func testEmptyOrFailedDraftThrows() async {
        for agent in [FakeAgent(answer: .success(" \n")), FakeAgent(answer: .failure(ProviderError(message: "quota")))] {
            do { _ = try await ReadmeDraft.draft(agent, plan: plan()); XCTFail("should throw") } catch {}
        }
    }

    // MARK: local CI

    private func localCI(_ runner: FakeRunner, act: Bool = true, docker: Bool = true, actrc: Bool = false) -> LocalCI {
        LocalCI(deps: .init(runner: runner, actInstalled: { act }, dockerReady: { docker }, hasActConfig: { actrc }))
    }
    private func writeWorkflow() throws {
        try "name: CI\njobs:\n  build:\n    runs-on: ubuntu-latest\n".write(to: root.appendingPathComponent(".github/workflows/ci.yml"), atomically: true, encoding: .utf8)
    }

    func testLocalRunPassesAndFailsAndNamesAnImage() async throws {
        try writeWorkflow()
        for success in [true, false] {
            let runner = FakeRunner(lines: ["step"], success: success), seen = Locked<[String]>([])
            let out = try await localCI(runner).run(folder: root, stack: .rust) { l in seen.withLock { $0.append(l) } }
            XCTAssertEqual(out, success ? .passed : .failed)
            XCTAssertEqual(seen.value, ["step"])
            let req = try XCTUnwrap(runner.seen.value.first)
            XCTAssertEqual([req.workflowFile, req.job, req.event], ["ci.yml", "build", "push"])
            XCTAssertEqual(req.nativeArchitecture, true)
            XCTAssertEqual(req.platforms, ["ubuntu-latest=catthehacker/ubuntu:act-latest"])
        }
        let own = FakeRunner(lines: [], success: true)
        _ = try await localCI(own, actrc: true).run(folder: root, stack: .rust)
        XCTAssertNil(own.seen.value.first?.platforms, "the user's actrc decides")
    }

    func testLocalRunSaysPlainlyWhatIsMissingAndRunsNothing() async throws {
        try writeWorkflow()
        let runner = FakeRunner(lines: [], success: true)
        let cases: [(LocalCI, ProviderKind, String)] = [(localCI(runner, act: false), .github, "act isn't installed"),
                                                        (localCI(runner, docker: false), .github, "Docker isn't running"),
                                                        (localCI(runner), .gitlab, "GitHub Actions")]
        for (ci, provider, expected) in cases {
            guard case .unavailable(let why) = try await ci.run(folder: root, stack: .node, provider: provider) else { XCTFail(expected); continue }
            XCTAssertTrue(why.contains(expected), why)
        }
        XCTAssertTrue(runner.seen.value.isEmpty)
    }

    func testASkippedJobIsNotAPass() async throws {
        try writeWorkflow()
        let runner = FakeRunner(lines: ["🚧  Skipping unsupported platform -- Try running with `-P macos-15=...`"], success: true)
        guard case .unavailable(let why) = try await localCI(runner).run(folder: root, stack: .rust) else { return XCTFail() }
        XCTAssertTrue(why.contains("nothing was tested"))
    }

    #if os(macOS)
    func testSwiftRunsOnThisMacWithoutDocker() async throws {
        try "jobs:\n  build:\n    runs-on: macos-15\n".write(to: root.appendingPathComponent(".github/workflows/ci.yml"), atomically: true, encoding: .utf8)
        let runner = FakeRunner(lines: [], success: true)
        let out = try await localCI(runner, docker: false).run(folder: root, stack: .swift)
        XCTAssertEqual(out, .passed)
        XCTAssertEqual(runner.seen.value.first?.platforms?.last, "macos-15=-self-hosted")
    }
    #endif

    // MARK: runner mappings, shared with the CI Runners pane

    func testMappingsCoverEveryRunnerLabelAndStayInContainersUnlessAsked() {
        let wf = """
        # runs-on: macos-11
        jobs:
          a:
            runs-on: ${{ matrix.os }}
            strategy: { matrix: { os: [ubuntu-22.04, macos-14, macos-latest-xlarge] } }
        """
        let contained = ActRunner.platforms(workflows: [wf], macOnHost: false, hasUserConfig: false)
        XCTAssertEqual(contained, ["ubuntu-22.04=catthehacker/ubuntu:act-22.04", "ubuntu-latest=catthehacker/ubuntu:act-latest"])
        #if os(macOS)
        let mine = ActRunner.platforms(workflows: [wf], macOnHost: true, hasUserConfig: true)
        XCTAssertEqual(mine, ["macos-14=-self-hosted", "macos-latest-xlarge=-self-hosted"])
        #endif
        XCTAssertEqual(ActRunner.platforms(workflows: [], macOnHost: true, hasUserConfig: false), ["ubuntu-latest=catthehacker/ubuntu:act-latest"], "one mapping keeps act from asking")
    }

    func testMappedReadsOnlyTheChosenWorkflow() throws {
        let dir = root.appendingPathComponent(".github/workflows")
        try "runs-on: macos-14\n".write(to: dir.appendingPathComponent("mac.yml"), atomically: true, encoding: .utf8)
        try "runs-on: ubuntu-24.04\n".write(to: dir.appendingPathComponent("linux.yaml"), atomically: true, encoding: .utf8)
        let one = ActRunner.mapped(CIRunRequest(repoPath: root.path, workflowFile: "linux.yaml"), macOnHost: true, hasUserConfig: false)
        XCTAssertEqual(one.platforms, ["ubuntu-24.04=catthehacker/ubuntu:act-24.04", "ubuntu-latest=catthehacker/ubuntu:act-latest"])
        XCTAssertNil(ActRunner.mapped(CIRunRequest(repoPath: root.path, workflowFile: "linux.yaml"), macOnHost: true, hasUserConfig: true).platforms)
        #if os(macOS)
        XCTAssertEqual(ActRunner.mapped(CIRunRequest(repoPath: root.path), macOnHost: true, hasUserConfig: true).platforms, ["macos-14=-self-hosted"])
        #endif
    }

    func testActIsPointedAtTheDockerContextOnlyWhenTheDefaultSocketLeadsNowhere() {
        let colima = ActRunner.dockerOverride(hostSet: false, defaultSocket: false, contextHost: "unix:///h/.colima/default/docker.sock")
        XCTAssertEqual(colima.env, ["DOCKER_HOST": "unix:///h/.colima/default/docker.sock"])
        XCTAssertEqual(colima.args, ["--container-daemon-socket", "-"])
        for (set, socket, host) in [(true, false, "unix:///x"), (false, true, "unix:///x"), (false, false, "ssh://box")] {
            XCTAssertTrue(ActRunner.dockerOverride(hostSet: set, defaultSocket: socket, contextHost: host).env.isEmpty)
        }
    }

    // MARK: starter CI on a project with no code

    /// Runs the workflow's script the way a runner does, with stand-ins for every toolchain that log their calls.
    private func runScript(_ stack: ProjectStack, files: [String: String] = [:], failing: String? = nil) async throws -> (status: Int32, output: String, calls: [String]) {
        let base = root.appendingPathComponent("ci-\(UUID().uuidString)"), project = base.appendingPathComponent("p"), bin = base.appendingPathComponent("bin")
        for d in [project, bin] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        // What the wizard itself writes must not count as source.
        var p = RepoWizardPlan(folder: project, name: "demo"); p.stack = stack; p.publish = false; p.starterCI = true; p.license = "MIT"; p.extras = [.contributing, .renovate]
        for f in RepoWizard(provider: nil).files(for: p) { try RepoWizard.defaultWrite(project.appendingPathComponent(f.path), f.contents) }
        for (n, c) in files { try RepoWizard.defaultWrite(project.appendingPathComponent(n), c) }
        let log = base.appendingPathComponent("calls")
        for tool in ["swift", "npm", "pip", "pytest", "cargo", "go", "mvn", "gradle"] {
            let url = bin.appendingPathComponent(tool)
            try "#!/bin/sh\necho \"\(tool) $*\" >> '\(log.path)'\nexit \(failing == tool ? 1 : 0)\n".write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        let script = "PATH='\(bin.path)':/usr/bin:/bin\n" + RepoTemplates.ciScript(stack).joined(separator: "\n")
        let r = try await Shell.run("/bin/sh", ["-e", "-c", script], cwd: project)
        let calls = (try? String(contentsOf: log, encoding: .utf8))?.split(separator: "\n").map(String.init) ?? []
        return (r.status, r.stdout, calls)
    }

    func testStarterCIPassesOnAFreshProjectInEveryLanguage() async throws {
        for stack in ProjectStack.allCases {
            let r = try await runScript(stack)
            XCTAssertEqual(r.status, 0, "\(stack)")
            XCTAssertEqual(r.calls, [], "\(stack): nothing to build")
            XCTAssertTrue(r.output.contains(stack == .other ? "add your build" : "nothing to build or test"), "\(stack): \(r.output)")
            for provider in [ProviderKind.github, .gitlab, .bitbucket] {
                let yml = try XCTUnwrap(RepoTemplates.starterCI(stack: stack, provider: provider, branch: "main")).contents
                for line in RepoTemplates.ciScript(stack) { XCTAssertTrue(yml.contains(line), "\(provider) \(stack)") }
            }
        }
    }

    func testStarterCIStillFailsOnceThereIsCodeThatFails() async throws {
        let cases: [(ProjectStack, String, String)] = [(.swift, "Package.swift", "swift"), (.node, "index.js", "npm"), (.python, "app.py", "pytest"),
                                                       (.rust, "src/main.rs", "cargo"), (.go, "main.go", "go"), (.java, "pom.xml", "mvn")]
        for (stack, file, tool) in cases {
            let ok = try await runScript(stack, files: [file: ""])
            XCTAssertEqual(ok.status, 0, "\(stack)"); XCTAssertTrue(ok.calls.contains { $0.hasPrefix(tool) }, "\(stack): \(ok.calls)")
            let bad = try await runScript(stack, files: [file: ""], failing: tool)
            XCTAssertNotEqual(bad.status, 0, "\(stack) hides a failure")
        }
    }

    func testWizardActionsOfferTheNewOptions() async throws {
        let action = try XCTUnwrap(ActionRegistry.standard.action("repo_wizard_readme"))
        XCTAssertEqual(action.tier, ActionTier.write, "it sends data to an agent")
        for p in ["dependencies", "readme_text", "run_ci"] { XCTAssertTrue(Actions.wizardParams.contains { $0.name == p }, p) }
        let preview = try XCTUnwrap(ActionRegistry.standard.action("repo_wizard_preview"))
        let out = try await preview.handler(ActionArgs(["folder": .string(root.appendingPathComponent("p").path), "name": "p",
                                                        "dependencies": "renovate", "readme_text": "# Reviewed"]))
        XCTAssertTrue(out.contains("renovate.json") && out.contains("README.md"), out)
    }
}

/// The whole wizard against a real throwaway GitHub repository. Creates one and deletes it again.
/// Opt in: COMMITTO_NETWORK_TESTS=1 and COMMITTO_GITHUB_TOKEN (scopes: repo, workflow, delete_repo).
/// COMMITTO_LIVE_VISIBILITY=public also requires the ruleset to apply (free plans refuse rules on private repositories).
final class RepoWizardLiveTests: XCTestCase {
    func testThrowawayRepositoryOnGitHub() async throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["COMMITTO_NETWORK_TESTS"] == "1", "network test")
        let token = env["COMMITTO_GITHUB_TOKEN"] ?? ""
        try XCTSkipIf(token.isEmpty, "set COMMITTO_GITHUB_TOKEN to create a throwaway repository")
        let visibility = env["COMMITTO_LIVE_VISIBILITY"].flatMap(RepoVisibility.init(rawValue:)) ?? .private

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("committo-live-\(UUID().uuidString)")
        // git pushes with the same token; it is read from the environment and never written to disk.
        let git = ["GIT_CONFIG_COUNT": "2", "GIT_CONFIG_KEY_0": "credential.helper", "GIT_CONFIG_VALUE_0": "",
                   "GIT_CONFIG_KEY_1": "credential.helper",
                   "GIT_CONFIG_VALUE_1": "!f() { echo username=x-access-token; echo \"password=$COMMITTO_GITHUB_TOKEN\"; }; f",
                   "GIT_AUTHOR_NAME": "Committo test", "GIT_AUTHOR_EMAIL": "test@example.com",
                   "GIT_COMMITTER_NAME": "Committo test", "GIT_COMMITTER_EMAIL": "test@example.com"]
        let saved = git.keys.map { ($0, getenv($0).map { String(cString: $0) }) }
        for (k, v) in git { setenv(k, v, 1) }
        defer {
            for (k, v) in saved { if let v { setenv(k, v, 1) } else { unsetenv(k) } }
            try? FileManager.default.removeItem(at: root)
        }

        let provider = GitHubProvider(token: token)
        let owner = try await provider.currentUser()
        let name = "committo-wizard-test-\(UUID().uuidString.prefix(8).lowercased())"
        var p = RepoWizardPlan(folder: root.appendingPathComponent(name), name: name)
        p.description = "Throwaway repository made by a Committo test; safe to delete."
        p.visibility = visibility; p.starterCI = true; p.ruleset = .solo; p.extras = [.renovate]

        func delete() async {
            var req = URLRequest(url: URL(string: "https://api.github.com/repos/\(owner)/\(name)")!)
            req.httpMethod = "DELETE"; req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.setValue("committo-tests", forHTTPHeaderField: "User-Agent")
            let status = ((try? await HTTP.send(req))?.1 as? HTTPURLResponse)?.statusCode
            if status != 204 { XCTFail("Delete \(owner)/\(name) by hand: GitHub answered \(status.map(String.init) ?? "nothing")") }
        }
        do {
            let wizard = RepoWizard(provider: provider)
            let r = try await wizard.run(p)
            let remote = try XCTUnwrap(r.remote)
            XCTAssertTrue(r.written.contains("renovate.json") && r.written.contains(".github/workflows/ci.yml"))
            let rules = try XCTUnwrap(r.rulesets)
            if visibility == .public { XCTAssertTrue(rules.allApplied, "\(rules.outcomes)") } else { XCTAssertFalse(rules.outcomes.isEmpty) }
            let ci = try await wizard.waitForFirstCI(repo: remote.fullName, sha: try XCTUnwrap(r.headSHA))
            XCTAssertEqual(ci, .passed)
        } catch {
            if !FileManager.default.fileExists(atPath: p.folder.appendingPathComponent(".git").path) { throw error }
            await delete(); throw error
        }
        await delete()
    }
}
