import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// What the provider and its rulesets require before (and allow for) merging one pull request (SPEC §7.2, §7.6).
public struct MergeRules: Equatable, Sendable {
    /// Methods that can't be used here, each with the reason shown next to the locked option.
    public var locks: [MergeMethod: String] = [:]
    public var requiredApprovals = 0
    public var requiredChecks: [String] = []
    /// Every status check or the whole pipeline must pass, whatever its name.
    public var requiresPassingChecks = false
    public var requiresSignatures = false
    public var autoMergeAllowed = false
    /// Things worth knowing that aren't a lock, e.g. "fast-forward only".
    public var notes: [String] = []
    public init() {}

    mutating func lock(_ m: MergeMethod, _ why: String) { if locks[m] == nil { locks[m] = why } }
    public func allowed(on kind: ProviderKind) -> [MergeMethod] { MergeMethod.supported(by: kind).filter { locks[$0] == nil } }
    /// The repository's habit when it is allowed, else the first allowed method.
    public func defaultMethod(on kind: ProviderKind, habit: MergeMethod?) -> MergeMethod? {
        let a = allowed(on: kind)
        return habit.flatMap { a.contains($0) ? $0 : nil } ?? a.first
    }
}

public struct MergeContext: Equatable, Sendable {
    public var rules = MergeRules()
    public var approvals: [String] = []
    public var changesRequested: [String] = []
    /// nil while the provider is still working it out.
    public var mergeable: Bool?
    public var behindBase = false
    /// False when the rules could not be read; the card says so instead of implying there are none.
    public var rulesKnown = true
    public init() {}
}

public extension MergeMethod {
    /// How this branch has been merged recently, from `git log --first-parent --format=%P%x09%s`.
    static func habit(log: String) -> MergeMethod? {
        var n: [MergeMethod: Int] = [:]
        for line in log.split(separator: "\n") {
            let f = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
            guard f.count == 2 else { continue }
            let subject = String(f[1])
            if f[0].split(separator: " ").count > 1 { n[.merge, default: 0] += 1 }
            else if subject.range(of: #"\(#\d+\)$"#, options: .regularExpression) != nil { n[.squash, default: 0] += 1 }
        }
        return n.max { ($0.value, $1.key.rawValue) < ($1.value, $0.key.rawValue) }?.key
    }
}

extension GitRepository {
    public func mergeHabit(base: String) async -> MergeMethod? {
        for ref in ["origin/\(base)", base] {
            if let out = try? await git(["log", "--first-parent", "-n", "40", "--format=%P%x09%s", ref, "--"]) { return MergeMethod.habit(log: out) }
        }
        return nil
    }
}

extension HostingProvider {
    public func mergeContext(repo: String, number: Int, base: String) async throws -> MergeContext {
        var c = MergeContext(); c.rulesKnown = false; return c
    }
    public func merge(repo: String, number: Int, method: String, sha: String, whenChecksPass: Bool) async throws {
        if whenChecksPass { throw ProviderError.unsupported("Auto-merge", on: kind) }
        try await merge(repo: repo, number: number, method: method)
    }
}

// MARK: GitHub

extension GitHubProvider {
    static func apply(repository j: JSONValue, to r: inout MergeRules) {
        for (key, m) in [("allow_merge_commit", MergeMethod.merge), ("allow_squash_merge", .squash), ("allow_rebase_merge", .rebase)] where j[key]?.bool == false {
            r.lock(m, "\(m.label) is turned off in the repository settings.")
        }
        r.autoMergeAllowed = j["allow_auto_merge"]?.bool ?? false
    }
    /// `GET /repos/{repo}/rules/branches/{branch}`: the ruleset rules in force on the branch.
    static func apply(branchRules j: JSONValue, to r: inout MergeRules) {
        for rule in j.array ?? [] {
            let p = rule["parameters"]
            func only(_ methods: [String], _ why: String) {
                for m in MergeMethod.allCases where !methods.contains(m.rawValue) { r.lock(m, why) }
            }
            switch rule["type"]?.string {
            case "required_linear_history": r.lock(.merge, "The ruleset requires linear history.")
            case "required_signatures": r.requiresSignatures = true
            case "required_status_checks":
                r.requiredChecks += (p?["required_status_checks"]?.array ?? []).compactMap { $0["context"]?.string }
            case "pull_request":
                r.requiredApprovals = max(r.requiredApprovals, p?["required_approving_review_count"]?.int ?? 0)
                if let a = p?["allowed_merge_methods"]?.array?.compactMap(\.string), !a.isEmpty { only(a, "The ruleset allows only \(a.joined(separator: ", ")).") }
            case "merge_queue":
                if let m = p?["merge_method"]?.string?.lowercased() { only([m], "The merge queue uses \(m).") }
                r.notes.append("This branch uses a merge queue.")
            default: break
            }
        }
    }
    /// The latest approving or blocking review per person; plain comments don't replace a verdict.
    static func verdicts(_ j: JSONValue) -> (approved: [String], changesRequested: [String]) {
        var last: [String: String] = [:]
        for v in j.array ?? [] {
            guard let who = v["user"]?["login"]?.string, let s = v["state"]?.string, s != "COMMENTED", s != "PENDING" else { continue }
            last[who] = s
        }
        return (last.filter { $0.value == "APPROVED" }.keys.sorted(), last.filter { $0.value == "CHANGES_REQUESTED" }.keys.sorted())
    }
    public func mergeContext(repo: String, number: Int, base: String) async throws -> MergeContext {
        var c = MergeContext()
        let pr = try await HTTP.json(request("/repos/\(repo)/pulls/\(number)"))
        c.mergeable = pr["mergeable"]?.bool
        c.behindBase = pr["mergeable_state"]?.string == "behind"
        Self.apply(repository: try await HTTP.json(request("/repos/\(repo)")), to: &c.rules)
        let branch = base.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? base
        do { Self.apply(branchRules: try await HTTP.json(request("/repos/\(repo)/rules/branches/\(branch)")), to: &c.rules) }
        catch is ProviderError { c.rulesKnown = false }
        (c.approvals, c.changesRequested) = Self.verdicts(try await HTTP.json(request("/repos/\(repo)/pulls/\(number)/reviews?per_page=100")))
        return c
    }

    func autoMergeRequest(nodeID: String, method: String, sha: String) -> URLRequest {
        var r = request("", method: "POST", body: [
            "query": "mutation($id:ID!,$method:PullRequestMergeMethod!,$sha:GitObjectID){enablePullRequestAutoMerge(input:{pullRequestId:$id,mergeMethod:$method,expectedHeadOid:$sha}){clientMutationId}}",
            "variables": ["id": .string(nodeID), "method": .string(method.uppercased()), "sha": .string(sha)]])
        r.url = URL(string: host == "github.com" ? "https://api.github.com/graphql" : "https://\(host)/api/graphql")
        return r
    }
    /// `sha` makes the provider refuse if the head moved since it was reviewed.
    public func merge(repo: String, number: Int, method: String, sha: String, whenChecksPass: Bool) async throws {
        guard whenChecksPass else {
            _ = try await HTTP.json(request("/repos/\(repo)/pulls/\(number)/merge", method: "PUT", body: ["merge_method": .string(method), "sha": .string(sha)]))
            return
        }
        guard let node = try await HTTP.json(request("/repos/\(repo)/pulls/\(number)"))["node_id"]?.string else { throw ProviderError(message: "GitHub did not return this pull request's id.") }
        let j = try await HTTP.json(autoMergeRequest(nodeID: node, method: method, sha: sha))
        if let e = j["errors"]?.array?.first?["message"]?.string { throw ProviderError(message: e) }
    }
}

// MARK: GitLab

extension GitLabProvider {
    static func apply(project j: JSONValue, to r: inout MergeRules) {
        switch j["squash_option"]?.string {
        case "never": r.lock(.squash, "Squashing is turned off in the project settings.")
        case "always": r.lock(.merge, "The project requires squashing.")
        default: break
        }
        if j["merge_method"]?.string == "ff" { r.notes.append("The project merges by fast-forward only: no merge commit is created.") }
        if j["merge_method"]?.string == "rebase_merge" { r.notes.append("The project requires the branch to be up to date before merging.") }
        r.requiresPassingChecks = j["only_allow_merge_if_pipeline_succeeds"]?.bool ?? false
        r.autoMergeAllowed = true
    }
    public func mergeContext(repo: String, number: Int, base: String) async throws -> MergeContext {
        var c = MergeContext()
        let p = "/projects/\(enc(repo))"
        Self.apply(project: try await HTTP.json(request(p)), to: &c.rules)
        let mr = try await HTTP.json(request("\(p)/merge_requests/\(number)"))
        if mr["has_conflicts"]?.bool == true { c.mergeable = false }
        else if ["unchecked", "checking"].contains(mr["merge_status"]?.string ?? "") { c.mergeable = nil }
        else { c.mergeable = true }
        c.behindBase = mr["detailed_merge_status"]?.string == "need_rebase"
        do {
            let a = try await HTTP.json(request("\(p)/merge_requests/\(number)/approvals"))
            c.rules.requiredApprovals = a["approvals_required"]?.int ?? 0
            c.approvals = (a["approved_by"]?.array ?? []).compactMap { $0["user"]?["username"]?.string }
        } catch is ProviderError { c.rulesKnown = false }
        return c
    }
    func mergeRequest(repo: String, number: Int, method: String, sha: String, whenChecksPass: Bool) -> URLRequest {
        var b: [String: JSONValue] = ["squash": .bool(method == "squash"), "sha": .string(sha)]
        if whenChecksPass { b["auto_merge"] = true; b["merge_when_pipeline_succeeds"] = true }
        return request("/projects/\(enc(repo))/merge_requests/\(number)/merge", method: "PUT", body: .object(b))
    }
    public func merge(repo: String, number: Int, method: String, sha: String, whenChecksPass: Bool) async throws {
        guard method != "rebase" else { throw ProviderError(message: "GitLab can't rebase-merge through its API. Use merge or squash.") }
        _ = try await HTTP.json(mergeRequest(repo: repo, number: number, method: method, sha: sha, whenChecksPass: whenChecksPass))
    }
}
