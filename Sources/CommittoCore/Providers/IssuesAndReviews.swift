import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// What a provider's API can do in Committo. The UI hides every action that isn't listed (SPEC §7.5).
public struct ProviderCapabilities: OptionSet, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    public static let comment = ProviderCapabilities(rawValue: 1 << 0)
    public static let createPullRequest = ProviderCapabilities(rawValue: 1 << 1)
    public static let merge = ProviderCapabilities(rawValue: 1 << 2)
    public static let issues = ProviderCapabilities(rawValue: 1 << 3)
    public static let inlineComments = ProviderCapabilities(rawValue: 1 << 4)
    public static let approve = ProviderCapabilities(rawValue: 1 << 5)
    public static let requestChanges = ProviderCapabilities(rawValue: 1 << 6)
    public static let editPullRequest = ProviderCapabilities(rawValue: 1 << 7)
}

public struct Issue: Identifiable, Hashable, Sendable {
    public var id: String { "\(repo)#\(number)" }
    public let repo: String, number: Int, title: String, body: String, author: String, state: String
    public let labels: [String], assignees: [String], url: String, comments: Int, updatedAt: Date
}
public struct IssueComment: Identifiable, Hashable, Sendable { public let id: String, author: String, body: String, createdAt: Date }

public enum ReviewVerdict: String, CaseIterable, Sendable {
    case approve, requestChanges, comment
    public var label: String { switch self { case .approve: "Approve"; case .requestChanges: "Request changes"; case .comment: "Comment" } }
    public var symbol: String { switch self { case .approve: "checkmark.circle"; case .requestChanges: "xmark.octagon"; case .comment: "text.bubble" } }
    public func isSupported(by caps: ProviderCapabilities) -> Bool {
        switch self { case .approve: caps.contains(.approve); case .requestChanges: caps.contains(.requestChanges); case .comment: caps.contains(.comment) }
    }
}

/// A comment on a line of a pull request's diff. `line` is the line in the new version of the file (nil for a file-level comment).
public struct ReviewComment: Identifiable, Hashable, Sendable {
    public let id: String, path: String, line: Int?, body: String, author: String, createdAt: Date
}

public struct IssueFilter: Equatable, Sendable {
    public enum State: String, CaseIterable, Sendable { case open, closed, all }
    public var state: State = .open
    public var labels: [String] = []
    public var query = ""
    public init(state: State = .open, labels: [String] = [], query: String = "") { self.state = state; self.labels = labels; self.query = query }

    /// Text search runs here (title, body, number, labels, author) so every provider behaves the same; state and labels are asked of the provider too.
    public func apply(_ issues: [Issue]) -> [Issue] {
        let words = query.lowercased().split(separator: " ").map(String.init)
        return issues.filter { i in
            if state != .all && i.state != state.rawValue { return false }
            if !labels.allSatisfy({ l in i.labels.contains { $0.caseInsensitiveCompare(l) == .orderedSame } }) { return false }
            let hay = ("#\(i.number) \(i.title) \(i.body) \(i.author) " + i.labels.joined(separator: " ")).lowercased()
            return words.allSatisfy { hay.contains($0) }
        }
    }
    public static func allLabels(_ issues: [Issue]) -> [String] { Array(Set(issues.flatMap(\.labels))).sorted { $0.lowercased() < $1.lowercased() } }
}

/// Everything "Issue to agent" and "link PR to issue" need that isn't network: names, prompts, text edits.
public enum IssueWork {
    /// `agent/<n>-<slug>`, the slug at most 40 characters and never ending in a dash.
    public static func branchName(number: Int, title: String) -> String {
        var slug = ""
        var lastDash = true
        for ch in title.lowercased().unicodeScalars {
            if ch.isASCII, (ch.properties.isAlphabetic || ("0"..."9").contains(Character(ch))) { slug.unicodeScalars.append(ch); lastDash = false }
            else if !lastDash { slug += "-"; lastDash = true }
        }
        slug = String(slug.prefix(40))
        while slug.hasSuffix("-") { slug.removeLast() }
        return slug.isEmpty ? "agent/\(number)" : "agent/\(number)-\(slug)"
    }

    /// The task text the agent starts with: the issue, its discussion, and what to do with it.
    public static func prompt(issue: Issue, comments: [IssueComment]) -> String {
        var t = "Work on issue #\(issue.number): \(issue.title)\n\n"
        t += issue.body.isEmpty ? "(The issue has no description.)\n" : issue.body + "\n"
        if !issue.labels.isEmpty { t += "\nLabels: \(issue.labels.joined(separator: ", "))\n" }
        if !comments.isEmpty {
            t += "\nDiscussion:\n" + comments.prefix(20).map { "- @\($0.author): \($0.body.replacingOccurrences(of: "\n", with: " "))" }.joined(separator: "\n") + "\n"
        }
        t += "\nImplement what the issue asks for on this branch, add or update tests, and commit with messages that mention #\(issue.number). Do not push."
        return t
    }

    public static func closingLine(_ number: Int) -> String { "Closes #\(number)" }

    /// Adds "Closes #n" to a pull request description unless some closing keyword for that issue is already there.
    public static func linking(body: String, issue number: Int) -> String {
        if isLinked(body: body, issue: number) { return body }
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? closingLine(number) : trimmed + "\n\n" + closingLine(number)
    }
    public static func isLinked(body: String, issue number: Int) -> Bool {
        let pattern = "(?i)\\b(close[sd]?|fix(e[sd])?|resolve[sd]?)\\s*:?\\s+#\(number)\\b"
        return body.range(of: pattern, options: .regularExpression) != nil
    }
}

/// One line of a unified patch with its line numbers, so a comment can be attached to a line of the new file.
public struct PatchLine: Identifiable, Hashable, Sendable {
    public enum Kind: Sendable { case hunk, context, added, removed }
    public let id: Int
    public let kind: Kind
    public let text: String
    public let oldLine: Int?
    public let newLine: Int?
    /// Only lines that exist in the new file can take a review comment.
    public var isCommentable: Bool { newLine != nil && kind != .hunk }
}

public enum PatchLines {
    public static func parse(_ patch: String) -> [PatchLine] {
        var out: [PatchLine] = []
        var o = 0, n = 0
        var rows = patch.split(separator: "\n", omittingEmptySubsequences: false)
        if rows.last?.isEmpty == true { rows.removeLast() }
        for raw in rows {
            let line = String(raw)
            if line.hasPrefix("@@") {
                // @@ -a,b +c,d @@
                let nums = line.split(separator: " ").dropFirst().prefix(2).map { $0.dropFirst().split(separator: ",").first.flatMap { Int($0) } ?? 0 }
                if nums.count == 2 { o = nums[0]; n = nums[1] }
                out.append(PatchLine(id: out.count, kind: .hunk, text: line, oldLine: nil, newLine: nil))
            } else if line.hasPrefix("+") { out.append(PatchLine(id: out.count, kind: .added, text: String(line.dropFirst()), oldLine: nil, newLine: n)); n += 1 }
            else if line.hasPrefix("-") { out.append(PatchLine(id: out.count, kind: .removed, text: String(line.dropFirst()), oldLine: o, newLine: nil)); o += 1 }
            else if line.hasPrefix("\\") { continue }   // "\ No newline at end of file"
            else if !out.isEmpty {
                out.append(PatchLine(id: out.count, kind: .context, text: String(line.dropFirst()), oldLine: o, newLine: n)); o += 1; n += 1
            }
        }
        return out
    }
}

// MARK: GitHub

extension GitHubProvider {
    func issue(_ j: JSONValue, repo: String) -> Issue {
        Issue(repo: repo, number: j["number"]?.int ?? 0, title: j["title"]?.string ?? "", body: j["body"]?.string ?? "", author: j["user"]?["login"]?.string ?? "",
              state: j["state"]?.string ?? "open", labels: j["labels"]?.array?.compactMap { $0["name"]?.string ?? $0.string } ?? [],
              assignees: j["assignees"]?.array?.compactMap { $0["login"]?.string } ?? [], url: j["html_url"]?.string ?? "", comments: j["comments"]?.int ?? 0, updatedAt: HTTP.date(j["updated_at"]?.string))
    }
    func issuesRequest(repo: String, filter: IssueFilter) -> URLRequest {
        var q = "state=\(filter.state.rawValue)&per_page=100"
        if !filter.labels.isEmpty { q += "&labels=" + filter.labels.map { $0.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? $0 }.joined(separator: ",") }
        return request("/repos/\(repo)/issues?\(q)")
    }
    func createIssueRequest(repo: String, title: String, body: String, labels: [String]) -> URLRequest {
        request("/repos/\(repo)/issues", method: "POST", body: ["title": .string(title), "body": .string(body), "labels": .array(labels.map { .string($0) })])
    }
    func reviewRequest(repo: String, number: Int, verdict: ReviewVerdict, body: String) -> URLRequest {
        let event = switch verdict { case .approve: "APPROVE"; case .requestChanges: "REQUEST_CHANGES"; case .comment: "COMMENT" }
        return request("/repos/\(repo)/pulls/\(number)/reviews", method: "POST", body: ["event": .string(event), "body": .string(body)])
    }
    func reviewCommentRequest(repo: String, number: Int, path: String, line: Int, body: String, commitSHA: String) -> URLRequest {
        request("/repos/\(repo)/pulls/\(number)/comments", method: "POST",
                body: ["body": .string(body), "commit_id": .string(commitSHA), "path": .string(path), "line": .number(Double(line)), "side": "RIGHT"])
    }

    public var capabilities: ProviderCapabilities { [.comment, .createPullRequest, .merge, .issues, .inlineComments, .approve, .requestChanges, .editPullRequest] }
    public func issues(repo: String, filter: IssueFilter) async throws -> [Issue] {
        // GitHub lists pull requests as issues too; they carry a `pull_request` key.
        let items = try await HTTP.json(issuesRequest(repo: repo, filter: filter)).array ?? []
        return filter.apply(items.filter { $0["pull_request"] == nil }.map { issue($0, repo: repo) })
    }
    public func issue(repo: String, number: Int) async throws -> Issue { issue(try await HTTP.json(request("/repos/\(repo)/issues/\(number)")), repo: repo) }
    public func issueComments(repo: String, number: Int) async throws -> [IssueComment] {
        try await HTTP.json(request("/repos/\(repo)/issues/\(number)/comments?per_page=100")).array?.map {
            IssueComment(id: String($0["id"]?.int ?? 0), author: $0["user"]?["login"]?.string ?? "", body: $0["body"]?.string ?? "", createdAt: HTTP.date($0["created_at"]?.string)) } ?? []
    }
    public func createIssue(repo: String, title: String, body: String, labels: [String]) async throws -> Issue {
        issue(try await HTTP.json(createIssueRequest(repo: repo, title: title, body: body, labels: labels)), repo: repo)
    }
    public func commentOnIssue(repo: String, number: Int, body: String) async throws { try await comment(repo: repo, number: number, body: body) }
    public func updatePullRequestBody(repo: String, number: Int, body: String) async throws {
        _ = try await HTTP.json(request("/repos/\(repo)/pulls/\(number)", method: "PATCH", body: ["body": .string(body)]))
    }
    public func reviewComments(repo: String, number: Int) async throws -> [ReviewComment] {
        try await HTTP.json(request("/repos/\(repo)/pulls/\(number)/comments?per_page=100")).array?.map {
            ReviewComment(id: String($0["id"]?.int ?? 0), path: $0["path"]?.string ?? "", line: $0["line"]?.int ?? $0["original_line"]?.int, body: $0["body"]?.string ?? "",
                          author: $0["user"]?["login"]?.string ?? "", createdAt: HTTP.date($0["created_at"]?.string)) } ?? []
    }
    public func addReviewComment(repo: String, number: Int, path: String, line: Int, body: String, commitSHA: String) async throws {
        _ = try await HTTP.json(reviewCommentRequest(repo: repo, number: number, path: path, line: line, body: body, commitSHA: commitSHA))
    }
    public func submitReview(repo: String, number: Int, verdict: ReviewVerdict, body: String) async throws {
        if verdict == .requestChanges && body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ProviderError(message: "GitHub needs a message when you request changes. Say what should change.")
        }
        _ = try await HTTP.json(reviewRequest(repo: repo, number: number, verdict: verdict, body: body))
    }
}

// MARK: GitLab

extension GitLabProvider {
    func issue(_ j: JSONValue, repo: String) -> Issue {
        Issue(repo: repo, number: j["iid"]?.int ?? 0, title: j["title"]?.string ?? "", body: j["description"]?.string ?? "", author: j["author"]?["username"]?.string ?? "",
              state: j["state"]?.string == "opened" ? "open" : (j["state"]?.string ?? "open"), labels: j["labels"]?.array?.compactMap { $0.string } ?? [],
              assignees: j["assignees"]?.array?.compactMap { $0["username"]?.string } ?? [], url: j["web_url"]?.string ?? "", comments: j["user_notes_count"]?.int ?? 0, updatedAt: HTTP.date(j["updated_at"]?.string))
    }
    func issuesRequest(repo: String, filter: IssueFilter) -> URLRequest {
        let state = filter.state == .open ? "opened" : filter.state.rawValue
        var q = "state=\(state)&per_page=100"
        if !filter.labels.isEmpty { q += "&labels=" + filter.labels.map { $0.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? $0 }.joined(separator: ",") }
        return request("/projects/\(enc(repo))/issues?\(q)")
    }
    func createIssueRequest(repo: String, title: String, body: String, labels: [String]) -> URLRequest {
        request("/projects/\(enc(repo))/issues", method: "POST", body: ["title": .string(title), "description": .string(body), "labels": .string(labels.joined(separator: ","))])
    }
    func discussionRequest(repo: String, number: Int, path: String, line: Int, body: String, refs: (base: String, start: String, head: String)) -> URLRequest {
        let pos: JSONValue = ["position_type": "text", "base_sha": .string(refs.base), "start_sha": .string(refs.start), "head_sha": .string(refs.head),
                              "new_path": .string(path), "old_path": .string(path), "new_line": .number(Double(line))]
        return request("/projects/\(enc(repo))/merge_requests/\(number)/discussions", method: "POST", body: ["body": .string(body), "position": pos])
    }

    public var capabilities: ProviderCapabilities { [.comment, .createPullRequest, .merge, .issues, .inlineComments, .approve, .editPullRequest] }
    public func issues(repo: String, filter: IssueFilter) async throws -> [Issue] {
        filter.apply(try await HTTP.json(issuesRequest(repo: repo, filter: filter)).array?.map { issue($0, repo: repo) } ?? [])
    }
    public func issue(repo: String, number: Int) async throws -> Issue { issue(try await HTTP.json(request("/projects/\(enc(repo))/issues/\(number)")), repo: repo) }
    public func issueComments(repo: String, number: Int) async throws -> [IssueComment] {
        try await HTTP.json(request("/projects/\(enc(repo))/issues/\(number)/notes?sort=asc&per_page=100")).array?
            .filter { $0["system"]?.bool != true }
            .map { IssueComment(id: String($0["id"]?.int ?? 0), author: $0["author"]?["username"]?.string ?? "", body: $0["body"]?.string ?? "", createdAt: HTTP.date($0["created_at"]?.string)) } ?? []
    }
    public func createIssue(repo: String, title: String, body: String, labels: [String]) async throws -> Issue {
        issue(try await HTTP.json(createIssueRequest(repo: repo, title: title, body: body, labels: labels)), repo: repo)
    }
    public func commentOnIssue(repo: String, number: Int, body: String) async throws {
        _ = try await HTTP.json(request("/projects/\(enc(repo))/issues/\(number)/notes", method: "POST", body: ["body": .string(body)]))
    }
    public func updatePullRequestBody(repo: String, number: Int, body: String) async throws {
        _ = try await HTTP.json(request("/projects/\(enc(repo))/merge_requests/\(number)", method: "PUT", body: ["description": .string(body)]))
    }
    public func reviewComments(repo: String, number: Int) async throws -> [ReviewComment] {
        let discussions = try await HTTP.json(request("/projects/\(enc(repo))/merge_requests/\(number)/discussions?per_page=100")).array ?? []
        return discussions.flatMap { $0["notes"]?.array ?? [] }.compactMap { n in
            guard n["system"]?.bool != true, let pos = n["position"], let path = pos["new_path"]?.string ?? pos["old_path"]?.string else { return nil }
            return ReviewComment(id: String(n["id"]?.int ?? 0), path: path, line: pos["new_line"]?.int, body: n["body"]?.string ?? "",
                                 author: n["author"]?["username"]?.string ?? "", createdAt: HTTP.date(n["created_at"]?.string))
        }
    }
    public func addReviewComment(repo: String, number: Int, path: String, line: Int, body: String, commitSHA: String) async throws {
        // GitLab anchors a diff note to the merge request's diff refs, not to one commit.
        let mr = try await HTTP.json(request("/projects/\(enc(repo))/merge_requests/\(number)"))
        guard let refs = mr["diff_refs"], let base = refs["base_sha"]?.string, let start = refs["start_sha"]?.string, let head = refs["head_sha"]?.string else {
            throw ProviderError(message: "GitLab hasn't computed this merge request's diff yet. Try again in a moment.")
        }
        _ = try await HTTP.json(discussionRequest(repo: repo, number: number, path: path, line: line, body: body, refs: (base, start, head)))
    }
    public func submitReview(repo: String, number: Int, verdict: ReviewVerdict, body: String) async throws {
        switch verdict {
        case .requestChanges: throw ProviderError.unsupported("Requesting changes", on: kind)
        case .approve:
            _ = try await HTTP.json(request("/projects/\(enc(repo))/merge_requests/\(number)/approve", method: "POST", body: .object([:])))
            if !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { try await comment(repo: repo, number: number, body: body) }
        case .comment: try await comment(repo: repo, number: number, body: body)
        }
    }
}
