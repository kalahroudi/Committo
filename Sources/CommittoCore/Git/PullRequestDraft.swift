import Foundation

public enum MergeMethod: String, CaseIterable, Sendable {
    case merge, squash, rebase

    public static func supported(by kind: ProviderKind) -> [MergeMethod] {
        switch kind {
        case .github, .gitea, .bitbucket: return MergeMethod.allCases
        case .gitlab: return [.merge, .squash]
        default: return []
        }
    }
    public var label: String { switch self { case .merge: "Merge commit"; case .squash: "Squash and merge"; case .rebase: "Rebase and merge" } }
}

public enum PRPushState: Equatable, Sendable {
    case noUpstream
    case ahead(Int)
    case pushed
}

public struct PullRequestDraft: Equatable, Sendable {
    public var title: String
    public var body: String
    public let head: String
    public let base: String
    public let commitSubjects: [String]
    public var draft = false

    public init(title: String, body: String, head: String, base: String, commitSubjects: [String], draft: Bool = false) {
        self.title = title; self.body = body; self.head = head; self.base = base; self.commitSubjects = commitSubjects; self.draft = draft
    }

    public static func suggest(head: String, base: String, commits: [(subject: String, body: String)]) -> PullRequestDraft {
        let subjects = commits.map(\.subject)
        if commits.count == 1, let c = commits.first {
            return PullRequestDraft(title: c.subject, body: c.body.trimmingCharacters(in: .whitespacesAndNewlines), head: head, base: base, commitSubjects: subjects)
        }
        let words = head.split(whereSeparator: { "/-_".contains($0) }).dropFirst(head.contains("/") ? 1 : 0)
        var title = words.joined(separator: " ")
        title = title.prefix(1).uppercased() + title.dropFirst()
        if title.isEmpty { title = head }
        let body = subjects.map { "- \($0)" }.joined(separator: "\n")
        return PullRequestDraft(title: title, body: body, head: head, base: base, commitSubjects: subjects)
    }

    public var canCreate: Bool { !title.trimmingCharacters(in: .whitespaces).isEmpty && head != base && !commitSubjects.isEmpty }

    public var blocker: String? {
        if head == base { return "The branch is the base branch. Switch to a feature branch first." }
        if commitSubjects.isEmpty { return "Nothing to propose: \(head) has no commits that \(base) lacks." }
        if title.trimmingCharacters(in: .whitespaces).isEmpty { return "Give the pull request a title." }
        return nil
    }
}

extension GitRepository {
    public func defaultBaseBranch(remote: String = "origin") async -> String? {
        if let sym = try? await git(["symbolic-ref", "--short", "refs/remotes/\(remote)/HEAD"]) {
            let s = sym.trimmingCharacters(in: .whitespacesAndNewlines)
            if s.hasPrefix(remote + "/") { return String(s.dropFirst(remote.count + 1)) }
        }
        for name in ["main", "master", "develop"] {
            if (try? await git(["rev-parse", "--verify", "--quiet", "refs/remotes/\(remote)/\(name)"])) != nil { return name }
        }
        return nil
    }

    public func commitsForPullRequest(head: String, base: String, remote: String = "origin") async throws -> [(subject: String, body: String)] {
        let baseRef = (try? await git(["rev-parse", "--verify", "--quiet", "refs/remotes/\(remote)/\(base)"])) != nil ? "\(remote)/\(base)" : base
        let out = try await git(["log", "--reverse", "--format=%s%x1f%b%x1e", "\(baseRef)..\(head)"])
        return out.components(separatedBy: "\u{1e}").compactMap { rec in
            let r = rec.trimmingCharacters(in: .whitespacesAndNewlines); if r.isEmpty { return nil }
            let parts = r.components(separatedBy: "\u{1f}")
            return (parts[0], parts.count > 1 ? parts[1] : "")
        }
    }

    public func pullRequestDraft(head: String, base: String) async throws -> PullRequestDraft {
        .suggest(head: head, base: base, commits: try await commitsForPullRequest(head: head, base: base))
    }

    public func pushState(of branch: String) async -> PRPushState {
        guard (try? await git(["rev-parse", "--verify", "--quiet", "\(branch)@{upstream}"])) != nil else { return .noUpstream }
        let n = Int((try? await git(["rev-list", "--count", "\(branch)@{upstream}..\(branch)"]))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? 0
        return n > 0 ? .ahead(n) : .pushed
    }
}
