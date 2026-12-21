import Foundation

/// SPEC §11.1: ⌘K entries and simple buttons come from the same declaration as MCP tools. The app asks the registry for these
/// instead of keeping a second list; hand-built palette entries stay and win when they cover the same action.
public struct PaletteEntry: Identifiable, Sendable {
    public var id: String { action.id }
    public let action: Action
    /// The single free-text input the action needs (prompted for), or nil when it runs with none.
    public let prompt: ActionParam?
    public var title: String { action.title + (prompt != nil || action.tier == .destructive ? "…" : "") }
    public var needsConfirmation: Bool { action.tier == .destructive }
}

extension ActionRegistry {
    /// Actions the palette can run directly: repository-scoped, with no required input or one required text input.
    /// Actions with several inputs, choices, lists or numbers need a real form and are left to the hand-built sheets and to MCP.
    public func paletteEntries(excluding handBuilt: Set<String> = []) -> [PaletteEntry] {
        actions.compactMap { a in
            guard a.repoScoped, !handBuilt.contains(a.id) else { return nil }
            let required = a.params.filter(\.required)
            switch required.count {
            case 0: return PaletteEntry(action: a, prompt: nil)
            case 1 where required[0].kind == .string && required[0].choices == nil: return PaletteEntry(action: a, prompt: required[0])
            default: return nil
            }
        }
    }
}

extension Action {
    /// Runs the action the way a ⌘K entry or button does: schema-validated like an MCP call, `confirm` set only by the
    /// caller after the person agreed (destructive actions refuse without it), result text clipped.
    public func invoke(repo: String, input: [String: JSONValue] = [:], confirmed: Bool = false) async throws -> String {
        var args = input
        if repoScoped { args["repo"] = .string(repo) }
        if tier == .destructive {
            guard confirmed else { throw ProviderError(message: "\(title) needs confirmation") }
            args["confirm"] = .bool(true)
        }
        if let problem = validate(.object(args)) { throw ProviderError(message: problem) }
        return ActionRegistry.clip(try await handler(ActionArgs(.object(args))))
    }
}
