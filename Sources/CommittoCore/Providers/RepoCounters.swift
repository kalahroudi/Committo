import Foundation

/// Open pull requests and issues of one repository, for the popover (SPEC §3.1).
public struct RepoCounts: Codable, Hashable, Sendable {
    public var openPRs: Int, openIssues: Int
    /// Open pull requests that ask the signed-in user for a review.
    public var awaitingReview: Int
    /// The newest CI run on the default branch failed.
    public var ciFailing: Bool
    public var fetchedAt: Date
    /// When pull requests and issues of the last 30 days were last updated (nil in caches written before this existed).
    public var events: [Date]?
    public init(openPRs: Int, openIssues: Int, awaitingReview: Int = 0, ciFailing: Bool = false, fetchedAt: Date = Date(), events: [Date]? = nil) {
        self.events = events
        self.openPRs = openPRs; self.openIssues = openIssues; self.awaitingReview = awaitingReview; self.ciFailing = ciFailing; self.fetchedAt = fetchedAt
    }
}

public protocol RepoCounting: Sendable {
    func counts(repo: String, me: String) async throws -> RepoCounts
}

extension GitHubProvider: RepoCounting {
    public func counts(repo: String, me: String) async throws -> RepoCounts {
        let info = try await HTTP.json(request("/repos/\(repo)"))
        let prs = try await HTTP.json(request("/repos/\(repo)/pulls?state=open&per_page=100")).array ?? []
        let waiting = prs.filter { $0["requested_reviewers"]?.array?.contains { $0["login"]?.string == me } == true }.count
        var total = prs.count, issues = max(0, (info["open_issues_count"]?.int ?? 0) - prs.count) // the count includes pull requests
        if prs.count == 100 {
            func search(_ kind: String) async throws -> Int {
                try await HTTP.json(request("/search/issues?per_page=1&q=repo:\(repo)+is:\(kind)+is:open"))["total_count"]?.int ?? 0
            }
            total = try await search("pr"); issues = try await search("issue")
        }
        var failing = false
        if let branch = info["default_branch"]?.string {
            failing = (try? await runs(repo: repo, branch: branch, limit: 1))?.first?.state == .failure
        }
        // GitHub's issues list includes pull requests.
        let since = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-RepoActivity.window))
        let events = (try? await HTTP.json(request("/repos/\(repo)/issues?state=all&per_page=100&since=\(since)")))?.array?.map { HTTP.date($0["updated_at"]?.string) }
        return RepoCounts(openPRs: total, openIssues: issues, awaitingReview: waiting, ciFailing: failing, events: events)
    }
}

extension GitLabProvider: RepoCounting {
    public func counts(repo: String, me: String) async throws -> RepoCounts {
        let info = try await HTTP.json(request("/projects/\(enc(repo))"))
        let mrs = try await HTTP.json(request("/projects/\(enc(repo))/merge_requests?state=opened&per_page=100")).array ?? []
        let waiting = mrs.filter { $0["reviewers"]?.array?.contains { $0["username"]?.string == me } == true }.count
        var failing = false
        if let branch = info["default_branch"]?.string {
            failing = (try? await runs(repo: repo, branch: branch, limit: 1))?.first?.state == .failure
        }
        let since = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-RepoActivity.window))
        var events: [Date] = []
        for kind in ["issues", "merge_requests"] {
            let list = try? await HTTP.json(request("/projects/\(enc(repo))/\(kind)?per_page=100&updated_after=\(since)"))
            events += list?.array?.map { HTTP.date($0["updated_at"]?.string) } ?? []
        }
        return RepoCounts(openPRs: mrs.count, openIssues: info["open_issues_count"]?.int ?? 0, awaitingReview: waiting, ciFailing: failing, events: events)
    }
}

/// Counts keyed by repository path, kept on disk: show `cached` at once, then `refresh` in the
/// background (stale-while-revalidate). A failed fetch keeps the old value.
public actor RepoCounterCache {
    public static let shared = RepoCounterCache()
    private let file: URL
    /// Nil after `purge`; read from disk again on the next use.
    private var loaded: [String: RepoCounts]?
    private var values: [String: RepoCounts] {
        get {
            if let loaded { return loaded }
            let read = Self.load(file)
            loaded = read
            return read
        }
        set { loaded = newValue }
    }
    private var inFlight: [String: Task<RepoCounts?, Never>] = [:]

    public init(file: URL = RepoStore.supportDirectory.appendingPathComponent("counters.json")) {
        self.file = file
        loaded = Self.load(file)
    }
    /// What is on disk, for readers outside the actor (MCP `repo_list`).
    public static func load(_ file: URL = RepoStore.supportDirectory.appendingPathComponent("counters.json")) -> [String: RepoCounts] {
        (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([String: RepoCounts].self, from: $0) } ?? [:]
    }

    public func cached() -> [String: RepoCounts] { values }
    /// Drops the in-memory copy (memory pressure); what was fetched stays on disk.
    public func purge() { loaded = nil }
    var isLoaded: Bool { loaded != nil }

    /// The value for `key`, fetched again only when older than `maxAge`. Concurrent calls share one fetch.
    public func refresh(_ key: String, maxAge: TimeInterval, fetch: @escaping @Sendable () async -> RepoCounts?) async -> RepoCounts? {
        if let v = values[key], Date().timeIntervalSince(v.fetchedAt) < maxAge { return v }
        if let running = inFlight[key] { return await running.value ?? values[key] }
        let task = Task { await fetch() }
        inFlight[key] = task
        let new = await task.value
        inFlight[key] = nil
        if let new {
            values[key] = new
            try? JSONEncoder().encode(values).write(to: file, options: .atomic)
        }
        return values[key]
    }

    /// Counts for the repository at `url` from its provider; nil without a connected GitHub or GitLab account.
    public static func fetch(_ url: URL) async -> RepoCounts? {
        guard let (provider, slug) = await RemoteContext.resolve(GitRepository(url: url)), let counting = provider as? RepoCounting else { return nil }
        let me = (try? await provider.currentUser()) ?? ""
        return try? await counting.counts(repo: slug, me: me)
    }
}
