import SwiftUI
import AppKit
import CommittoCore

extension CommandPalette {
    /// Registry actions that already have a hand-built ⌘K entry or sheet; the generated entry would only repeat them.
    static let handBuiltActionIDs: Set<String> = [
        "fetch", "pull", "push", "push_force_lease", "force_push_preview", "stash_push", "stash_pop", "undo", "head_save", "remote_add",
        "branch_orphan", "sparse_set", "sparse_disable", "sparse_state", "submodule_update", "submodule_sync", "clean_preview", "clean_untracked",
        "maintenance", "patch_apply", "worktree_add", "remote_set_url", "ignore_add", "file_move", "file_delete", "lfs_track", "hook_set",
    ]

    /// ⌘K entries generated from the action registry (SPEC §11.1): everything an agent can do on this repository that needs
    /// at most one text input. Same ids, tiers and validation as MCP; destructive ones ask first.
    var registryActions: [PaletteAction] {
        guard model.current != nil else { return [] }
        return ActionRegistry.standard.paletteEntries(excluding: Self.handBuiltActionIDs).map { e in
            PaletteAction(title: e.title, symbol: Self.symbol(e.action.tier), hint: e.action.tier.label, key: "action:\(e.action.id)") { $0.runRegistry(e) }
        }
    }

    static func symbol(_ t: ActionTier) -> String {
        switch t { case .read: "eye"; case .write: "slider.horizontal.3"; case .destructive: "exclamationmark.triangle" }
    }
}

extension AppModel {
    /// Runs a registry action from ⌘K or a button: asks for its one input and for confirmation when destructive, then shows
    /// the result as a notice.
    func runRegistry(_ e: PaletteEntry) {
        guard let repo = current else { return }
        var input: [String: JSONValue] = [:]
        if let p = e.prompt {
            guard let v = Self.ask(title: e.action.title, message: e.action.summary, field: p.summary, confirm: e.needsConfirmation) else { return }
            input[p.name] = .string(v)
        } else if e.needsConfirmation, Self.ask(title: e.action.title, message: e.action.summary, field: nil, confirm: true) == nil {
            return
        }
        let action = e.action, path = repo.url.path
        ops.run("action:\(action.id)", action.title, serial: action.tier != .read, quiet: action.tier == .read,
                onFinish: { [weak self] in await self?.refresh() }) { [weak self] _ in
            let out = try await action.invoke(repo: path, input: input, confirmed: true)
            self?.ops.post(Notice(kind: .success, title: action.title, details: out.isEmpty ? nil : out))
        }
    }

    /// A small alert with an optional text field. Returns the text ("" when there is no field), or nil on cancel.
    private static func ask(title: String, message: String, field: String?, confirm: Bool) -> String? {
        let alert = NSAlert()
        alert.messageText = title; alert.informativeText = message + (confirm ? "\n\nThis can't be undone with a click." : "")
        alert.addButton(withTitle: confirm ? "Do it" : "Run"); alert.addButton(withTitle: "Cancel")
        if confirm { alert.alertStyle = .warning }
        var tf: NSTextField?
        if let field {
            let t = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24)); t.placeholderString = field
            alert.accessoryView = t; alert.window.initialFirstResponder = t; tf = t
        }
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        if let tf { let v = tf.stringValue.trimmingCharacters(in: .whitespacesAndNewlines); return v.isEmpty ? nil : v }
        return ""
    }
}
