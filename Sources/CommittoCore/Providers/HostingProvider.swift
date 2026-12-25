import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct RemoteRepo: Identifiable, Hashable, Sendable {
    public var id: String { fullName }
    public let fullName: String, cloneURL: String, htmlURL: String, description: String?, isPrivate: Bool, updatedAt: Date, language: String?, stars: Int
}
public struct CheckRun: Hashable, Sendable { public let name: String; public let status: String; public let conclusion: String? ; public let url: String? }
public struct PullRequest: Identifiable, Hashable, Codable, Sendable {
    public var id: String { "\(repo)#\(number)" }
    public let repo: String, number: Int, title: String, body: String, author: String, headRef: String, baseRef: String, headSHA: String
    public let url: String, isDraft: Bool, updatedAt: Date, additions: Int, deletions: Int, changedFiles: Int, comments: Int, state: String
}
public struct PRFile: Identifiable, Hashable, Codable, Sendable { public var id: String { filename }; public let filename: String, status: String, additions: Int, deletions: Int, patch: String? }

public protocol HostingProvider: Sendable {
    var kind: ProviderKind { get }
    func currentUser() async throws -> String
    func repositories(limit: Int) async throws -> [RemoteRepo]
    func pullRequests(repo: String, state: String) async throws -> [PullRequest]
    func pullRequest(repo: String, number: Int) async throws -> PullRequest
    func files(repo: String, number: Int) async throws -> [PRFile]
    func checks(repo: String, sha: String) async throws -> [CheckRun]
    func comment(repo: String, number: Int, body: String) async throws
    func createPullRequest(repo: String, title: String, body: String, head: String, base: String, draft: Bool) async throws -> PullRequest
    func merge(repo: String, number: Int, method: String) async throws
    /// Merges only if the head is still `sha`; `whenChecksPass` turns on the provider's auto-merge instead.
    func merge(repo: String, number: Int, method: String, sha: String, whenChecksPass: Bool) async throws
    /// Ruleset locks, required checks and approvals, and reviews for one pull request (SPEC §7.2, §7.6).
    func mergeContext(repo: String, number: Int, base: String) async throws -> MergeContext
    /// Registers an SSH public key as a *signing* key (not an authentication key) so commits show as verified.
    func uploadSigningKey(title: String, publicKey: String) async throws
    /// Adds an ASCII-armored GPG public key to the signed-in account, so commits signed with it show as verified.
    func uploadGPGKey(title: String, armoredKey: String) async throws
    /// Starts a fork of `repo`. The provider finishes it asynchronously; poll `isForkReady` before cloning.
    func fork(repo: String, options: ForkOptions) async throws -> RemoteRepo
    func isForkReady(fullName: String) async throws -> Bool
    /// Points an open pull request at another base branch (after its parent in a stack merged).
    func updatePullRequestBase(repo: String, number: Int, base: String) async throws

    /// What this provider's API can do here. The UI hides every action a provider can't do (SPEC §7.5).
    var capabilities: ProviderCapabilities { get }
    func issues(repo: String, filter: IssueFilter) async throws -> [Issue]
    func issue(repo: String, number: Int) async throws -> Issue
    func issueComments(repo: String, number: Int) async throws -> [IssueComment]
    func createIssue(repo: String, title: String, body: String, labels: [String]) async throws -> Issue
    func commentOnIssue(repo: String, number: Int, body: String) async throws
    /// Replaces the pull request's description; used to link an issue ("Closes #n").
    func updatePullRequestBody(repo: String, number: Int, body: String) async throws
    func reviewComments(repo: String, number: Int) async throws -> [ReviewComment]
    /// A comment on one line of the new version of `path` in the pull request.
    func addReviewComment(repo: String, number: Int, path: String, line: Int, body: String, commitSHA: String) async throws
    func submitReview(repo: String, number: Int, verdict: ReviewVerdict, body: String) async throws

    /// Creates an empty repository on the provider (repo wizard, SPEC §6.5).
    func createRepository(_ r: NewRemoteRepo) async throws -> RemoteRepo
    /// Whether (and how well) this provider can apply a branch-protection rule (SPEC §6.7).
    func protectionSupport(for rule: ProtectionRule) -> RuleSupport
    /// Applies these rules to the branch in `spec` with the provider's own API.
    func applyProtection(repo: String, spec: RulesetSpec, rules: [ProtectionRule]) async throws
}

public extension HostingProvider {
    func updatePullRequestBase(repo: String, number: Int, base: String) async throws {
        throw ProviderError(message: "\(kind.displayName) can't change a pull request's base from here. Change it on the website.")
    }
}

public struct ForkOptions: Sendable, Equatable {
    public var owner: String?           // organisation / namespace; nil = the signed-in user
    public var name: String?
    public var defaultBranchOnly = false
    public init(owner: String? = nil, name: String? = nil, defaultBranchOnly: Bool = false) { self.owner = owner; self.name = name; self.defaultBranchOnly = defaultBranchOnly }
}

extension HostingProvider {
    public func uploadSigningKey(title: String, publicKey: String) async throws {
        throw ProviderError(message: "Uploading signing keys is not supported for \(kind.rawValue) yet. Add the key in the provider's web settings.")
    }
    public func uploadGPGKey(title: String, armoredKey: String) async throws {
        throw ProviderError(message: "Uploading GPG keys is not supported for \(kind.rawValue) yet. Add the key in the provider's web settings.")
    }
    public func fork(repo: String, options: ForkOptions) async throws -> RemoteRepo {
        throw ProviderError(message: "Forking is not supported for \(kind.rawValue) yet. Fork in the provider's web UI, then clone your fork.")
    }
    public func isForkReady(fullName: String) async throws -> Bool { true }

    public var capabilities: ProviderCapabilities { [.createPullRequest, .merge, .comment] }
    public func createPullRequest(repo: String, title: String, body: String, head: String, base: String, draft: Bool) async throws -> PullRequest {
        throw ProviderError.unsupported("Creating pull requests", on: kind)
    }
    public func merge(repo: String, number: Int, method: String) async throws { throw ProviderError.unsupported("Merging", on: kind) }
    public func issues(repo: String, filter: IssueFilter) async throws -> [Issue] { throw ProviderError.unsupported("Issues", on: kind) }
    public func issue(repo: String, number: Int) async throws -> Issue { throw ProviderError.unsupported("Issues", on: kind) }
    public func issueComments(repo: String, number: Int) async throws -> [IssueComment] { throw ProviderError.unsupported("Issues", on: kind) }
    public func createIssue(repo: String, title: String, body: String, labels: [String]) async throws -> Issue { throw ProviderError.unsupported("Creating issues", on: kind) }
    public func commentOnIssue(repo: String, number: Int, body: String) async throws { throw ProviderError.unsupported("Commenting on issues", on: kind) }
    public func updatePullRequestBody(repo: String, number: Int, body: String) async throws { throw ProviderError.unsupported("Editing a pull request", on: kind) }
    public func reviewComments(repo: String, number: Int) async throws -> [ReviewComment] { [] }
    public func addReviewComment(repo: String, number: Int, path: String, line: Int, body: String, commitSHA: String) async throws { throw ProviderError.unsupported("Inline review comments", on: kind) }
    public func submitReview(repo: String, number: Int, verdict: ReviewVerdict, body: String) async throws { throw ProviderError.unsupported("Submitting a review", on: kind) }
}

public struct ProviderError: LocalizedError, Sendable {
    public let message: String
    public var status: Int? = nil
    public var errorDescription: String? { message }
    static func unsupported(_ what: String, on kind: ProviderKind) -> ProviderError {
        ProviderError(message: "\(what) isn't supported for \(kind.displayName) in Committo. Use the provider's website for this.")
    }
}

/// A provider may redirect to a signed storage URL (job logs); the account token must not follow it there.
final class RedirectGuard: NSObject, URLSessionTaskDelegate, Sendable {
    static func follow(_ new: URLRequest, from old: URL?) -> URLRequest {
        var r = new
        if r.url?.host != old?.host || r.url?.scheme != old?.scheme { r.setValue(nil, forHTTPHeaderField: "Authorization") }
        return r
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(Self.follow(request, from: task.originalRequest?.url))
    }
}

enum HTTP {
    // ISO8601DateFormatter is thread-safe for date(from:) and is never reconfigured after init.
    nonisolated(unsafe) static let iso: ISO8601DateFormatter = { let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f }()
    nonisolated(unsafe) static let iso2 = ISO8601DateFormatter()
    static func date(_ s: String?) -> Date { s.flatMap { iso.date(from: $0) ?? iso2.date(from: $0) } ?? Date() }
    /// How requests reach the network. Tests replace it with a mock server; nothing else should.
    nonisolated(unsafe) static var send: @Sendable (URLRequest) async throws -> (Data, URLResponse) = { try await session.data(for: $0) }
    static let session = URLSession(configuration: .default, delegate: RedirectGuard(), delegateQueue: nil)
    static func data(_ req: URLRequest) async throws -> Data {
        let (d, resp) = try await send(req)
        if let h = resp as? HTTPURLResponse, !(200..<300).contains(h.statusCode) {
            let j = try? JSONDecoder().decode(JSONValue.self, from: d)
            let msg = j?["message"]?.string ?? j?["error"]?["message"]?.string ?? j?["error"]?.string ?? "HTTP \(h.statusCode)"
            throw ProviderError(message: msg, status: h.statusCode)
        }
        return d
    }
    static func json(_ req: URLRequest) async throws -> JSONValue {
        let d = try await data(req)
        return d.isEmpty ? .null : try JSONDecoder().decode(JSONValue.self, from: d)
    }
}

public enum Providers {
    public static func make(for account: Account, token: String) -> HostingProvider? {
        switch account.provider {
        case .github: GitHubProvider(host: account.host, token: token)
        case .gitlab: GitLabProvider(host: account.host, token: token)
        case .bitbucket: BitbucketProvider(host: account.host, username: account.username, token: token)
        case .gitea: GiteaProvider(host: account.host, token: token)
        case .azureDevOps: nil   // auth + clone supported; PR API on the roadmap
        }
    }
}

public struct GitHubProvider: HostingProvider {
    public let kind = ProviderKind.github
    let host: String, token: String
    public init(host: String = "github.com", token: String) { self.host = host; self.token = token }
    var api: String { host == "github.com" ? "https://api.github.com" : "https://\(host)/api/v3" }

    func request(_ path: String, method: String = "GET", body: JSONValue? = nil, accept: String = "application/vnd.github+json") -> URLRequest {
        var r = URLRequest(url: URL(string: api + path)!); r.httpMethod = method
        r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        r.setValue(accept, forHTTPHeaderField: "Accept")
        r.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        if let body { r.httpBody = body.serialized().data(using: .utf8); r.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        return r
    }
    func pr(_ j: JSONValue, repo: String) -> PullRequest {
        PullRequest(repo: repo, number: j["number"]?.int ?? 0, title: j["title"]?.string ?? "", body: j["body"]?.string ?? "", author: j["user"]?["login"]?.string ?? "",
                    headRef: j["head"]?["ref"]?.string ?? "", baseRef: j["base"]?["ref"]?.string ?? "", headSHA: j["head"]?["sha"]?.string ?? "",
                    url: j["html_url"]?.string ?? "", isDraft: j["draft"]?.bool ?? false, updatedAt: HTTP.date(j["updated_at"]?.string),
                    additions: j["additions"]?.int ?? 0, deletions: j["deletions"]?.int ?? 0, changedFiles: j["changed_files"]?.int ?? 0,
                    comments: (j["comments"]?.int ?? 0) + (j["review_comments"]?.int ?? 0), state: (j["merged"]?.bool == true || j["merged_at"]?.string != nil) ? "merged" : (j["state"]?.string ?? "open"))
    }
    public func currentUser() async throws -> String { try await HTTP.json(request("/user"))["login"]?.string ?? "" }
    func signingKeyRequest(title: String, publicKey: String) -> URLRequest {
        request("/user/ssh_signing_keys", method: "POST", body: ["title": .string(title), "key": .string(publicKey)])
    }
    public func uploadSigningKey(title: String, publicKey: String) async throws { _ = try await HTTP.json(signingKeyRequest(title: title, publicKey: publicKey)) }
    func gpgKeyRequest(title: String, armoredKey: String) -> URLRequest {
        request("/user/gpg_keys", method: "POST", body: ["name": .string(title), "armored_public_key": .string(armoredKey)])
    }
    public func uploadGPGKey(title: String, armoredKey: String) async throws { _ = try await HTTP.json(gpgKeyRequest(title: title, armoredKey: armoredKey)) }
    func remoteRepo(_ j: JSONValue) -> RemoteRepo {
        RemoteRepo(fullName: j["full_name"]?.string ?? "", cloneURL: j["clone_url"]?.string ?? "", htmlURL: j["html_url"]?.string ?? "", description: j["description"]?.string,
                   isPrivate: j["private"]?.bool ?? false, updatedAt: HTTP.date(j["pushed_at"]?.string), language: j["language"]?.string, stars: j["stargazers_count"]?.int ?? 0)
    }
    func forkRequest(repo: String, options: ForkOptions) -> URLRequest {
        var b: [String: JSONValue] = [:]
        if let o = options.owner { b["organization"] = .string(o) }
        if let n = options.name { b["name"] = .string(n) }
        if options.defaultBranchOnly { b["default_branch_only"] = .bool(true) }
        return request("/repos/\(repo)/forks", method: "POST", body: .object(b))
    }
    public func fork(repo: String, options: ForkOptions) async throws -> RemoteRepo { remoteRepo(try await HTTP.json(forkRequest(repo: repo, options: options))) }
    /// GitHub answers 404 for a fork until it exists.
    public func isForkReady(fullName: String) async throws -> Bool {
        do { _ = try await HTTP.json(request("/repos/\(fullName)")); return true } catch let e as ProviderError where e.status == 404 { return false }
    }
    func repositoriesRequest(page: Int, perPage: Int) -> URLRequest {
        request("/user/repos?sort=pushed&per_page=\(perPage)&page=\(page)")
    }
    public func repositories(limit: Int) async throws -> [RemoteRepo] {
        try await RepoPaging.collect(limit: limit) { page, perPage in
            try await HTTP.json(repositoriesRequest(page: page, perPage: perPage)).array?.map {
                RemoteRepo(fullName: $0["full_name"]?.string ?? "", cloneURL: $0["clone_url"]?.string ?? "", htmlURL: $0["html_url"]?.string ?? "", description: $0["description"]?.string,
                           isPrivate: $0["private"]?.bool ?? false, updatedAt: HTTP.date($0["pushed_at"]?.string), language: $0["language"]?.string, stars: $0["stargazers_count"]?.int ?? 0)
            } ?? []
        }
    }
    public func pullRequests(repo: String, state: String) async throws -> [PullRequest] {
        try await HTTP.json(request("/repos/\(repo)/pulls?state=\(state)&per_page=50")).array?.map { pr($0, repo: repo) } ?? []
    }
    public func pullRequest(repo: String, number: Int) async throws -> PullRequest { pr(try await HTTP.json(request("/repos/\(repo)/pulls/\(number)")), repo: repo) }
    public func files(repo: String, number: Int) async throws -> [PRFile] {
        try await HTTP.json(request("/repos/\(repo)/pulls/\(number)/files?per_page=100")).array?.map {
            PRFile(filename: $0["filename"]?.string ?? "", status: $0["status"]?.string ?? "", additions: $0["additions"]?.int ?? 0, deletions: $0["deletions"]?.int ?? 0, patch: $0["patch"]?.string) } ?? []
    }
    public func checks(repo: String, sha: String) async throws -> [CheckRun] {
        try await HTTP.json(request("/repos/\(repo)/commits/\(sha)/check-runs"))["check_runs"]?.array?.map {
            CheckRun(name: $0["name"]?.string ?? "", status: $0["status"]?.string ?? "", conclusion: $0["conclusion"]?.string, url: $0["html_url"]?.string) } ?? []
    }
    public func comment(repo: String, number: Int, body: String) async throws {
        _ = try await HTTP.json(request("/repos/\(repo)/issues/\(number)/comments", method: "POST", body: ["body": .string(body)]))
    }
    func createPullRequestRequest(repo: String, title: String, body: String, head: String, base: String, draft: Bool) -> URLRequest {
        request("/repos/\(repo)/pulls", method: "POST", body: ["title": .string(title), "body": .string(body), "head": .string(head), "base": .string(base), "draft": .bool(draft)])
    }
    func mergeRequest(repo: String, number: Int, method: String) -> URLRequest {
        request("/repos/\(repo)/pulls/\(number)/merge", method: "PUT", body: ["merge_method": .string(method)])
    }
    public func createPullRequest(repo: String, title: String, body: String, head: String, base: String, draft: Bool) async throws -> PullRequest {
        pr(try await HTTP.json(createPullRequestRequest(repo: repo, title: title, body: body, head: head, base: base, draft: draft)), repo: repo)
    }
    public func merge(repo: String, number: Int, method: String) async throws {
        _ = try await HTTP.json(mergeRequest(repo: repo, number: number, method: method))
    }
    func retargetRequest(repo: String, number: Int, base: String) -> URLRequest {
        request("/repos/\(repo)/pulls/\(number)", method: "PATCH", body: ["base": .string(base)])
    }
    public func updatePullRequestBase(repo: String, number: Int, base: String) async throws {
        _ = try await HTTP.json(retargetRequest(repo: repo, number: number, base: base))
    }
}

public struct GitLabProvider: HostingProvider {
    public let kind = ProviderKind.gitlab
    let host: String, token: String
    public init(host: String = "gitlab.com", token: String) { self.host = host; self.token = token }
    func request(_ path: String, method: String = "GET", body: JSONValue? = nil) -> URLRequest {
        var r = URLRequest(url: URL(string: "https://\(host)/api/v4\(path)")!); r.httpMethod = method
        r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body { r.httpBody = body.serialized().data(using: .utf8); r.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        return r
    }
    func enc(_ repo: String) -> String { repo.addingPercentEncoding(withAllowedCharacters: CharacterSet.alphanumerics) ?? repo }
    func mr(_ j: JSONValue, repo: String) -> PullRequest {
        PullRequest(repo: repo, number: j["iid"]?.int ?? 0, title: j["title"]?.string ?? "", body: j["description"]?.string ?? "", author: j["author"]?["username"]?.string ?? "",
                    headRef: j["source_branch"]?.string ?? "", baseRef: j["target_branch"]?.string ?? "", headSHA: j["sha"]?.string ?? "", url: j["web_url"]?.string ?? "",
                    isDraft: j["draft"]?.bool ?? false, updatedAt: HTTP.date(j["updated_at"]?.string), additions: 0, deletions: 0,
                    changedFiles: Int(j["changes_count"]?.string ?? "") ?? 0, comments: j["user_notes_count"]?.int ?? 0, state: j["state"]?.string == "opened" ? "open" : (j["state"]?.string ?? "open"))
    }
    public func currentUser() async throws -> String { try await HTTP.json(request("/user"))["username"]?.string ?? "" }
    func signingKeyRequest(title: String, publicKey: String) -> URLRequest {
        request("/user/keys", method: "POST", body: ["title": .string(title), "key": .string(publicKey), "usage_type": "signing"])
    }
    public func uploadSigningKey(title: String, publicKey: String) async throws { _ = try await HTTP.json(signingKeyRequest(title: title, publicKey: publicKey)) }
    func gpgKeyRequest(title: String, armoredKey: String) -> URLRequest {
        request("/user/gpg_keys", method: "POST", body: ["key": .string(armoredKey)])
    }
    public func uploadGPGKey(title: String, armoredKey: String) async throws { _ = try await HTTP.json(gpgKeyRequest(title: title, armoredKey: armoredKey)) }
    func remoteRepo(_ j: JSONValue) -> RemoteRepo {
        RemoteRepo(fullName: j["path_with_namespace"]?.string ?? "", cloneURL: j["http_url_to_repo"]?.string ?? "", htmlURL: j["web_url"]?.string ?? "", description: j["description"]?.string,
                   isPrivate: j["visibility"]?.string != "public", updatedAt: HTTP.date(j["last_activity_at"]?.string), language: nil, stars: j["star_count"]?.int ?? 0)
    }
    func forkRequest(repo: String, options: ForkOptions, branches: String? = nil) -> URLRequest {
        var b: [String: JSONValue] = [:]
        if let o = options.owner { b["namespace_path"] = .string(o) }
        if let n = options.name { b["name"] = .string(n); b["path"] = .string(n) }
        if let branches { b["branches"] = .string(branches) }
        return request("/projects/\(enc(repo))/fork", method: "POST", body: .object(b))
    }
    public func fork(repo: String, options: ForkOptions) async throws -> RemoteRepo {
        var branches: String?
        if options.defaultBranchOnly { branches = try await HTTP.json(request("/projects/\(enc(repo))"))["default_branch"]?.string }
        return remoteRepo(try await HTTP.json(forkRequest(repo: repo, options: options, branches: branches)))
    }
    /// A GitLab fork is an import; it is usable once `import_status` is finished (or absent).
    public func isForkReady(fullName: String) async throws -> Bool {
        let st = try await HTTP.json(request("/projects/\(enc(fullName))"))["import_status"]?.string
        if st == "failed" { throw ProviderError(message: "GitLab could not finish creating the fork.") }
        return st == nil || st == "none" || st == "finished"
    }
    func repositoriesRequest(page: Int, perPage: Int) -> URLRequest {
        request("/projects?membership=true&order_by=last_activity_at&per_page=\(perPage)&page=\(page)")
    }
    public func repositories(limit: Int) async throws -> [RemoteRepo] {
        try await RepoPaging.collect(limit: limit) { page, perPage in
            try await HTTP.json(repositoriesRequest(page: page, perPage: perPage)).array?.map {
                RemoteRepo(fullName: $0["path_with_namespace"]?.string ?? "", cloneURL: $0["http_url_to_repo"]?.string ?? "", htmlURL: $0["web_url"]?.string ?? "", description: $0["description"]?.string,
                           isPrivate: $0["visibility"]?.string != "public", updatedAt: HTTP.date($0["last_activity_at"]?.string), language: nil, stars: $0["star_count"]?.int ?? 0) } ?? []
        }
    }
    public func pullRequests(repo: String, state: String) async throws -> [PullRequest] {
        try await HTTP.json(request("/projects/\(enc(repo))/merge_requests?state=\(state == "open" ? "opened" : state)&per_page=50")).array?.map { mr($0, repo: repo) } ?? []
    }
    public func pullRequest(repo: String, number: Int) async throws -> PullRequest { mr(try await HTTP.json(request("/projects/\(enc(repo))/merge_requests/\(number)")), repo: repo) }
    public func files(repo: String, number: Int) async throws -> [PRFile] {
        try await HTTP.json(request("/projects/\(enc(repo))/merge_requests/\(number)/changes"))["changes"]?.array?.map {
            let patch = $0["diff"]?.string
            let lines = (patch ?? "").split(separator: "\n")
            return PRFile(filename: $0["new_path"]?.string ?? "", status: $0["new_file"]?.bool == true ? "added" : $0["deleted_file"]?.bool == true ? "removed" : "modified",
                          additions: lines.filter { $0.hasPrefix("+") && !$0.hasPrefix("+++") }.count, deletions: lines.filter { $0.hasPrefix("-") && !$0.hasPrefix("---") }.count, patch: patch) } ?? []
    }
    public func checks(repo: String, sha: String) async throws -> [CheckRun] {
        try await HTTP.json(request("/projects/\(enc(repo))/repository/commits/\(sha)/statuses")).array?.map {
            CheckRun(name: $0["name"]?.string ?? "", status: "completed", conclusion: $0["status"]?.string == "success" ? "success" : $0["status"]?.string, url: $0["target_url"]?.string) } ?? []
    }
    public func comment(repo: String, number: Int, body: String) async throws {
        _ = try await HTTP.json(request("/projects/\(enc(repo))/merge_requests/\(number)/notes", method: "POST", body: ["body": .string(body)]))
    }
    func createPullRequestRequest(repo: String, title: String, body: String, head: String, base: String, draft: Bool) -> URLRequest {
        request("/projects/\(enc(repo))/merge_requests", method: "POST", body: ["title": .string(draft ? "Draft: \(title)" : title), "description": .string(body), "source_branch": .string(head), "target_branch": .string(base)])
    }
    func mergeRequest(repo: String, number: Int, method: String) -> URLRequest {
        request("/projects/\(enc(repo))/merge_requests/\(number)/merge", method: "PUT", body: ["squash": .bool(method == "squash")])
    }
    public func createPullRequest(repo: String, title: String, body: String, head: String, base: String, draft: Bool) async throws -> PullRequest {
        mr(try await HTTP.json(createPullRequestRequest(repo: repo, title: title, body: body, head: head, base: base, draft: draft)), repo: repo)
    }
    func retargetRequest(repo: String, number: Int, base: String) -> URLRequest {
        request("/projects/\(enc(repo))/merge_requests/\(number)", method: "PUT", body: ["target_branch": .string(base)])
    }
    public func updatePullRequestBase(repo: String, number: Int, base: String) async throws {
        _ = try await HTTP.json(retargetRequest(repo: repo, number: number, base: base))
    }
    public func merge(repo: String, number: Int, method: String) async throws {
        guard method != "rebase" else { throw ProviderError(message: "GitLab can't rebase-merge through its API. Use merge or squash.") }
        _ = try await HTTP.json(mergeRequest(repo: repo, number: number, method: method))
    }
}
