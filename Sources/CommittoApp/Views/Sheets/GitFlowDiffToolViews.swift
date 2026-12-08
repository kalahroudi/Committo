import SwiftUI
import AppKit
import CommittoCore

// MARK: External diff tool

extension AppModel {
    static let diffToolKey = "externalDiffTool"

    /// The chosen external diff tool, or nil when none is set.
    var diffTool: DiffTool? {
        guard let d = UserDefaults.standard.data(forKey: Self.diffToolKey) else { return nil }
        return try? JSONDecoder().decode(DiffTool.self, from: d)
    }

    func setDiffTool(_ t: DiffTool?) {
        if let t, let d = try? JSONEncoder().encode(t) { UserDefaults.standard.set(d, forKey: Self.diffToolKey) }
        else { UserDefaults.standard.removeObject(forKey: Self.diffToolKey) }
    }

    func openInDiffTool(_ diff: FileDiff, place: ImageDiff.Place) {
        guard let tool = diffTool else {
            ops.post(Notice(kind: .info, title: "No external diff tool chosen", suggestion: "Pick one in Settings → General."))
            return
        }
        guard tool.isInstalled else {
            ops.post(Notice(kind: .error, title: "\(tool.name) was not found", suggestion: tool.program.map { "Install its command-line tool (\($0)) or pick another in Settings → General." }))
            return
        }
        perform("Opening \(diff.path) in \(tool.name)", key: "difftool:\(diff.path)") { try await $0.openInDiffTool(diff, in: place, tool: tool) }
    }
}

/// Icon button that opens one file's diff in the external tool; hidden when none is chosen.
struct ExternalDiffButton: View {
    @Environment(AppModel.self) var model
    let diff: FileDiff
    let place: ImageDiff.Place?
    @AppStorage(AppModel.diffToolKey) private var stored: Data?

    var body: some View {
        if let place, let tool = model.diffTool, stored != nil {
            Button { model.openInDiffTool(diff, place: place) } label: { Image(systemName: "arrow.up.forward.square") }
                .buttonStyle(.borderless).help("Open in \(tool.name)")
        }
    }
}

/// Settings → General: which external diff tool to use.
struct DiffToolSetting: View {
    @Environment(AppModel.self) var model
    @State private var choice = ""
    @State private var template = ""

    var body: some View {
        Picker("External diff tool", selection: $choice) {
            Text("None").tag("")
            ForEach(DiffTool.presets) { t in Text(t.isInstalled ? t.name : "\(t.name) (not installed)").tag(t.id) }
            Text("Custom command…").tag("custom")
        }
        .onChange(of: choice) { _, c in save(c) }
        if choice == "custom" {
            TextField("Command", text: $template, prompt: Text(#"mytool "$LOCAL" "$REMOTE""#))
                .onSubmit { save("custom") }
            let problems = DiffTool.custom(template).templateProblems
            if let p = problems.first { Text(p).font(.caption).foregroundStyle(.orange) }
            else { Text("$LOCAL is the old file, $REMOTE the new one, $MERGED the path in the repository.").font(.caption).foregroundStyle(.secondary) }
        } else if let t = DiffTool.presets.first(where: { $0.id == choice }), !t.isInstalled {
            Text("\(t.program.map { "\($0) was not found on your PATH." } ?? "The app was not found.") Install its command-line tool first.").font(.caption).foregroundStyle(.orange)
        }
        Color.clear.frame(height: 0).onAppear {
            let t = model.diffTool
            choice = t?.id ?? ""; template = t?.id == "custom" ? t?.template ?? "" : ""
        }
        .onChange(of: template) { _, _ in if choice == "custom" { save("custom") } }
    }

    func save(_ c: String) {
        switch c {
        case "": model.setDiffTool(nil)
        case "custom": model.setDiffTool(DiffTool.custom(template).templateProblems.isEmpty ? DiffTool.custom(template) : nil)
        default: model.setDiffTool(DiffTool.presets.first { $0.id == c })
        }
    }
}

// MARK: git-flow

enum GitFlowSheetRequest: Identifiable {
    case setup
    case start(GitFlowKind)
    case finish(String)
    var id: String {
        switch self { case .setup: "setup"; case .start(let k): "start-\(k.rawValue)"; case .finish(let b): "finish-\(b)" }
    }
}

extension AppModel {
    func showGitFlow(_ r: GitFlowSheetRequest, afterDismiss: Bool = false) {
        guard afterDismiss else { gitFlowSheet = r; return }
        afterPalette { self.gitFlowSheet = r }
    }

    func initGitFlow(_ c: GitFlowConfig) {
        perform("Setting up git-flow", key: "gitflow", success: "git-flow is set up: features from \(c.develop), hotfixes from \(c.main)") { try await $0.initGitFlow(c) }
    }

    func startGitFlow(_ kind: GitFlowKind, name: String) {
        let prefix = gitFlow?.prefix(kind) ?? ""
        perform("Starting \(kind.rawValue) \(name)", key: "gitflow", success: "On \(prefix)\(name)") { try await $0.startGitFlow(kind, name: name) }
    }

    func finishGitFlow(_ branch: String, tagMessage: String?, keepBranch: Bool) {
        perform("Finishing \(branch)", key: "gitflow") { [weak self] r in
            let record = try await r.finishGitFlow(branch, tagMessage: tagMessage, keepBranch: keepBranch)
            await MainActor.run {
                var details = "Merged into \(record.moved.keys.sorted().joined(separator: " and "))"
                if let t = record.tag { details += ", tagged \(t)" }
                if !keepBranch { details += ", deleted \(branch)" }
                self?.ops.post(Notice(kind: .success, title: "Finished \(branch)", details: details + ". Push when ready.",
                                      actions: [NoticeAction(title: "Undo") { [weak self] in
                                          self?.perform("Undoing finish of \(branch)", key: "gitflow", success: "Back as it was before finishing \(branch)") {
                                              try await $0.undoGitFlowFinish(record)
                                          }
                                      }]))
            }
        }
    }

    /// The current branch when it is a feature, release or hotfix.
    var currentFlowBranch: String? {
        guard let c = gitFlow, c.classify(status.branch) != nil else { return nil }
        return status.branch
    }
}

/// Git-flow menu for the Branches header: set up, start, finish the current branch.
struct GitFlowMenu: View {
    @Environment(AppModel.self) var model
    var body: some View {
        Menu {
            if model.gitFlow == nil {
                Button("Set up git-flow…", systemImage: "arrow.triangle.branch") { model.showGitFlow(.setup) }
            } else {
                ForEach(GitFlowKind.allCases) { k in
                    Button("Start \(k.rawValue)…", systemImage: symbol(k)) { model.showGitFlow(.start(k)) }
                }
                if let b = model.currentFlowBranch {
                    Divider()
                    Button("Finish \(b)…", systemImage: "flag.checkered") { model.showGitFlow(.finish(b)) }
                }
                Divider()
                Button("git-flow settings…", systemImage: "gearshape") { model.showGitFlow(.setup) }
            }
        } label: { Image(systemName: "arrow.triangle.branch").frame(width: 22, height: 22).contentShape(Rectangle()) }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help("git-flow: feature, release and hotfix branches")
    }

    func symbol(_ k: GitFlowKind) -> String {
        switch k { case .feature: "sparkles"; case .release: "shippingbox"; case .hotfix: "bandage" }
    }
}

struct GitFlowSheet: View {
    @Environment(AppModel.self) var model
    @Environment(\.dismiss) var dismiss
    let request: GitFlowSheetRequest

    var body: some View {
        switch request {
        case .setup: GitFlowSetupView(initial: model.gitFlow ?? defaultConfig) { model.initGitFlow($0); dismiss() } cancel: { dismiss() }
        case .start(let k): GitFlowStartView(kind: k, config: model.gitFlow ?? GitFlowConfig()) { model.startGitFlow(k, name: $0); dismiss() } cancel: { dismiss() }
        case .finish(let b): GitFlowFinishView(branch: b) { msg, keep in model.finishGitFlow(b, tagMessage: msg, keepBranch: keep); dismiss() } cancel: { dismiss() }
        }
    }

    var defaultConfig: GitFlowConfig {
        var c = GitFlowConfig()
        let locals = Set(model.branches.filter { !$0.isRemote }.map(\.name))
        if !locals.contains("main"), locals.contains("master") { c.main = "master" }
        return c
    }
}

struct GitFlowSetupView: View {
    @State var config: GitFlowConfig
    let save: (GitFlowConfig) -> Void
    let cancel: () -> Void
    init(initial: GitFlowConfig, save: @escaping (GitFlowConfig) -> Void, cancel: @escaping () -> Void) {
        _config = State(initialValue: initial); self.save = save; self.cancel = cancel
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("git-flow", systemImage: "arrow.triangle.branch").font(.title3.weight(.semibold))
            Text("Features branch off develop; releases and hotfixes are merged into the main branch with a version tag. Settings are saved in this repository's config, the same keys the git-flow tool uses.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Form {
                TextField("Production branch", text: $config.main)
                TextField("Development branch", text: $config.develop)
                TextField("Feature prefix", text: $config.feature)
                TextField("Release prefix", text: $config.release)
                TextField("Hotfix prefix", text: $config.hotfix)
                TextField("Version tag prefix", text: $config.versionTag)
            }.formStyle(.grouped)
            Text("If \(config.develop) doesn't exist it is created from \(config.main).").font(.caption).foregroundStyle(.secondary)
            HStack { Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button("Save") { save(config) }.keyboardShortcut(.defaultAction).disabled(config.main.isEmpty || config.develop.isEmpty)
            }
        }.padding(20).frame(width: 460)
    }
}

struct GitFlowStartView: View {
    let kind: GitFlowKind
    let config: GitFlowConfig
    let start: (String) -> Void
    let cancel: () -> Void
    @State private var name = ""
    var trimmed: String { name.trimmingCharacters(in: .whitespaces) }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Start \(kind.rawValue)").font(.title3.weight(.semibold))
            TextField(kind.tags ? "Version" : "Name", text: $name, prompt: Text(kind.tags ? "1.4.0" : "login-form"))
                .textFieldStyle(.roundedBorder).onSubmit { if !trimmed.isEmpty { start(trimmed) } }
            Text("Creates \(config.prefix(kind))\(trimmed.isEmpty ? "…" : trimmed) from \(config.base(kind)) and switches to it.\(kind.tags ? " Finishing tags it \(config.versionTag)\(trimmed.isEmpty ? "…" : trimmed)." : "")")
                .font(.caption).foregroundStyle(.secondary)
            HStack { Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button("Start") { start(trimmed) }.keyboardShortcut(.defaultAction).disabled(trimmed.isEmpty || trimmed.contains(" "))
            }
        }.padding(20).frame(width: 420)
    }
}

struct GitFlowFinishView: View {
    @Environment(AppModel.self) var model
    let branch: String
    let finish: (String?, Bool) -> Void
    let cancel: () -> Void
    @State private var steps: [GitFlowStep] = []
    @State private var tagMessage = ""
    @State private var keep = false
    @State private var failure: String?

    var tags: Bool { steps.contains { if case .tag = $0.action { true } else { false } } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Finish \(branch)", systemImage: "flag.checkered").font(.title3.weight(.semibold))
            if let failure { Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(steps.enumerated()), id: \.offset) { i, s in
                    Text("\(i + 1). \(s.text)").font(.callout)
                }
            }
            if tags { TextField("Tag message", text: $tagMessage, prompt: Text("Release notes (optional)")) }
            Toggle("Keep the branch", isOn: $keep).onChange(of: keep) { _, _ in Task { await load() } }
            Text("Every merge is checked first; if one would conflict, nothing changes. Undo is in the notice afterwards. Nothing is pushed.")
                .font(.caption).foregroundStyle(.secondary)
            if !model.status.isClean {
                Label("Commit or stash your changes first: finishing switches branches.", systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
            }
            HStack { Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button("Finish") { finish(tagMessage.isEmpty ? nil : tagMessage, keep) }.keyboardShortcut(.defaultAction)
                    .disabled(steps.isEmpty || !model.status.isClean)
            }
        }
        .padding(20).frame(width: 480)
        .task { await load() }
    }

    func load() async {
        guard let r = model.current else { return }
        do { steps = try await r.gitFlowFinishPlan(branch, keepBranch: keep); failure = nil }
        catch { failure = (error as? LocalizedError)?.errorDescription ?? "\(error)" }
    }
}
