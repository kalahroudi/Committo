import SwiftUI
import CommittoCore

/// History rows for the current repository and filter, loaded a page at a time.
/// `git log` runs in the background; layout of each page runs off the main actor on a copy of the
/// (small) lane state; a newer query cancels the one it replaces.
@MainActor @Observable
final class HistoryStore {
    static let pageSize = 400
    /// After a change in the newest page, reload this many rows at most so a deep scroll position mostly survives.
    static let maxReload = 4_000

    private(set) var filter = HistoryFilter()
    private(set) var rows: [GraphRow] = []
    /// Widest row so far (lanes), kept incrementally so views don't scan every row.
    private(set) var maxLanes = 1
    private(set) var isEnd = true
    /// The first page for the current filter is on its way (rows may still show the previous result).
    private(set) var loadingFirst = false
    private(set) var loadingMore = false
    private(set) var error: ExplainedError?
    /// Bumped when the filter changes from outside the filter bar (a repository opens with its remembered filter,
    /// a remembered branch is gone), so the bar can take the new values without fighting what the user is typing.
    private(set) var restored = 0

    static let memoryKey = "historyFilters"
    /// The last filter used in each repository (`HistoryFilterMemory`), kept in user defaults.
    private var memory = HistoryFilterMemory(data: UserDefaults.standard.data(forKey: HistoryStore.memoryKey))

    private var repo: GitRepository?
    private var pager = HistoryPager(filter: HistoryFilter())
    private var generation = 0
    private var task: Task<Void, Never>?
    /// The row that last scrolled into view and the selected commits, as the History pane reports them;
    /// `releaseMemory` keeps everything up to them.
    @ObservationIgnored var lastShown: GraphRow.ID?
    @ObservationIgnored var pinned: Set<String> = []

    /// New repository: drop rows and start from the filter last used there.
    func reset(for repo: GitRepository?) {
        cancel()
        self.repo = repo
        filter = repo.map { memory.filter(for: $0.url.path) } ?? HistoryFilter()
        restored &+= 1
        pager = HistoryPager(filter: filter)
        rows = []; maxLanes = 1; isEnd = true; error = nil
        lastShown = nil; pinned = []
        loadingFirst = repo != nil
    }

    func setFilter(_ f: HistoryFilter) {
        guard f != filter else { return }
        filter = f
        remember()
        reload()
    }

    /// Puts a branch scope that no longer exists back to all branches.
    func dropMissingRef(knownRefs: Set<String>) {
        let r = filter.resolved(knownRefs: knownRefs)
        guard r != filter else { return }
        filter = r
        restored &+= 1
        remember()
        reload()
    }

    private func remember() {
        guard let repo else { return }
        memory.remember(filter, for: repo.url.path)
        UserDefaults.standard.set(memory.encoded(), forKey: Self.memoryKey)
    }

    /// Starts over with the first page of the current filter. Old rows stay until the new ones arrive.
    func reload() {
        guard let repo else { return }
        let gen = begin()
        loadingFirst = true
        let filter = filter
        task = Task { [weak self] in
            await self?.load(repo, gen: gen, pager: HistoryPager(filter: filter), limit: Self.pageSize, replace: true)
        }
    }

    /// Next page, if there is one and nothing else is loading.
    func loadMore() {
        guard let repo, !isEnd, !loadingMore, !loadingFirst, task == nil else { return }
        let gen = begin()
        loadingMore = true
        let pager = pager
        task = Task { [weak self] in
            await self?.load(repo, gen: gen, pager: pager, limit: Self.pageSize, replace: false)
        }
    }

    /// Called after every repository refresh: checks the newest page and keeps everything loaded when it
    /// is unchanged; otherwise reloads about as many rows as were shown. Returns when rows are current.
    func refresh() async {
        guard let repo else { return }
        if rows.isEmpty || loadingFirst {
            if task == nil || !loadingFirst { reload() }
            await task?.value
            return
        }
        let filter = filter, shown = rows.count
        guard let first = try? await repo.history(filter, limit: Self.pageSize), repo == self.repo, filter == self.filter else { return }
        let prefix = rows.prefix(first.commits.count).map(\.commit)
        if prefix == first.commits && (!first.isEnd || shown == first.commits.count) { return }
        let gen = begin()
        loadingFirst = true
        let limit = min(max(shown, Self.pageSize), Self.maxReload)
        let t: Task<Void, Never> = Task { [weak self] in
            await self?.load(repo, gen: gen, pager: HistoryPager(filter: filter), limit: limit, replace: true)
        }
        task = t
        await t.value
    }

    /// Memory pressure: drops the pages below what the user is looking at. Scrolling down loads them again.
    func releaseMemory() {
        // A first page on its way replaces the rows anyway.
        guard !loadingFirst,
              let trimmed = HistoryPager.trim(rows, filter: filter, page: Self.pageSize, anchor: lastShown, pinned: pinned) else { return }
        _ = begin()
        rows = trimmed.rows; pager = trimmed.pager; isEnd = false
        maxLanes = rows.reduce(1) { max($0, $1.laneCount) }
    }

    private func begin() -> Int {
        task?.cancel()
        task = nil
        loadingMore = false
        generation += 1
        return generation
    }

    private func cancel() {
        task?.cancel(); task = nil
        generation += 1
        loadingFirst = false; loadingMore = false
    }

    private func load(_ repo: GitRepository, gen: Int, pager start: HistoryPager, limit: Int, replace: Bool) async {
        defer {
            if gen == generation { loadingFirst = false; loadingMore = false; task = nil }
        }
        do {
            let page = try await repo.history(start.filter, skip: start.nextSkip, limit: limit)
            try Task.checkCancellation()
            guard gen == generation else { return }
            var next = start
            let fresh = next.admit(page)
            let filter = start.filter
            let layout = next.layout
            let (newLayout, newRows) = await Task.detached(priority: .userInitiated) {
                var l = layout
                let rows = HistoryPager.rows(fresh, filter: filter, layout: &l)
                return (l, rows)
            }.value
            guard gen == generation, !Task.isCancelled else { return }
            next.layout = newLayout
            pager = next
            let lanes = newRows.reduce(1) { max($0, $1.laneCount) }
            if replace { rows = newRows; maxLanes = lanes } else { rows += newRows; maxLanes = max(maxLanes, lanes) }
            isEnd = next.isEnd
            error = nil
        } catch is CancellationError {
        } catch {
            guard gen == generation else { return }
            if replace { rows = []; maxLanes = 1 }
            isEnd = true
            self.error = GitErrorExplainer.explain(error)
        }
    }
}
