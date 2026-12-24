import Foundation
#if canImport(Glibc)
import Glibc
#endif

// MARK: Policy (SPEC §11.2)

/// Which tiers agents may use. Stored in a small file so the app's Settings and the separate `committo mcp` process agree;
/// the server re-reads it on every call, so a toggle takes effect at once.
public struct MCPPolicy: Codable, Equatable, Sendable {
    public var allowRead = true
    public var allowWrite = true
    /// Off by default: destructive tools are not even listed until this is on, and then still need `confirm: true`.
    public var allowDestructive = false
    public init(allowRead: Bool = true, allowWrite: Bool = true, allowDestructive: Bool = false) {
        self.allowRead = allowRead; self.allowWrite = allowWrite; self.allowDestructive = allowDestructive
    }
    public func allows(_ t: ActionTier) -> Bool {
        switch t { case .read: allowRead; case .write: allowWrite; case .destructive: allowDestructive }
    }
    public mutating func set(_ t: ActionTier, _ on: Bool) {
        switch t { case .read: allowRead = on; case .write: allowWrite = on; case .destructive: allowDestructive = on }
    }
}

public struct MCPPolicyStore: Sendable {
    public static let shared = MCPPolicyStore()
    public let file: URL
    public init(file: URL = RepoStore.supportDirectory.appendingPathComponent("mcp-policy.json")) { self.file = file }
    public func load() -> MCPPolicy { (try? JSONDecoder().decode(MCPPolicy.self, from: Data(contentsOf: file))) ?? MCPPolicy() }
    public func save(_ p: MCPPolicy) { try? JSONEncoder().encode(p).write(to: file, options: .atomic) }
}

// MARK: Audit log (SPEC §11.3)

public enum AuditOutcome: String, Codable, Sendable { case ok, error, denied, needsConfirmation, invalid }

/// One MCP-invoked action: who, what, when, result. Arguments are shortened and secrets are masked before they are written.
public struct AuditEntry: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let time: Date
    public let client: String
    public let tool: String
    public let tier: ActionTier?
    public let outcome: AuditOutcome
    public let args: String
    public let result: String
    public let millis: Int
    /// Transport the call came in on ("stdio" or "http"); nil in entries written before this existed.
    public let via: String?
}

public final class AuditLog: Sendable {
    public static let shared = AuditLog()
    public let file: URL
    public let maxEntries: Int, maxBytes: Int
    private let lock = Locked<Int>(0)

    public init(file: URL = RepoStore.supportDirectory.appendingPathComponent("mcp-audit.jsonl"), maxEntries: Int = 1_000, maxBytes: Int = 512 * 1024) {
        self.file = file; self.maxEntries = maxEntries; self.maxBytes = maxBytes
    }

    static let secretKeys = ["token", "password", "secret", "authorization", "apikey", "api_key", "credential"]

    /// Compact JSON of the arguments with long values cut and secret-looking keys masked.
    public static func redact(_ args: JSONValue) -> String {
        func walk(_ key: String, _ v: JSONValue) -> JSONValue {
            if secretKeys.contains(where: { key.lowercased().contains($0) }) { return "«hidden»" }
            switch v {
            case .string(let s): return .string(s.count > 160 ? String(s.prefix(160)) + "…" : s)
            case .array(let a): return .array(a.prefix(20).map { walk(key, $0) } + (a.count > 20 ? [.string("… +\(a.count - 20) more")] : []))
            case .object(let o): return .object(Dictionary(uniqueKeysWithValues: o.map { ($0.key, walk($0.key, $0.value)) }))
            default: return v
            }
        }
        guard case .object(let o) = args else { return "{}" }
        let s = JSONValue.object(Dictionary(uniqueKeysWithValues: o.map { ($0.key, walk($0.key, $0.value)) })).serialized()
        return s.count > 600 ? String(s.prefix(600)) + "…" : s
    }

    public static func summarize(_ text: String) -> String {
        let one = text.split(whereSeparator: \.isNewline).prefix(3).joined(separator: " ⏎ ")
        return one.count > 240 ? String(one.prefix(240)) + "…" : one
    }

    public func record(client: String, tool: String, tier: ActionTier?, outcome: AuditOutcome, args: JSONValue, result: String, millis: Int, now: Date = Date(), via: String? = nil) {
        let e = AuditEntry(id: UUID().uuidString, time: now, client: String(client.prefix(80)), tool: String(tool.prefix(80)), tier: tier, outcome: outcome,
                           args: Self.redact(args), result: Self.summarize(result), millis: millis, via: via)
        append(e)
    }

    private static let encoder: JSONEncoder = { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]; return e }()
    private static let decoder: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }()

    func append(_ e: AuditEntry) {
        guard var line = try? Self.encoder.encode(e) else { return }
        line.append(0x0A)
        lock.withLock { _ in
            // One O_APPEND write per line: the app and the `committo mcp` process can both log without tearing a line.
            let fd = open(file.path, O_WRONLY | O_APPEND | O_CREAT, 0o600)
            guard fd >= 0 else { return }
            line.withUnsafeBytes { _ = write(fd, $0.baseAddress, $0.count) }
            close(fd)
            trimIfNeeded()
        }
    }

    /// Keeps the file bounded: past `maxBytes` or `maxEntries`, the oldest half is dropped. Caller holds the lock.
    private func trimIfNeeded() {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? Int, size > maxBytes || size > maxEntries * 150 else { return }
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return }
        var lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        guard lines.count > maxEntries || size > maxBytes else { return }
        lines = Array(lines.suffix(max(1, min(maxEntries, lines.count) / 2)))
        try? (lines.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
    }

    /// Newest first. Lines that do not parse (a torn write, a hand edit) are skipped.
    public func recent(limit: Int = 200) -> [AuditEntry] {
        let text = lock.withLock { _ in (try? String(contentsOf: file, encoding: .utf8)) ?? "" }
        return text.split(separator: "\n").suffix(limit).reversed().compactMap { try? Self.decoder.decode(AuditEntry.self, from: Data($0.utf8)) }
    }

    public func clear() { lock.withLock { _ in try? FileManager.default.removeItem(at: file) } }
}
