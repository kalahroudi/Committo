import Foundation

/// Recent activity of a repository for the popover's sparkline and ranking (SPEC §3.1):
/// commits on any branch plus pull request and issue updates.
public enum RepoActivity {
    public static let points = 6
    public static let bucket: TimeInterval = 5 * 86_400
    public static var window: TimeInterval { bucket * Double(points) }

    /// Events per five days, oldest first.
    public static func buckets(_ dates: [Date], now: Date = Date()) -> [Int] {
        var out = Array(repeating: 0, count: points)
        for d in dates {
            let age = max(0, now.timeIntervalSince(d))
            guard age < window else { continue }
            out[points - 1 - Int(age / bucket)] += 1
        }
        return out
    }

    /// Commit dates of the last 30 days on local and remote branches (at most 1,000).
    public static func commitDates(_ repo: GitRepository) async -> [Date] {
        guard let r = try? await Shell.run("git", ["log", "--branches", "--remotes", "--since=30.days", "--format=%ct", "--max-count=1000"], cwd: repo.url, timeout: 30),
              r.status == 0 else { return [] }
        return r.stdout.split(separator: "\n").compactMap { TimeInterval($0).map(Date.init(timeIntervalSince1970:)) }
    }

    /// The repositories with the most activity first; the newest commit decides between equals.
    public static func ranked(_ repos: [RepoSummary], dates: [String: [Date]], now: Date = Date()) -> [RepoSummary] {
        let score = Dictionary(repos.map { ($0.repo.url.path, buckets(dates[$0.repo.url.path] ?? [], now: now).reduce(0, +)) }) { a, _ in a }
        return repos.sorted {
            let a = score[$0.repo.url.path] ?? 0, b = score[$1.repo.url.path] ?? 0
            return a == b ? ($0.lastActivity ?? .distantPast) > ($1.lastActivity ?? .distantPast) : a > b
        }
    }
}
