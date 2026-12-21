import XCTest
@testable import CommittoCore

/// M5: the action registry is the single source of truth (SPEC §11). These tests fail the build when an action lacks a schema,
/// a tier or a trace, when its tier contradicts the catalog, or when a catalog row has neither an action nor an entry in
/// `notExposedYet`.
final class ActionRegistryTests: XCTestCase {
    static let registry = ActionRegistry.standard

    /// Catalog rows that are built in the engine but have no registry action yet. Every entry is a deliberate, visible gap:
    /// the test fails if an entry becomes covered (remove it) or names a row that is not in the catalog.
    static let notExposedYet: Set<String> = [
        "Notes (git notes), mailmap, attributes",
        "Clone: URL or provider picker, shallow, partial, sparse",
        "Clone with LFS: detect, install git-lfs, download now, on demand or chosen paths, size shown first",
        "Clone with submodules: init and update recursively, parallel, shallow, HTTPS rewrite, retry failed",
        "Import existing",
        "Fork on the provider, clone it, add `upstream`",
        "Sync fork with upstream (fast-forward, or rebase/merge with preview)",
        "Stage hunk or single lines",
        "Create and apply patch",
        "Fixup / squash commit for autosquash",
        "Orphan branch",
        "Interactive rebase: pick, reword, edit, squash, fixup, drop, reorder",
        "Undo last history change",
        "Push rejected: pull with rebase, or merge",
        "Plain force push (advanced, blocked on protected)",
        "Search content (pickaxe -S, -G, grep)",
        "Blame and file history",
        "Open a diff in an external tool (FileMerge, Kaleidoscope, Beyond Compare, VS Code, custom command)",
        "Side-by-side and image diff (side by side, swipe, onion skin)",
        "Compare two branches: commits each lacks, files since the fork point or tip to tip",
        "Bisect, guided, optionally with an agent test",
        "Submodules: add, update, sync, remove",
        "Initialise submodules in an existing clone; keep them in step on pull and switch",
        "LFS in an existing repo: fetch missing files, prune old ones, list locks",
        "Sparse checkout, partial clone",
        "Identity profiles per repository: name, email, signing; suggested by remote or folder",
        "Config: aliases",
        "Signing: SSH, GPG, 1Password",
        "git-flow: set up, start and finish feature / release / hotfix, undo a finish",
        "Restore a lost commit or branch from the reflog",
    ]

    static var rows: [CatalogCoverageTests.Row] { get throws { try CatalogCoverageTests.catalogRows() } }

    /// Tiers named in the catalog's Tier cell: "W / D (drop)" → write, destructive.
    static func tiers(_ cell: String) -> Set<ActionTier> {
        var out: Set<ActionTier> = []
        for tok in cell.split(whereSeparator: { $0 == "/" }).map({ $0.trimmingCharacters(in: .whitespaces) }) {
            switch tok.first { case "R": out.insert(.read); case "W": out.insert(.write); case "D": out.insert(.destructive); default: break }
        }
        return out
    }

    static func catalogTiers() throws -> [String: Set<ActionTier>] {
        let text = try String(contentsOf: CatalogCoverageTests.repoRoot.appendingPathComponent("design/GIT-OPERATIONS.md"), encoding: .utf8)
        var out: [String: Set<ActionTier>] = [:]
        for line in text.split(separator: "\n") {
            let c = line.split(separator: "|", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
            guard c.count == 11, c[1] != "Area", !c[1].hasPrefix("---") else { continue }
            out[CatalogCoverageTests.key(.init(area: c[1], operation: c[2], engine: c[8])), default: []].formUnion(tiers(c[4]))
        }
        return out
    }

    // MARK: Shape

    func testEveryActionHasASchemaATierAndATrace() {
        var seen = Set<String>()
        for a in Self.registry.actions {
            XCTAssertTrue(seen.insert(a.id).inserted, "duplicate action id \(a.id)")
            XCTAssertNotNil(a.id.range(of: "^[a-z][a-z0-9_]*$", options: .regularExpression), "\(a.id): ids are snake_case")
            XCTAssertFalse(a.title.isEmpty, a.id); XCTAssertGreaterThan(a.summary.count, 10, "\(a.id): describe what it does")
            XCTAssertTrue(!a.trace.catalog.isEmpty || a.trace.spec != nil, "\(a.id): no catalog row and no SPEC section")
            let s = a.inputSchema
            XCTAssertEqual(s["type"]?.string, "object", a.id)
            XCTAssertEqual(s["additionalProperties"]?.bool, false, "\(a.id): schema must be closed")
            let props = Set(s["properties"]?.object?.keys.map { $0 } ?? [])
            XCTAssertEqual(props, Set(a.allParams.map(\.name)), a.id)
            for r in s["required"]?.array?.compactMap(\.string) ?? [] { XCTAssertTrue(props.contains(r), "\(a.id): required \(r) is not a property") }
            for p in a.allParams { XCTAssertFalse(p.summary.isEmpty, "\(a.id).\(p.name): describe the parameter"); XCTAssertNotNil(s["properties"]?[p.name]?["type"]?.string, "\(a.id).\(p.name)") }
            XCTAssertEqual(a.repoScoped, props.contains("repo"), a.id)
            XCTAssertEqual(a.tier == .destructive, props.contains("confirm"), "\(a.id): exactly the destructive actions take `confirm`")
            XCTAssertEqual(a.inputSchema["properties"]?["confirm"]?["type"]?.string ?? "boolean", "boolean")
        }
        XCTAssertGreaterThanOrEqual(Self.registry.actions.count, 40)
        for t in ActionTier.allCases { XCTAssertFalse(Self.registry.actions(in: t).isEmpty, "no \(t.rawValue) action") }
    }

    func testTheOriginalToolsAreStillThere() {
        for n in ["list_recent_repos", "repo_status", "repo_log", "repo_diff", "security_scan", "agent_lens", "securitycage_status", "securitycage_install",
                  "securitycage_scan", "create_branch", "commit_all", "ci_list_workflows", "ci_run"] {
            XCTAssertNotNil(Self.registry.action(n), "\(n) was dropped")
        }
        for n in ["branch_cleanup_plan", "branch_cleanup_apply", "restack_plan", "stack_restack", "range_diff", "history_scrub_preview", "history_scrub",
                  "issue_list", "issue_get", "issue_create", "issue_comment", "repo_wizard_preview", "repo_wizard_run", "ruleset_apply", "pr_merge"] {
            XCTAssertNotNil(Self.registry.action(n), "\(n) missing: delivered in PRs #38-#42")
        }
    }

    func testCommittedActionTiersAreRight() {
        // Spec 11.2: force-push, remote merge, rule apply, branch delete and hard reset are destructive.
        for n in ["push_force_lease", "pr_merge", "ruleset_apply", "branch_delete", "reset", "history_scrub", "branch_cleanup_apply", "stack_restack", "discard", "remote_branch_delete", "rebase"] {
            XCTAssertEqual(Self.registry.action(n)?.tier, .destructive, n)
        }
        for n in ["repo_status", "repo_log", "branch_cleanup_plan", "restack_plan", "history_scrub_preview", "range_diff", "reset_preview", "force_push_preview", "issue_list", "repo_wizard_preview"] {
            XCTAssertEqual(Self.registry.action(n)?.tier, .read, n)
        }
    }

    // MARK: Traceability

    func testTracesPointAtRealCatalogRowsAndSpecSections() throws {
        let keys = Set(try Self.rows.map(CatalogCoverageTests.key))
        let spec = try String(contentsOf: CatalogCoverageTests.repoRoot.appendingPathComponent("design/SPEC.md"), encoding: .utf8)
        let sections = Set(spec.split(separator: "\n").compactMap { l -> String? in
            let t = l.drop { $0 == "#" || $0 == "*" || $0 == " " }
            guard let first = t.split(whereSeparator: { $0 == " " }).first else { return nil }
            let n = first.hasSuffix(".") ? String(first.dropLast()) : String(first)
            return n.first?.isNumber == true ? n : nil
        })
        for a in Self.registry.actions {
            for r in a.trace.catalog { XCTAssertTrue(keys.contains(r), "\(a.id): '\(r)' is not a row in GIT-OPERATIONS.md") }
            if let s = a.trace.spec {
                XCTAssertTrue(s.hasPrefix("SPEC §"), "\(a.id): \(s)")
                XCTAssertTrue(sections.contains(String(s.dropFirst("SPEC §".count))), "\(a.id): SPEC has no section \(s)")
            }
        }
    }

    func testActionTiersAgreeWithTheCatalog() throws {
        let tiers = try Self.catalogTiers()
        var byRow: [String: [Action]] = [:]
        for a in Self.registry.actions { for r in a.trace.catalog { byRow[r, default: []].append(a) } }
        for (row, actions) in byRow {
            guard let t = tiers[row], let lowest = t.min() else { XCTFail("no tier for \(row)"); continue }
            let top = actions.map(\.tier).max()!
            XCTAssertGreaterThanOrEqual(top, lowest, "\(row): catalog says \(t) but the strongest action is \(top)")
            if t == [.destructive] { XCTAssertEqual(top, .destructive, "\(row): catalog says destructive; no destructive action is registered for it") }
            for a in actions where a.tier == .destructive { XCTAssertTrue(t.contains(.destructive), "\(a.id) is destructive but '\(row)' is not a D row") }
            if t == [.read] { for a in actions { XCTAssertEqual(a.tier, .read, "\(a.id) changes things but '\(row)' is a read row") } }
        }
    }

    func testEveryBuiltCatalogRowIsExposedOrListedAsNotYet() throws {
        let rows = try Self.rows
        let covered = Set(Self.registry.actions.flatMap(\.trace.catalog))
        let keys = Set(rows.map(CatalogCoverageTests.key))
        var missing: [String] = []
        for r in rows where r.engine != "no" {
            let k = CatalogCoverageTests.key(r)
            if !covered.contains(k) && !Self.notExposedYet.contains(k) { missing.append("\(r.area) / \(r.operation)") }
        }
        XCTAssertTrue(missing.isEmpty, "Operations with no registry action (add one, or list it in notExposedYet):\n  " + missing.joined(separator: "\n  "))
        for n in Self.notExposedYet {
            XCTAssertTrue(keys.contains(n), "notExposedYet names a row that is not in the catalog: \(n)")
            XCTAssertFalse(covered.contains(n), "'\(n)' has an action now: remove it from notExposedYet")
        }
    }

    /// COVERAGE row 5 and SPEC M5 quote the numbers; keep them honest.
    func testDocsQuoteTheRegistryCounts() throws {
        let n = Self.registry.actions.count
        let built = try Self.rows.filter { $0.engine != "no" }.count
        let covered = Set(Self.registry.actions.flatMap(\.trace.catalog))
        let exposed = try Self.rows.filter { $0.engine != "no" && covered.contains(CatalogCoverageTests.key($0)) }.count
        let cov = try String(contentsOf: CatalogCoverageTests.repoRoot.appendingPathComponent("design/COVERAGE.md"), encoding: .utf8)
        XCTAssertTrue(cov.contains("\(n) registry actions"), "COVERAGE.md row 5 must say '\(n) registry actions'")
        XCTAssertTrue(cov.contains("\(exposed) of \(built) built catalog rows"), "COVERAGE.md row 5 must say '\(exposed) of \(built) built catalog rows'")
    }

    // MARK: Schema validation

    func testValidationRejectsWrongTypesUnknownKeysAndOversizedInput() {
        let a = Self.registry.action("repo_log")!
        XCTAssertNil(a.validate(["limit": 5, "path": "a.txt"]))
        XCTAssertNotNil(a.validate(["limit": "5"]))
        XCTAssertNotNil(a.validate(["limit": .number(5.5)]))
        XCTAssertNotNil(a.validate(["limit": 0]))
        XCTAssertNotNil(a.validate(["limit": 100_000]))
        XCTAssertNotNil(a.validate(["nope": 1]))
        XCTAssertNotNil(a.validate(["path": .string(String(repeating: "x", count: 5_000))]))
        XCTAssertNotNil(a.validate(["path": "a\u{0}b"]))
        XCTAssertNotNil(a.validate(.array([])))
        XCTAssertNil(a.validate(["limit": .null]), "null counts as absent")
        let stage = Self.registry.action("stage")!
        XCTAssertNotNil(stage.validate([:]), "paths is required")
        XCTAssertNotNil(stage.validate(["paths": "a.txt"]))
        XCTAssertNotNil(stage.validate(["paths": [1, 2]]))
        XCTAssertNotNil(stage.validate(["paths": .array((0..<501).map { .string("f\($0)") })]))
        XCTAssertNil(stage.validate(["paths": ["a", "b"]]))
        XCTAssertNotNil(Self.registry.action("tag_list")!.validate(["confirm": true]), "read actions take no confirm")
        let reset = Self.registry.action("reset")!
        XCTAssertNotNil(reset.validate(["target": "HEAD", "mode": "sideways"]))
        XCTAssertNil(reset.validate(["target": "HEAD", "mode": "soft", "confirm": true]))
    }

    func testRefsThatLookLikeOptionsAreRefused() throws {
        for bad in ["--upload-pack=x", "-D", "a b", "a\nb", ""] {
            XCTAssertThrowsError(try ActionArgs(["name": .string(bad)]).ref("name"), bad)
        }
        XCTAssertEqual(try ActionArgs(["name": "feature/x-1"]).ref("name"), "feature/x-1")
    }

    func testRemoteParsing() {
        XCTAssertEqual(RemoteContext.parse("git@github.com:o/r.git")?.path, "o/r")
        XCTAssertEqual(RemoteContext.parse("https://gitlab.com/g/s/r.git")?.path, "g/s/r")
        XCTAssertEqual(RemoteContext.parse("https://github.com/o/r")?.kind, .github)
        XCTAssertNil(RemoteContext.parse("not a url"))
    }

    func testResultsAreCapped() {
        let big = String(repeating: "x", count: ActionRegistry.maxResultChars + 500)
        let c = ActionRegistry.clip(big)
        XCTAssertLessThan(c.count, ActionRegistry.maxResultChars + 100)
        XCTAssertTrue(c.contains("output cut"))
        XCTAssertEqual(ActionRegistry.clip("short"), "short")
    }
}
