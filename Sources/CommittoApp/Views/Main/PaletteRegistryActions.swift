import SwiftUI
import AppKit
import CommittoCore

extension CommandPalette {
    /// Registry actions that already have a hand-built ⌘K entry or sheet; the generated entry would only repeat them.
    static let handBuiltActionIDs: Set<String> = [
        "fetch", "pull", "push", "push_force_lease", "force_push_preview", "stash_push", "stash_pop", "undo", "head_save", "remote_add",
        "branch_orphan", "sparse_set", "sparse_disable", "sparse_state", "submodule_update", "submodule_sync", "clean_preview", "clean_untracked",
        "maintenance", "patch_apply", "worktree_add", "remote_set_url", "ignore_add", "file_move", "file_delete", "lfs_track", "hook_set",
        "repo_fork", "repo_clone", "repo_wizard_preview", "repo_wizard_readme", "repo_wizard_run",
    ]

    /// ⌘K entries generated from the action registry (SPEC §11.1): everything an agent can do. Same ids, tiers and
    /// validation as MCP; actions with inputs open a form, destructive ones ask first.
    var registryActions: [PaletteAction] {
        ActionRegistry.standard.paletteEntries(excluding: Self.handBuiltActionIDs, hasRepository: model.current != nil).map { e in
            PaletteAction(title: e.title, symbol: Self.symbol(e.action.tier), hint: e.action.tier.label, key: "action:\(e.action.id)") { m in
                m.afterPalette { m.startRegistry(e) }
            }
        }
    }

    static func symbol(_ t: ActionTier) -> String {
        switch t { case .read: "eye"; case .write: "slider.horizontal.3"; case .destructive: "exclamationmark.triangle" }
    }
}

extension Pane {
    var actionArea: ActionArea {
        switch self {
        case .changes: .changes; case .history: .history; case .branches: .branches; case .lens: .lens; case .pulls: .pulls
        case .security: .security; case .ci: .ci; case .insights: .insights; case .reflog: .timeMachine
        }
    }
}

/// The toolbar's "Actions" menu: buttons generated from the registry for the pane in front, plus the repository-wide ones.
struct RegistryActionsMenu: View {
    @Environment(AppModel.self) var model
    var body: some View {
        Menu {
            Section(model.pane.rawValue) { buttons(model.pane.actionArea) }
            Menu("Repository") { buttons(.repository) }
            Divider()
            Button("All actions (⌘K)…", systemImage: "command") { model.showPalette = true }
        } label: { Label("Actions", systemImage: "bolt.circle") }
        .help("Every action for this view, the same ones agents have")
    }

    @ViewBuilder func buttons(_ area: ActionArea) -> some View {
        let entries = ActionRegistry.standard.paletteEntries(excluding: CommandPalette.handBuiltActionIDs, hasRepository: model.current != nil, area: area)
        if entries.isEmpty { Text("No more actions here") }
        ForEach(entries) { e in
            Button(e.title, systemImage: CommandPalette.symbol(e.action.tier)) { model.startRegistry(e) }
                .disabled(model.ops.isRunning("action:\(e.action.id)"))
        }
    }
}

extension AppModel {
    /// A button or ⌘K entry for a registry action: opens the form when it takes inputs, otherwise runs it, after asking
    /// when it is destructive.
    func startRegistry(_ e: PaletteEntry) {
        if !e.fields.isEmpty { registryForm = e; return }
        if e.needsConfirmation {
            let alert = NSAlert()
            alert.messageText = e.action.title; alert.informativeText = e.action.summary + "\n\nThis can't be undone with a click."
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Do it"); alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        runRegistry(e.action, input: [:])
    }

    /// Runs through the operation center and shows the result as a notice. A destructive action reaches this only after
    /// the person agreed, in the form or the alert.
    func runRegistry(_ action: Action, input: [String: JSONValue]) {
        let path = current?.url.path ?? ""
        guard !action.repoScoped || !path.isEmpty else { return }
        ops.run("action:\(action.id)", action.title, serial: action.repoScoped && action.tier != .read, quiet: action.tier == .read,
                onFinish: { [weak self] in await self?.refresh() }) { [weak self] _ in
            let out = try await action.invoke(repo: path, input: input, confirmed: true)
            self?.ops.post(Notice(kind: .success, title: action.title, details: out.isEmpty ? nil : out))
        }
    }
}
