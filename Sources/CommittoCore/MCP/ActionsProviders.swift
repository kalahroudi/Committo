import Foundation

extension Actions {
    // MARK: Pull requests, issues, rulesets, wizard
    static let providers: [Action] = [
        Action("pr_list", "List pull requests", "Open pull requests on the repository's provider.", tier: .read,
               params: [.string("state", "open or closed (default open)", choices: ["open", "closed"])], trace: .spec("SPEC §7.1")) { a in
            let (p, slug) = try await RemoteContext.require(a.repo())
            let prs = try await p.pullRequests(repo: slug, state: a.string("state") ?? "open")
            return Fmt.lines(prs.prefix(50).map { "#\($0.number) \($0.title) — \($0.headRef) → \($0.baseRef) by @\($0.author)" }, empty: "No pull requests.")
        },
        Action("pr_checkout", "Check out a pull request", "Check a pull request out on branch pr/<number> in its own worktree. Works offline once synced.", tier: .write,
               params: [.integer("number", "Pull request number", required: true, range: 1...10_000_000)], trace: .spec("SPEC §7.1")) { a in
            let repo = try a.repo()
            let n = a.int("number") ?? 0
            var stale = false
            if let (p, slug) = await RemoteContext.resolve(repo) {
                do { try await repo.syncPullRequest(try await p.pullRequest(repo: slug, number: n), kind: p.kind) }
                catch { if await repo.syncedPullRequestHead(n) == nil { throw error }; stale = true }
            }
            let c = try await repo.checkOutPullRequest(n)
            let note = c.outcome == .keptLocalWork ? " The branch holds local work, so it was not moved." : ""
            return "\(c.branch) at \(c.path.path).\(note)" + (stale ? " Could not sync; this is the last synced copy." : "")
        },
        Action("pr_merge", "Merge a pull request", "Merge a pull request on the provider. Cannot be undone from Committo.", tier: .destructive,
               params: [.integer("number", "Pull request number", required: true, range: 1...10_000_000), .string("method", "Merge method (default merge)", choices: MergeMethod.allCases.map(\.rawValue))],
               trace: .spec("SPEC §7.6")) { a in
            let (p, slug) = try await RemoteContext.require(a.repo())
            try await p.merge(repo: slug, number: a.int("number") ?? 0, method: a.string("method") ?? "merge"); return "Merged #\(a.int("number") ?? 0)."
        },
        Action("issue_list", "List issues", "Issues on the repository's provider, filtered by state, labels and text.", tier: .read,
               params: [.string("state", "open, closed or all (default open)", choices: IssueFilter.State.allCases.map(\.rawValue)), .strings("labels", "Only issues with these labels"), .string("query", "Text to search for", maxLength: 500)],
               trace: .spec("SPEC §7.4")) { a in
            let (p, slug) = try await RemoteContext.require(a.repo())
            let f = IssueFilter(state: IssueFilter.State(rawValue: a.string("state") ?? "open") ?? .open, labels: a.strings("labels") ?? [], query: a.string("query") ?? "")
            let issues = f.apply(try await p.issues(repo: slug, filter: f))
            return Fmt.lines(issues.prefix(50).map { "#\($0.number) [\($0.state)] \($0.title)" + ($0.labels.isEmpty ? "" : " (\($0.labels.joined(separator: ", ")))") }, empty: "No issues.")
        },
        Action("issue_get", "Read an issue", "One issue with its comments, as a prompt-ready text.", tier: .read,
               params: [.integer("number", "Issue number", required: true, range: 1...10_000_000)], trace: .spec("SPEC §7.4")) { a in
            let (p, slug) = try await RemoteContext.require(a.repo())
            let n = a.int("number") ?? 0
            return IssueWork.prompt(issue: try await p.issue(repo: slug, number: n), comments: try await p.issueComments(repo: slug, number: n))
        },
        Action("issue_create", "Create an issue", "Open a new issue on the provider.", tier: .write,
               params: [.string("title", "Title", required: true, maxLength: 500), .string("body", "Body (Markdown)"), .strings("labels", "Labels")], trace: .spec("SPEC §7.4")) { a in
            let (p, slug) = try await RemoteContext.require(a.repo())
            let i = try await p.createIssue(repo: slug, title: try a.require("title"), body: a.string("body") ?? "", labels: a.strings("labels") ?? [])
            return "Created #\(i.number) \(i.url)"
        },
        Action("issue_comment", "Comment on an issue", "Add a comment to an issue.", tier: .write,
               params: [.integer("number", "Issue number", required: true, range: 1...10_000_000), .string("body", "Comment (Markdown)", required: true)], trace: .spec("SPEC §7.4")) { a in
            let (p, slug) = try await RemoteContext.require(a.repo())
            try await p.commentOnIssue(repo: slug, number: a.int("number") ?? 0, body: try a.require("body")); return "Commented."
        },
        Action("ruleset_apply", "Apply branch protection", "Apply a Solo, Team or Strict protection preset to a branch on the provider. Changes who can push.", tier: .destructive,
               params: [.string("preset", "Preset", required: true, choices: RulesetPreset.allCases.map(\.rawValue)), .string("branch", "Branch (default main)", maxLength: 200), .strings("checks", "Required status-check names")],
               trace: .spec("SPEC §6.3")) { a in
            let (p, slug) = try await RemoteContext.require(a.repo())
            let spec = RulesetSpec.preset(RulesetPreset(rawValue: try a.require("preset")) ?? .solo, branch: try a.optionalRef("branch") ?? "main", checks: a.strings("checks") ?? [])
            let res = try await Rulesets.apply(spec, repo: slug, on: p)
            return res.outcomes.map { "\($0.0.title): \($0.1)" }.joined(separator: "\n")
        },
        Action("repo_wizard_preview", "Preview the new-repo wizard", "Check a new-repository plan and list the files the wizard would write. Changes nothing.", tier: .read, repo: false,
               params: wizardParams, trace: .spec("SPEC §6.4")) { a in
            let plan = try wizardPlan(a, publish: false)
            let w = RepoWizard(provider: nil)
            let problems = w.validate(plan)
            var out = (problems.isEmpty ? "Plan is valid." : "Problems:\n" + problems.joined(separator: "\n")) + "\nFiles:\n" + w.files(for: plan).map { "  " + $0.path }.joined(separator: "\n")
            if a.bool("run_ci") { out += "\nLocal CI: " + (await LocalCI().problem(stack: plan.stack, provider: .github) ?? "act can run the starter workflow here.") }
            return out
        },
        Action("repo_wizard_readme", "Draft a README with AI", "Send the new repository's name, description, language and licence to an AI agent and return a README draft to review; pass it back as `readme_text`. With `preview` it only returns what would be sent.", tier: .write, repo: false,
               params: wizardParams + [.string("agent", "Agent id (default: the one chosen in Settings)", maxLength: 100), .boolean("preview", "Only show what would be sent")], trace: .spec("SPEC §6.4")) { a in
            let plan = try wizardPlan(a, publish: false)
            let prompt = ReadmeDraft.prompt(for: plan)
            if a.bool("preview") { return "Would send:\n" + prompt }
            let registry = AgentRegistry()
            let wanted = a.string("agent") ?? UserDefaults.standard.string(forKey: "agentID")
            guard let agent = wanted.flatMap({ registry.backend(id: $0) }).flatMap({ $0.isAvailable ? $0 : nil }) ?? (a.string("agent") == nil ? registry.preferred : nil) else {
                throw ProviderError(message: "No AI agent is available. Without `readme_text` the wizard writes its template README.")
            }
            let text = try await ReadmeDraft.draft(agent, plan: plan)
            return "Sent to \(agent.displayName):\n\(prompt)\n\nDraft:\n\(text)"
        },
        Action("repo_wizard_run", "Create a repository", "Create a local repository with its first commit and generated files; with `publish` also create it on the provider, push it and apply the ruleset.", tier: .write, repo: false,
               params: wizardParams, trace: .catalog(Row.initRepo)) { a in
            var plan = try wizardPlan(a, publish: a.bool("publish"))
            var provider: HostingProvider?
            if plan.publish {
                let kind = ProviderKind(rawValue: a.string("provider") ?? "github") ?? .github
                guard let acct = AccountStore.shared.all().first(where: { $0.provider == kind }), let token = await AccountStore.shared.resolveToken(for: acct) else {
                    throw ProviderError(message: "No \(kind.displayName) account connected. Add one in Settings → Accounts, or leave `publish` off.")
                }
                provider = Providers.make(for: acct, token: token)
            }
            plan.ruleset = a.string("ruleset").flatMap(RulesetPreset.init(rawValue:))
            let res = try await RepoWizard(provider: provider).run(plan)
            var out = "Created \(res.repo.url.path)" + (res.remote.map { "\nRemote: \($0.htmlURL)" } ?? "") + "\nFiles: " + res.written.joined(separator: ", ")
            if a.bool("run_ci") {
                let tail = Locked<[String]>([])
                let outcome = try await LocalCI().run(folder: res.repo.url, stack: plan.stack, provider: provider?.kind ?? .github) { l in
                    tail.withLock { $0.append(l); if $0.count > 40 { $0.removeFirst() } }
                }
                out += "\n" + outcome.summary
                if outcome == .failed { out += "\n" + tail.value.joined(separator: "\n") }
            }
            return out
        },
    ]

    static let wizardParams: [ActionParam] = [
        .string("folder", "Folder for the repository (created if missing)", required: true, maxLength: 4096), .string("name", "Repository name", required: true, maxLength: 200),
        .string("description", "One-line description", maxLength: 500), .string("visibility", "private (default), internal or public", choices: RepoVisibility.allCases.map(\.rawValue)),
        .string("branch", "Default branch (default main)", maxLength: 200), .string("stack", "Project type for README, .gitignore and CI", choices: ProjectStack.allCases.map(\.rawValue)),
        .string("license", "SPDX licence id, e.g. Apache-2.0", maxLength: 100), .boolean("starter_ci", "Add a starter CI workflow"),
        .boolean("publish", "Create it on the provider and push"), .string("provider", "Provider for `publish` (default github)", choices: ["github", "gitlab", "bitbucket"]),
        .string("ruleset", "Protection preset to apply after publishing", choices: RulesetPreset.allCases.map(\.rawValue)),
        .string("dependencies", "Dependency update config: dependabot (GitHub) or renovate", choices: ["dependabot", "renovate"]),
        .string("readme_text", "A reviewed README to write instead of the template", maxLength: 20000),
        .boolean("run_ci", "Run the starter CI locally with act (preview: only say whether it can)"),
    ]

    static func wizardPlan(_ a: ActionArgs, publish: Bool) throws -> RepoWizardPlan {
        var p = RepoWizardPlan(folder: URL(fileURLWithPath: (try a.require("folder") as NSString).expandingTildeInPath), name: try a.require("name"))
        p.description = a.string("description") ?? ""
        p.visibility = a.string("visibility").flatMap(RepoVisibility.init(rawValue:)) ?? .private
        p.defaultBranch = a.string("branch") ?? "main"
        p.stack = a.string("stack").flatMap(ProjectStack.init(rawValue:)) ?? .other
        p.license = a.string("license")
        p.starterCI = a.bool("starter_ci")
        p.publish = publish
        p.readmeText = a.string("readme_text")
        if let d = a.string("dependencies").flatMap(RepoWizardPlan.Extra.init(rawValue:)) { p.extras.insert(d) }
        return p
    }

    // MARK: Security
    static let security: [Action] = [
        Action("security_scan", "Security scan", "Scan uncommitted changes for secrets, risky code patterns and CI red flags.", tier: .read, trace: .spec("SPEC §7.10")) { a in
            let f = try await SecurityScanner().scanWorkingTree(a.repo())
            return f.isEmpty ? "No findings." : f.map(finding).joined(separator: "\n")
        },
        Action("agent_lens", "Agent Lens", "What agents are doing: branches/worktrees with agent attribution, size and liveness.", tier: .read, trace: .spec("SPEC §8")) { a in
            let items = await AgentLens.scan(try a.repo())
            return items.isEmpty ? "No agent branches." : items.map { "\($0.isLive ? "● " : "")\($0.agent.displayName) \($0.branch) — \($0.commits.count) commits, \($0.filesChanged) files +\($0.additions)/-\($0.deletions)" + ($0.worktree.map { " @ \($0)" } ?? "") }.joined(separator: "\n")
        },
        Action("securitycage_status", "SecurityCage status", "SecurityCage install state: pinned version, Node/npm/container readiness, and whether an update is available.", tier: .read, repo: false, trace: .spec("SPEC §7.10")) { _ in
            let sc = SecurityCageManager(); let st = await sc.status()
            var out = "node: \(st.node ?? "missing")\(st.nodeOK ? "" : " (need 22.18+)")  npm: \(st.npm)  container: \(st.container ?? "none")\n"
            out += st.pin.map { "installed \($0.label) (\($0.repo))" } ?? "not installed"
            if st.pin != nil, let u = try? await sc.checkForUpdate() { out += "\nupdate available: \(u.commitsBehind) commit(s) behind -> \(u.remote.sha.prefix(7)) \(u.remote.message)" }
            return out
        },
        Action("securitycage_install", "Install SecurityCage", "Install SecurityCage pinned to the latest commit SHA (or `sha`). Runs npm ci --ignore-scripts and a self-test before activating. Also used to update.", tier: .write, repo: false,
               params: [.string("sha", "Specific commit SHA (default: latest)", maxLength: 64)], trace: .spec("SPEC §7.10")) { a in
            let pin = try await SecurityCageManager().install(sha: a.string("sha"))
            return "Installed \(pin.label) (sha256 \(pin.tarballSHA256.prefix(12))…)"
        },
        Action("securitycage_rollback", "Roll back SecurityCage", "Switch back to the previously installed SecurityCage version.", tier: .write, repo: false, trace: .spec("SPEC §7.10")) { _ in
            let sc = SecurityCageManager(); try sc.rollback()
            return "Rolled back to \(sc.pin()?.label ?? "?")."
        },
        Action("securitycage_scan", "SecurityCage scan", "Run SecurityCage's free offline plan on a repo or PR checkout. Pass `changed_files` to scope to a pull request. PR code is treated as untrusted by default.", tier: .read,
               params: [.strings("changed_files", "Paths changed by the PR"), .boolean("trust_repo_config", "Only for repos you own")], trace: .spec("SPEC §7.10")) { a in
            let res = try await SecurityCageManager().plan(repo: a.repo().url, changed: a.strings("changed_files"), untrusted: !a.bool("trust_repo_config"))
            if res.findings.isEmpty { return "No items. \(res.surfaces) entry point(s) checked." }
            return res.findings.prefix(5).map { "[\($0.severity.label) · \($0.certainty ?? "?")] \($0.title) — \($0.file)\n  fix: \($0.fixPrompt ?? $0.advice)" }.joined(separator: "\n") + "\n\(res.findings.count) item(s) total."
        },
    ]

    // MARK: CI
    static let ci: [Action] = [
        Action("ci_list_workflows", "List CI workflows", "List GitHub Actions jobs runnable locally via act.", tier: .read, trace: .spec("SPEC §7.2")) { a in
            try await ActRunner().workflows(in: a.repo().url).map { "\($0.file) :: \($0.job) (\($0.events))" }.joined(separator: "\n")
        },
        Action("ci_run", "Run CI locally", "Run a workflow/job locally with act (or on a LAN runner if `server` is set). Returns the log tail.", tier: .write,
               params: [.string("workflow", "Workflow file name", maxLength: 300), .string("job", "Job id", maxLength: 200), .string("event", "Event (default push)", maxLength: 100), .string("server", "Name of configured LAN CI server", maxLength: 200)],
               trace: .spec("SPEC §7.2")) { a in
            let r = try a.repo()
            var req = CIRunRequest(repoPath: r.url.path, workflowFile: a.string("workflow"), job: a.string("job"), event: a.string("event") ?? "push")
            req.dryRun = false
            let runner: CIRunner
            if let s = a.string("server"), let cfg = CIServerStore.load().first(where: { $0.name == s }), let rr = cfg.runner() { runner = rr } else { runner = ActRunner(); req = ActRunner.mapped(req, macOnHost: false) }   // an agent's run stays in containers
            var log: [String] = [], ok = false
            for try await e in runner.run(req) { switch e { case .log(let l): log.append(l); case .finished(let s): ok = s } }
            return (ok ? "PASSED" : "FAILED") + "\n" + log.suffix(80).joined(separator: "\n")
        },
        Action("ci_status", "Hosted CI status", "Recent GitHub Actions or GitLab CI runs; with `run`, that run's jobs and steps.", tier: .read,
               params: [.string("run", "Run or pipeline id", maxLength: 30), .string("branch", "Only this branch", maxLength: 200)], trace: .spec("SPEC §7.9")) { a in
            let (ci, slug) = try await hostedCI(a.repo())
            if let run = a.string("run") {
                return Fmt.lines(try await ci.jobs(repo: slug, runID: run).flatMap { j in
                    ["\(j.id) [\(j.state.rawValue)] \(j.name)" + (j.runner.map { " on \($0)" } ?? "")] + j.steps.map { "    [\($0.state.rawValue)] \($0.name)" }
                }, empty: "No jobs.")
            }
            return Fmt.lines(try await ci.runs(repo: slug, branch: try a.optionalRef("branch"), limit: 20).map {
                "\($0.id) [\($0.state.rawValue)] \($0.name) — \($0.ref) @\($0.sha.prefix(7)) \($0.url)"
            }, empty: "No runs.")
        },
        Action("ci_logs", "Hosted CI job log", "The last lines of one job's log. GitHub has it only after the job ends.", tier: .read,
               params: [.string("job", "Job id from ci_status", required: true, maxLength: 30)], trace: .spec("SPEC §7.9")) { a in
            let (ci, slug) = try await hostedCI(a.repo())
            return Fmt.lines(CILog.tail(try await ci.jobLog(repo: slug, jobID: try a.require("job"))), empty: "The log is empty.")
        },
        Action("ci_rerun", "Re-run hosted CI", "Re-run a GitHub Actions run or retry a GitLab pipeline.", tier: .write,
               params: [.string("run", "Run or pipeline id", required: true, maxLength: 30), .boolean("failed_only", "Only the failed jobs")], trace: .spec("SPEC §7.9")) { a in
            let (ci, slug) = try await hostedCI(a.repo())
            try await ci.rerun(repo: slug, runID: try a.require("run"), failedOnly: a.bool("failed_only")); return "Re-run requested."
        },
        Action("ci_cancel", "Cancel hosted CI", "Cancel a queued or running GitHub Actions run or GitLab pipeline.", tier: .write,
               params: [.string("run", "Run or pipeline id", required: true, maxLength: 30)], trace: .spec("SPEC §7.9")) { a in
            let (ci, slug) = try await hostedCI(a.repo())
            try await ci.cancel(repo: slug, runID: try a.require("run")); return "Cancel requested."
        },
    ]

    static func hostedCI(_ repo: GitRepository) async throws -> (HostedCI, String) {
        let (p, slug) = try await RemoteContext.require(repo)
        guard let ci = p as? HostedCI else { throw ProviderError.unsupported("Hosted CI status", on: p.kind) }
        return (ci, slug)
    }
}
