import XCTest
@testable import CommittoCore

final class RepoListTests: XCTestCase {
    func repo(_ full: String, desc: String? = nil, lang: String? = nil, age: Double = 0) -> RemoteRepo {
        RemoteRepo(fullName: full, cloneURL: "https://github.com/\(full).git", htmlURL: "https://github.com/\(full)", description: desc, isPrivate: false,
                   updatedAt: Date(timeIntervalSince1970: 1_000_000 - age), language: lang, stars: 0)
    }

    func testEmptyQuerySortsByRecentActivity() {
        let r = RepoList.filter([repo("a/old", age: 100), repo("a/new", age: 1)], query: "  ")
        XCTAssertEqual(r.map(\.name), ["new", "old"])
    }

    func testNameMatchesOutrankDescriptionMatches() {
        let r = RepoList.filter([repo("a/tools", desc: "swift helpers"), repo("a/swift-kit"), repo("b/my-swiftly")], query: "swift")
        XCTAssertEqual(r.map(\.name), ["swift-kit", "my-swiftly", "tools"])
    }

    func testEveryWordMustMatch() {
        let r = RepoList.filter([repo("acme/api", lang: "Go"), repo("acme/web", lang: "TypeScript")], query: "acme go")
        XCTAssertEqual(r.map(\.name), ["api"])
        XCTAssertTrue(RepoList.filter([repo("acme/api")], query: "nothing").isEmpty)
    }

    func testOwnerAndNameAndSSHURL() {
        let r = repo("group/sub/proj")
        XCTAssertEqual(r.name, "proj"); XCTAssertEqual(r.owner, "group/sub")
        XCTAssertEqual(r.sshURL, "git@github.com:group/sub/proj.git")
    }

    func testPagingStopsOnShortPageAndHonoursLimit() async throws {
        var calls: [Int] = []
        let all = try await RepoPaging.collect(limit: 250) { page, per in
            calls.append(page); return (0..<(page < 3 ? per : 40)).map { repo("o/r\(page)-\($0)") }
        }
        XCTAssertEqual(calls, [1, 2, 3]); XCTAssertEqual(all.count, 240)
        let capped = try await RepoPaging.collect(limit: 150) { page, per in (0..<per).map { repo("o/p\(page)-\($0)") } }
        XCTAssertEqual(capped.count, 150)
    }

    func testPageRequests() {
        XCTAssertEqual(GitHubProvider(token: "t").repositoriesRequest(page: 2, perPage: 100).url?.absoluteString, "https://api.github.com/user/repos?sort=pushed&per_page=100&page=2")
        XCTAssertTrue(GitLabProvider(token: "t").repositoriesRequest(page: 3, perPage: 100).url?.absoluteString.hasSuffix("per_page=100&page=3") == true)
    }
}
