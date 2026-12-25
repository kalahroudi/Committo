import XCTest
@testable import CommittoCore

final class MemoryPressureTests: XCTestCase {
    /// A simulated signal drops the pages below the first, and loading on brings back exactly what was there.
    func testSignalDropsHistoryPagesAndPagingBringsThemBack() async throws {
        let filter = HistoryFilter(), all = HistoryLayoutTests.syntheticHistory(100)
        let loaded = Locked<(rows: [GraphRow], pager: HistoryPager)>((rows: [], pager: HistoryPager(filter: filter)))
        @Sendable func loadPage() {
            loaded.withLock { state in
                let skip = state.pager.nextSkip, end = min(skip + 10, all.count)
                state.rows += state.pager.append(HistoryPage(commits: Array(all[skip..<end]), nextSkip: end, isEnd: end == all.count))
            }
        }
        while !loaded.value.pager.isEnd { loadPage() }
        let whole = loaded.value.rows
        XCTAssertEqual(whole.count, 100)

        let hub = MemoryPressureHub()
        hub.onPressure { loaded.withLock { state in if let t = HistoryPager.trim(state.rows, filter: filter, page: 10) { state = t } } }
        await hub.signal()
        XCTAssertEqual(loaded.value.rows, Array(whole.prefix(10)), "the first page stays on screen")
        XCTAssertFalse(loaded.value.pager.isEnd)
        while !loaded.value.pager.isEnd { loadPage() }
        XCTAssertEqual(loaded.value.rows, whole, "same commits, same lanes")
    }

    func testTrimKeepsTheRowOnScreenAndSelectedCommits() {
        let filter = HistoryFilter()
        let rows = CommitGraph.layout(HistoryLayoutTests.syntheticHistory(100))
        XCTAssertEqual(HistoryPager.trim(rows, filter: filter, page: 10, anchor: rows[40].id)?.rows.count, 46)
        XCTAssertEqual(HistoryPager.trim(rows, filter: filter, page: 10, anchor: rows[3].id, pinned: [rows[70].id, rows[2].id])?.rows.count, 71)
        XCTAssertNil(HistoryPager.trim(rows, filter: filter, page: 10, pinned: [rows[99].id]), "nothing below the selection")
        XCTAssertNil(HistoryPager.trim(rows, filter: filter, page: 100), "one page is all there is")
        XCTAssertNil(HistoryPager.trim(rows, filter: HistoryFilter(search: "abcdef1"), page: 10), "hash search adds a row the paging doesn't count")
    }

    func testSignalDropsProviderCountsWhichReloadFromDisk() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("committo-pressure-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = RepoCounterCache(file: dir.appendingPathComponent("counters.json"))
        let counts = RepoCounts(openPRs: 3, openIssues: 2, awaitingReview: 1, ciFailing: true)
        _ = await cache.refresh("repo", maxAge: 60) { counts }

        let hub = MemoryPressureHub()
        hub.onPressure { await cache.purge() }
        await hub.signal()
        var isLoaded = await cache.isLoaded
        XCTAssertFalse(isLoaded)
        // Still fresh, so no fetch: the value comes back from disk.
        let back = await cache.refresh("repo", maxAge: 60) { XCTFail("fetched again"); return nil }
        XCTAssertEqual(back, counts)
        isLoaded = await cache.isLoaded
        XCTAssertTrue(isLoaded)
        await hub.signal()
        let cached = await cache.cached()
        XCTAssertEqual(cached, ["repo": counts])
    }
}
