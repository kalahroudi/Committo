import Foundation

// MARK: Per-agent scopes (SPEC §11.3)

/// What one named agent (Claude Code, Cursor, ...) may do, on top of the global tier policy: a tier ceiling and an optional
/// list of repository folders. The client is identified by the `clientInfo.name` it sends in `initialize`, or, over HTTP,
/// by its own bearer token (which cannot be spoofed by a client name). A scope named `*` applies to every client with no scope of its own.
public struct AgentScope: Codable, Equatable, Sendable, Identifiable {
    public static let fallbackName = "*"
    public var id: String { name.lowercased() }
    public var name: String
    /// Highest tier this agent may use. Never raises what the global policy allows; only lowers it.
    public var maxTier: ActionTier
    /// Repository folders this agent may touch. Empty means any repository.
    public var repos: [String]
    public var enabled: Bool
    /// A bearer token for this agent exists in the Keychain (HTTP transport).
    public var hasToken: Bool

    public init(name: String, maxTier: ActionTier = .write, repos: [String] = [], enabled: Bool = true, hasToken: Bool = false) {
        self.name = String(name.prefix(80)); self.maxTier = maxTier; self.repos = repos; self.enabled = enabled; self.hasToken = hasToken
    }
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: Keys.self)
        name = String((try c.decode(String.self, forKey: .name)).prefix(80))
        maxTier = try c.decodeIfPresent(ActionTier.self, forKey: .maxTier) ?? .write
        repos = try c.decodeIfPresent([String].self, forKey: .repos) ?? []
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        hasToken = try c.decodeIfPresent(Bool.self, forKey: .hasToken) ?? false
    }
    enum Keys: String, CodingKey { case name, maxTier, repos, enabled, hasToken }

    /// nil when the call may go ahead; otherwise the plain sentence to return to the agent.
    public func check(tier: ActionTier, repoPath: String?, needsRepo: Bool) -> String? {
        guard enabled else { return "Agent '\(name)' is turned off in Committo → Settings → MCP." }
        if tier > maxTier { return "Agent '\(name)' may use up to \(maxTier.label) tools. Change this in Committo → Settings → MCP." }
        guard needsRepo, !repos.isEmpty else { return nil }
        guard let repoPath, !repoPath.isEmpty else { return "Agent '\(name)' is limited to specific repositories; pass `repo` explicitly." }
        let p = Self.canonical(repoPath)
        if repos.contains(where: { let r = Self.canonical($0); return p == r || p.hasPrefix(r == "/" ? "/" : r + "/") }) { return nil }
        return "Agent '\(name)' may not use that repository. Allowed: \(repos.joined(separator: ", "))."
    }

    static func canonical(_ path: String) -> String {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath).resolvingSymlinksInPath().standardized.path
    }
}

public struct AgentScopes: Codable, Equatable, Sendable {
    public var scopes: [AgentScope]
    public init(_ scopes: [AgentScope] = []) { self.scopes = scopes }

    /// The scope for a client name (case-insensitive), else the `*` scope, else nil (only the global policy applies).
    public func scope(for client: String) -> AgentScope? {
        let k = client.lowercased()
        return scopes.first { $0.id == k } ?? scopes.first { $0.name == AgentScope.fallbackName }
    }
    public mutating func upsert(_ s: AgentScope) {
        if let i = scopes.firstIndex(where: { $0.id == s.id }) { scopes[i] = s } else { scopes.append(s) }
    }
    public mutating func remove(_ name: String) { scopes.removeAll { $0.id == name.lowercased() } }
}

public struct MCPAgentStore: Sendable {
    public static let shared = MCPAgentStore()
    public let file: URL
    public init(file: URL = RepoStore.supportDirectory.appendingPathComponent("mcp-agents.json")) { self.file = file }
    public func load() -> AgentScopes { (try? JSONDecoder().decode(AgentScopes.self, from: Data(contentsOf: file))) ?? AgentScopes() }
    public func save(_ s: AgentScopes) { try? JSONEncoder().encode(s).write(to: file, options: .atomic) }
}

// MARK: Tokens (Keychain)

public enum MCPTokens {
    static let httpAccount = "mcp-http-token"
    static func agentAccount(_ name: String) -> String { "mcp-agent-token-" + name.lowercased() }

    /// 256 random bits as hex.
    public static func generate() -> String {
        var g = SystemRandomNumberGenerator()
        return (0..<4).map { _ in String(format: "%016llx", g.next() as UInt64) }.joined()
    }
    /// The shared bearer token, created on first use.
    public static func httpToken() -> String {
        if let t = Keychain.get(httpAccount), t.count >= 32 { return t }
        let t = generate(); Keychain.set(t, for: httpAccount); return t
    }
    @discardableResult public static func rotateHTTPToken() -> String { let t = generate(); Keychain.set(t, for: httpAccount); return t }
    @discardableResult public static func newAgentToken(_ name: String) -> String { let t = generate(); Keychain.set(t, for: agentAccount(name)); return t }
    public static func agentToken(_ name: String) -> String? { Keychain.get(agentAccount(name)) }
    public static func deleteAgentToken(_ name: String) { Keychain.delete(agentAccount(name)) }

    /// Constant-time comparison, so response timing does not reveal a prefix of the token.
    public static func equal(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        var d = x.count ^ y.count
        for i in 0..<max(x.count, y.count) { d |= Int((i < x.count ? x[i] : 0) ^ (i < y.count ? y[i] : 0)) }
        return d == 0
    }
}

/// Settings for the optional HTTP transport. Off by default.
public struct MCPHTTPSettings: Codable, Equatable, Sendable {
    public var enabled = false
    public var port: UInt16 = 7772
    public init(enabled: Bool = false, port: UInt16 = 7772) { self.enabled = enabled; self.port = port }
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: Keys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        port = try c.decodeIfPresent(UInt16.self, forKey: .port) ?? 7772
    }
    enum Keys: String, CodingKey { case enabled, port }
    public static var file: URL { RepoStore.supportDirectory.appendingPathComponent("mcp-http.json") }
    public static func load(_ f: URL = file) -> MCPHTTPSettings { (try? JSONDecoder().decode(MCPHTTPSettings.self, from: Data(contentsOf: f))) ?? MCPHTTPSettings() }
    public func save(_ f: URL = MCPHTTPSettings.file) { try? JSONEncoder().encode(self).write(to: f, options: .atomic) }
}
