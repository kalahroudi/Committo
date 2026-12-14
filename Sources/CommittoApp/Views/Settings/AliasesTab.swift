import SwiftUI
import CommittoCore

/// Settings › Aliases: `alias.*` entries of the global git config (or of the open repository).
struct AliasesTab: View {
    @Environment(AppModel.self) var model
    @State private var scope: ConfigScope = .global
    @State private var aliases: [GitAlias] = []
    @State private var loaded = false
    @State private var name = ""
    @State private var command = ""
    @State private var builtins: Set<String> = []
    @State private var error: String?
    @State private var removing: GitAlias?

    var repoURL: URL? { scope == .local ? model.current?.url : nil }
    var problem: String? { name.isEmpty && command.isEmpty ? nil : GitAliases.problem(name: name, command: command, builtins: builtins) }
    var canAdd: Bool { !name.isEmpty && problem == nil }

    var body: some View {
        Form {
            if model.current != nil {
                Picker("Where", selection: $scope) {
                    Text("All repositories").tag(ConfigScope.global)
                    Text("Only \(model.current?.name ?? "this repository")").tag(ConfigScope.local)
                }.pickerStyle(.segmented)
            }
            SwiftUI.Section("Your aliases") {
                if !loaded { ProgressView().controlSize(.small) }
                else if aliases.isEmpty { Text("No aliases yet. Add one below, e.g. “st” for “status -sb”.").foregroundStyle(.secondary) }
                ForEach(aliases) { a in
                    HStack {
                        Text("git \(a.name)").monospaced().fontWeight(.medium)
                        Text(a.command).monospaced().foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                        if a.isShell { Text("runs in a shell").font(.caption2).foregroundStyle(.orange) }
                        Spacer()
                        Button { name = a.name; command = a.command } label: { Image(systemName: "pencil") }.buttonStyle(.borderless).help("Edit").frame(width: 24, height: 24)
                        Button { removing = a } label: { Image(systemName: "minus.circle") }.buttonStyle(.borderless).help("Remove").frame(width: 24, height: 24)
                    }
                }
            }
            SwiftUI.Section("Add or change") {
                HStack {
                    TextField("name", text: $name).frame(width: 110)
                    TextField("command, e.g. log --oneline -20", text: $command).onSubmit(save)
                    ActionButton(title: "Save", symbol: "checkmark", key: "alias-save", help: problem ?? "Save the alias", prominent: true, enabled: canAdd, action: save)
                }
                if let p = problem ?? error { Text(p).font(.caption).foregroundStyle(.orange) }
                HStack(spacing: 6) {
                    Text("Ideas:").font(.caption).foregroundStyle(.secondary)
                    ForEach(GitAliases.suggestions.filter { s in !aliases.contains { $0.name == s.name } }) { s in
                        Button(s.name) { name = s.name; command = s.command }.buttonStyle(.bordered).controlSize(.small).help("git \(s.name) = \(s.command)")
                    }
                }
                Text("A command starting with ! runs in a shell. Aliases can't reuse the name of a git command.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .task(id: "\(scope.rawValue)|\(model.current?.url.path ?? "")") { await reload() }
        .task { builtins = await GitAliases.builtinCommands() }
        .confirmationDialog("Remove “git \(removing?.name ?? "")”?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible, presenting: removing) { a in
            Button("Remove", role: .destructive) { remove(a) }
        } message: { a in Text("Its command was “\(a.command)”. You can add it again from the field below.") }
    }

    func reload() async {
        if scope == .local && model.current == nil { scope = .global }
        aliases = await GitAliases.list(scope: scope, in: repoURL); loaded = true
    }
    func save() {
        guard canAdd else { return }
        let n = name, c = command, sc = scope, url = repoURL
        model.ops.run("alias-save", "Saving alias \(n)", serial: false, success: "git \(n) now runs “\(c)”") { _ in
            try await GitAliases.set(n, to: c, scope: sc, in: url)
        }
        Task { try? await Task.sleep(nanoseconds: 400_000_000); await reload(); name = ""; command = "" }
    }
    func remove(_ a: GitAlias) {
        let sc = scope, url = repoURL
        model.ops.run("alias-remove:\(a.name)", "Removing alias \(a.name)", serial: false, success: "Removed git \(a.name)") { _ in
            try await GitAliases.remove(a.name, scope: sc, in: url)
        }
        Task { try? await Task.sleep(nanoseconds: 400_000_000); await reload() }
    }
}
