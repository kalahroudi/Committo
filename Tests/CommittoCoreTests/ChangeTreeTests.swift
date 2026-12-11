import XCTest
@testable import CommittoCore

final class ChangeTreeTests: XCTestCase {
    func change(_ p: String, staged: Bool = false) -> FileChange { FileChange(path: p, oldPath: nil, kind: .modified, staged: staged) }

    func testFoldersFirstThenFilesAndCounts() {
        let t = ChangeTree.build([change("README.md"), change("src/b.swift"), change("src/a.swift"), change("docs/x.md")])
        XCTAssertEqual(t.map(\.name), ["docs", "src", "README.md"])
        XCTAssertEqual(t[1].children.map(\.name), ["a.swift", "b.swift"])
        XCTAssertEqual(t[1].fileCount, 2)
    }

    func testSingleChildChainsCollapse() {
        let t = ChangeTree.build([change("Sources/App/Views/a.swift"), change("Sources/App/Views/b.swift")])
        XCTAssertEqual(t.count, 1)
        XCTAssertEqual(t[0].name, "Sources/App/Views"); XCTAssertEqual(t[0].path, "Sources/App/Views")
    }

    func testChainStopsWhereFolderHasFilesOrBranches() {
        let t = ChangeTree.build([change("a/x.txt"), change("a/b/y.txt"), change("a/c/z.txt")])
        XCTAssertEqual(t[0].name, "a")
        XCTAssertEqual(t[0].children.map(\.name), ["b", "c", "x.txt"])
    }

    func testRowsRespectCollapsedFoldersAndDepth() {
        let t = ChangeTree.build([change("a/x.txt"), change("a/b/y.txt"), change("a/c/z.txt")])
        let open = ChangeTree.rows(t, collapsed: [])
        XCTAssertEqual(open.map(\.depth), [0, 1, 2, 1, 2, 1])
        let closed = ChangeTree.rows(t, collapsed: ["dir:a/b"])
        XCTAssertEqual(closed.count, open.count - 1)
        XCTAssertEqual(ChangeTree.rows(t, collapsed: ["dir:a"]).count, 1)
    }

    func testFolderFilePathsCoverEveryDescendant() {
        let t = ChangeTree.build([change("a/x.txt"), change("a/b/y.txt"), change("c.txt")])
        XCTAssertEqual(Set(t[0].filePaths), ["a/x.txt", "a/b/y.txt"])
    }

    func testStagedAndUnstagedVersionsOfOneFileKeepDistinctIDs() {
        let t = ChangeTree.build([change("a/x.txt", staged: true)]) + ChangeTree.build([change("a/x.txt")])
        XCTAssertNotEqual(t[0].children[0].id, t[1].children[0].id)
    }
}
