import XCTest
@testable import CommittoCore

/// M5: import, identity, alias, signing and fork actions.
final class ActionsSetupTests: XCTestCase {
    var dir: URL!
    let reg = ActionRegistry.standard

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("committo-setup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    @discardableResult
    private func run(_ id: String, _ input: [String: JSONValue] = [:]) async throws -> String {
        try await reg.action(id)!.invoke(repo: dir.path, input: input)
    }
    private func git(_ args: String...) async throws -> String { try await Shell.check("git", args, cwd: dir) }
    private func initRepo() async throws {
        _ = try await git("init", "-q", "-b", "main")
        _ = try await git("config", "user.name", "T"); _ = try await git("config", "user.email", "t@example.com")
        _ = try await git("config", "commit.gpgsign", "false")
    }
    private func assertRefused(_ id: String, _ input: [String: JSONValue], _ expected: String, line: UInt = #line) async {
        do { try await run(id, input); XCTFail("\(id) should refuse", line: line) } catch { if !expected.isEmpty { XCTAssertTrue("\(error)".contains(expected), "\(error)", line: line) } }
    }

    func testTiersAndTraces() {
        for id in ["identity_status", "alias_list", "signing_status"] { XCTAssertEqual(reg.action(id)?.tier, .read, id) }
        for id in ["repo_fork", "repo_import", "identity_apply", "alias_set", "alias_remove", "signing_set"] {
            XCTAssertEqual(reg.action(id)?.tier, .write, id)
            XCTAssertFalse(reg.action(id)!.trace.catalog.isEmpty, id)
        }
    }

    func testImportWritesIgnoresAndCommits() async throws {
        try "hello\n".write(to: dir.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try "x".write(to: dir.appendingPathComponent("junk.log"), atomically: true, encoding: .utf8)
        // A commit needs an identity on a machine without a global one.
        _ = try await git("init", "-q", "-b", "trunk"); _ = try await git("config", "user.name", "T")
        _ = try await git("config", "user.email", "t@example.com"); _ = try await git("config", "commit.gpgsign", "false")
        try await run("repo_import", ["path": .string(dir.path), "ignore": ["*.log"]])
        let files = try await git("ls-files")
        XCTAssertEqual(files.split(separator: "\n").sorted(), [".gitignore", "a.txt"])
        await assertRefused("repo_import", ["path": .string(dir.path)], "already a repository")
        await assertRefused("repo_import", ["path": .string(NSHomeDirectory())], "not the home")
        await assertRefused("repo_import", ["path": .string(dir.path + "/a.txt")], "not a folder")
    }

    func testImportStopsOnASecret() async throws {
        try await initRepo()
        let key = "-----BEGIN RSA " + "PRIVATE KEY-----\nMIIEowIBAAKCAQEA\n-----END RSA PRIVATE KEY-----\n"
        try key.write(to: dir.appendingPathComponent("id_rsa"), atomically: true, encoding: .utf8)
        await assertRefused("repo_import", ["path": .string(dir.path)], "not committed")
        let committed = await GitRepository(url: dir).hasCommits()
        XCTAssertFalse(committed)
    }

    func testAliasesAreLocalAndHarmless() async throws {
        try await initRepo()
        try await run("alias_set", ["name": "st", "command": "status -sb"])
        let stored = try await git("config", "--local", "--get", "alias.st")
        XCTAssertEqual(stored.trimmingCharacters(in: .newlines), "status -sb")
        let list = try await run("alias_list")
        XCTAssertTrue(list.contains("st = status -sb"), list)
        try await run("alias_remove", ["name": "st"])
        let after = try await run("alias_list")
        XCTAssertFalse(after.contains("st = status -sb"), after)
        for bad in ["!sh -c id", "-c core.pager=id log", "rebase -x id", "push", "log --output=/tmp/x", "diff --ext-diff", "log --ex", "status; id", "commit -m 'x'"] {
            await assertRefused("alias_set", ["name": "bad", "command": .string(bad)], "")
            XCTAssertNotNil(Actions.aliasProblem(bad), bad)
        }
        XCTAssertNil(Actions.aliasProblem("log --oneline --graph"))
    }

    func testApplyingASavedProfile() async throws {
        try await initRepo()
        let profiles = IdentityProfiles([IdentityProfile(label: "Work", name: "Wendy", email: "wendy@acme.test")])
        let out = try await Actions.applyProfile("work", from: profiles, to: GitRepository(url: dir))
        XCTAssertTrue(out.contains("Wendy"), out)
        let status = try await run("identity_status")
        XCTAssertTrue(status.contains("wendy@acme.test"), status)
        do { _ = try await Actions.applyProfile("nope", from: profiles, to: GitRepository(url: dir)); XCTFail("unknown profile") } catch {}
    }

    func testSigningOnlyUsesKeysAlreadyHereAndCanBeTurnedOff() async throws {
        try await initRepo()
        await assertRefused("signing_set", ["method": "ssh", "key": "/tmp/not-a-key.pub"], "not a key")
        await assertRefused("signing_set", ["method": "gpg", "key": "0000"], "No usable GPG key")
        await assertRefused("signing_set", ["method": "x509"], "must be one of")
        _ = try await git("config", "commit.gpgsign", "true")
        try await run("signing_set", ["method": "off"])
        let value = try await git("config", "--local", "--get", "commit.gpgsign")
        XCTAssertEqual(value.trimmingCharacters(in: .newlines), "false")
        let status = try await run("signing_status")
        XCTAssertTrue(status.contains("not signed"), status)
    }

    func testForkRefusesWithoutAUsableSource() async {
        await assertRefused("repo_fork", ["source": "nonsense", "parent": .string(dir.path)], "owner/repo")
        await assertRefused("repo_fork", ["source": "https://nowhere.invalid/o/r", "parent": .string(dir.path)], "No matching")
    }
}
