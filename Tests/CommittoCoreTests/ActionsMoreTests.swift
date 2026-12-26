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
        XCTAssertEqual(all.map(\.id), reg.actions.map(\.id), "every action is offered")
        for e in all {
            XCTAssertEqual(e.needsConfirmation, e.action.tier == .destructive)
            XCTAssertEqual(e.fields.map(\.name), e.action.params.map(\.name), "the form asks for exactly the schema's inputs")
            XCTAssertEqual(e.title.hasSuffix("…"), !e.fields.isEmpty || e.needsConfirmation, e.id)
        }
        XCTAssertTrue(all.first { $0.id == "repo_status" }!.fields.isEmpty)
        let without = reg.paletteEntries(hasRepository: false)
        XCTAssertNotNil(without.first { $0.id == "repo_import" })
        XCTAssertTrue(without.allSatisfy { !$0.action.repoScoped })
        XCTAssertNil(reg.paletteEntries(excluding: ["repo_status"]).first { $0.id == "repo_status" })
    }

    func testEveryActionHasAPlaceInTheApp() {
        for area in ActionArea.allCases { XCTAssertFalse(reg.paletteEntries(area: area).isEmpty, "\(area) has no action") }
        let expected: [String: ActionArea] = ["stage": .changes, "reset": .history, "stack_restack": .branches, "push_force": .branches, "agent_lens": .lens,
                                              "pr_merge": .pulls, "securitycage_scan": .security, "ci_run": .ci, "repo_contributors": .insights,
                                              "reflog_restore": .timeMachine, "identity_apply": .repository, "repo_clone": .repository]
        for (id, area) in expected { XCTAssertEqual(reg.action(id)?.area, area, id) }
    }

    func testFormValuesFollowTheSchemaTypes() throws {
        XCTAssertNil(try ActionParam.string("a", "x").value(fromForm: ""))
        XCTAssertEqual(try ActionParam.string("a", "x", required: true).value(fromForm: ""), .string(""))
        XCTAssertEqual(try ActionParam.integer("n", "x").value(fromForm: " 12 "), .number(12))
        XCTAssertThrowsError(try ActionParam.integer("n", "x").value(fromForm: "twelve"))
        XCTAssertEqual(try ActionParam.strings("p", "x").value(fromForm: "a.txt\n\n b.txt \n"), ["a.txt", "b.txt"])
        XCTAssertNil(try ActionParam.boolean("b", "x").value(fromForm: ""))
        XCTAssertEqual(try ActionParam.boolean("b", "x").value(fromForm: "", isOn: true), .bool(true))
    }
}
