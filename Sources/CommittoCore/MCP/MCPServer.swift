import Foundation

/// Stdio MCP server exposing Committo to agents (Claude Code, Cursor, Codex, ...).
/// Tools are generated from `ActionRegistry` (SPEC §11.1); every call is checked against the tier policy and audited (§11.2-11.3).
public final class MCPServer: Sendable {
    /// Longest accepted JSON-RPC message, in bytes.
    public static let maxMessageBytes = 1 << 20
    /// Deepest accepted JSON nesting; deeper input is refused before it is parsed.
    public static let maxDepth = 48
    public static let supportedProtocols = ["2025-06-18", "2025-03-26", "2024-11-05"]

    public let registry: ActionRegistry
    private let policy: @Sendable () -> MCPPolicy
    private let audit: AuditLog?
    private let agents: @Sendable () -> AgentScopes
    private let confirmer: MCPConfirmer?
    /// The one connection of the stdio transport; HTTP creates one `MCPSession` per client.
    public let stdioSession = MCPSession(via: "stdio")

    /// `confirmer` is asked after the caller sent `confirm: true`; without one (tests, library use) `confirm: true` alone suffices.
    /// `committo mcp` and the app pass the in-app prompt, so a destructive call with no app to ask is refused.
    public init(registry: ActionRegistry = .standard, policy: @escaping @Sendable () -> MCPPolicy = { MCPPolicyStore.shared.load() }, audit: AuditLog? = .shared,
                agents: @escaping @Sendable () -> AgentScopes = { MCPAgentStore.shared.load() }, confirmer: MCPConfirmer? = nil) {
        self.registry = registry; self.policy = policy; self.audit = audit; self.agents = agents; self.confirmer = confirmer
    }

    public func serveStdio() async {
        while let line = readLine(strippingNewline: true) {
            if let reply = await handleLine(line) { FileHandle.standardOutput.write(Data((reply + "\n").utf8)) }
        }
    }

    // MARK: Framing
    static func error(_ id: JSONValue, _ code: Int, _ msg: String) -> JSONValue {
        ["jsonrpc": "2.0", "id": id, "error": ["code": .number(Double(code)), "message": .string(msg)]]
    }

    /// Nesting depth of the JSON text, ignoring brackets inside strings. Cheap and non-recursive, so hostile input cannot overflow the stack.
    static func depth(of s: String) -> Int {
        var d = 0, maxD = 0, inStr = false, esc = false
        for b in s.utf8 {
            if inStr { if esc { esc = false } else if b == 0x5C { esc = true } else if b == 0x22 { inStr = false }; continue }
            switch b {
            case 0x22: inStr = true
            case 0x5B, 0x7B: d += 1; maxD = max(maxD, d)
            case 0x5D, 0x7D: d -= 1
            default: break
            }
        }
        return maxD
    }

    /// A control character inside a string, or anywhere other than as whitespace between tokens.
    static func hasBadControl(_ s: String) -> Bool {
        var inStr = false, esc = false
        for b in s.utf8 {
            if inStr { if esc { esc = false } else if b == 0x5C { esc = true } else if b == 0x22 { inStr = false } else if b < 0x20 { return true }; continue }
            if b == 0x22 { inStr = true } else if b < 0x20 && b != 0x09 && b != 0x0A && b != 0x0D { return true }
        }
        return false
    }

    /// One line in, at most one line out. Never throws or crashes on malformed input.
    public func handleLine(_ line: String, session: MCPSession? = nil) async -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        if line.utf8.count > Self.maxMessageBytes { return Self.error(.null, -32600, "Message too large (max \(Self.maxMessageBytes) bytes)").serialized() }
        if Self.depth(of: trimmed) > Self.maxDepth { return Self.error(.null, -32700, "JSON nested too deeply").serialized() }
        // Raw control characters are never valid JSON; swift-corelibs' decoder traps on them instead of throwing, so refuse them first.
        if Self.hasBadControl(trimmed) { return Self.error(.null, -32700, "Parse error: control character").serialized() }
        guard let msg = JSONValue.parse(trimmed) else { return Self.error(.null, -32700, "Parse error").serialized() }
        return await handle(msg, session: session ?? stdioSession)?.serialized()
    }

    public func handle(_ m: JSONValue, session: MCPSession? = nil) async -> JSONValue? {
        let session = session ?? stdioSession
        guard case .object(let o) = m else { return Self.error(.null, -32600, "Invalid Request: expected a JSON object (batches are not supported)") }
        // Responses from the client (no method) need no reply.
        guard let method = o["method"]?.string else {
            if o["result"] != nil || o["error"] != nil { return nil }
            return Self.error(o["id"].flatMap(Self.validID) ?? .null, -32600, "Invalid Request: no method")
        }
        guard o["jsonrpc"]?.string == "2.0" else { return Self.error(o["id"].flatMap(Self.validID) ?? .null, -32600, "Invalid Request: jsonrpc must be \"2.0\"") }
        guard let rawID = o["id"] else { return nil }   // notifications get no reply
        guard let id = Self.validID(rawID) else { return Self.error(.null, -32600, "Invalid Request: id must be a string or number") }
        func ok(_ r: JSONValue) -> JSONValue { ["jsonrpc": "2.0", "id": id, "result": r] }
        let params = o["params"] ?? [:]
        if o["params"] != nil, params.object == nil { return Self.error(id, -32602, "Invalid params: expected an object") }
        switch method {
        case "initialize":
            let asked = params["protocolVersion"]?.string
            let version = asked.flatMap { Self.supportedProtocols.contains($0) ? $0 : nil } ?? Self.supportedProtocols[0]
            if let n = params["clientInfo"]?["name"]?.string { session.setClient(n) }
            return ok(["protocolVersion": .string(version),
                       "capabilities": ["tools": ["listChanged": false], "resources": ["subscribe": false, "listChanged": false], "prompts": ["listChanged": false]],
                       "serverInfo": ["name": "committo", "version": "0.1.0"]])
        case "ping": return ok([:])
        case "tools/list":
            let p = policy(), scope = agents().scope(for: session.identity)
            return ok(["tools": .array(registry.actions.filter { a in p.allows(a.tier) && (scope.map { $0.enabled && a.tier <= $0.maxTier } ?? true) }.map(Self.describe))])
        case "tools/call": return await call(id: id, params: params, session: session)
        case "resources/list": return ok(["resources": .array(MCPExtras.resources)])
        case "resources/templates/list": return ok(["resourceTemplates": .array(MCPExtras.resourceTemplates)])
        case "resources/read": return await readResource(id: id, params: params, session: session)
        case "prompts/list": return ok(["prompts": .array(MCPExtras.prompts)])
        case "prompts/get":
            guard let name = params["name"]?.string else { return Self.error(id, -32602, "Invalid params: name required") }
            switch MCPExtras.prompt(name, params["arguments"] ?? [:]) {
            case .success(let r): return ok(r)
            case .failure(let e): return Self.error(id, -32602, e.message)
            }
        default: return Self.error(id, -32601, "Method not found")
        }
    }

    static func validID(_ v: JSONValue) -> JSONValue? {
        switch v { case .string, .number: v; default: nil }
    }

    static func describe(_ a: Action) -> JSONValue {
        ["name": .string(a.id), "title": .string(a.title), "description": .string("[\(a.tier.rawValue)] " + a.summary), "inputSchema": a.inputSchema,
         "annotations": ["readOnlyHint": .bool(a.tier == .read), "destructiveHint": .bool(a.tier == .destructive), "idempotentHint": .bool(a.tier == .read), "openWorldHint": false]]
    }

    // MARK: tools/call
    private func call(id: JSONValue, params: JSONValue, session: MCPSession) async -> JSONValue {
        func ok(_ r: JSONValue) -> JSONValue { ["jsonrpc": "2.0", "id": id, "result": r] }
        func text(_ s: String, error: Bool = false) -> JSONValue {
            var r: JSONValue = ["content": [["type": "text", "text": .string(ActionRegistry.clip(s))]]]
            if error, case .object(var o) = r { o["isError"] = true; r = .object(o) }
            return ok(r)
        }
        guard let name = params["name"]?.string else { return Self.error(id, -32602, "Invalid params: name required") }
        switch await run(name, params["arguments"] ?? [:], session: session) {
        case .ok(let t): return text(t)
        case .failed(let t): return text(t, error: true)
        case .unknown: return Self.error(id, -32602, "Unknown tool: \(name.prefix(60))")
        }
    }

    private func readResource(id: JSONValue, params: JSONValue, session: MCPSession) async -> JSONValue {
        guard let uri = params["uri"]?.string else { return Self.error(id, -32602, "Invalid params: uri required") }
        guard let (tool, args) = MCPExtras.resolve(uri: uri) else { return Self.error(id, -32002, "Resource not found: \(uri.prefix(120))") }
        switch await run(tool, args, session: session, resource: uri) {
        case .ok(let t): return ["jsonrpc": "2.0", "id": id, "result": ["contents": [["uri": .string(uri), "mimeType": "text/plain", "text": .string(ActionRegistry.clip(t))]]]]
        case .failed(let t): return Self.error(id, -32603, t)
        case .unknown: return Self.error(id, -32002, "Resource not found: \(uri.prefix(120))")
        }
    }

    enum Run { case ok(String), failed(String), unknown }

    /// The one path every tool call and resource read takes: schema check, global tier policy, per-agent scope, confirmation, audit.
    func run(_ name: String, _ args: JSONValue, session: MCPSession, resource: String? = nil) async -> Run {
        let who = session.identity, via = session.via
        let label = resource.map { "resource \($0.prefix(60))" } ?? name
        func log(_ tier: ActionTier?, _ o: AuditOutcome, _ r: String, _ ms: Int = 0) { audit?.record(client: who, tool: resource == nil ? name : "resource:\(name)", tier: tier, outcome: o, args: args, result: r, millis: ms, via: via) }
        guard let action = registry.action(name) else { log(nil, .invalid, "unknown tool"); return .unknown }
        if let problem = action.validate(args) { log(action.tier, .invalid, problem); return .failed("Invalid arguments: \(problem)") }
        if !policy().allows(action.tier) {
            let msg = "\(action.tier.label) actions are turned off for agents. Turn them on in Committo → Settings → MCP."
            log(action.tier, .denied, msg); return .failed(msg)
        }
        if let scope = agents().scope(for: who) {
            var repoPath: String? = nil
            if action.repoScoped { repoPath = args["repo"]?.string }
            if let msg = scope.check(tier: action.tier, repoPath: repoPath, needsRepo: action.repoScoped) { log(action.tier, .denied, msg); return .failed(msg) }
        }
        if action.tier == .destructive {
            if args["confirm"]?.bool != true {
                let msg = "'\(name)' is destructive and was NOT run. Tell the user exactly what it will do, and call it again with confirm: true only after they agree."
                log(action.tier, .needsConfirmation, msg); return .failed(msg)
            }
            if let confirmer {
                let req = ConfirmRequest(client: who, tool: name, summary: AuditLog.redact(args))
                if await !confirmer(req) {
                    let msg = "'\(label)' was NOT run: the user did not approve it in Committo (declined, timed out, or the app is not running)."
                    log(action.tier, .denied, msg); return .failed(msg)
                }
            }
        }
        let start = Date()
        func ms() -> Int { Int(Date().timeIntervalSince(start) * 1000) }
        do {
            let out = try await action.handler(ActionArgs(args))
            log(action.tier, .ok, out, ms()); return .ok(out)
        } catch {
            let msg = "Error: \(error.localizedDescription)"
            log(action.tier, .error, msg, ms()); return .failed(msg)
        }
    }
}

/// One client connection: its name from `initialize`, which transport it came in on, and, over HTTP, the agent its token proves.
public final class MCPSession: Sendable {
    public let via: String
    private let client = Locked("unknown")
    public let pinnedAgent: String?
    public init(via: String, pinnedAgent: String? = nil) { self.via = via; self.pinnedAgent = pinnedAgent }
    func setClient(_ n: String) { client.withLock { $0 = String(n.prefix(80)) } }
    public var clientName: String { client.value }
    /// A token-proven agent name wins over whatever the client calls itself.
    public var identity: String { pinnedAgent ?? client.value }
}

public enum CIServerStore {
    static var file: URL { RepoStore.supportDirectory.appendingPathComponent("ci-servers.json") }
    public static func load() -> [CIServerConfig] { (try? JSONDecoder().decode([CIServerConfig].self, from: Data(contentsOf: file))) ?? [] }
    public static func save(_ s: [CIServerConfig]) { try? JSONEncoder().encode(s).write(to: file, options: .atomic) }
}
