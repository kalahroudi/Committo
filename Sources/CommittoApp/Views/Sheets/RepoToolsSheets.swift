import SwiftUI
import CommittoCore

/// Picks the sheet for a repository tool.
enum RepoToolSheets {
    @ViewBuilder static func view(_ t: RepoToolSheet) -> some View {
        switch t {
        case .addSubmodule: AddSubmoduleSheet()
        case .removeSubmodule(let s): RemoveSubmoduleSheet(submodule: s)
        case .orphan: OrphanBranchSheet()
        case .maintenance: MaintenanceSheet()
        case .sparse: SparseSheet()
        case .lfsPrune: LFSPruneSheet()
        }
    }
}

/// Add a submodule: URL, folder, optional branch.
struct AddSubmoduleSheet: View {
    @Environment(AppModel.self) var model
    @Environment(\.dismiss) var dismiss
    @State private var url = ""
    @State private var path = ""
    @State private var branch = ""
    @State private var problem: String?
    @FocusState private var focused: Bool

    var urlTrimmed: String { url.trimmingCharacters(in: .whitespacesAndNewlines) }
    var pathTrimmed: String { path.trimmingCharacters(in: .whitespaces) }
    var valid: Bool { !urlTrimmed.isEmpty && !pathTrimmed.isEmpty && problem == nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add a submodule").font(.title3.weight(.semibold))
            Text("Clones another repository into a folder of this one and records the commit it is at. Commit the result to share it.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextField("Repository URL (https://… or git@…)", text: $url).textFieldStyle(.roundedBorder).focused($focused)
                .onChange(of: url) { _, v in if path.isEmpty || path == suggested(from: oldURL) { path = suggested(from: v) }; oldURL = v }
            TextField("Folder, e.g. vendor/lib", text: $path).textFieldStyle(.roundedBorder)
                .onChange(of: path) { _, _ in Task { await check() } }
            TextField("Branch to follow (optional)", text: $branch).textFieldStyle(.roundedBorder)
            if let problem { Label(problem, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                ActionButton(title: "Add Submodule", symbol: "shippingbox", key: "submodule-add", help: valid ? "git submodule add" : "Enter the URL and a free folder", prominent: true, enabled: valid) {
                    model.addSubmodule(url: urlTrimmed, path: pathTrimmed, branch: branch.trimmingCharacters(in: .whitespaces).isEmpty ? nil : branch)
                    dismiss()
                }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20).frame(width: 480).onAppear { focused = true }
    }

    @State private var oldURL = ""
    func suggested(from url: String) -> String {
        let last = url.trimmingCharacters(in: .whitespacesAndNewlines).split(whereSeparator: { $0 == "/" || $0 == ":" }).last.map(String.init) ?? ""
        return last.hasSuffix(".git") ? String(last.dropLast(4)) : last
    }
    func check() async {
        guard let r = model.current, !pathTrimmed.isEmpty else { problem = nil; return }
        let p = await r.newSubmodulePathProblem(pathTrimmed)
        problem = p.map { "That folder won't work: \($0)." }
    }
}

/// Remove a submodule, saying what would be lost when it has local work.
struct RemoveSubmoduleSheet: View {
    @Environment(AppModel.self) var model
    @Environment(\.dismiss) var dismiss
    let submodule: Submodule
    @State private var risks: [String]?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Remove submodule \(submodule.path)?").font(.title3.weight(.semibold))
            Text("The folder leaves the working copy and .gitmodules loses its entry; both changes are staged for you to commit. The submodule's history stays in .git/modules, so adding it back is quick.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let risks {
                if risks.isEmpty {
                    Label("Nothing is lost: no local changes, nothing unpushed.", systemImage: "checkmark.circle").font(.callout).foregroundStyle(.green)
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        Label("This folder has work that exists nowhere else:", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.callout.weight(.medium))
                        ForEach(risks, id: \.self) { Text("• \($0)").font(.callout) }
                        Text("Changes and untracked files in the folder are deleted with it. Unpushed commits stay in .git/modules.").font(.caption).foregroundStyle(.secondary)
                    }
                }
            } else { HStack { ProgressView().controlSize(.small); Text("Checking for local work…").foregroundStyle(.secondary) } }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                ActionButton(title: (risks ?? []).isEmpty ? "Remove" : "Remove and Lose Changes", symbol: "trash", key: "submodule-remove:\(submodule.path)",
                             help: "git submodule deinit + git rm", prominent: true, enabled: risks != nil) {
                    model.removeSubmodule(submodule, force: !(risks ?? []).isEmpty); dismiss()
                }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20).frame(width: 480)
        .task { risks = (try? await model.current?.submoduleRemovalRisk(submodule.path)) ?? [] }
    }
}

/// New branch with no history.
struct OrphanBranchSheet: View {
    @Environment(AppModel.self) var model
    @Environment(\.dismiss) var dismiss
    @State private var name = ""
    @State private var removeFiles = false
    @State private var problem: String?
    @FocusState private var focused: Bool
    var trimmed: String { name.trimmingCharacters(in: .whitespaces) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New branch with no history").font(.title3.weight(.semibold))
            Text("An orphan branch shares no commits with \(model.status.branch.isEmpty ? "this one" : model.status.branch): its first commit is its root. Useful for gh-pages, docs or a fresh start.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextField("Branch name, e.g. gh-pages", text: $name).textFieldStyle(.roundedBorder).focused($focused).onSubmit(create)
                .onChange(of: name) { _, _ in Task { problem = await model.current?.newBranchProblem(trimmed) } }
            Toggle("Also remove the current files from the folder", isOn: $removeFiles)
                .help("Without this the files stay as new, uncommitted files")
            Text(removeFiles ? "Your files and uncommitted changes are saved in a snapshot first (Time Machine, 30 days)."
                             : "Your files stay in the folder as new files; nothing is deleted.")
                .font(.caption).foregroundStyle(.secondary)
            if !trimmed.isEmpty, let problem { Text("Not usable: \(problem)").font(.caption).foregroundStyle(.orange) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                ActionButton(title: "Create Branch", symbol: "plus.square.dashed", key: "orphan", help: "git checkout --orphan", prominent: true, enabled: !trimmed.isEmpty && problem == nil, action: create)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20).frame(width: 460).onAppear { focused = true }
    }
    func create() { guard !trimmed.isEmpty, problem == nil else { return }; model.createOrphanBranch(trimmed, removeFiles: removeFiles); dismiss() }
}

/// gc, repack, prune and fsck with results in plain language.
struct MaintenanceSheet: View {
    @Environment(AppModel.self) var model
    @Environment(\.dismiss) var dismiss
    @State private var size: Int64?
    @State private var confirm: MaintenanceTask?
    @State private var pruneCount: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Repository maintenance").font(.title3.weight(.semibold))
            Text(size.map { "The object store takes \(ByteCountFormatter.string(fromByteCount: $0, countStyle: .file)). Git does most of this by itself; run these after big imports or when the repository feels slow." }
                 ?? "Reading the repository size…").font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ForEach(MaintenanceTask.allCases) { row($0) }
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }
        }
        .padding(20).frame(width: 540)
        .task(id: model.maintenanceReports.count) { size = await model.current?.objectStoreSize() }
        .confirmationDialog(confirm.map { "\($0.title)?" } ?? "", isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }), titleVisibility: .visible, presenting: confirm) { t in
            Button(t.title, role: .destructive) { model.runMaintenance(t) }
        } message: { t in
            Text(t == .prune ? "\(pruneCount.map { "\($0) unreachable object\($0 == 1 ? "" : "s") older than two weeks will be deleted. " } ?? "")Commits you reset away or deleted branches older than that can't be recovered afterwards."
                 : "Reflog entries older than 90 days and unreachable objects older than two weeks are deleted. Recent undo and Time Machine points stay.")
        }
    }

    func row(_ t: MaintenanceTask) -> some View {
        let report = model.maintenanceReports[t]
        return HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(t.title).fontWeight(.medium)
                Text(t.explanation).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let report {
                    Label(report.headline, systemImage: report.healthy ? "checkmark.circle" : "exclamationmark.triangle.fill")
                        .font(.callout).foregroundStyle(report.healthy ? .green : .orange)
                    ForEach(report.findings, id: \.self) { Text("• \($0)").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                    if !report.healthy {
                        Text("Try fetching from the remote first; if objects stay missing, clone again and copy your uncommitted work over.").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Spacer()
            ActionButton(title: report == nil ? "Run" : "Run Again", symbol: t == .fsck ? "stethoscope" : "wand.and.stars", key: "maintenance:\(t.rawValue)",
                         help: t.deletesData ? "Asks first: deletes data that can't be recovered" : "Runs git \(t.rawValue)") {
                if t == .prune { Task { pruneCount = try? await model.current?.prunePreview(); confirm = t } }
                else if t.deletesData { confirm = t } else { model.runMaintenance(t) }
            }
        }
        .padding(10).background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
    }
}

/// Limit the working folder to some directories (cone-mode sparse checkout).
struct SparseSheet: View {
    @Environment(AppModel.self) var model
    @Environment(\.dismiss) var dismiss
    @State private var state: SparseState?
    @State private var text = ""
    var dirs: [String] { text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Sparse checkout").font(.title3.weight(.semibold))
            Text("Keep only some folders in the working copy (plus the files at the top level). Other files stay in history and come back when you change this list or turn it off. Useful for huge repositories.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let state {
                Label(state.enabled ? "On: \(state.directories.count) folder\(state.directories.count == 1 ? "" : "s")" : "Off: every file is checked out",
                      systemImage: state.enabled ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle").font(.callout)
            }
            Text("Folders to keep, one per line").font(.caption).foregroundStyle(.secondary)
            TextEditor(text: $text).font(.system(.body, design: .monospaced)).frame(height: 120)
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.secondary.opacity(0.3)))
            HStack {
                if state?.enabled == true {
                    ActionButton(title: "Turn Off", symbol: "arrow.uturn.backward", key: "sparse", help: "Bring every file back") { model.disableSparse(); dismiss() }
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                ActionButton(title: "Apply", symbol: "checkmark", key: "sparse", help: "git sparse-checkout set --cone", prominent: true, enabled: !dirs.isEmpty) {
                    model.setSparse(dirs); dismiss()
                }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20).frame(width: 480)
        .task { let s = await model.current?.sparseState(); state = s; text = (s?.directories ?? []).joined(separator: "\n") }
    }
}

/// Delete old local copies of LFS files, after showing how many and how big.
struct LFSPruneSheet: View {
    @Environment(AppModel.self) var model
    @Environment(\.dismiss) var dismiss
    @State private var verify = true
    @State private var report: LFSPruneReport?
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Clean up old LFS files").font(.title3.weight(.semibold))
            Text("Git LFS keeps a local copy of every version you ever downloaded. This deletes the ones no recent commit or unpushed work needs.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Toggle("Only delete files the LFS server has", isOn: $verify).help("--verify-remote: a deleted file can always be downloaded again")
            if let failure { Label(failure, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange) }
            else if let report { Text(report.summary).font(.callout.weight(.medium)) }
            else { HStack { ProgressView().controlSize(.small); Text("Checking what can go…").foregroundStyle(.secondary) } }
            if !verify { Text("Without the check, a file nobody uploaded is gone for good.").font(.caption).foregroundStyle(.orange) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                ActionButton(title: report.map { $0.prunable > 0 ? "Delete \($0.prunable) File\($0.prunable == 1 ? "" : "s")" : "Nothing to Delete" } ?? "Delete",
                             symbol: "trash", key: "lfs-prune", help: "git lfs prune", prominent: true, enabled: (report?.prunable ?? 0) > 0) {
                    model.lfsPrune(verifyRemote: verify, expected: report); dismiss()
                }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20).frame(width: 480)
        .task(id: verify) {
            report = nil; failure = nil
            do { report = try await model.current?.lfsPrunePreview(verifyRemote: verify) }
            catch { failure = GitErrorExplainer.explain(error).title }
        }
    }
}

/// Branches header menu: the less common repository tools.
struct RepoToolsMenu: View {
    @Environment(AppModel.self) var model
    var body: some View {
        Menu {
            Button("New branch with no history…", systemImage: "plus.square.dashed") { model.repoTool = .orphan }
            Button("Add submodule…", systemImage: "shippingbox") { model.repoTool = .addSubmodule }
            Button("Sparse checkout…", systemImage: "line.3.horizontal.decrease.circle") { model.repoTool = .sparse }
            Divider()
            Button("Repository maintenance…", systemImage: "wrench.and.screwdriver") { model.repoTool = .maintenance }
        } label: { Image(systemName: "ellipsis.circle").frame(width: 22, height: 22).contentShape(Rectangle()) }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help("More: orphan branch, submodules, sparse checkout, maintenance")
    }
}
