import XCTest
@testable import CommittoCore

/// `Locked` is the one `@unchecked Sendable` type in Core; these tests hammer it and the classes built on it from many
/// threads at once. Run under `--sanitize=thread` in CI, so a missing lock shows up as a data race, not just a bad count.
final class LockedTests: XCTestCase {
    func testConcurrentIncrementsAreNotLost() {
        let counter = Locked(0)
        DispatchQueue.concurrentPerform(iterations: 10_000) { _ in counter.withLock { $0 += 1 } }
        XCTAssertEqual(counter.value, 10_000)
    }

    func testConcurrentReadersAndWritersOnACollection() {
        let dict = Locked<[Int: Int]>([:])
        DispatchQueue.concurrentPerform(iterations: 2_000) { i in
            if i.isMultiple(of: 2) { dict.withLock { $0[i] = i } } else { _ = dict.value.count }
        }
        XCTAssertEqual(dict.value.count, 1_000)
    }

    func testWithLockRethrowsAndKeepsState() {
        struct Boom: Error {}
        let l = Locked(1)
        XCTAssertThrowsError(try l.withLock { v -> Void in v = 2; throw Boom() })
        XCTAssertEqual(l.value, 2)
    }

    func testRecordSplitterFromManyThreadsEmitsWholeRecords() {
        let records = Locked<[String]>([])
        let splitter = RecordSplitter { d, _ in let s = String(decoding: d, as: UTF8.self); records.withLock { $0.append(s) } }
        DispatchQueue.concurrentPerform(iterations: 500) { i in splitter.feed(Data("line-\(i)\n".utf8)) }
        splitter.finish()
        let got = records.value
        XCTAssertEqual(got.count, 500)
        XCTAssertEqual(Set(got), Set((0..<500).map { "line-\($0)" }))
    }

    func testRepoStoreConcurrentTouchesKeepEveryRepo() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("committo-locked-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("recents.json")
        let store = RepoStore(file: file)
        DispatchQueue.concurrentPerform(iterations: 200) { i in
            store.touch(dir.appendingPathComponent("repo-\(i % 50)"))
            _ = store.all()
        }
        XCTAssertEqual(store.all().count, 50)
        XCTAssertEqual(RepoStore(file: file).all().count, 50, "the saved file matches the final state")
    }

    func testAccountStoreConcurrentReads() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("committo-acct-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let accounts = [Account(provider: .github, host: "github.com", username: "a", method: .ghCLI)]
        try JSONEncoder().encode(accounts).write(to: dir.appendingPathComponent("accounts.json"))
        let store = AccountStore(file: dir.appendingPathComponent("accounts.json"))
        DispatchQueue.concurrentPerform(iterations: 1_000) { _ in XCTAssertEqual(store.all().count, 1) }
    }

    func testCancelHolderTerminatesWhenCancelledBeforeOrAfterSet() async throws {
        // Cancel racing the start of a process must still kill it: run many short-lived cancellations concurrently.
        let base = ProcessSupervisor.shared.liveCount
        await withTaskGroup(of: Void.self) { g in
            for _ in 0..<16 {
                g.addTask {
                    let t = Task { try await Shell.run("sleep", ["30"]) }
                    t.cancel()
                    _ = try? await t.value
                }
            }
        }
        for _ in 0..<50 where ProcessSupervisor.shared.liveCount > base { try await Task.sleep(nanoseconds: 100_000_000) }
        XCTAssertEqual(ProcessSupervisor.shared.liveCount, base)
    }
}
