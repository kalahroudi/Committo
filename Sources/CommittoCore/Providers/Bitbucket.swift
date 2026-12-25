import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Bitbucket Cloud (API 2.0): list and read pull requests, files, checks, comment and merge. Create, issues and
/// review verdicts aren't offered here, so the UI hides them (SPEC §7.5).
/// Authentication is the account's username plus an app password.
public struct BitbucketProvider: HostingProvider {
    public let kind = ProviderKind.bitbucket
    let host: String, username: String, token: String
    public init(host: String = "bitbucket.org", username: String, token: String) { self.host = host; self.username = username; self.token = token }
    var api: String { host == "bitbucket.org" ? "https://api.bitbucket.org/2.0" : "https://\(host)/api/2.0" }

    public var capabilities: ProviderCapabilities { [.comment, .merge] }
    /// How long to wait between looks at a merge Bitbucket is still doing.
    var mergePoll: Duration = .seconds(2)

    func request(_ path: String, method: String = "GET", body: JSONValue? = nil) -> URLRequest {
        var r = URLRequest(url: URL(string: api + path)!); r.httpMethod = method
        r.setValue("Basic " + Data("\(username):\(token)".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body { r.httpBody = body.serialized().data(using: .utf8); r.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        return r
    }
    func pr(_ j: JSONValue, repo: String) -> PullRequest {
        let state: String
        switch j["state"]?.string?.uppercased() { case "MERGED": state = "merged"; case "DECLINED", "SUPERSEDED": state = "closed"; default: state = "open" }
        return PullRequest(repo: repo, number: j["id"]?.int ?? 0, title: j["title"]?.string ?? "", body: j["description"]?.string ?? "",
                           author: j["author"]?["nickname"]?.string ?? j["author"]?["display_name"]?.string ?? "",
                           headRef: j["source"]?["branch"]?["name"]?.string ?? "", baseRef: j["destination"]?["branch"]?["name"]?.string ?? "",
                           headSHA: j["source"]?["commit"]?["hash"]?.string ?? "", url: j["links"]?["html"]?["href"]?.string ?? "",
                           isDraft: j["draft"]?.bool ?? false, updatedAt: HTTP.date(j["updated_on"]?.string), additions: 0, deletions: 0, changedFiles: 0,
                           comments: j["comment_count"]?.int ?? 0, state: state)
    }
    func pullRequestsRequest(repo: String, state: String) -> URLRequest {
        let states = state == "open" ? ["OPEN"] : state == "merged" ? ["MERGED"] : state == "closed" ? ["DECLINED", "SUPERSEDED"] : ["OPEN", "MERGED", "DECLINED", "SUPERSEDED"]
        return request("/repositories/\(repo)/pullrequests?pagelen=50&" + states.map { "state=\($0)" }.joined(separator: "&"))
    }

    public func currentUser() async throws -> String {
        let j = try await HTTP.json(request("/user"))
        return j["nickname"]?.string ?? j["username"]?.string ?? j["display_name"]?.string ?? ""
    }
    public func repositories(limit: Int) async throws -> [RemoteRepo] {
        try await RepoPaging.collect(limit: limit) { page, perPage in
            try await HTTP.json(request("/repositories?role=member&sort=-updated_on&pagelen=\(perPage)&page=\(page)"))["values"]?.array?.map { r in
                let https = r["links"]?["clone"]?.array?.first { $0["name"]?.string == "https" }?["href"]?.string ?? ""
                return RemoteRepo(fullName: r["full_name"]?.string ?? "", cloneURL: https, htmlURL: r["links"]?["html"]?["href"]?.string ?? "", description: r["description"]?.string,
                                  isPrivate: r["is_private"]?.bool ?? true, updatedAt: HTTP.date(r["updated_on"]?.string), language: r["language"]?.string, stars: 0)
            } ?? []
        }
    }
    public func pullRequests(repo: String, state: String) async throws -> [PullRequest] {
        try await HTTP.json(pullRequestsRequest(repo: repo, state: state))["values"]?.array?.map { pr($0, repo: repo) } ?? []
    }
    public func pullRequest(repo: String, number: Int) async throws -> PullRequest { pr(try await HTTP.json(request("/repositories/\(repo)/pullrequests/\(number)")), repo: repo) }

    public func files(repo: String, number: Int) async throws -> [PRFile] {
        let stat = try await HTTP.json(request("/repositories/\(repo)/pullrequests/\(number)/diffstat?pagelen=100"))["values"]?.array ?? []
        // The patch text comes from the raw diff, which is not JSON. A failure there leaves the list without patches rather than hiding the files.
        let raw = (try? await HTTP.data(request("/repositories/\(repo)/pullrequests/\(number)/diff"))).map { String(decoding: $0, as: UTF8.self) } ?? ""
        let patches = Self.splitDiff(raw)
        return stat.map { f in
            let path = f["new"]?["path"]?.string ?? f["old"]?["path"]?.string ?? ""
            return PRFile(filename: path, status: f["status"]?.string ?? "modified", additions: f["lines_added"]?.int ?? 0, deletions: f["lines_removed"]?.int ?? 0, patch: patches[path])
        }
    }
    /// Raw `git diff` output → patch text (from the first `@@`) by new path.
    static func splitDiff(_ raw: String) -> [String: String] {
        var out: [String: String] = [:]
        var path: String?, lines: [Substring] = [], inHunk = false
        func flush() { if let p = path, !lines.isEmpty { out[p] = lines.joined(separator: "\n") } }
        for line in raw.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("diff --git ") {
                flush(); lines = []; inHunk = false
                path = line.range(of: " b/", options: .backwards).map { String(line[$0.upperBound...]) }
            } else if !inHunk {
                if line.hasPrefix("@@") { inHunk = true; lines.append(line) }
                else if line.hasPrefix("+++ b/") { path = String(line.dropFirst(6)) }
            } else { lines.append(line) }
        }
        flush()
        return out
    }
    public func checks(repo: String, sha: String) async throws -> [CheckRun] {
        try await HTTP.json(request("/repositories/\(repo)/commit/\(sha)/statuses"))["values"]?.array?.map { s in
            let state = s["state"]?.string ?? ""
            let conclusion: String? = switch state { case "SUCCESSFUL": "success"; case "FAILED": "failure"; case "STOPPED": "cancelled"; default: nil }
            return CheckRun(name: s["name"]?.string ?? s["key"]?.string ?? "", status: conclusion == nil ? "in_progress" : "completed", conclusion: conclusion, url: s["url"]?.string)
        } ?? []
    }
    func commentRequest(repo: String, number: Int, body: String) -> URLRequest {
        request("/repositories/\(repo)/pullrequests/\(number)/comments", method: "POST", body: ["content": ["raw": .string(body)]])
    }
    public func comment(repo: String, number: Int, body: String) async throws { _ = try await HTTP.json(commentRequest(repo: repo, number: number, body: body)) }

    // MARK: Merge

    static func strategy(_ method: String) -> String {
        switch method { case "squash": "squash"; case "rebase": "rebase_fast_forward"; default: "merge_commit" }
    }
    func mergeRequest(repo: String, number: Int, method: String) -> URLRequest {
        request("/repositories/\(repo)/pullrequests/\(number)/merge", method: "POST", body: ["type": "pullrequest", "merge_strategy": .string(Self.strategy(method))])
    }
    public func merge(repo: String, number: Int, method: String) async throws {
        let j = try await HTTP.json(mergeRequest(repo: repo, number: number, method: method))
        if j["state"]?.string == "MERGED" { return }
        // A large merge is answered with 202 and finishes later.
        for _ in 0..<15 {
            try await Task.sleep(for: mergePoll)
            if try await pullRequest(repo: repo, number: number).state == "merged" { return }
        }
        throw ProviderError(message: "Bitbucket accepted the merge but hasn't finished it. Reload in a moment.")
    }
    /// Bitbucket's merge call takes no expected commit, so the head is re-read right before merging.
    public func merge(repo: String, number: Int, method: String, sha: String, whenChecksPass: Bool) async throws {
        if whenChecksPass { throw ProviderError.unsupported("Auto-merge", on: kind) }
        let head = try await pullRequest(repo: repo, number: number).headSHA
        guard !head.isEmpty, !sha.isEmpty, head.hasPrefix(sha) || sha.hasPrefix(head) else {
            throw ProviderError(message: "The pull request has new commits since you looked at it. Reload and review them first.")
        }
        try await merge(repo: repo, number: number, method: method)
    }
    static func apply(restrictions: [JSONValue], branch: String, to r: inout MergeRules) {
        for x in restrictions where matches(branch, glob: x["pattern"]?.string ?? "") {
            switch x["kind"]?.string {
            case "require_approvals_to_merge": r.requiredApprovals = max(r.requiredApprovals, x["value"]?.int ?? 0)
            case "require_passing_builds_to_merge": r.requiresPassingChecks = true
            default: break
            }
        }
    }
    static func matches(_ branch: String, glob: String) -> Bool {
        let parts = glob.split(separator: "*", omittingEmptySubsequences: false).map { NSRegularExpression.escapedPattern(for: String($0)) }
        return branch.range(of: "^" + parts.joined(separator: ".*") + "$", options: .regularExpression) != nil
    }
    public func mergeContext(repo: String, number: Int, base: String) async throws -> MergeContext {
        var c = MergeContext()
        let j = try await HTTP.json(request("/repositories/\(repo)/pullrequests/\(number)"))
        let offered = j["destination"]?["branch"]?["merge_strategies"]?.array?.compactMap(\.string) ?? ["merge_commit", "squash"]
        for m in MergeMethod.allCases where !offered.contains(Self.strategy(m.rawValue)) { c.rules.lock(m, "This repository doesn't allow it.") }
        for p in j["participants"]?.array ?? [] {
            let who = p["user"]?["nickname"]?.string ?? p["user"]?["display_name"]?.string ?? ""
            if p["approved"]?.bool == true { c.approvals.append(who) }
            if p["state"]?.string == "changes_requested" { c.changesRequested.append(who) }
        }
        // Reading restrictions needs admin rights; without them the card says the rules are unknown.
        do { Self.apply(restrictions: try await HTTP.json(request("/repositories/\(repo)/branch-restrictions?pagelen=100"))["values"]?.array ?? [], branch: base, to: &c.rules) }
        catch is ProviderError { c.rulesKnown = false }
        return c
    }

    /// Existing comments, including inline ones, are readable; adding one on a line isn't offered.
    public func reviewComments(repo: String, number: Int) async throws -> [ReviewComment] {
        try await HTTP.json(request("/repositories/\(repo)/pullrequests/\(number)/comments?pagelen=100"))["values"]?.array?.compactMap { c in
            guard c["deleted"]?.bool != true, let path = c["inline"]?["path"]?.string else { return nil }
            return ReviewComment(id: String(c["id"]?.int ?? 0), path: path, line: c["inline"]?["to"]?.int, body: c["content"]?["raw"]?.string ?? "",
                                 author: c["user"]?["nickname"]?.string ?? c["user"]?["display_name"]?.string ?? "", createdAt: HTTP.date(c["created_on"]?.string))
        } ?? []
    }
}
