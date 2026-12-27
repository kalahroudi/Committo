import SwiftUI
import CommittoCore

/// Popover counters and activity: cached values show at once, stale ones are fetched again in the background.
@MainActor @Observable
final class CounterModel {
    static let shared = CounterModel()
    /// How many repositories are asked for counts and watched for CI.
    static let watched = 6

    var counts: [String: RepoCounts] = [:]
    private var commits: [String: [Date]] = [:]

    /// Commits plus pull request and issue updates, per repository path.
    var activity: [String: [Date]] {
        commits.merging(counts.mapValues { $0.events ?? [] }) { $0 + $1 }
    }
    func ranked(_ repos: [RepoSummary]) -> [RepoSummary] { RepoActivity.ranked(repos, dates: activity) }
    func sparkline(_ path: String) -> [Int] { RepoActivity.buckets(activity[path] ?? []) }

    /// Commit dates are local and cheap, so every listed repository gets them; that decides who is asked for counts.
    func loadActivity(_ repos: [RepoSummary]) async {
        counts = await RepoCounterCache.shared.cached()
        commits = await withTaskGroup(of: (String, [Date]).self) { group in
            for repo in repos.map(\.repo) { group.addTask { (repo.url.path, await RepoActivity.commitDates(repo)) } }
            var out: [String: [Date]] = [:]
            for await (path, dates) in group { out[path] = dates }
            return out
        }
    }

    func refresh(_ repos: [RepoSummary], maxAge: TimeInterval) async {
        await withTaskGroup(of: (String, RepoCounts?).self) { group in
            for url in repos.map(\.repo.url) {
                group.addTask { (url.path, await RepoCounterCache.shared.refresh(url.path, maxAge: maxAge) { await RepoCounterCache.fetch(url) }) }
            }
            for await (path, value) in group { if let value { counts[path] = value } }
        }
    }
}
