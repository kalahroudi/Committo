import SwiftUI
import CommittoCore

/// Popover counters: cached values show at once, stale ones are fetched again in the background.
@MainActor @Observable
final class CounterModel {
    var counts: [String: RepoCounts] = [:]

    func refresh(_ repos: [RepoSummary], maxAge: TimeInterval) async {
        counts = await RepoCounterCache.shared.cached()
        await withTaskGroup(of: (String, RepoCounts?).self) { group in
            for url in repos.map(\.repo.url) {
                group.addTask { (url.path, await RepoCounterCache.shared.refresh(url.path, maxAge: maxAge) { await RepoCounterCache.fetch(url) }) }
            }
            for await (path, value) in group { if let value { counts[path] = value } }
        }
    }
}
