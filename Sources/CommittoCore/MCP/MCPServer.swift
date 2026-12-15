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
    private let client = Locked("unknown")

    public init(registry: ActionRegistry = .standard, policy: @escaping @Sendable () -> MCPPolicy = { MCPPolicyStore.shared.load() }, audit: AuditLog? = .shared) {
        self.registry = registry; self.policy = policy; self.audit = audit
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
    public func handleLine(_ line: String) async -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        if line.utf8.count > Self.maxMessageBytes { return Self.error(.null, -32600, "Message too large (max \(Self.maxMessageBytes) bytes)").serialized() }
        if Self.depth(of: trimmed) > Self.maxDepth { return Self.error(.null, -32700, "JSON nested too deeply").serialized() }
        // Raw control characters are never valid JSON; swift-corelibs' decoder traps on them instead of throwing, so refuse them first.
        if Self.hasBadControl(trimmed) { return Self.error(.null, -32700, "Parse error: control character").serialized() }
        guard let msg = JSONValue.parse(trimmed) else { return Self.error(.null, -32700, "Parse error").serialized() }
        return await handle(msg)?.serialized()
    }

    public func handle(_ m: JSONValue) async -> JSONValue? {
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
            if let n = params["clientInfo"]?["name"]?.string { client.withLock { $0 = String(n.prefix(80)) } }
            return ok(["protocolVersion": .string(version), "capabilities": ["tools": ["listChanged": false]], "serverInfo": ["name": "committo", "version": "0.1.0"]])
        case "ping": return ok([:])
        case "tools/list":
            let p = policy()
            return ok(["tools": .array(registry.actions.filter { p.allows($0.tier) }.map(Self.describe))])
        case "tools/call": return await call(id: id, params: params)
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
    private func call(id: JSONValue, params: JSONValue) async -> JSONValue {
        func ok(_ r: JSONValue) -> JSONValue { ["jsonrpc": "2.0", "id": id, "result": r] }
        func text(_ s: String, error: Bool = false) -> JSONValue {
            var r: JSONValue = ["content": [["type": "text", "text": .string(ActionRegistry.clip(s))]]]
            if error, case .object(var o) = r { o["isError"] = true; r = .object(o) }
            return ok(r)
        }
        guard let name = params["name"]?.string else { return Self.error(id, -32602, "Invalid params: name required") }
        let who = client.value
        guard let action = registry.action(name) else {
            audit?.record(client: who, tool: name, tier: nil, outcome: .invalid, args: params["arguments"] ?? [:], result: "unknown tool", millis: 0)
            return Self.error(id, -32602, "Unknown tool: \(name.prefix(60))")
        }
        let args = params["arguments"] ?? [:]
        if let problem = action.validate(args) {
            audit?.record(client: who, tool: name, tier: action.tier, outcome: .invalid, args: args, result: problem, millis: 0)
            return text("Invalid arguments: \(problem)", error: true)
        }
        let p = policy()
        guard p.allows(action.tier) else {
            let msg = "\(action.tier.label) actions are turned off for agents. Turn them on in Committo → Settings → MCP."
            audit?.record(client: who, tool: name, tier: action.tier, outcome: .denied, args: args, result: msg, millis: 0)
            return text(msg, error: true)
        }
        if action.tier == .destructive, args["confirm"]?.bool != true {
            let msg = "'\(name)' is destructive and was NOT run. Tell the user exactly what it will do, and call it again with confirm: true only after they agree."
            audit?.record(client: who, tool: name, tier: action.tier, outcome: .needsConfirmation, args: args, result: msg, millis: 0)
            return text(msg, error: true)
        }
        let start = Date()
        func ms() -> Int { Int(Date().timeIntervalSince(start) * 1000) }
        do {
            let out = try await action.handler(ActionArgs(args))
            audit?.record(client: who, tool: name, tier: action.tier, outcome: .ok, args: args, result: out, millis: ms())
            return text(out)
        } catch {
            let msg = "Error: \(error.localizedDescription)"
            audit?.record(client: who, tool: name, tier: action.tier, outcome: .error, args: args, result: msg, millis: ms())
            return text(msg, error: true)
        }
    }
}

public enum CIServerStore {
    static var file: URL { RepoStore.supportDirectory.appendingPathComponent("ci-servers.json") }
    public static func load() -> [CIServerConfig] { (try? JSONDecoder().decode([CIServerConfig].self, from: Data(contentsOf: file))) ?? [] }
    public static func save(_ s: [CIServerConfig]) { try? JSONEncoder().encode(s).write(to: file, options: .atomic) }
}
