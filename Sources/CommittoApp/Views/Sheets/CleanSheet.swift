import SwiftUI
import CommittoCore

/// Clean untracked files: the `git clean -n` dry run as a checklist with sizes. Only checked items are removed,
/// and they are saved in a snapshot first, so Undo (or Time Machine) brings them back.
struct CleanSheet: View {
    @Environment(AppModel.self) var model
    @Environment(\.dismiss) var dismiss

    enum Scope: String, CaseIterable, Identifiable {
        case untracked = "Untracked", withIgnored = "Untracked and ignored", onlyIgnored = "Only ignored"
        var id: String { rawValue }
        var symbol: String { switch self { case .untracked: "questionmark.square.dashed"; case .withIgnored: "square.stack.3d.up"; case .onlyIgnored: "eye.slash" } }
    }
    @State private var scope: Scope = .untracked
    @State private var directories = true
    @State private var items: [CleanCandidate]?
    @State private var checked: Set<String> = []
    @State private var loadError: String?
    @State private var confirming = false

    var options: CleanOptions { CleanOptions(directories: directories, ignored: scope == .withIgnored, onlyIgnored: scope == .onlyIgnored) }
    var chosen: [CleanCandidate] { (items ?? []).filter { checked.contains($0.path) } }
    var chosenSize: Int64 { chosen.reduce(0) { $0 + $1.size } }
    var chosenFiles: Int { chosen.reduce(0) { $0 + $1.fileCount } }
    func bytes(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Clean working copy", systemImage: "xmark.bin").font(.title3.weight(.semibold))
                Spacer()
                Button("Reload", systemImage: "arrow.clockwise") { Task { await load() } }.labelStyle(.iconOnly).buttonStyle(.borderless).help("Run the dry run again")
            }
            HStack(spacing: 12) {
                Picker("Include", selection: $scope) { ForEach(Scope.allCases) { Label($0.rawValue, systemImage: $0.symbol).tag($0) } }
                    .pickerStyle(.segmented).labelsHidden().help("Which files the dry run lists (git clean, -x, -X)")
                Toggle(isOn: $directories) { Label("Folders", systemImage: "folder") }.toggleStyle(.checkbox).help("Include untracked folders (git clean -d)")
            }
            Group {
                if let loadError { Label(GitErrorExplainer.explain(message: loadError).title, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).frame(maxWidth: .infinity, minHeight: 200) }
                else if let items {
                    if items.isEmpty { EmptyState(symbol: "checkmark.seal", title: "Nothing to clean", message: scope == .untracked ? "No untracked files. Include ignored files to see build output and caches." : "No files match.") }
                    else { list(items) }
                } else { LoadingState(title: "Running a dry run…") }
            }.frame(minHeight: 240, maxHeight: 380)
            if let items, !items.isEmpty {
                HStack(spacing: 12) {
                    Button("All", systemImage: "checkmark.square") { checked = Set(items.map(\.path)) }.help("Check all")
                    Button("None", systemImage: "square") { checked = [] }.help("Uncheck all")
                    Spacer()
                    Text("\(chosen.count) of \(items.count) · \(chosenFiles.formatted()) file\(chosenFiles == 1 ? "" : "s") · \(bytes(chosenSize))")
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }.buttonStyle(.borderless).labelStyle(.iconOnly)
            }
            Label("Checked items are saved in a snapshot first. Undo in the notice, or Time Machine for 30 days, brings them back.", systemImage: "clock.arrow.circlepath")
                .font(.caption).foregroundStyle(.secondary)
            HStack { Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                ActionButton(title: chosen.isEmpty ? "Clean" : "Clean \(chosen.count), \(bytes(chosenSize))", symbol: "xmark.bin.fill", key: "clean",
                             help: "Remove the checked items from disk", prominent: true, enabled: !chosen.isEmpty) { confirming = true }
            }
        }
        .padding(22).frame(width: 620)
        .task(id: options) { await load() }
        .confirmationDialog("Remove \(chosen.count) item\(chosen.count == 1 ? "" : "s") from disk?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Remove \(chosenFiles.formatted()) file\(chosenFiles == 1 ? "" : "s") (\(bytes(chosenSize)))", role: .destructive) {
                model.clean(chosen, options: options) { dismiss() }
            }
        } message: {
            Text("\(chosen.prefix(4).map(\.path).joined(separator: ", "))\(chosen.count > 4 ? " and \(chosen.count - 4) more" : "") will be deleted. A snapshot is saved first: Undo or Time Machine restores them. Empty folders aren't kept.")
        }
    }

    func list(_ items: [CleanCandidate]) -> some View {
        List(items) { c in
            Toggle(isOn: Binding(get: { checked.contains(c.path) }, set: { if $0 { checked.insert(c.path) } else { checked.remove(c.path) } })) {
                HStack(spacing: 8) {
                    Image(systemName: c.isDirectory ? "folder" : "doc").foregroundStyle(c.isIgnored ? Color.secondary : Color.green).frame(width: 16)
                    Text(c.path).lineLimit(1).truncationMode(.middle)
                    if c.isIgnored { Chip(text: "ignored", symbol: "eye.slash", tint: .secondary) }
                    Spacer()
                    if c.isDirectory { Text("\(c.fileCount.formatted()) files").font(.caption).foregroundStyle(.tertiary) }
                    Text(bytes(c.size)).font(.caption).foregroundStyle(.secondary).monospacedDigit().frame(width: 70, alignment: .trailing)
                }.frame(minHeight: 24).contentShape(Rectangle())
            }.toggleStyle(.checkbox)
        }.listStyle(.inset)
    }

    func load() async {
        guard let r = model.current else { return }
        items = nil; loadError = nil
        do {
            let got = try await r.cleanPreview(options)
            guard !Task.isCancelled else { return }
            items = got
            // Untracked files start checked; ignored ones (build output, caches, secrets like .env) must be chosen.
            checked = Set(got.filter { !$0.isIgnored }.map(\.path))
        } catch { if !Task.isCancelled { loadError = error.localizedDescription } }
    }
}

/// Working-copy snapshots (from clean, delete and restore) in Time Machine, newest first, each restorable.
struct FileSnapshotsStrip: View {
    @Environment(AppModel.self) var model
    @State private var snapshots: [FileSnapshotInfo] = []

    var body: some View {
        Group {
            if !snapshots.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "doc.on.doc").foregroundStyle(.secondary)
                    Text("Saved files").font(.callout.weight(.semibold))
                    Menu {
                        ForEach(snapshots.prefix(30)) { s in
                            Button("\(s.label) · \(s.fileCount) file\(s.fileCount == 1 ? "" : "s") · \(s.date.relative)", systemImage: "arrow.uturn.backward") { restore(s) }
                        }
                    } label: { Text("\(snapshots.count) snapshot\(snapshots.count == 1 ? "" : "s")") }
                    .menuStyle(.borderlessButton).fixedSize().help("Put files saved before a clean, delete or restore back into the working copy")
                    Spacer()
                    Text("Kept 30 days").font(.caption).foregroundStyle(.tertiary)
                }.padding(.horizontal, 12).padding(.vertical, 8).background(.bar)
            }
        }
        .task(id: "\(model.current?.url.path ?? "")#\(model.statusVersion)") {
            snapshots = (try? await model.current?.fileSnapshots()) ?? []
        }
    }

    func restore(_ s: FileSnapshotInfo) {
        model.perform("Restoring saved files", key: "restore-snapshot:\(s.ref)", success: "Restored \(s.fileCount) file\(s.fileCount == 1 ? "" : "s")") { r in
            try await r.restoreFiles(try await r.fileSnapshot(ref: s.ref))
        }
    }
}
