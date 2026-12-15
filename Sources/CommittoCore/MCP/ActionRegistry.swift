import Foundation

// MARK: Model (SPEC §11.1, M5)

/// Risk tier of an action (SPEC §11.2). Ordered: read < write < destructive.
public enum ActionTier: String, Codable, Sendable, CaseIterable, Comparable {
    case read, write, destructive
    private var rank: Int { switch self { case .read: 0; case .write: 1; case .destructive: 2 } }
    public static func < (a: ActionTier, b: ActionTier) -> Bool { a.rank < b.rank }
    public var label: String { switch self { case .read: "Read"; case .write: "Write"; case .destructive: "Destructive" } }
}

/// One input of an action. The JSON Schema in `tools/list` is generated from these, and the same declaration validates calls.
public struct ActionParam: Sendable {
    public enum Kind: String, Sendable { case string, integer, boolean, array }
    public let name: String, kind: Kind, summary: String
    public var required = false
    public var choices: [String]? = nil
    public var maxLength = ActionRegistry.defaultMaxString
    public var maxItems = ActionRegistry.defaultMaxItems
    public var range: ClosedRange<Int>? = nil

    public static func string(_ name: String, _ summary: String, required: Bool = false, choices: [String]? = nil, maxLength: Int = ActionRegistry.defaultMaxString) -> ActionParam {
        var p = ActionParam(name: name, kind: .string, summary: summary); p.required = required; p.choices = choices; p.maxLength = maxLength; return p
    }
    public static func integer(_ name: String, _ summary: String, required: Bool = false, range: ClosedRange<Int>? = nil) -> ActionParam {
        var p = ActionParam(name: name, kind: .integer, summary: summary); p.required = required; p.range = range; return p
    }
    public static func boolean(_ name: String, _ summary: String) -> ActionParam { ActionParam(name: name, kind: .boolean, summary: summary) }
    /// An array of strings.
    public static func strings(_ name: String, _ summary: String, required: Bool = false, maxItems: Int = ActionRegistry.defaultMaxItems) -> ActionParam {
        var p = ActionParam(name: name, kind: .array, summary: summary); p.required = required; p.maxItems = maxItems; return p
    }

    var schema: JSONValue {
        var o: [String: JSONValue] = ["type": .string(kind.rawValue), "description": .string(summary)]
        switch kind {
        case .string:
            o["maxLength"] = .number(Double(maxLength))
            if let c = choices { o["enum"] = .array(c.map(JSONValue.string)) }
        case .integer:
            if let r = range { o["minimum"] = .number(Double(r.lowerBound)); o["maximum"] = .number(Double(r.upperBound)) }
        case .array:
            o["items"] = ["type": "string", "maxLength": .number(Double(ActionRegistry.defaultMaxItemString))]
            o["maxItems"] = .number(Double(maxItems))
        case .boolean: break
        }
        return .object(o)
    }
}

/// Where an action is documented: rows of `design/GIT-OPERATIONS.md` (by operation text) or, for features outside the git
/// catalog, a SPEC section such as `SPEC §7.4`. The registry test checks that every reference resolves.
public struct ActionTrace: Sendable {
    public let catalog: [String]
    public let spec: String?
    public static func catalog(_ rows: String...) -> ActionTrace { ActionTrace(catalog: rows, spec: nil) }
    public static func spec(_ s: String) -> ActionTrace { ActionTrace(catalog: [], spec: s) }
}

/// The arguments of one call, already validated against the action's schema.
public struct ActionArgs: Sendable {
    public let raw: JSONValue
    public init(_ raw: JSONValue) { self.raw = raw }
    public func string(_ k: String) -> String? { raw[k]?.string }
    public func int(_ k: String) -> Int? { raw[k]?.int }
    public func bool(_ k: String) -> Bool { raw[k]?.bool ?? false }
    public func strings(_ k: String) -> [String]? { raw[k]?.array?.compactMap(\.string) }
    public func require(_ k: String) throws -> String {
        guard let s = string(k), !s.isEmpty else { throw ProviderError(message: "\(k) required") }
        return s
    }
    public func repo() throws -> GitRepository {
        if let p = string("repo") {
            let u = URL(fileURLWithPath: (p as NSString).expandingTildeInPath)
            guard GitRepository.isRepository(u) else { throw ProviderError(message: "Not a git repo: \(p)") }
            return GitRepository(url: u)
        }
        if let r = RepoStore.shared.all().first(where: { GitRepository.isRepository($0.url) }) { return GitRepository(url: r.url) }
        throw ProviderError(message: "No repo given and no recent repos known")
    }
}

public struct Action: Sendable {
    public let id: String, title: String, summary: String, tier: ActionTier
    public let params: [ActionParam]
    /// Takes the optional `repo` path (default: the most recent repo).
    public let repoScoped: Bool
    public let trace: ActionTrace
    public let handler: @Sendable (ActionArgs) async throws -> String

    public init(_ id: String, _ title: String, _ summary: String, tier: ActionTier, repo: Bool = true, params: [ActionParam] = [],
                trace: ActionTrace, handler: @escaping @Sendable (ActionArgs) async throws -> String) {
        self.id = id; self.title = title; self.summary = summary; self.tier = tier; self.params = params; repoScoped = repo; self.trace = trace; self.handler = handler
    }

    /// Every declared input, including the ones the registry adds (`repo`, and `confirm` for destructive actions).
    public var allParams: [ActionParam] {
        var p = params
        if repoScoped { p.insert(.string("repo", "Repository path (default: most recent repo)", maxLength: 4096), at: 0) }
        if tier == .destructive { p.append(.boolean("confirm", "Must be true. Destructive actions do nothing until the caller confirms with the user.")) }
        return p
    }

    /// JSON Schema for `tools/list`.
    public var inputSchema: JSONValue {
        let ps = allParams
        return ["type": "object", "properties": .object(Dictionary(uniqueKeysWithValues: ps.map { ($0.name, $0.schema) })),
                "required": .array(ps.filter(\.required).map { .string($0.name) }), "additionalProperties": false]
    }

    /// nil when the arguments fit the schema; otherwise one plain sentence naming the first problem.
    public func validate(_ args: JSONValue) -> String? {
        guard case .object(let o) = args else { return "arguments must be an object" }
        let ps = allParams
        for k in o.keys.sorted() where !ps.contains(where: { $0.name == k }) { return "unknown argument '\(k.prefix(40))'" }
        for p in ps {
            guard let v = o[p.name], v != .null else { if p.required { return "missing required argument '\(p.name)'" }; continue }
            switch p.kind {
            case .string:
                guard let s = v.string else { return "'\(p.name)' must be a string" }
                if s.utf8.count > p.maxLength { return "'\(p.name)' is too long (max \(p.maxLength) bytes)" }
                if let c = p.choices, !c.contains(s) { return "'\(p.name)' must be one of: \(c.joined(separator: ", "))" }
                if s.contains("\0") { return "'\(p.name)' contains a NUL byte" }
            case .integer:
                guard case .number(let n) = v, n == n.rounded(), abs(n) < 1e12 else { return "'\(p.name)' must be an integer" }
                if let r = p.range, !r.contains(Int(n)) { return "'\(p.name)' must be between \(r.lowerBound) and \(r.upperBound)" }
            case .boolean:
                guard v.bool != nil else { return "'\(p.name)' must be true or false" }
            case .array:
                guard let a = v.array else { return "'\(p.name)' must be an array of strings" }
                if a.count > p.maxItems { return "'\(p.name)' has too many items (max \(p.maxItems))" }
                for e in a {
                    guard let s = e.string else { return "'\(p.name)' must contain only strings" }
                    if s.utf8.count > ActionRegistry.defaultMaxItemString { return "an item of '\(p.name)' is too long" }
                    if s.contains("\0") { return "'\(p.name)' contains a NUL byte" }
                }
            }
        }
        return nil
    }
}

// MARK: Registry

/// The single list of everything an agent (and, by the same ids, a button or ⌘K entry) can do. `MCPServer` generates its
/// tools from `all`; `ActionRegistryTests` fails when an action lacks a schema, tier or trace, and when a catalog row
/// has neither an action nor an entry in the explicit not-yet list.
public struct ActionRegistry: Sendable {
    public static let defaultMaxString = 20_000
    public static let defaultMaxItemString = 4_096
    public static let defaultMaxItems = 500
    /// Longest result text returned to an agent; the rest is replaced by a note.
    public static let maxResultChars = 100_000

    public let actions: [Action]
    public init(_ actions: [Action]) { self.actions = actions }
    public static let standard = ActionRegistry(Actions.all)

    public func action(_ id: String) -> Action? { actions.first { $0.id == id } }
    public func actions(in tier: ActionTier) -> [Action] { actions.filter { $0.tier == tier } }

    public static func clip(_ s: String) -> String {
        s.count <= maxResultChars ? s : String(s.prefix(maxResultChars)) + "\n… output cut at \(maxResultChars) characters"
    }
}
