import XCTest
@testable import CommittoCore

/// The registry actions added to close the M5 gap run against a real repository, and the palette is generated from the registry.
final class ActionsMoreTests: XCTestCase {
    var dir: URL!
    var repo: GitRepository!
    let reg = ActionRegistry.standard

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("committo-more-\(UUID().uuidString)")
        try await GitRepository.initialize(at: dir)
        repo = GitRepository(url: dir)
        for (k, v) in [("user.name", "Test"), ("user.email", "t@example.com"), ("commit.gpgsign", "false")] { _ = try await Shell.check("git", ["config", k, v], cwd: dir) }
        try write("a.txt", "one\n"); try await repo.stageAll(); try await repo.commit("first")
        try write("a.txt", "one\ntwo\n"); try await repo.stageAll(); try await repo.commit("second")
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: dir) }
    func write(_ n: String, _ s: String) throws { try s.write(to: dir.appendingPathComponent(n), atomically: true, encoding: .utf8) }

    func run(_ id: String, _ args: [String: JSONValue] = [:], confirmed: Bool = false) async throws -> String {
        try await reg.action(id)!.invoke(repo: dir.path, input: args, confirmed: confirmed)
    }

    func testNotesAndSearchAndHistory() async throws {
        let head = try await Shell.check("git", ["rev-parse", "HEAD"], cwd: dir).trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try await run("note_set", ["commit": .string(head), "text": "remember this"])
        let note = try await run("note_get", ["commit": .string(head)])
        XCTAssertEqual(note, "remember this")
        let hits = try await run("log_search", ["kind": "pickaxe", "query": "two"])
        XCTAssertTrue(hits.contains("second"), hits)
        let none = try await run("log_search", ["kind": "message", "query": "zzz-none"])
        XCTAssertEqual(none, "No matches.")
        let hist = try await run("file_history", ["path": "a.txt"]); XCTAssertTrue(hist.contains("first"))
        let blame = try await run("file_blame", ["path": "a.txt"]); XCTAssertTrue(blame.contains("two"))
        let cmp = try await run("branch_compare", ["base": "HEAD~1", "head": "HEAD"]); XCTAssertTrue(cmp.contains("1 ahead"), cmp)
    }

    func testUndoOrphanSparseAndBisect() async throws {
        let steps = try await run("undo_steps"); XCTAssertTrue(steps.contains("1:"), steps)
        _ = try await run("undo", ["steps": 1])
        let log = try await run("repo_log"); XCTAssertFalse(log.contains("second"), log)
        _ = try await run("branch_orphan", ["name": "fresh"])
        let st = try await run("repo_status"); XCTAssertTrue(st.contains("fresh"), st)
        let sp = try await run("sparse_state"); XCTAssertEqual(sp, "Off (all files).")
        let bs = try await run("bisect_status"); XCTAssertEqual(bs, "No bisect running.")
    }

    func testPatchRoundTripAndLineStaging() async throws {
        let patch = try await run("patch_create", ["commit": "HEAD"])
        XCTAssertTrue(patch.contains("+two"))
        _ = try await Shell.check("git", ["reset", "--hard", "HEAD~1"], cwd: dir)
        let prev = try await run("patch_preview", ["patch": .string(patch)]); XCTAssertTrue(prev.contains("applies cleanly: true"), prev)
        _ = try await run("patch_apply", ["patch": .string(patch), "mode": "stage"])
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("a.txt")), "one\ntwo\n")
        _ = try await Shell.check("git", ["reset", "-q"], cwd: dir)
        let lines = try await run("repo_diff_lines", ["path": "a.txt"]); XCTAssertTrue(lines.contains("+two"), lines)
    }

    func testDestructiveNeedsConfirmationAndRefusesBadRebase() async throws {
        do { _ = try await run("rebase_interactive", ["onto": "HEAD~1", "steps": ["pick abc"]]); XCTFail("needs confirm") } catch { XCTAssertTrue("\(error)".contains("confirmation") || "\(error)".contains("needs")) }
        do { _ = try await run("rebase_interactive", ["onto": "HEAD~1", "steps": ["pick deadbeef"]], confirmed: true); XCTFail("bad plan") } catch {}
        do { _ = try await run("push_force", ["branch": "main"]); XCTFail("needs confirm") } catch {}
        do { _ = try await run("repo_clone", ["url": "ext::sh -c touch /tmp/x", "dest": "/tmp/nope"]); XCTFail("ext refused") } catch {
            XCTAssertTrue("\(error)".contains("not allowed"), "\(error)")
        }
    }

    func testPaletteIsGeneratedFromTheRegistry() {
        let all = reg.paletteEntries()
        XCTAssertGreaterThan(all.count, 20)
        for e in all {
            XCTAssertTrue(e.action.repoScoped)
            XCTAssertLessThanOrEqual(e.action.params.filter(\.required).count, 1, e.id)
            if let p = e.prompt { XCTAssertEqual(p.kind, .string); XCTAssertNil(p.choices) }
            XCTAssertEqual(e.needsConfirmation, e.action.tier == .destructive)
        }
        XCTAssertNotNil(all.first { $0.id == "repo_status" && $0.prompt == nil })
        XCTAssertNotNil(all.first { $0.id == "note_get" }, "commit is a single required string")
        XCTAssertNil(all.first { $0.id == "list_recent_repos" }, "not repo scoped")
        XCTAssertNil(all.first { $0.id == "stage_lines" }, "needs a form")
        XCTAssertNil(reg.paletteEntries(excluding: ["repo_status"]).first { $0.id == "repo_status" })
    }
}
