import Foundation

/// MCP resources (read-only views of repo status, Agent Lens, open PRs) and prompts (SPEC §11.4).
/// Resources are served by the same read-tier actions as the tools, through the same policy, scope and audit path.
enum MCPExtras {
    struct PromptError: Error { let message: String }

    /// `committo://<name>[?repo=<path>]` → (action id, arguments).
    static let resourceActions: [(name: String, action: String, title: String, summary: String)] = [
        ("repos", "list_recent_repos", "Recent repositories", "Repositories Committo knows, with branch and dirty state."),
        ("status", "repo_status", "Repository status", "Branch, upstream sync and changed files."),
        ("lens", "agent_lens", "Agent Lens", "Branches and worktrees with agent attribution, size and liveness."),
        ("prs", "pr_list", "Open pull requests", "Open pull requests on the repository's provider."),
    ]

    static var resources: [JSONValue] {
        resourceActions.map { ["uri": .string("committo://\($0.name)"), "name": .string($0.name), "title": .string($0.title), "description": .string($0.summary + " Uses the most recent repository."), "mimeType": "text/plain"] }
    }
    static var resourceTemplates: [JSONValue] {
        resourceActions.filter { $0.name != "repos" }.map { ["uriTemplate": .string("committo://\($0.name){?repo}"), "name": .string($0.name + "-for-repo"), "title": .string($0.title + " (a given repository)"), "description": .string($0.summary), "mimeType": "text/plain"] }
    }

    static func resolve(uri: String) -> (String, JSONValue)? {
        guard uri.utf8.count <= 5_000, let c = URLComponents(string: uri), c.scheme == "committo", c.fragment == nil, c.path.isEmpty || c.path == "/",
              let host = c.host, let r = resourceActions.first(where: { $0.name == host }) else { return nil }
        var args: [String: JSONValue] = [:]
        for q in c.queryItems ?? [] {
            guard q.name == "repo", r.name != "repos", let v = q.value, !v.isEmpty else { return nil }
            args["repo"] = .string(v)
        }
        return (r.action, .object(args))
    }

    // MARK: Prompts
    static let prompts: [JSONValue] = [
        ["name": "review_pr", "title": "Review this PR", "description": "Review a pull request: read the change, check CI, and report findings by severity.",
         "arguments": [["name": "number", "description": "Pull request number", "required": true], ["name": "repo", "description": "Repository path (default: most recent)", "required": false]]],
        ["name": "resolve_conflicts", "title": "Resolve conflicts", "description": "Work through the merge or rebase conflicts in a repository, file by file.",
         "arguments": [["name": "repo", "description": "Repository path (default: most recent)", "required": false]]],
    ]

    /// Tool ids a prompt tells the agent to use; a test checks every one exists in the registry.
    static let promptTools: [String: [String]] = [
        "review_pr": ["pr_list", "repo_show", "repo_diff", "repo_log", "ci_list_workflows"],
        "resolve_conflicts": ["repo_status", "repo_diff", "stage", "operation_abort", "rerere_status"],
    ]

    static func prompt(_ name: String, _ args: JSONValue) -> Result<JSONValue, PromptError> {
        guard case .object(let a) = args else { return .failure(PromptError(message: "Invalid params: arguments must be an object")) }
        var strings: [String: String] = [:]
        for (k, v) in a {
            guard let s = v.string else { return .failure(PromptError(message: "Invalid params: argument '\(k.prefix(40))' must be a string")) }
            guard s.utf8.count <= 4096, !s.contains("\0") else { return .failure(PromptError(message: "Invalid params: argument '\(k.prefix(40))' is too long or has a NUL byte")) }
            strings[k] = s
        }
        let known: Set<String> = name == "review_pr" ? ["number", "repo"] : ["repo"]
        if let bad = strings.keys.first(where: { !known.contains($0) }) { return .failure(PromptError(message: "Invalid params: unknown argument '\(bad.prefix(40))'")) }
        let repoPart = strings["repo"].map { " in the repository at \(quote($0))" } ?? " in the most recent repository"
        let repoArg = strings["repo"].map { " (pass repo: \(quote($0)))" } ?? ""
        let text: String
        switch name {
        case "review_pr":
            guard let n = strings["number"].flatMap({ Int($0) }), (1...10_000_000).contains(n) else { return .failure(PromptError(message: "Invalid params: 'number' must be a pull request number")) }
            text = """
            Review pull request #\(n)\(repoPart).
            1. Call `pr_list`\(repoArg) and find #\(n): its title, branches, author and size.
            2. Read the change with `repo_diff` and `repo_show` (and `repo_log` for the commit messages) on the head branch. Do not modify anything.
            3. Check CI with `ci_list_workflows`, and note anything that should have run.
            4. Report: a one-line verdict, then findings grouped as blocking, should-fix and nits, each with file and line and what to change. Say what you could not check.
            """
        case "resolve_conflicts":
            text = """
            Resolve the merge or rebase conflicts\(repoPart).
            1. Call `repo_status`\(repoArg) to list the conflicted files, and `rerere_status` to see what git already knows how to resolve.
            2. For each file, read it with `repo_diff`, work out what each side meant to do, and edit the file so both intentions survive. Remove every conflict marker.
            3. Mark each resolved file with `stage`. Do not commit or continue the operation yourself.
            4. If a conflict is not safely resolvable, stop and explain; `operation_abort` is the way out, but only the user decides that.
            5. Finish with a short summary per file of what you kept from each side.
            """
        default: return .failure(PromptError(message: "Unknown prompt: \(name.prefix(60))"))
        }
        return .success(["description": .string(name == "review_pr" ? "Review a pull request" : "Resolve conflicts"),
                         "messages": [["role": "user", "content": ["type": "text", "text": .string(text)]]]])
    }

    /// Argument values go into the prompt as a JSON string so they cannot add lines or instructions of their own.
    private static func quote(_ s: String) -> String { JSONValue.string(s).serialized() }
}
