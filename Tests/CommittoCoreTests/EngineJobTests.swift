import XCTest
@testable import CommittoCore

/// `committo-engine du` and `secrets` must agree with the Swift fallbacks they replace.
final class EngineJobTests: XCTestCase {
    private func repo() async throws -> GitRepository {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("engine-jobs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        _ = try await Shell.check("git", ["init", "-q"], cwd: dir)
        return GitRepository(url: dir)
    }

    private func write(_ repo: GitRepository, _ path: String, _ text: String) throws {
        let u = repo.url.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: u)
    }

    private func engine() throws -> String {
        guard let exe = Engine.locate() else { throw XCTSkip("committo-engine is not built") }
        return exe
    }

    func testCleanPreviewSizesMatchTheSwiftWalk() async throws {
        let exe = try engine()
        let r = try await repo()
        try write(r, "out/a.txt", "12345")
        try write(r, "out/deep/.hidden", "123")
        try write(r, "loose name.txt", "12")
        try FileManager.default.createSymbolicLink(at: r.url.appendingPathComponent("out/link"), withDestinationURL: r.url.appendingPathComponent("loose name.txt"))
        let options = CleanOptions(directories: true)
        let fast = try await r.cleanPreview(options, engine: exe)
        let slow = try await r.cleanPreview(options, engine: nil)
        XCTAssertEqual(fast, slow)
        XCTAssertEqual(fast.first { $0.path == "out/" }?.size, 8)
        XCTAssertEqual(fast.first { $0.path == "out/" }?.fileCount, 2)
        // A binary that cannot do the job falls back.
        let broken = try await r.cleanPreview(options, engine: "/usr/bin/false")
        XCTAssertEqual(broken, slow)
    }

    func testTreeScanFindsSecretsWithAndWithoutTheEngine() async throws {
        let exe = try engine()
        let r = try await repo()
        // Built from parts so this file does not trip the scanner itself.
        let aws = "AKIA" + "ABCDEFGHIJKLMNOP"
        try write(r, "src/config.py", "x = 1\r\nkey = \"\(aws)\"\r\neval(input())\r\n")
        try write(r, "committed.txt", "-----BEGIN " + "PRIVATE KEY-----\n")
        _ = try await r.git(["add", "committed.txt"])
        try write(r, ".env", "A=1\n")
        try write(r, ".gitignore", "skip.txt\n")
        try write(r, "skip.txt", aws)
        for engine in [exe, nil] {
            let got = try await SecurityScanner().scanTree(r, engine: engine)
            XCTAssertEqual(got.findings.map { "\($0.rule) \($0.file):\($0.line)" }.sorted(),
                           ["file.sensitive .env:1", "secret.aws-key src/config.py:2", "secret.private-key committed.txt:1"], "engine: \(engine ?? "none")")
            XCTAssertEqual(got.total, 3)
            XCTAssertEqual(got.files, 4)
            XCTAssertFalse(got.findings.contains { $0.snippet.contains(aws) }, "secrets are redacted")
        }
    }

    /// Every secret rule must compile in the engine's regex dialect, or the engine scan silently falls back.
    func testEngineAcceptsEverySecretRule() async throws {
        let exe = try engine()
        let r = try await repo()
        let rules = SecurityScanner.secretRules.map { JSONValue.object(["id": .string($0.id), "pattern": .string($0.regex.pattern)]) }
        _ = try await Engine.result(TreeScan.self, exe, ["secrets", r.url.path], stdin: JSONValue.object(["rules": .array(rules)]).serialized())
    }
}
