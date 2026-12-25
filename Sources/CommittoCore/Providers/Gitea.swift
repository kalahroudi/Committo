import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Gitea and Forgejo (API v1), including Codeberg: pull requests, reviews, issues and merge (SPEC §7.5).
/// Creating repositories, branch protection and forking aren't offered from here.
public struct GiteaProvider: HostingProvider {
    public let kind = ProviderKind.gitea
    let host: String, token: String
    public init(host: String = "codeberg.org", token: String) { self.host = host; self.token = token }

    public var capabilities: ProviderCapabilities { [.comment, .createPullRequest, .merge, .issues, .inlineComments, .approve, .requestChanges, .editPullRequest] }

    func request(_ path: String, method: String = "GET", body: JSONValue? = nil) -> URLRequest {
        var r = URLRequest(url: URL(string: "https://\(host)/api/v1\(path)")!); r.httpMethod = method
        r.setValue("token \(token)", forHTTPHeaderField: "Authorization")
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body { r.httpBody = body.serialized().data(using: .utf8); r.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        return r
    }
    private func list(_ path: String) async throws -> [JSONValue] { try await HTTP.json(request(path)).array ?? [] }
    private func write(_ path: String, method: String = "POST", _ body: JSONValue) async throws { _ = try await HTTP.json(request(path, method: method, body: body)) }

    func pr(_ j: JSONValue, repo: String) -> PullRequest {
        let title = j["title"]?.string ?? ""
        return PullRequest(repo: repo, number: j["number"]?.int ?? 0, title: title, body: j["body"]?.string ?? "", author: j["user"]?["login"]?.string ?? "",
                           headRef: j["head"]?["ref"]?.string ?? "", baseRef: j["base"]?["ref"]?.string ?? "", headSHA: j["head"]?["sha"]?.string ?? "",
                           url: j["html_url"]?.string ?? "", isDraft: j["draft"]?.bool ?? title.uppercased().hasPrefix("WIP:"), updatedAt: HTTP.date(j["updated_at"]?.string),
                           additions: j["additions"]?.int ?? 0, deletions: j["deletions"]?.int ?? 0, changedFiles: j["changed_files"]?.int ?? 0,
                           comments: (j["comments"]?.int ?? 0) + (j["review_comments"]?.int ?? 0), state: j["merged"]?.bool == true ? "merged" : (j["state"]?.string ?? "open"))
    }
    func remoteRepo(_ j: JSONValue) -> RemoteRepo {
        RemoteRepo(fullName: j["full_name"]?.string ?? "", cloneURL: j["clone_url"]?.string ?? "", htmlURL: j["html_url"]?.string ?? "", description: j["description"]?.string,
                   isPrivate: j["private"]?.bool ?? false, updatedAt: HTTP.date(j["updated_at"]?.string), language: j["language"]?.string, stars: j["stars_count"]?.int ?? 0)
    }

    public func currentUser() async throws -> String { try await HTTP.json(request("/user"))["login"]?.string ?? "" }
    public func repositories(limit: Int) async throws -> [RemoteRepo] {
        try await RepoPaging.collect(limit: limit) { page, perPage in try await list("/user/repos?page=\(page)&limit=\(perPage)").map(remoteRepo) }
    }
    public func pullRequests(repo: String, state: String) async throws -> [PullRequest] {
        // Gitea has no "merged" state: merged pull requests are closed ones.
        let prs = try await list("/repos/\(repo)/pulls?state=\(state == "merged" ? "closed" : state)&sort=recentupdate&limit=50").map { pr($0, repo: repo) }
        return state == "merged" ? prs.filter { $0.state == "merged" } : prs
    }
    public func pullRequest(repo: String, number: Int) async throws -> PullRequest { pr(try await HTTP.json(request("/repos/\(repo)/pulls/\(number)")), repo: repo) }
    public func files(repo: String, number: Int) async throws -> [PRFile] {
        let files = try await list("/repos/\(repo)/pulls/\(number)/files?limit=50")
        // Patch text comes from the raw diff; without it the list still shows.
        let raw = (try? await HTTP.data(request("/repos/\(repo)/pulls/\(number).diff"))).map { String(decoding: $0, as: UTF8.self) } ?? ""
        let patches = BitbucketProvider.splitDiff(raw)
        return files.map { f in
            let path = f["filename"]?.string ?? ""
            let status = f["status"]?.string ?? "modified"
            return PRFile(filename: path, status: status == "deleted" ? "removed" : status == "changed" ? "modified" : status,
                          additions: f["additions"]?.int ?? 0, deletions: f["deletions"]?.int ?? 0, patch: patches[path])
        }
    }
    public func checks(repo: String, sha: String) async throws -> [CheckRun] {
        var seen = Set<String>()
        // Newest first; only the latest status of each context counts.
        return try await list("/repos/\(repo)/commits/\(sha)/statuses?sort=recentupdate&limit=50").compactMap { s in
            let name = s["context"]?.string ?? ""
            guard seen.insert(name).inserted else { return nil }
            let state = s["status"]?.string ?? s["state"]?.string ?? ""
            let conclusion: String? = switch state { case "success": "success"; case "failure", "error": "failure"; case "warning": "neutral"; default: nil }
            return CheckRun(name: name, status: conclusion == nil ? "in_progress" : "completed", conclusion: conclusion, url: s["target_url"]?.string)
        }
    }
    public func comment(repo: String, number: Int, body: String) async throws { try await write("/repos/\(repo)/issues/\(number)/comments", ["body": .string(body)]) }
    public func createPullRequest(repo: String, title: String, body: String, head: String, base: String, draft: Bool) async throws -> PullRequest {
        let b: JSONValue = ["title": .string(draft ? "WIP: \(title)" : title), "body": .string(body), "head": .string(head), "base": .string(base)]
        return pr(try await HTTP.json(request("/repos/\(repo)/pulls", method: "POST", body: b)), repo: repo)
    }
    public func updatePullRequestBase(repo: String, number: Int, base: String) async throws {
        try await write("/repos/\(repo)/pulls/\(number)", method: "PATCH", ["base": .string(base)])
    }
    public func updatePullRequestBody(repo: String, number: Int, body: String) async throws {
        try await write("/repos/\(repo)/pulls/\(number)", method: "PATCH", ["body": .string(body)])
    }

    // MARK: Merge

    func mergeRequest(repo: String, number: Int, method: String, sha: String? = nil, whenChecksPass: Bool = false) -> URLRequest {
        var b: [String: JSONValue] = ["Do": .string(method)]
        if let sha { b["head_commit_id"] = .string(sha) }
        if whenChecksPass { b["merge_when_checks_succeed"] = true }
        return request("/repos/\(repo)/pulls/\(number)/merge", method: "POST", body: .object(b))
    }
    public func merge(repo: String, number: Int, method: String) async throws { _ = try await HTTP.json(mergeRequest(repo: repo, number: number, method: method)) }
    public func merge(repo: String, number: Int, method: String, sha: String, whenChecksPass: Bool) async throws {
        _ = try await HTTP.json(mergeRequest(repo: repo, number: number, method: method, sha: sha, whenChecksPass: whenChecksPass))
    }
    static func apply(repository j: JSONValue, to r: inout MergeRules) {
        for (key, m) in [("allow_merge_commits", MergeMethod.merge), ("allow_squash_merge", .squash), ("allow_rebase", .rebase)] where j[key]?.bool == false {
            r.lock(m, "\(m.label) is turned off in the repository settings.")
        }
        r.autoMergeAllowed = true
    }
    public func mergeContext(repo: String, number: Int, base: String) async throws -> MergeContext {
        var c = MergeContext()
        c.mergeable = try await HTTP.json(request("/repos/\(repo)/pulls/\(number)"))["mergeable"]?.bool
        Self.apply(repository: try await HTTP.json(request("/repos/\(repo)")), to: &c.rules)
        let branch = base.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? base
        do {
            let b = try await HTTP.json(request("/repos/\(repo)/branches/\(branch)"))
            c.rules.requiredApprovals = b["required_approvals"]?.int ?? 0
            if b["enable_status_check"]?.bool == true {
                c.rules.requiredChecks = b["status_check_contexts"]?.array?.compactMap(\.string) ?? []
                c.rules.requiresPassingChecks = true
            }
        } catch is ProviderError { c.rulesKnown = false }
        var last: [String: String] = [:]
        for v in try await list("/repos/\(repo)/pulls/\(number)/reviews?limit=50") {
            guard let who = v["user"]?["login"]?.string, let s = v["state"]?.string, s == "APPROVED" || s == "REQUEST_CHANGES", v["dismissed"]?.bool != true else { continue }
            last[who] = s
        }
        c.approvals = last.filter { $0.value == "APPROVED" }.keys.sorted()
        c.changesRequested = last.filter { $0.value == "REQUEST_CHANGES" }.keys.sorted()
        return c
    }

    // MARK: Reviews

    public func reviewComments(repo: String, number: Int) async throws -> [ReviewComment] {
        var out: [ReviewComment] = []
        for review in try await list("/repos/\(repo)/pulls/\(number)/reviews?limit=50") {
            guard let id = review["id"]?.int, review["comments_count"]?.int != 0 else { continue }
            for c in try await list("/repos/\(repo)/pulls/\(number)/reviews/\(id)/comments") {
                guard let path = c["path"]?.string else { continue }
                out.append(ReviewComment(id: String(c["id"]?.int ?? 0), path: path, line: c["position"]?.int.flatMap { $0 > 0 ? $0 : nil }, body: c["body"]?.string ?? "",
                                         author: c["user"]?["login"]?.string ?? "", createdAt: HTTP.date(c["created_at"]?.string)))
            }
        }
        return out
    }
    public func addReviewComment(repo: String, number: Int, path: String, line: Int, body: String, commitSHA: String) async throws {
        let c: JSONValue = ["path": .string(path), "body": .string(body), "new_position": .number(Double(line))]
        try await write("/repos/\(repo)/pulls/\(number)/reviews", ["event": "COMMENT", "commit_id": .string(commitSHA), "comments": .array([c])])
    }
    public func submitReview(repo: String, number: Int, verdict: ReviewVerdict, body: String) async throws {
        let event = switch verdict { case .approve: "APPROVED"; case .requestChanges: "REQUEST_CHANGES"; case .comment: "COMMENT" }
        try await write("/repos/\(repo)/pulls/\(number)/reviews", ["event": .string(event), "body": .string(body)])
    }

    // MARK: Issues

    func issue(_ j: JSONValue, repo: String) -> Issue {
        Issue(repo: repo, number: j["number"]?.int ?? 0, title: j["title"]?.string ?? "", body: j["body"]?.string ?? "", author: j["user"]?["login"]?.string ?? "",
              state: j["state"]?.string ?? "open", labels: j["labels"]?.array?.compactMap { $0["name"]?.string } ?? [],
              assignees: j["assignees"]?.array?.compactMap { $0["login"]?.string } ?? [], url: j["html_url"]?.string ?? "", comments: j["comments"]?.int ?? 0, updatedAt: HTTP.date(j["updated_at"]?.string))
    }
    public func issues(repo: String, filter: IssueFilter) async throws -> [Issue] {
        var q = "type=issues&state=\(filter.state.rawValue)&limit=50"
        if !filter.labels.isEmpty { q += "&labels=" + filter.labels.map { $0.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? $0 }.joined(separator: ",") }
        return try await list("/repos/\(repo)/issues?\(q)").map { issue($0, repo: repo) }
    }
    public func issue(repo: String, number: Int) async throws -> Issue { issue(try await HTTP.json(request("/repos/\(repo)/issues/\(number)")), repo: repo) }
    public func issueComments(repo: String, number: Int) async throws -> [IssueComment] {
        try await list("/repos/\(repo)/issues/\(number)/comments").map {
            IssueComment(id: String($0["id"]?.int ?? 0), author: $0["user"]?["login"]?.string ?? "", body: $0["body"]?.string ?? "", createdAt: HTTP.date($0["created_at"]?.string))
        }
    }
    public func createIssue(repo: String, title: String, body: String, labels: [String]) async throws -> Issue {
        var b: [String: JSONValue] = ["title": .string(title), "body": .string(body)]
        if !labels.isEmpty {
            // Gitea takes label ids, not names.
            let known = try await list("/repos/\(repo)/labels?limit=50")
            b["labels"] = .array(try labels.map { name in
                guard let id = known.first(where: { $0["name"]?.string?.caseInsensitiveCompare(name) == .orderedSame })?["id"]?.int else {
                    throw ProviderError(message: "This repository has no label called “\(name)”.")
                }
                return .number(Double(id))
            })
        }
        return issue(try await HTTP.json(request("/repos/\(repo)/issues", method: "POST", body: .object(b))), repo: repo)
    }
    public func commentOnIssue(repo: String, number: Int, body: String) async throws { try await comment(repo: repo, number: number, body: body) }
}
