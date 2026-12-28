import SwiftUI
import CommittoCore

/// A stash in the Branches list: message, branch, age and file count, with its actions.
struct StashRow: View {
    @Environment(AppModel.self) var model
    let stash: Stash
    let onBranch: () -> Void
    let onDrop: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "tray.full").foregroundStyle(.secondary).frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(stash.message).lineLimit(1)
                Text(StashRow.caption(stash)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if model.ops.isRunning(model.stashKey(stash)) { ProgressView().controlSize(.mini) }
            Menu { StashMenu(stash: stash, onBranch: onBranch, onDrop: onDrop) } label: {
                Image(systemName: "ellipsis.circle").frame(width: 26, height: 26).contentShape(Rectangle())
            }.menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width: 30).help("Stash actions")
        }
        .frame(minHeight: 32)
        .contentShape(Rectangle())
        .contextMenu { StashMenu(stash: stash, onBranch: onBranch, onDrop: onDrop) }
    }

    static func caption(_ s: Stash) -> String {
        var parts = [s.branch.map { "on \($0)" } ?? "detached", s.date.relative]
        if let n = s.fileCount { parts.append("\(n) file\(n == 1 ? "" : "s")") }
        return parts.joined(separator: " · ")
    }
}

struct StashMenu: View {
    @Environment(AppModel.self) var model
    let stash: Stash
    let onBranch: () -> Void
    let onDrop: () -> Void
    var body: some View {
        let busy = model.ops.isRunning(model.stashKey(stash))
        Group {
            Button("Apply", systemImage: "tray.and.arrow.up") { model.applyStash(stash, pop: false) }
            Button("Pop (apply and remove)", systemImage: "tray.and.arrow.up.fill") { model.applyStash(stash, pop: true) }
            Button("Apply to new branch…", systemImage: "arrow.triangle.branch") { onBranch() }
            Divider()
            Button("Copy message", systemImage: "text.quote") { model.copyToPasteboard(stash.message) }
            Divider()
            Button("Drop…", role: .destructive) { onDrop() }
        }.disabled(busy)
    }
}

/// The selected stash: what it holds (tracked changes and untracked files) as read-only diffs, with its actions.
struct StashDetail: View {
    @Environment(AppModel.self) var model
    let stash: Stash
    let onBranch: () -> Void
    let onDrop: () -> Void
    var onClose: (() -> Void)? = nil
    @State private var files: [FileDiff]?
    @State private var selected: String?
    @State private var failed = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if failed { EmptyState(symbol: "exclamationmark.triangle", title: "Couldn't read this stash", message: "It may have been dropped elsewhere. Refresh with ⌘R.") }
            else if let files {
                if files.isEmpty { EmptyState(symbol: "tray", title: "Empty stash", message: "This stash holds no file changes.") }
                else {
                    HSplitView {
                        List(files, selection: $selected) { f in
                            HStack(spacing: 6) {
                                Text((f.path as NSString).lastPathComponent).lineLimit(1)
                                if f.isNewFile { Chip(text: "new", tint: .green) }
                                Spacer()
                                Text("+\(f.additions)").foregroundStyle(.green); Text("−\(f.deletions)").foregroundStyle(.red)
                            }.font(.caption).tag(f.path).help(f.path)
                            .contextMenu {
                                Button("Restore only this file", systemImage: "tray.and.arrow.up") {
                                    // Untracked files live in the stash's third parent.
                                    model.restoreFile = RestoreFileTarget(path: f.path, commit: stash.hasUntracked && f.isNewFile ? stash.hash + "^3" : stash.hash,
                                                                          label: "stash “\(stash.message)”")
                                }.disabled(f.header.contains("\ndeleted file mode"))
                                Button("Copy path", systemImage: "doc.on.doc") { model.copyToPasteboard(f.path) }
                            }
                        }.listStyle(.inset).frame(minWidth: 200, idealWidth: 240, maxWidth: 340)
                        Group {
                            if let f = files.first(where: { $0.path == selected }) { DiffView(diff: f.readOnly, staged: false) }
                            else { EmptyState(symbol: "doc.text.magnifyingglass", title: "Select a file", message: "See what the stash changes in it.") }
                        }.frame(minWidth: 320)
                    }
                }
            } else { LoadingState(title: "Reading stash…") }
        }
        .task(id: stash.hash) { await load() }
    }

    var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(stash.message).font(.headline).lineLimit(2)
                Spacer()
                Chip(text: stash.shortHash, tint: Theme.accent)
                if let onClose {
                    Button(action: onClose) { Image(systemName: "xmark").frame(width: 22, height: 22).contentShape(Rectangle()) }
                        .buttonStyle(.borderless).help("Close")
                }
            }
            HStack(spacing: 12) {
                Label(stash.branch ?? "detached HEAD", systemImage: "arrow.triangle.branch")
                Label(stash.date.formatted(date: .abbreviated, time: .shortened), systemImage: "calendar")
                if let n = stash.fileCount { Label("\(n) file\(n == 1 ? "" : "s")", systemImage: "doc.on.doc") }
            }.font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                let key = model.stashKey(stash)
                ActionButton(title: "Apply", symbol: "tray.and.arrow.up", key: key, help: "Apply the changes and keep the stash") { model.applyStash(stash, pop: false) }
                ActionButton(title: "Pop", symbol: "tray.and.arrow.up.fill", key: key, help: "Apply the changes and remove the stash (kept if there are conflicts)") { model.applyStash(stash, pop: true) }
                ActionButton(title: "To New Branch…", symbol: "arrow.triangle.branch", key: key, help: "git stash branch: new branch at the commit the stash was made on, with the stash applied", showTitle: false) { onBranch() }
                Spacer()
                ActionButton(title: "Drop…", symbol: "trash", key: key, help: "Delete this stash", showTitle: false) { onDrop() }
            }
        }.padding(12)
    }

    func load() async {
        files = nil; failed = false
        guard let r = model.current else { return }
        do {
            let got = try await r.stashShow(stash.hash)
            guard !Task.isCancelled else { return }
            files = got
            if selected == nil || !got.contains(where: { $0.path == selected }) { selected = got.first?.path }
        } catch { if !Task.isCancelled { failed = true } }
    }
}
