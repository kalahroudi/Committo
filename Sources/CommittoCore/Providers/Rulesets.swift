import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

extension JSONValue { static func integer(_ n: Int) -> JSONValue { .number(Double(n)) } }

// MARK: Model (SPEC §6.3)

/// One protection a branch can carry. Providers map each to their own API, or say they can't.
public enum ProtectionRule: Hashable, Sendable {
    case requirePullRequest(approvals: Int)
    case requiredChecks([String])
    case blockForcePush
    case blockDeletion
    case linearHistory
    case signedCommits
    case codeOwnerReview

    public var title: String {
        switch self {
        case .requirePullRequest(let n): n > 0 ? "Require a pull request with \(n) approval\(n == 1 ? "" : "s")" : "Require a pull request"
        case .requiredChecks(let c): c.isEmpty ? "Require status checks" : "Require status checks: " + c.joined(separator: ", ")
        case .blockForcePush: "Block force-push"
        case .blockDeletion: "Block deleting the branch"
        case .linearHistory: "Require linear history"
        case .signedCommits: "Require signed commits"
        case .codeOwnerReview: "Require CODEOWNERS review"
        }
    }
    /// Stable key for the capability model and for test expectations.
    public var key: String {
        switch self {
        case .requirePullRequest: "pull_request"; case .requiredChecks: "status_checks"; case .blockForcePush: "no_force_push"
        case .blockDeletion: "no_deletion"; case .linearHistory: "linear_history"; case .signedCommits: "signed_commits"; case .codeOwnerReview: "code_owners"
        }
    }
}

public enum RuleSupport: Equatable, Sendable {
    case full
    case partial(String)
    case none(String)
    public var isAvailable: Bool { if case .none = self { false } else { true } }
}

public enum RulesetPreset: String, CaseIterable, Sendable, Codable {
    case solo, team, strict
    public var label: String { switch self { case .solo: "Solo"; case .team: "Team"; case .strict: "Strict" } }
    public var summary: String {
        switch self {
        case .solo: "Keep history safe: no force-push or deletion; checks must pass. You can still push to main."
        case .team: "Pull requests with one approval, checks must pass, linear history, no force-push."
        case .strict: "Two approvals, CODEOWNERS review, signed commits, linear history, nobody bypasses."
        }
    }
}

public struct RulesetSpec: Equatable, Sendable {
    public var name: String
    public var branch: String
    public var rules: [ProtectionRule]
    /// Repository admins may push past the rules (Solo: always; Team: through a pull request; Strict: never).
    public var adminBypass: Bypass
    public enum Bypass: String, Sendable { case always, pullRequest = "pull_request", never }

    public static func preset(_ p: RulesetPreset, branch: String, checks: [String]) -> RulesetSpec {
        var rules: [ProtectionRule] = []
        switch p {
        case .solo: rules = [.blockForcePush, .blockDeletion]
        case .team: rules = [.requirePullRequest(approvals: 1), .blockForcePush, .blockDeletion, .linearHistory]
        case .strict: rules = [.requirePullRequest(approvals: 2), .codeOwnerReview, .blockForcePush, .blockDeletion, .linearHistory, .signedCommits]
        }
        if !checks.isEmpty { rules.append(.requiredChecks(checks)) }
        return RulesetSpec(name: "Protect \(branch)", branch: branch, rules: rules, adminBypass: p == .solo ? .always : p == .team ? .pullRequest : .never)
    }
}

/// What will exist on the provider after Apply, one line per rule, so the user sees it before anything is sent.
public struct RulesetPreview: Equatable, Sendable {
    public struct Line: Equatable, Sendable { public let rule: ProtectionRule; public let support: RuleSupport }
    public let lines: [Line]
    public var willApply: [ProtectionRule] { lines.filter { $0.support.isAvailable }.map(\.rule) }
    public var unavailable: [Line] { lines.filter { !$0.support.isAvailable } }
}

public enum RuleOutcome: Equatable, Sendable {
    case applied
    case skipped(String)
    case failed(String)
}
public struct RulesetResult: Equatable, Sendable {
    public let outcomes: [(rule: ProtectionRule, outcome: RuleOutcome)]
    public var allApplied: Bool { outcomes.allSatisfy { $0.outcome == .applied } }
    public static func == (a: RulesetResult, b: RulesetResult) -> Bool { a.outcomes.count == b.outcomes.count && zip(a.outcomes, b.outcomes).allSatisfy { $0 == $1 } }
}

public enum Rulesets {
    public static func preview(_ spec: RulesetSpec, on provider: HostingProvider) -> RulesetPreview {
        RulesetPreview(lines: spec.rules.map { .init(rule: $0, support: provider.protectionSupport(for: $0)) })
    }

    /// Applies the rules the provider can do. They go in one request first; if that is refused, each rule is
    /// tried alone so the report says which ones failed and which still took effect (SPEC §6.3).
    public static func apply(_ spec: RulesetSpec, repo: String, on provider: HostingProvider) async throws -> RulesetResult {
        var outcomes: [(ProtectionRule, RuleOutcome)] = []
        var todo: [ProtectionRule] = []
        for r in spec.rules {
            if case .none(let why) = provider.protectionSupport(for: r) { outcomes.append((r, .skipped(why))) } else { todo.append(r) }
        }
        if todo.isEmpty { return RulesetResult(outcomes: outcomes) }
        do {
            try await provider.applyProtection(repo: repo, spec: spec, rules: todo)
            outcomes += todo.map { ($0, .applied) }
        } catch is CancellationError { throw CancellationError() }
        catch {
            if todo.count == 1 { outcomes.append((todo[0], .failed(error.localizedDescription))) }
            else {
                for r in todo {
                    try Task.checkCancellation()
                    do { try await provider.applyProtection(repo: repo, spec: spec, rules: [r]); outcomes.append((r, .applied)) }
                    catch is CancellationError { throw CancellationError() }
                    catch { outcomes.append((r, .failed(error.localizedDescription))) }
                }
            }
        }
        // Report in the order the preview showed them.
        let order = Dictionary(uniqueKeysWithValues: spec.rules.enumerated().map { ($1, $0) })
        return RulesetResult(outcomes: outcomes.sorted { (order[$0.0] ?? 0) < (order[$1.0] ?? 0) })
    }
}

// MARK: Creating the repository

public struct NewRemoteRepo: Sendable, Equatable {
    public var name: String
    public var description = ""
    public var visibility: RepoVisibility = .private
    /// Organisation / group / workspace; nil = the signed-in user's own account.
    public var owner: String?
    public init(name: String, description: String = "", visibility: RepoVisibility = .private, owner: String? = nil) {
        self.name = name; self.description = description; self.visibility = visibility; self.owner = owner
    }
    /// Provider rules in common: letters, digits, `.`, `-`, `_`; not empty, not `.git`, at most 100 characters.
    public static func nameProblem(_ n: String) -> String? {
        if n.isEmpty { return "Give the repository a name." }
        if n.count > 100 { return "Names are limited to 100 characters." }
        if n == "." || n == ".." || n.lowercased().hasSuffix(".git") { return "That name isn't allowed." }
        if n.unicodeScalars.contains(where: { !(CharacterSet.alphanumerics.contains($0) || "-_.".unicodeScalars.contains($0)) || $0.value > 127 }) {
            return "Use letters, digits, '-', '_' and '.' only."
        }
        return nil
    }
}

extension HostingProvider {
    public func createRepository(_ r: NewRemoteRepo) async throws -> RemoteRepo { throw ProviderError.unsupported("Creating repositories", on: kind) }
    public func protectionSupport(for rule: ProtectionRule) -> RuleSupport { .none("\(kind.displayName) branch protection can't be set from Committo yet.") }
    public func applyProtection(repo: String, spec: RulesetSpec, rules: [ProtectionRule]) async throws { throw ProviderError.unsupported("Branch protection", on: kind) }
}

// MARK: GitHub: repository rulesets

extension GitHubProvider {
    public func protectionSupport(for rule: ProtectionRule) -> RuleSupport {
        if case .signedCommits = rule { return .partial("Needs signing keys uploaded by every committer.") }
        return .full
    }
    func createRepositoryRequest(_ r: NewRemoteRepo) -> URLRequest {
        let body: JSONValue = ["name": .string(r.name), "description": .string(r.description), "private": .bool(r.visibility != .public), "auto_init": .bool(false)]
        return request(r.owner.map { "/orgs/\($0)/repos" } ?? "/user/repos", method: "POST", body: body)
    }
    public func createRepository(_ r: NewRemoteRepo) async throws -> RemoteRepo { remoteRepo(try await HTTP.json(createRepositoryRequest(r))) }

    /// The ruleset JSON: GitHub's `pull_request`, `required_status_checks`, `non_fast_forward`, … rule types.
    static func rulesetPayload(_ spec: RulesetSpec, rules: [ProtectionRule], name: String) -> JSONValue {
        var out: [JSONValue] = []
        var approvals: Int?, codeOwners = false
        for r in rules {
            switch r {
            case .requirePullRequest(let n): approvals = n
            case .codeOwnerReview: codeOwners = true
            case .requiredChecks(let c):
                out.append(["type": "required_status_checks", "parameters": ["strict_required_status_checks_policy": true,
                    "required_status_checks": .array(c.map { ["context": .string($0)] })]])
            case .blockForcePush: out.append(["type": "non_fast_forward"])
            case .blockDeletion: out.append(["type": "deletion"])
            case .linearHistory: out.append(["type": "required_linear_history"])
            case .signedCommits: out.append(["type": "required_signatures"])
            }
        }
        if approvals != nil || codeOwners {
            out.append(["type": "pull_request", "parameters": ["required_approving_review_count": .integer(approvals ?? 0), "dismiss_stale_reviews_on_push": true,
                "require_code_owner_review": .bool(codeOwners), "require_last_push_approval": false, "required_review_thread_resolution": true]])
        }
        var bypass: [JSONValue] = []
        if spec.adminBypass != .never { bypass = [["actor_id": 5, "actor_type": "RepositoryRole", "bypass_mode": .string(spec.adminBypass.rawValue)]] }
        return ["name": .string(name), "target": "branch", "enforcement": "active",
                "conditions": ["ref_name": ["include": [.string("refs/heads/\(spec.branch)")], "exclude": []]],
                "bypass_actors": .array(bypass), "rules": .array(out)]
    }
    public func applyProtection(repo: String, spec: RulesetSpec, rules: [ProtectionRule]) async throws {
        let name = rules.count == spec.rules.count || rules.count > 1 ? spec.name : "\(spec.name): \(rules[0].title)"
        _ = try await HTTP.json(request("/repos/\(repo)/rulesets", method: "POST", body: Self.rulesetPayload(spec, rules: rules, name: name)))
    }
}

// MARK: GitLab: protected branches and project settings

extension GitLabProvider {
    public func protectionSupport(for rule: ProtectionRule) -> RuleSupport {
        switch rule {
        case .requirePullRequest(let n): n > 0 ? .partial("Pushes are closed so changes go through merge requests; approval counts need GitLab Premium.") : .full
        case .requiredChecks: .partial("GitLab requires the whole pipeline to pass, not named jobs.")
        case .blockForcePush, .blockDeletion: .full
        case .linearHistory: .full
        case .signedCommits: .partial("Needs GitLab Premium.")
        case .codeOwnerReview: .partial("Needs GitLab Premium.")
        }
    }
    func createRepositoryRequest(_ r: NewRemoteRepo, namespaceID: Int?) -> URLRequest {
        var b: [String: JSONValue] = ["name": .string(r.name), "path": .string(r.name), "description": .string(r.description),
                                      "visibility": .string(r.visibility == .public ? "public" : r.visibility == .internal ? "internal" : "private"),
                                      "initialize_with_readme": .bool(false)]
        if let namespaceID { b["namespace_id"] = .integer(namespaceID) }
        return request("/projects", method: "POST", body: .object(b))
    }
    public func createRepository(_ r: NewRemoteRepo) async throws -> RemoteRepo {
        var ns: Int?
        if let owner = r.owner {
            let found = try await HTTP.json(request("/namespaces?search=\(enc(owner))")).array?.first { $0["path"]?.string == owner || $0["full_path"]?.string == owner }
            guard let id = found?["id"]?.int else { throw ProviderError(message: "GitLab has no group or user called \(owner) that you can create projects in.", status: 404) }
            ns = id
        }
        let j = try await HTTP.json(createRepositoryRequest(r, namespaceID: ns))
        return RemoteRepo(fullName: j["path_with_namespace"]?.string ?? "", cloneURL: j["http_url_to_repo"]?.string ?? "", htmlURL: j["web_url"]?.string ?? "", description: j["description"]?.string,
                          isPrivate: j["visibility"]?.string != "public", updatedAt: Date(), language: nil, stars: 0)
    }
    func protectBranchRequest(repo: String, branch: String, pushLevel: Int, codeOwners: Bool) -> URLRequest {
        request("/projects/\(enc(repo))/protected_branches", method: "POST", body: ["name": .string(branch), "push_access_level": .integer(pushLevel), "merge_access_level": .integer(30),
                                                                                     "allow_force_push": false, "code_owner_approval_required": .bool(codeOwners)])
    }
    public func applyProtection(repo: String, spec: RulesetSpec, rules: [ProtectionRule]) async throws {
        let p = enc(repo)
        let needsPR = rules.contains { if case .requirePullRequest = $0 { true } else { false } }
        let codeOwners = rules.contains(.codeOwnerReview)
        // Force-push and deletion are both covered by protecting the branch; a 409 means it already is.
        if needsPR || codeOwners || rules.contains(.blockForcePush) || rules.contains(.blockDeletion) {
            do { _ = try await HTTP.json(protectBranchRequest(repo: repo, branch: spec.branch, pushLevel: needsPR ? 0 : 40, codeOwners: codeOwners)) }
            catch let e as ProviderError where e.status == 409 {
                _ = try await HTTP.json(request("/projects/\(p)/protected_branches/\(enc(spec.branch))", method: "PATCH",
                    body: ["allow_force_push": false, "code_owner_approval_required": .bool(codeOwners)]))
            }
        }
        for r in rules {
            switch r {
            case .requirePullRequest(let n) where n > 0:
                do { _ = try await HTTP.json(request("/projects/\(p)/approvals", method: "POST", body: ["approvals_before_merge": .integer(n)])) }
                catch let e as ProviderError { throw ProviderError(message: "Merge requests are required, but the approval count was not set: \(e.message)", status: e.status) }
            case .requiredChecks:
                _ = try await HTTP.json(request("/projects/\(p)", method: "PUT", body: ["only_allow_merge_if_pipeline_succeeds": true]))
            case .linearHistory:
                _ = try await HTTP.json(request("/projects/\(p)", method: "PUT", body: ["merge_method": "ff"]))
            case .signedCommits:
                _ = try await HTTP.json(request("/projects/\(p)/push_rule", method: "POST", body: ["reject_unsigned_commits": true]))
            default: break
            }
        }
    }
}

// MARK: Bitbucket: branch restrictions (no rulesets)

extension BitbucketProvider {
    public func protectionSupport(for rule: ProtectionRule) -> RuleSupport {
        switch rule {
        case .requirePullRequest: .full
        case .requiredChecks: .partial("Bitbucket requires every build to pass, not named ones.")
        case .blockForcePush, .blockDeletion: .full
        case .linearHistory: .none("Bitbucket sets the merge strategy in the repository settings; there is no API for it.")
        case .signedCommits: .none("Bitbucket Cloud can't require signed commits.")
        case .codeOwnerReview: .none("Bitbucket uses default reviewers instead of CODEOWNERS.")
        }
    }
    public func createRepository(_ r: NewRemoteRepo) async throws -> RemoteRepo {
        let slug = r.name.lowercased()
        let j = try await HTTP.json(request("/repositories/\(r.owner ?? username)/\(slug)", method: "POST",
            body: ["scm": "git", "name": .string(r.name), "description": .string(r.description), "is_private": .bool(r.visibility != .public)]))
        let https = j["links"]?["clone"]?.array?.first { $0["name"]?.string == "https" }?["href"]?.string ?? ""
        return RemoteRepo(fullName: j["full_name"]?.string ?? "", cloneURL: https, htmlURL: j["links"]?["html"]?["href"]?.string ?? "", description: j["description"]?.string,
                          isPrivate: j["is_private"]?.bool ?? true, updatedAt: Date(), language: nil, stars: 0)
    }
    func restriction(repo: String, branch: String, kind: String, value: Int? = nil) -> URLRequest {
        var b: [String: JSONValue] = ["kind": .string(kind), "branch_match_kind": "glob", "pattern": .string(branch)]
        if let value { b["value"] = .integer(value) }
        return request("/repositories/\(repo)/branch-restrictions", method: "POST", body: .object(b))
    }
    public func applyProtection(repo: String, spec: RulesetSpec, rules: [ProtectionRule]) async throws {
        for r in rules {
            switch r {
            case .blockForcePush: _ = try await HTTP.json(restriction(repo: repo, branch: spec.branch, kind: "force"))
            case .blockDeletion: _ = try await HTTP.json(restriction(repo: repo, branch: spec.branch, kind: "delete"))
            case .requirePullRequest(let n):
                _ = try await HTTP.json(restriction(repo: repo, branch: spec.branch, kind: "push"))
                if n > 0 { _ = try await HTTP.json(restriction(repo: repo, branch: spec.branch, kind: "require_approvals_to_merge", value: n)) }
            case .requiredChecks: _ = try await HTTP.json(restriction(repo: repo, branch: spec.branch, kind: "require_passing_builds_to_merge", value: 1))
            default: break
            }
        }
    }
}
