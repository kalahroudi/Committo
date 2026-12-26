import Foundation

/// Where an action's button belongs in the app (SPEC §11.1 "UI placement"). `repository` actions are about the repository
/// as a whole and are offered on every pane.
public enum ActionArea: String, CaseIterable, Sendable {
    case changes, history, branches, lens, pulls, security, ci, insights, timeMachine, repository
}

extension Action {
    public var area: ActionArea {
        func any(_ prefixes: String...) -> Bool { prefixes.contains { id.hasPrefix($0) } }
        // Exact ids and narrow prefixes first: several prefixes below would otherwise claim them.
        if ["list_recent_repos", "maintenance", "hook_set"].contains(id) || any("repo_wizard", "repo_fork", "repo_import", "repo_clone", "identity_", "alias_", "signing_") { return .repository }
        if id == "agent_lens" { return .lens }
        if id == "repo_contributors" { return .insights }
        if any("security") { return .security }
        if any("ci_") { return .ci }
        if any("pr_", "issue_", "ruleset_") { return .pulls }
        if any("reflog", "undo", "head_save", "operation_") { return .timeMachine }
        if any("branch", "create_branch", "switch_branch", "repo_branches", "merge", "restack", "stack_", "flow_", "fetch", "pull", "push", "force_push", "fork_", "remote_", "worktree_") { return .branches }
        if any("repo_log", "repo_show", "log_", "file_history", "file_blame", "range_diff", "cherry_pick", "revert", "reset", "rebase", "commit_fixup", "note_", "bisect_", "history_", "release_", "tag_") { return .history }
        if any("stage", "unstage", "discard", "commit_all", "repo_diff", "repo_status", "amend", "clean_", "ignore_", "file_", "patch_", "export_patch", "stash_", "repo_text_file", "path_attributes", "lfs_", "sparse_", "submodule_", "rerere_") { return .changes }
        return .repository
    }
}

/// SPEC §11.1: ⌘K entries and buttons come from the same declaration as MCP tools. The app asks the registry for these
/// instead of keeping a second list; hand-built entries stay and win when they cover the same action.
public struct PaletteEntry: Identifiable, Sendable {
    public var id: String { action.id }
    public let action: Action
    /// The inputs a form asks for (`repo` and `confirm` are supplied by the app). Empty: the action runs directly.
    public var fields: [ActionParam] { action.params }
    public var title: String { action.title + (!fields.isEmpty || action.tier == .destructive ? "…" : "") }
    public var needsConfirmation: Bool { action.tier == .destructive }
}

extension ActionRegistry {
    /// Every action the app offers generically: with a repository open all of them, without one only those that need none.
    public func paletteEntries(excluding handBuilt: Set<String> = [], hasRepository: Bool = true, area: ActionArea? = nil) -> [PaletteEntry] {
        actions.filter { !handBuilt.contains($0.id) && (hasRepository || !$0.repoScoped) && (area == nil || $0.area == area) }.map(PaletteEntry.init)
    }
}

extension ActionParam {
    /// The value a form field's text stands for, or nil when it was left empty. Lists take one item per line.
    public func value(fromForm text: String, isOn: Bool = false) throws -> JSONValue? {
        switch kind {
        case .boolean: return isOn ? .bool(true) : nil
        case .string:
            if text.isEmpty { return required ? .string("") : nil }
            return .string(text)
        case .integer:
            let t = text.trimmingCharacters(in: .whitespaces)
            if t.isEmpty { return nil }
            guard let n = Int(t) else { throw ProviderError(message: "'\(name)' must be a whole number") }
            return .number(Double(n))
        case .array:
            let items = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            return items.isEmpty ? nil : .array(items.map(JSONValue.string))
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
