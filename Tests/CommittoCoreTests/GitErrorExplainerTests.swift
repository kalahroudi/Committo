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

    /// A bare "403" inside a hash or temp path must not turn a refused lease into a credentials error.
    func testStaleLeaseWithA403InsideAHashIsNotAnAuthError() {
        let msg = "To /tmp/remote-a403b.git\n ! [rejected]        main -> main (stale info)\nerror: failed to push some refs to '/tmp/remote-a403b.git'"
        XCTAssertEqual(GitErrorExplainer.explain(message: msg).title, "The remote branch moved since you last fetched")
        XCTAssertEqual(GitErrorExplainer.explain(message: "fatal: unable to access 'https://x/': The requested URL returned error: 403").title,
                       "Can't reach the remote", "unable to access wins first, unchanged")
        XCTAssertEqual(GitErrorExplainer.explain(message: "remote: HTTP 403 Forbidden").title, "The remote refused your credentials")
    }
}
