import XCTest
@testable import CommittoCore

/// MCP protocol conformance, tier enforcement, audit log and fuzzing (M5). Uses stub actions where a real git repo is not needed.
final class MCPProtocolTests: XCTestCase {
    var dir: URL!
    override func setUp() { dir = FileManager.default.temporaryDirectory.appendingPathComponent("committo-mcp-\(UUID().uuidString)"); try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    final class Counter: @unchecked Sendable { let n = Locked(0); func bump() { n.withLock { $0 += 1 } }; var value: Int { n.value } }

    func stubs(_ ran: Counter) -> ActionRegistry {
        ActionRegistry([
            Action("look", "Look", "Read something harmless.", tier: .read, repo: false, params: [.string("q", "Query")], trace: .spec("SPEC §3")) { a in ran.bump(); return "saw \(a.string("q") ?? "")" },
            Action("change", "Change", "Write something small.", tier: .write, repo: false, trace: .spec("SPEC §3")) { _ in ran.bump(); return "changed" },
            Action("boom", "Boom", "Destroy something important.", tier: .destructive, repo: false, trace: .spec("SPEC §3")) { _ in ran.bump(); return "destroyed" },
            Action("fail", "Fail", "Always throws an error.", tier: .write, repo: false, trace: .spec("SPEC §3")) { _ in ran.bump(); throw ProviderError(message: "nope") },
        ])
    }
    func server(_ ran: Counter, policy: MCPPolicy = MCPPolicy(), audit: AuditLog? = nil) -> MCPServer {
        MCPServer(registry: stubs(ran), policy: { policy }, audit: audit ?? AuditLog(file: dir.appendingPathComponent("audit.jsonl")))
    }
    func rpc(_ s: MCPServer, _ method: String, _ params: JSONValue = [:], id: JSONValue = 1) async -> JSONValue {
        let line = JSONValue.object(["jsonrpc": "2.0", "id": id, "method": .string(method), "params": params]).serialized()
        return JSONValue.parse(await s.handleLine(line) ?? "null") ?? .null
    }
    func call(_ s: MCPServer, _ name: String, _ args: JSONValue = [:]) async -> JSONValue { await rpc(s, "tools/call", ["name": .string(name), "arguments": args]) }
    func text(_ r: JSONValue) -> String { r["result"]?["content"]?[0]?["text"]?.string ?? "" }
    func isError(_ r: JSONValue) -> Bool { r["result"]?["isError"]?.bool == true }

    // MARK: Conformance

    func testInitializeNegotiatesProtocolAndDeclaresTools() async {
        let s = server(Counter())
        var r = await rpc(s, "initialize", ["protocolVersion": "2024-11-05", "clientInfo": ["name": "tester"]])
        XCTAssertEqual(r["result"]?["protocolVersion"]?.string, "2024-11-05")
        XCTAssertNotNil(r["result"]?["capabilities"]?["tools"]); XCTAssertEqual(r["result"]?["serverInfo"]?["name"]?.string, "committo")
        r = await rpc(s, "initialize", ["protocolVersion": "1999-01-01"])
        XCTAssertEqual(r["result"]?["protocolVersion"]?.string, MCPServer.supportedProtocols[0], "unknown versions get the newest we support")
        XCTAssertEqual(r["id"], 1)
    }

    func testIdsAreEchoedAsSentAndNotificationsGetNoReply() async {
        let s = server(Counter())
        let ids: [JSONValue] = [7, "abc", 0, .number(2.5)]
        for id in ids { let r = await rpc(s, "ping", id: id); XCTAssertEqual(r["id"], id); XCTAssertNotNil(r["result"]) }
        let note = await s.handleLine(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        XCTAssertNil(note)
        let resp = await s.handleLine(#"{"jsonrpc":"2.0","id":3,"result":{}}"#)
        XCTAssertNil(resp, "responses from the client need no reply")
    }

    func testToolsListHasSchemasAndAnnotations() async {
        let s = server(Counter(), policy: MCPPolicy(allowDestructive: true))
        let tools = (await rpc(s, "tools/list"))["result"]?["tools"]?.array ?? []
        XCTAssertEqual(tools.compactMap { $0["name"]?.string }, ["look", "change", "boom", "fail"])
        for t in tools {
            XCTAssertEqual(t["inputSchema"]?["type"]?.string, "object"); XCTAssertNotNil(t["description"]?.string); XCTAssertNotNil(t["annotations"]?["readOnlyHint"]?.bool)
        }
        XCTAssertEqual(tools[0]["annotations"]?["readOnlyHint"]?.bool, true)
        XCTAssertEqual(tools[2]["annotations"]?["destructiveHint"]?.bool, true)
        XCTAssertNotNil(tools[2]["inputSchema"]?["properties"]?["confirm"])
    }

    func testStandardRegistryListsOnlyEnabledTiers() async {
        let off = MCPServer(policy: { MCPPolicy(allowDestructive: false) }, audit: nil)
        let all = MCPServer(policy: { MCPPolicy(allowDestructive: true) }, audit: nil)
        let a = (await rpc(off, "tools/list"))["result"]?["tools"]?.array ?? [], b = (await rpc(all, "tools/list"))["result"]?["tools"]?.array ?? []
        XCTAssertEqual(b.count, ActionRegistry.standard.actions.count)
        XCTAssertEqual(a.count, ActionRegistry.standard.actions.filter { $0.tier != .destructive }.count)
        XCTAssertFalse(a.contains { $0["name"]?.string == "history_scrub" })
        XCTAssertTrue(b.contains { $0["name"]?.string == "history_scrub" })
    }

    func testProtocolErrors() async throws {
        let s = server(Counter())
        func err(_ line: String) async -> (Int?, JSONValue?) {
            let r = JSONValue.parse(await s.handleLine(line) ?? "null"); return (r?["error"]?["code"]?.int, r?["id"])
        }
        var e = await err("{not json"); XCTAssertEqual(e.0, -32700); XCTAssertEqual(e.1, .null)
        e = await err("[1,2,3]"); XCTAssertEqual(e.0, -32600)
        e = await err("42"); XCTAssertEqual(e.0, -32600)
        e = await err(#"{"id":1,"method":"ping"}"#); XCTAssertEqual(e.0, -32600, "jsonrpc version missing")
        e = await err(#"{"jsonrpc":"2.0","id":1}"#); XCTAssertEqual(e.0, -32600, "no method")
        e = await err(#"{"jsonrpc":"2.0","id":{"a":1},"method":"ping"}"#); XCTAssertEqual(e.0, -32600, "object id")
        e = await err(#"{"jsonrpc":"2.0","id":1,"method":"nope/nothing"}"#); XCTAssertEqual(e.0, -32601); XCTAssertEqual(e.1, 1)
        e = await err(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":[]}"#); XCTAssertEqual(e.0, -32602)
        e = await err(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{}}"#); XCTAssertEqual(e.0, -32602, "name required")
        e = await err(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"no_such_tool"}}"#); XCTAssertEqual(e.0, -32602, "unknown tool")
        e = await err(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":5}}"#); XCTAssertEqual(e.0, -32602)
        let blank = await s.handleLine("   "); XCTAssertNil(blank)
    }

    func testOversizedAndDeeplyNestedInputIsRefusedWithoutParsing() async {
        let s = server(Counter())
        let big = #"{"jsonrpc":"2.0","id":1,"method":"ping","params":{"x":""# + String(repeating: "a", count: MCPServer.maxMessageBytes) + #""}}"#
        var r = JSONValue.parse(await s.handleLine(big) ?? "")
        XCTAssertEqual(r?["error"]?["code"]?.int, -32600)
        let deep = String(repeating: "[", count: 200_000) + String(repeating: "]", count: 200_000)
        r = JSONValue.parse(await s.handleLine(deep) ?? "")
        XCTAssertEqual(r?["error"]?["code"]?.int, -32700)
        let inString = #"{"jsonrpc":"2.0","id":1,"method":"ping","params":{"s":"[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[["}}"#
        r = JSONValue.parse(await s.handleLine(inString) ?? "")
        XCTAssertNotNil(r?["result"], "brackets inside strings do not count as nesting")
    }

    func testBadEscapesAreAParseErrorNotATrap() async {
        let s = server(Counter())
        for line in [#"{"a":"\V"}"#, #"{"a":"\u12"}"#, #"{"a":"\ud800"}"#, #"{"a":"x\"#, #"{"a":1,}"#, "nul", #"{"a":01}"#] {
            let r = JSONValue.parse(await s.handleLine(line) ?? "")
            XCTAssertEqual(r?["error"]?["code"]?.int, -32700, line)
        }
    }

    func testControlCharactersAreAParseErrorNotATrap() async {
        let s = server(Counter())
        for line in ["{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"pi\u{1}ng\"}", "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"pi\tng\"}", "\u{1}{}"] {
            let r = JSONValue.parse(await s.handleLine(line) ?? "")
            XCTAssertEqual(r?["error"]?["code"]?.int, -32700, line)
        }
        let ok = JSONValue.parse(await s.handleLine("{\"jsonrpc\":\"2.0\",\t\"id\":1,\"method\":\"ping\"}") ?? "")
        XCTAssertNotNil(ok?["result"], "tabs between tokens are fine")
    }

    func testArgumentProblemsAreToolErrorsNotCrashes() async {
        let ran = Counter(); let s = server(ran)
        var r = await call(s, "look", ["q": 5]); XCTAssertTrue(isError(r)); XCTAssertTrue(text(r).hasPrefix("Invalid arguments"))
        r = await call(s, "look", ["zzz": 1]); XCTAssertTrue(isError(r))
        r = await call(s, "look", ["q": .string(String(repeating: "x", count: 30_000))]); XCTAssertTrue(isError(r))
        r = await call(s, "look", .string("not an object")); XCTAssertTrue(isError(r))
        XCTAssertEqual(ran.value, 0, "invalid calls never reach the handler")
        r = await call(s, "look", ["q": "hi"]); XCTAssertFalse(isError(r)); XCTAssertEqual(text(r), "saw hi")
        r = await call(s, "fail"); XCTAssertTrue(isError(r)); XCTAssertEqual(text(r), "Error: nope")
    }

    // MARK: Tiers

    func testDestructiveIsOffByDefaultAndNeverRuns() async {
        let ran = Counter(); let s = server(ran)
        let r = await call(s, "boom", ["confirm": true])
        XCTAssertTrue(isError(r)); XCTAssertTrue(text(r).contains("turned off")); XCTAssertEqual(ran.value, 0)
    }

    func testDestructiveNeedsExplicitConfirmationEvenWhenEnabled() async {
        let ran = Counter(); let s = server(ran, policy: MCPPolicy(allowDestructive: true))
        var r = await call(s, "boom"); XCTAssertTrue(isError(r)); XCTAssertTrue(text(r).contains("NOT run")); XCTAssertEqual(ran.value, 0)
        r = await call(s, "boom", ["confirm": false]); XCTAssertTrue(isError(r)); XCTAssertEqual(ran.value, 0)
        r = await call(s, "boom", ["confirm": "true"]); XCTAssertTrue(isError(r), "a string is not a confirmation"); XCTAssertEqual(ran.value, 0)
        r = await call(s, "boom", ["confirm": true]); XCTAssertFalse(isError(r)); XCTAssertEqual(text(r), "destroyed"); XCTAssertEqual(ran.value, 1)
    }

    func testWriteCanBeGatedAndReadStillWorks() async {
        let ran = Counter(); let s = server(ran, policy: MCPPolicy(allowWrite: false))
        var r = await call(s, "change"); XCTAssertTrue(isError(r)); XCTAssertEqual(ran.value, 0)
        r = await call(s, "look"); XCTAssertFalse(isError(r))
        let names = ((await rpc(s, "tools/list"))["result"]?["tools"]?.array ?? []).compactMap { $0["name"]?.string }
        XCTAssertEqual(names, ["look"])
    }

    func testPolicyIsReReadOnEveryCall() async {
        let store = MCPPolicyStore(file: dir.appendingPathComponent("policy.json"))
        let ran = Counter()
        let s = MCPServer(registry: stubs(ran), policy: { store.load() }, audit: nil)
        let denied = await call(s, "boom", ["confirm": true]); XCTAssertTrue(isError(denied))
        var p = store.load(); p.set(.destructive, true); store.save(p)
        let allowed = await call(s, "boom", ["confirm": true]); XCTAssertFalse(isError(allowed))
        XCTAssertEqual(store.load(), MCPPolicy(allowRead: true, allowWrite: true, allowDestructive: true))
        try? "garbage".write(to: store.file, atomically: true, encoding: .utf8)
        XCTAssertEqual(store.load(), MCPPolicy(), "a damaged file falls back to the safe defaults")
    }

    // MARK: Audit

    func testEveryCallIsAuditedWithOutcomeClientAndRedactedArguments() async {
        let log = AuditLog(file: dir.appendingPathComponent("a.jsonl"))
        let s = server(Counter(), audit: log)
        _ = await rpc(s, "initialize", ["clientInfo": ["name": "claude-code"]])
        _ = await call(s, "look", ["q": "hello"])
        _ = await call(s, "look", ["q": 1])
        _ = await call(s, "boom", ["confirm": true])
        _ = await call(s, "fail")
        _ = await call(s, "no_such_tool")
        let e = log.recent()
        XCTAssertEqual(e.map(\.tool), ["no_such_tool", "fail", "boom", "look", "look"], "newest first")
        XCTAssertEqual(e.map(\.outcome), [.invalid, .error, .denied, .invalid, .ok])
        XCTAssertEqual(e[4].client, "claude-code"); XCTAssertEqual(e[4].tier, .read); XCTAssertTrue(e[4].args.contains("hello")); XCTAssertEqual(e[4].result, "saw hello")
        XCTAssertNil(e[0].tier)
        XCTAssertLessThan(abs(e[4].time.timeIntervalSinceNow), 30)
    }

    func testAuditMasksSecretsAndShortensLongValues() {
        let s = AuditLog.redact(["token": "ghp_abc", "message": .string(String(repeating: "m", count: 1_000)), "nested": ["Password": "x", "ok": "fine"], "list": .array((0..<50).map { .string("p\($0)") })])
        XCTAssertFalse(s.contains("ghp_abc")); XCTAssertFalse(s.contains("\"x\"")); XCTAssertTrue(s.contains("«hidden»")); XCTAssertTrue(s.contains("fine"))
        XCTAssertLessThanOrEqual(s.count, 601)
        XCTAssertEqual(AuditLog.redact(.string("not an object")), "{}")
    }

    func testAuditLogStaysBounded() {
        let log = AuditLog(file: dir.appendingPathComponent("b.jsonl"), maxEntries: 50, maxBytes: 20_000)
        for i in 0..<400 { log.record(client: "c", tool: "t\(i)", tier: .read, outcome: .ok, args: ["i": .integer(i)], result: String(repeating: "r", count: 200), millis: 1) }
        let size = (try? FileManager.default.attributesOfItem(atPath: log.file.path)[.size] as? Int) ?? 0
        XCTAssertLessThan(size, 40_000)
        let e = log.recent(limit: 1_000)
        XCTAssertLessThanOrEqual(e.count, 50)
        XCTAssertEqual(e.first?.tool, "t399", "newest entry survives trimming")
        log.clear(); XCTAssertTrue(log.recent().isEmpty)
    }

    func testAuditSurvivesTornLinesAndConcurrentWriters() async {
        let log = AuditLog(file: dir.appendingPathComponent("c.jsonl"))
        await withTaskGroup(of: Void.self) { g in
            for i in 0..<40 { g.addTask { log.record(client: "c", tool: "t\(i)", tier: .write, outcome: .ok, args: [:], result: "ok", millis: 0) } }
        }
        XCTAssertEqual(log.recent().count, 40)
        if let h = try? FileHandle(forWritingTo: log.file) { h.seekToEndOfFile(); h.write(Data("{\"half\":".utf8)); try? h.close() }
        XCTAssertEqual(log.recent().count, 40, "a torn last line is skipped")
    }

    // MARK: Fuzz

    struct Rng: RandomNumberGenerator { var s: UInt64; mutating func next() -> UInt64 { s = s &* 6364136223846793005 &+ 1442695040888963407; return s ^ (s >> 29) } }

    func testFuzzedLinesNeverCrashAndAlwaysAnswerWellFormedJSONRPC() async {
        let s = server(Counter(), policy: MCPPolicy(allowDestructive: true))
        let seeds = [#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"look","arguments":{"q":"x"}}}"#,
                     #"{"jsonrpc":"2.0","id":"a","method":"tools/list"}"#, #"{"jsonrpc":"2.0","id":2,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}"#,
                     #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"boom","arguments":{"confirm":true}}}"#]
        var rng = Rng(s: 42)
        let junk: [UInt8] = Array("{}[]\",:\\0123456789truefalsnl \u{1}".utf8)
        for i in 0..<1_500 {
            var b = Array(seeds[i % seeds.count].utf8)
            for _ in 0..<Int.random(in: 1...6, using: &rng) where !b.isEmpty {
                let at = Int.random(in: 0..<b.count, using: &rng)
                switch Int.random(in: 0..<4, using: &rng) {
                case 0: b.remove(at: at)
                case 1: b[at] = junk.randomElement(using: &rng)!
                case 2: b.insert(junk.randomElement(using: &rng)!, at: at)
                default: b.removeSubrange(at..<min(b.count, at + Int.random(in: 1...8, using: &rng)))
                }
            }
            let line = String(decoding: b, as: UTF8.self)
            guard let reply = await s.handleLine(line) else { continue }
            guard let r = JSONValue.parse(reply) else { XCTFail("reply is not JSON for input: \(line)"); continue }
            XCTAssertEqual(r["jsonrpc"]?.string, "2.0", line)
            XCTAssertTrue(r["result"] != nil || r["error"]?["code"]?.int != nil, "neither result nor error for: \(line)")
            XCTAssertNotNil(r["id"], line)
        }
    }

    func testFuzzedArgumentsOnEveryRegisteredActionNeverReachAHandlerUnvalidated() async {
        // Real registry, repo-less environment: garbage arguments must be turned away by validation, never crash.
        let s = MCPServer(policy: { MCPPolicy(allowDestructive: true) }, audit: nil)
        var rng = Rng(s: 7)
        let values: [JSONValue] = [.null, true, 3, -1, .number(1e15), "", "--evil", "a\u{0}b", .string(String(repeating: "z", count: 30_000)), [], [1, 2], ["a": 1], .array(Array(repeating: "x", count: 600))]
        for a in ActionRegistry.standard.actions {
            for _ in 0..<6 {
                var args: [String: JSONValue] = [:]
                for p in a.allParams where Bool.random(using: &rng) { args[p.name] = values.randomElement(using: &rng)! }
                args["repo"] = "/nonexistent/committo-fuzz"; args["confirm"] = false
                if a.validate(.object(args)) != nil { continue }
                let r = await call(s, a.id, .object(args))
                XCTAssertNotNil(r["result"] ?? r["error"], a.id)   // never a crash; destructive ones stop at confirm
            }
        }
    }

    func testEndToEndOnARealRepositoryWithTheStandardRegistry() async throws {
        let repoDir = dir.appendingPathComponent("r")
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        let env = ["GIT_AUTHOR_NAME": "T", "GIT_AUTHOR_EMAIL": "t@e.com", "GIT_COMMITTER_NAME": "T", "GIT_COMMITTER_EMAIL": "t@e.com"]
        for (k, v) in env { setenv(k, v, 1) }
        defer { for k in env.keys { unsetenv(k) } }
        try await Shell.check("git", ["init", "-q", "-b", "main"], cwd: repoDir)
        try "one\n".write(to: repoDir.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try await Shell.check("git", ["add", "-A"], cwd: repoDir); try await Shell.check("git", ["commit", "-q", "-m", "first"], cwd: repoDir)
        let s = MCPServer(policy: { MCPPolicy(allowDestructive: true) }, audit: AuditLog(file: dir.appendingPathComponent("e2e.jsonl")))
        let p = repoDir.path
        var r = await call(s, "repo_log", ["repo": .string(p)]); XCTAssertTrue(text(r).contains("first"), text(r))
        try "two\n".write(to: repoDir.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        r = await call(s, "repo_status", ["repo": .string(p)]); XCTAssertTrue(text(r).contains("a.txt"))
        r = await call(s, "discard", ["repo": .string(p), "paths": ["a.txt"]]); XCTAssertTrue(isError(r), "no confirm → nothing discarded")
        XCTAssertEqual(try String(contentsOf: repoDir.appendingPathComponent("a.txt"), encoding: .utf8), "two\n")
        r = await call(s, "discard", ["repo": .string(p), "paths": ["a.txt"], "confirm": true]); XCTAssertFalse(isError(r), text(r))
        XCTAssertEqual(try String(contentsOf: repoDir.appendingPathComponent("a.txt"), encoding: .utf8), "one\n")
        r = await call(s, "create_branch", ["repo": .string(p), "name": "--bad"]); XCTAssertTrue(isError(r), "option-looking names are refused")
        r = await call(s, "branch_cleanup_plan", ["repo": .string(p)]); XCTAssertFalse(isError(r), text(r)); XCTAssertTrue(text(r).contains("default branch: main"))
        r = await call(s, "history_scrub_preview", ["repo": .string(p), "paths": ["a.txt"]]); XCTAssertFalse(isError(r), text(r)); XCTAssertTrue(text(r).contains("1 commit"))
        try "three\n".write(to: repoDir.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
        try await Shell.check("git", ["add", "-A"], cwd: repoDir); try await Shell.check("git", ["commit", "-q", "-m", "second"], cwd: repoDir)
        r = await call(s, "range_diff", ["repo": .string(p), "old": "HEAD~1..HEAD", "new": "HEAD~1..HEAD"]); XCTAssertFalse(isError(r), text(r))
        r = await call(s, "restack_plan", ["repo": .string(p), "branch": "main", "onto": "main"]); XCTAssertNotNil(r["result"])
        let audited = AuditLog(file: dir.appendingPathComponent("e2e.jsonl")).recent()
        XCTAssertTrue(audited.contains { $0.tool == "discard" && $0.outcome == .needsConfirmation })
        XCTAssertTrue(audited.contains { $0.tool == "discard" && $0.outcome == .ok })
    }
}
