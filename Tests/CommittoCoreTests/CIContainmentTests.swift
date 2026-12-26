import XCTest
@testable import CommittoCore

/// PR-card, agent and LAN runs: containers only, in the Mac's own architecture, and a skipped job is never a pass.
final class CIContainmentTests: XCTestCase {
    var root: URL!
    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("committo-contain-\(UUID().uuidString)")
        let wf = root.appendingPathComponent(".github/workflows")
        try FileManager.default.createDirectory(at: wf, withIntermediateDirectories: true)
        try "on: [push]\njobs:\n  a:\n    runs-on: macos-14\n  b:\n    runs-on: ubuntu-latest\n  c:\n    runs-on: [self-hosted, gpu]\n"
            .write(to: wf.appendingPathComponent("ci.yml"), atomically: true, encoding: .utf8)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    func testContainedRunsNeverMapAJobToTheHost() {
        let r = ActRunner.contained(CIRunRequest(repoPath: root.path), hasUserConfig: false, userConfig: "")
        XCTAssertEqual(r.contained, true); XCTAssertEqual(r.nativeArchitecture, true)
        let p = r.platforms ?? []
        XCTAssertTrue(p.contains("macos-14="), "\(p)"); XCTAssertTrue(p.contains("macos-latest=")); XCTAssertTrue(p.contains("self-hosted="))
        XCTAssertFalse(p.contains { $0.hasSuffix("-self-hosted") }, "\(p)")
    }

    func testTheUsersHostMappingsAreOverridden() {
        let config = "-P ubuntu-latest=-self-hosted\n--platform=gpu=-self-hosted\n-P\nbig=-self-hosted\n-P ubuntu-22.04=node:20\n"
        let p = ActRunner.contained(CIRunRequest(repoPath: root.path), hasUserConfig: true, userConfig: config).platforms ?? []
        XCTAssertTrue(p.contains("ubuntu-latest=catthehacker/ubuntu:act-latest"), "\(p)")
        XCTAssertTrue(p.contains("gpu=")); XCTAssertTrue(p.contains("big="))
        XCTAssertFalse(p.contains { $0.hasPrefix("ubuntu-22.04=") }, "a container image the user chose stays")
    }

    /// act reads `.actrc` from its working directory, so a contained run names the repository instead of starting in it.
    func testContainedArgumentsNameTheRepository() {
        var r = CIRunRequest(repoPath: "/r", workflowFile: "ci.yml")
        r.contained = true
        let a = ActRunner.arguments(r)
        XCTAssertEqual(Array(a.prefix(5)), ["push", "-C", "/r", "-W", "/r/.github/workflows/ci.yml"])
        r.workflowFile = nil
        XCTAssertTrue(ActRunner.arguments(r).contains("/r/.github/workflows"))
        let own = ActRunner.arguments(CIRunRequest(repoPath: "/r", workflowFile: "ci.yml"))
        XCTAssertFalse(own.contains("-C")); XCTAssertTrue(own.contains(".github/workflows/ci.yml"))
    }

    func testValuesActWouldReadAsOptionsAreRefused() {
        XCTAssertNil(ActRunner.optionLike(CIRunRequest(repoPath: "/r", workflowFile: "ci.yml", job: "build")))
        XCTAssertNotNil(ActRunner.optionLike(CIRunRequest(repoPath: "/r", event: "-Pubuntu-latest=-self-hosted")))
        XCTAssertNotNil(ActRunner.optionLike(CIRunRequest(repoPath: "/r", job: "--privileged")))
        XCTAssertNotNil(ActRunner.optionLike(CIRunRequest(repoPath: "/r", workflowFile: "../../x.yml")))
    }

    func testASkippedOrEmptyRunIsNotAPass() {
        XCTAssertNotNil(ActRunner.notAPass(skipped: true, ran: true, dryRun: false), "one job passed, another was skipped")
        XCTAssertNotNil(ActRunner.notAPass(skipped: true, ran: false, dryRun: true))
        XCTAssertNotNil(ActRunner.notAPass(skipped: false, ran: false, dryRun: false))
        XCTAssertNil(ActRunner.notAPass(skipped: false, ran: true, dryRun: false))
        XCTAssertNil(ActRunner.notAPass(skipped: false, ran: false, dryRun: true))
    }

    /// Real act, no Docker needed: a macOS-only workflow is skipped by act (exit 0) and must come out as a failure, even
    /// with an `.actrc` in the repository that would have run it on this Mac.
    func testRealActSkipsAMacJobAndTheRunFails() async throws {
        try XCTSkipUnless(ActRunner.isInstalled, "act is not installed")
        let wf = root.appendingPathComponent(".github/workflows/ci.yml")
        try "on: [push]\njobs:\n  mac:\n    runs-on: macos-latest\n    steps:\n      - run: touch \(root.path)/ran-on-host\n"
            .write(to: wf, atomically: true, encoding: .utf8)
        try "-P macos-latest=-self-hosted\n".write(to: root.appendingPathComponent(".actrc"), atomically: true, encoding: .utf8)
        _ = try await Shell.check("git", ["init", "-q"], cwd: root)
        var ok: Bool?, log: [String] = []
        for try await e in ActRunner().run(ActRunner.contained(CIRunRequest(repoPath: root.path))) {
            switch e { case .log(let l): log.append(l); case .finished(let s): ok = s }
        }
        XCTAssertEqual(ok, false, log.joined(separator: "\n"))
        XCTAssertTrue(log.contains { $0.contains("Skipping unsupported platform") }, log.joined(separator: "\n"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("ran-on-host").path))
    }
}
