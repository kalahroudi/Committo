import Foundation

/// Everything the new-repo wizard decides (SPEC §6, mock 5). One value drives preview and run.
public struct RepoWizardPlan: Sendable {
    public enum Extra: String, CaseIterable, Sendable { case contributing, security, codeowners, editorconfig, prTemplate, dependabot, renovate }
    public var folder: URL
    public var name: String
    public var description = ""
    public var visibility: RepoVisibility = .private
    public var owner: String?
    public var defaultBranch = "main"
    public var signInitialCommit = false
    public var commitMessage = "Initial commit"
    public var stack: ProjectStack = .other
    public var license: String?
    public var licenseHolder = ""
    public var gitignore = true
    /// Extra ignore patterns, e.g. from the engine scan of an existing folder.
    public var ignore: [String] = []
    public var readme = true
    /// A README the user reviewed (an AI draft, for example). Nil or blank writes the template.
    public var readmeText: String?
    public var extras: Set<Extra> = []
    public var lfsTrack: [String] = []
    public var starterCI = false
    /// Create the repository on the provider, add `origin` and push.
    public var publish = true
    public var ruleset: RulesetPreset?
    public init(folder: URL, name: String) { self.folder = folder; self.name = name }
}

public struct GeneratedFile: Equatable, Sendable { public let path: String, contents: String }

public enum WizardStep: String, CaseIterable, Sendable, Codable {
    case prepare, files, commit, createRemote, push, protect
    public var label: String {
        switch self {
        case .prepare: "Create the repository"; case .files: "Write files"; case .commit: "First commit"
        case .createRemote: "Create it on the provider"; case .push: "Push"; case .protect: "Apply branch protection"
        }
    }
}

/// A step failed; earlier steps stay done, so running the wizard again resumes where it stopped.
public struct WizardFailure: LocalizedError, Sendable {
    public let step: WizardStep
    public let message: String
    public let completed: [WizardStep]
    public var errorDescription: String? { "\(step.label) failed: \(message)" }
}

public struct WizardResult: Sendable {
    public var repo: GitRepository
    public var remote: RemoteRepo?
    public var rulesets: RulesetResult?
    public var headSHA: String?
    public var checkNames: [String]
    public var written: [String]
}

public enum CIWait: Equatable, Sendable { case passed, failed([String]), timedOut, noChecks }

public struct RepoWizard: Sendable {
    /// Seams for failure injection and for tests that must not sleep.
    public struct Deps: Sendable {
        public var write: @Sendable (URL, String) throws -> Void
        public var sleep: @Sendable (TimeInterval) async throws -> Void
        public init(write: @escaping @Sendable (URL, String) throws -> Void = RepoWizard.defaultWrite,
                    sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64($0 * 1e9)) }) {
            self.write = write; self.sleep = sleep
        }
    }
    public static let defaultWrite: @Sendable (URL, String) throws -> Void = { url, text in
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    public let provider: HostingProvider?
    public let deps: Deps
    public init(provider: HostingProvider?, deps: Deps = Deps()) { self.provider = provider; self.deps = deps }

    // MARK: pure planning

    /// Branch names git accepts and providers don't mangle.
    public static func branchNameProblem(_ n: String) -> String? {
        if n.isEmpty { return "Give the default branch a name." }
        if n.hasPrefix("-") || n.hasPrefix("/") || n.hasSuffix("/") || n.hasSuffix(".") || n.hasSuffix(".lock") || n.contains("..") || n.contains("//") || n.contains("@{") {
            return "That isn't a valid branch name."
        }
        if n.unicodeScalars.contains(where: { $0.value < 33 || $0.value == 127 || "~^:?*[\\".unicodeScalars.contains($0) }) { return "That isn't a valid branch name." }
        return nil
    }

    /// The files the wizard would create in `plan.folder`, skipping any that are already there (Add existing offers only what is missing).
    public func files(for plan: RepoWizardPlan, year: Int = Calendar(identifier: .gregorian).component(.year, from: Date())) -> [GeneratedFile] {
        var out: [GeneratedFile] = []
        let fm = FileManager.default
        func add(_ path: String, _ text: String?) {
            guard let text, !fm.fileExists(atPath: plan.folder.appendingPathComponent(path).path) else { return }
            out.append(GeneratedFile(path: path, contents: text))
        }
        let kind = provider?.kind ?? .github
        if plan.gitignore {
            var seen = Set<String>(), lines: [String] = []
            for p in RepoTemplates.ignores(for: plan.stack) + plan.ignore where seen.insert(p).inserted { lines.append(p) }
            add(".gitignore", lines.joined(separator: "\n") + "\n")
        }
        if plan.readme {
            let own = plan.readmeText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            add("README.md", own.isEmpty ? RepoTemplates.readme(name: plan.name, description: plan.description, stack: plan.stack, license: plan.license) : own + "\n")
        }
        if let l = plan.license { add("LICENSE", LicenseCatalog.text(l, holder: plan.licenseHolder.isEmpty ? plan.owner ?? plan.name : plan.licenseHolder, year: year)) }
        for e in plan.extras.sorted(by: { $0.rawValue < $1.rawValue }) {
            switch e {
            case .contributing: add("CONTRIBUTING.md", RepoTemplates.contributing(name: plan.name, branch: plan.defaultBranch))
            case .security: add("SECURITY.md", RepoTemplates.security(name: plan.name))
            case .codeowners: add(kind == .gitlab ? "CODEOWNERS" : ".github/CODEOWNERS", RepoTemplates.codeowners(owner: plan.owner ?? plan.licenseHolder))
            case .editorconfig: add(".editorconfig", RepoTemplates.editorconfig)
            case .prTemplate: add(kind == .gitlab ? ".gitlab/merge_request_templates/Default.md" : ".github/pull_request_template.md", RepoTemplates.pullRequestTemplate)
            case .dependabot: if kind == .github { add(".github/dependabot.yml", RepoTemplates.dependabot(stack: plan.stack)) }
            case .renovate:
                if !RepoTemplates.otherRenovatePaths.contains(where: { fm.fileExists(atPath: plan.folder.appendingPathComponent($0).path) }) {
                    add("renovate.json", RepoTemplates.renovate)
                }
            }
        }
        if plan.starterCI, let ci = RepoTemplates.starterCI(stack: plan.stack, provider: kind, branch: plan.defaultBranch) { add(ci.path, ci.contents) }
        return out
    }

    /// Status-check names the starter workflow will report; they fill the ruleset's required checks.
    public func checkNames(for plan: RepoWizardPlan) -> [String] {
        guard plan.starterCI, let kind = provider?.kind else { return [] }
        return RepoTemplates.starterCI(stack: plan.stack, provider: kind, branch: plan.defaultBranch)?.checkNames ?? []
    }

    /// The ruleset the plan asks for, with checks filled in from the generated CI.
    public func rulesetSpec(for plan: RepoWizardPlan) -> RulesetSpec? {
        plan.ruleset.map { RulesetSpec.preset($0, branch: plan.defaultBranch, checks: checkNames(for: plan)) }
    }

    /// Problems that stop the wizard before it touches anything.
    public func validate(_ plan: RepoWizardPlan) -> [String] {
        var p: [String] = []
        if let m = NewRemoteRepo.nameProblem(plan.name) { p.append(m) }
        if let m = Self.branchNameProblem(plan.defaultBranch) { p.append(m) }
        if plan.extras.isSuperset(of: [.dependabot, .renovate]) { p.append("Pick Dependabot or Renovate, not both: they would open the same updates twice.") }
        if plan.publish && provider == nil { p.append("Connect an account for this provider first, or untick \"Create on provider\".") }
        if plan.ruleset != nil && !plan.publish { p.append("Branch protection needs the repository to be created on the provider.") }
        if plan.commitMessage.trimmingCharacters(in: .whitespaces).isEmpty { p.append("The first commit needs a message.") }
        return p
    }

    // MARK: run

    /// Creates the repository end to end. Safe to run again after a failure: finished steps are detected and skipped.
    public func run(_ plan: RepoWizardPlan, progress: @Sendable (WizardStep) -> Void = { _ in }) async throws -> WizardResult {
        let problems = validate(plan)
        if let first = problems.first { throw WizardFailure(step: .prepare, message: first, completed: []) }
        var done: [WizardStep] = []
        func fail(_ s: WizardStep, _ e: Error) -> Error {
            if e is CancellationError { return e }
            return WizardFailure(step: s, message: (e as? LocalizedError)?.errorDescription ?? "\(e)", completed: done)
        }
        let fm = FileManager.default
        let folderExisted = fm.fileExists(atPath: plan.folder.path)
        var repo: GitRepository
        var written: [String] = []

        // 1. init + LFS
        progress(.prepare)
        let hadRepo = GitRepository.isRepository(plan.folder)
        do {
            try fm.createDirectory(at: plan.folder, withIntermediateDirectories: true)
            var setup = ProjectSetupPlan(); setup.lfsTrack = plan.lfsTrack; setup.defaultBranch = plan.defaultBranch
            repo = try await GitRepository.prepareProject(at: plan.folder, plan: setup)
        } catch {
            if !folderExisted { try? fm.removeItem(at: plan.folder) }
            throw fail(.prepare, error)
        }
        done.append(.prepare)

        // 2. files: all or nothing. A failure (disk full, permissions) removes what this run wrote.
        progress(.files)
        let toWrite = files(for: plan)
        do {
            for f in toWrite {
                try Task.checkCancellation()
                try deps.write(plan.folder.appendingPathComponent(f.path), f.contents)
                written.append(f.path)
            }
            if plan.gitignore, !plan.ignore.isEmpty, fm.fileExists(atPath: plan.folder.appendingPathComponent(".gitignore").path), !toWrite.contains(where: { $0.path == ".gitignore" }) {
                try repo.appendIgnores(plan.ignore)
            }
        } catch {
            for p in written { try? fm.removeItem(at: plan.folder.appendingPathComponent(p)) }
            if !hadRepo && !folderExisted { try? fm.removeItem(at: plan.folder) }
            else if !hadRepo { try? fm.removeItem(at: plan.folder.appendingPathComponent(".git")) }
            throw fail(.files, error)
        }
        done.append(.files)

        // 3. first commit (so rules have a branch to attach to)
        progress(.commit)
        do {
            if await repo.revParse("HEAD") == nil {
                try await repo.stageAll()
                try await repo.git(["commit"] + (plan.signInitialCommit ? ["-S"] : []) + ["-m", plan.commitMessage])
            }
        } catch { throw fail(.commit, error) }
        done.append(.commit)
        let head = await repo.revParse("HEAD")
        var result = WizardResult(repo: repo, remote: nil, rulesets: nil, headSHA: head, checkNames: checkNames(for: plan), written: written)
        guard plan.publish, let provider else { return result }

        // 4. remote: reuse an `origin` left by an earlier attempt instead of creating a second repository
        progress(.createRemote)
        do {
            if try await repo.remotes().contains("origin") {
                let url = try await repo.git(["remote", "get-url", "origin"]).trimmingCharacters(in: .whitespacesAndNewlines)
                result.remote = RemoteRepo(fullName: Self.fullName(fromRemoteURL: url) ?? plan.name, cloneURL: url, htmlURL: "", description: nil, isPrivate: plan.visibility != .public, updatedAt: Date(), language: nil, stars: 0)
            } else {
                let r = try await provider.createRepository(NewRemoteRepo(name: plan.name, description: plan.description, visibility: plan.visibility, owner: plan.owner))
                try await repo.addRemote("origin", url: r.cloneURL)
                result.remote = r
            }
        } catch { throw fail(.createRemote, error) }
        done.append(.createRemote)

        // 5. push
        progress(.push)
        do { try await repo.push(remote: "origin", branch: plan.defaultBranch, localBranch: plan.defaultBranch, setUpstream: true) }
        catch { throw fail(.push, Self.explainPush(error, workflowFiles: written.contains { $0.hasPrefix(".github/workflows/") })) }
        done.append(.push)

        // 6. rules, after the push so the branch exists. Per-rule failures are results, not errors.
        if let spec = rulesetSpec(for: plan), let remote = result.remote {
            progress(.protect)
            do { result.rulesets = try await Rulesets.apply(spec, repo: remote.fullName, on: provider) }
            catch { throw fail(.protect, error) }
            done.append(.protect)
        }
        return result
    }

    /// `owner/name` from an https or ssh remote URL.
    static func fullName(fromRemoteURL u: String) -> String? {
        var s = u
        if s.hasSuffix(".git") { s.removeLast(4) }
        let parts = s.split(whereSeparator: { $0 == "/" || $0 == ":" }).map(String.init)
        return parts.count >= 2 ? parts.suffix(2).joined(separator: "/") : nil
    }

    static func explainPush(_ e: Error, workflowFiles: Bool) -> Error {
        let m = (e as? LocalizedError)?.errorDescription ?? "\(e)"
        if workflowFiles, m.contains("workflow") && (m.contains("scope") || m.contains("refusing")) {
            return ProviderError(message: "The token can't push workflow files. Add the `workflow` scope to your token, or untick the starter CI. Nothing is lost; run the wizard again to resume.")
        }
        return e
    }

    // MARK: first green CI

    /// Polls the provider until the pushed commit's checks finish. The first check often takes a minute to appear.
    public func waitForFirstCI(repo: String, sha: String, timeout: TimeInterval = 600, interval: TimeInterval = 10) async throws -> CIWait {
        guard let provider else { return .noChecks }
        var waited: TimeInterval = 0, sawAny = false
        while true {
            try Task.checkCancellation()
            let runs = (try? await provider.checks(repo: repo, sha: sha)) ?? []
            if !runs.isEmpty {
                sawAny = true
                if runs.allSatisfy({ $0.status == "completed" }) {
                    let bad = runs.filter { !["success", "neutral", "skipped"].contains($0.conclusion ?? "") }.map(\.name)
                    return bad.isEmpty ? .passed : .failed(bad)
                }
            }
            if waited >= timeout { return sawAny ? .timedOut : .noChecks }
            try await deps.sleep(interval); waited += interval
        }
    }
}
