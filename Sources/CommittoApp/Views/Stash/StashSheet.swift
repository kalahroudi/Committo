import SwiftUI
import CommittoCore

/// Save changes to a stash: optional message, untracked files, keep the index, or only some files.
struct StashSheet: View {
    @Environment(AppModel.self) var model
    @Environment(\.dismiss) var dismiss
    @State private var message = ""
    @State private var includeUntracked = true
    @State private var keepIndex = false
    @State private var onlySelected = false
    @State private var chosen = Set<String>()
    @FocusState private var focused: Bool

    /// One row per path (a file can be both staged and unstaged); conflicted files can't be stashed.
    var files: [FileChange] {
        var seen = Set<String>()
        return model.status.changes.filter { $0.kind != .conflicted && seen.insert($0.path).inserted }
    }
    var hasStaged: Bool { model.status.stagedTotal > 0 }
    var valid: Bool { !model.status.hasConflicts && !model.status.isClean && (!onlySelected || !chosen.isEmpty) }
    var chosenUntracked: Bool { files.contains { $0.kind == .untracked && chosen.contains($0.path) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Stash changes").font(.title3.weight(.semibold))
            Text("Saves your changes on \(model.status.branch) and cleans the working copy. Apply them again from Changes, under Stashes.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextField("Message (optional)", text: $message).textFieldStyle(.roundedBorder).focused($focused).onSubmit(save)
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Include new (untracked) files", isOn: $includeUntracked)
                Toggle("Keep staged changes in the working copy too", isOn: $keepIndex).disabled(!hasStaged)
                    .help("git stash --keep-index: staged changes are stashed and also left in place")
                Toggle("Only selected files", isOn: $onlySelected)
            }
            if onlySelected { picker }
            if model.status.hasConflicts {
                Label("Resolve the conflicted files first; git can't stash while a merge is unfinished.", systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
            } else if onlySelected && chosenUntracked && !includeUntracked {
                Label("New files you picked are included anyway.", systemImage: "info.circle").font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                ActionButton(title: onlySelected ? "Stash \(chosen.count) File\(chosen.count == 1 ? "" : "s")" : "Stash", symbol: "tray.and.arrow.down",
                             key: "stash", help: "Save to a new stash", prominent: true, enabled: valid, action: save)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20).frame(width: 480)
        .onAppear {
            focused = true
            if !model.stashPreselect.isEmpty { chosen = model.stashPreselect; onlySelected = true; model.stashPreselect = [] }
        }
    }

    var picker: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("\(chosen.count) of \(files.count) selected").font(.caption).foregroundStyle(.secondary)
                if model.status.isTruncated { Text("(first \(files.count) changes shown)").font(.caption).foregroundStyle(.tertiary) }
                Spacer()
                Button("All", systemImage: "checklist.checked") { chosen = Set(files.map(\.path)) }.buttonStyle(.borderless).labelStyle(.iconOnly).help("All")
                Button("None", systemImage: "checklist.unchecked") { chosen = [] }.buttonStyle(.borderless).labelStyle(.iconOnly).help("None")
            }
            List(files) { f in
                Toggle(isOn: Binding(get: { chosen.contains(f.path) }, set: { if $0 { chosen.insert(f.path) } else { chosen.remove(f.path) } })) {
                    HStack(spacing: 6) {
                        Text(f.kind.rawValue).font(.system(size: 10, weight: .bold, design: .monospaced)).foregroundStyle(.secondary).frame(width: 12)
                        Text((f.path as NSString).lastPathComponent)
                        Text((f.path as NSString).deletingLastPathComponent).font(.caption).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.head)
                    }
                }.toggleStyle(.checkbox)
            }
            .listStyle(.bordered(alternatesRowBackgrounds: true)).frame(height: 200)
        }
    }

    func save() {
        guard valid, !model.ops.isRunning("stash") else { return }
        model.saveStash(message: message, includeUntracked: includeUntracked, keepIndex: keepIndex && hasStaged,
                        paths: onlySelected ? files.map(\.path).filter(chosen.contains) : []) { dismiss() }
    }
}
