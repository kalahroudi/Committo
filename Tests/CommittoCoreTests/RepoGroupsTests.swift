import XCTest
@testable import CommittoCore

final class RepoGroupsTests: XCTestCase {
    private func store() throws -> (RepoStore, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("repogroups-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return (RepoStore(file: dir.appendingPathComponent("recents.json")), dir)
    }

    func testSectionsOrderPinnedGroupsRecent() {
        let now = Date()
        func r(_ name: String, _ age: Double, pinned: Bool = false, group: String? = nil) -> RecentRepo {
            var x = RecentRepo(path: "/r/\(name)", lastOpened: now.addingTimeInterval(-age)); x.pinned = pinned; x.group = group; return x
        }
        let repos = [r("a", 10), r("b", 5, group: "Work"), r("c", 1, pinned: true, group: "Work"), r("d", 2, group: "apps"),
                     r("e", 3), r("f", 20), r("g", 4, pinned: true)]
        let s = RepoSection.sections(repos, recentLimit: 2)
        XCTAssertEqual(s.map(\.kind), [.pinned, .group("apps"), .group("Work"), .recent])
        XCTAssertEqual(s[0].repos.map(\.name), ["c", "g"], "pinned by recency; a pinned grouped repo shows only under Pinned")
        XCTAssertEqual(s[2].repos.map(\.name), ["b"])
        XCTAssertEqual(s[3].repos.map(\.name), ["e", "a"], "ungrouped are cut to the limit")
        XCTAssertEqual(RepoSection.sections([]).count, 0)
    }

    func testGroupPinRenameDissolvePersist() throws {
        let (st, dir) = try store()
        let a = dir.appendingPathComponent("a"), b = dir.appendingPathComponent("b")
        st.touch(a); st.touch(b)
        st.setGroup(a.path, "  Client X ")
        st.setGroup(b.path, "Client X")
        st.setPinned(b.path, true)
        XCTAssertEqual(st.groups(), ["Client X"])
        XCTAssertEqual(st.all().first?.path, b.path, "pinned first")

        // Survives a reload from disk.
        let again = RepoStore(file: dir.appendingPathComponent("recents.json"))
        XCTAssertEqual(again.all().first { $0.path == a.path }?.group, "Client X")
        XCTAssertEqual(again.all().first { $0.path == b.path }?.pinned, true)

        st.renameGroup("Client X", to: "Clients")
        XCTAssertEqual(st.groups(), ["Clients"])
        st.renameGroup("Clients", to: "   ")
        XCTAssertEqual(st.groups(), ["Clients"], "blank rename is ignored")
        st.setGroup(a.path, "")
        XCTAssertNil(st.all().first { $0.path == a.path }?.group)
        st.dissolveGroup("Clients")
        XCTAssertEqual(st.groups(), [])

        let entry = try XCTUnwrap(st.all().first { $0.path == b.path })
        st.remove(entry)
        XCTAssertNil(st.all().first { $0.path == b.path })
        st.restore(entry)
        XCTAssertEqual(st.all().first { $0.path == b.path }?.pinned, true, "restore keeps the pin")
    }

    func testOldRecentsFileWithoutGroupStillLoads() throws {
        let (_, dir) = try store()
        let file = dir.appendingPathComponent("recents.json")
        try #"[{"path":"/x/old","lastOpened":700000000,"pinned":true}]"#.write(to: file, atomically: true, encoding: .utf8)
        let st = RepoStore(file: file)
        XCTAssertEqual(st.all().map(\.path), ["/x/old"])
        XCTAssertNil(st.all()[0].group)
    }
}
