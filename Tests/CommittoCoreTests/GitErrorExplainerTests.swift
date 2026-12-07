import XCTest
@testable import CommittoCore

final class GitErrorExplainerTests: XCTestCase {
    func testKnownFailuresGetPlainTitlesAndNextSteps() {
        let push = GitErrorExplainer.explain(message: "`git push` failed (1): ! [rejected] main -> main (fetch first)\nerror: failed to push some refs")
        XCTAssertEqual(push.title, "The remote has commits you don't have")
        XCTAssertEqual(push.suggestion, "Pull first, then push again.")
        XCTAssertTrue(push.details.contains("[rejected]"))

        XCTAssertEqual(GitErrorExplainer.explain(message: "fatal: Not possible to fast-forward, aborting.").title,
                       "Your branch and the remote have both moved on")
        XCTAssertEqual(GitErrorExplainer.explain(message: "error: Your local changes to the following files would be overwritten by checkout").title,
                       "Your uncommitted changes are in the way")
        XCTAssertEqual(GitErrorExplainer.explain(message: "ssh: Could not resolve host: github.com").title, "Can't reach the remote")
    }

    func testUnknownFailureFallsBackToGitsFirstLine() {
        let e = GitErrorExplainer.explain(message: "`git switch nope` failed (128): fatal: invalid reference: nope\nhint: something")
        XCTAssertEqual(e.title, "Invalid reference: nope")
        XCTAssertNil(e.suggestion)
    }
}

final class GitProgressTests: XCTestCase {
    func testPhasesMapOntoOneBar() {
        XCTAssertEqual(GitProgress.parse("Receiving objects:  50% (5/10), 1.00 MiB | 2 MiB/s")?.fraction ?? -1, 0.45, accuracy: 0.001)
        XCTAssertEqual(GitProgress.parse("remote: Compressing objects: 100% (3/3), done.")?.fraction ?? -1, 0.10, accuracy: 0.001)
        XCTAssertNil(GitProgress.parse("Cloning into 'x'..."))
    }
}
