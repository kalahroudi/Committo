import SwiftUI
import CommittoCore

/// What the Changes list can do with its selection: the right-click menu, the keyboard and the multi-selection panel.
extension ChangesView {
    static func folderTag(_ path: String, staged: Bool) -> String { "dir:\(staged ? "s" : "w"):\(path)" }

    /// The changes behind list ids; a folder stands for every file under it in its section.
    func changes(_ ids: Set<String>) -> [FileChange] {
        let folders = ids.filter { $0.hasPrefix("dir:") }.map { (staged: $0.hasPrefix("dir:s:"), prefix: String($0.dropFirst(6)) + "/") }
        return model.status.changes.filter { c in
            ids.contains(c.id) || folders.contains { $0.staged == c.staged && c.kind != .conflicted && c.path.hasPrefix($0.prefix) }
        }
    }

    /// Double-click and Return: resolve a conflict, else move between staged and unstaged.
    func primary(_ ids: Set<String>) {
        let t = changes(ids)
        if t.count == 1, t[0].kind == .conflicted { model.openMergeEditor(t[0].path) }
        else if t.contains(where: { !$0.staged }) { model.stage(t) }
        else { model.unstage(t) }
    }

    func askDiscard(_ t: [FileChange]) {
        let t = t.filter { $0.kind != .conflicted }
        if !t.isEmpty { discarding = t }
    }

    func discardTitle(_ t: [FileChange]) -> String {
        t.count == 1 ? "Discard changes to \((t[0].path as NSString).lastPathComponent)?" : "Discard changes to \(AppModel.files(Set(t.map(\.path)).count))?"
    }

    func discardMessage(_ t: [FileChange]) -> String {
        let new = t.filter { $0.kind == .untracked || ($0.staged && $0.kind == .added) }.count
        var s = new == 0 ? "Your edits are thrown away." : new == t.count ? "New files are deleted from disk."
            : "Your edits are thrown away and \(AppModel.files(new)) that \(new == 1 ? "is" : "are") new get deleted."
        if t.contains(where: \.staged) { s += " Staged files go back to the last commit." }
        return s + " A copy is saved first; Undo in the notice brings it back."
    }

    @ViewBuilder func changeMenu(_ ids: Set<String>) -> some View {
        let t = changes(ids)
        if t.isEmpty { EmptyView() }
        else if t.allSatisfy({ $0.kind == .conflicted }) { conflictMenu(t) }
        else { fileMenu(t.filter { $0.kind != .conflicted }) }
    }

    @ViewBuilder func conflictMenu(_ t: [FileChange]) -> some View {
        let paths = t.map(\.path), one = t.count == 1 ? t.first : nil
        if let f = one {
            Button("Resolve…", systemImage: "arrow.triangle.merge") { model.openMergeEditor(f.path) }
            Divider()
        }
        Button("Use my version", systemImage: "arrow.left.circle") { model.resolve(paths, using: .ours) }
        Button("Use their version", systemImage: "arrow.right.circle") { model.resolve(paths, using: .theirs) }
        Button("Mark as resolved", systemImage: "checkmark.circle") { model.resolve(paths, using: nil) }
        Divider()
        if let f = one { Button("Open in external merge tool", systemImage: "arrow.up.forward.app") { model.openExternalMergeTool(f.path) } }
        openItems(paths)
    }

    @ViewBuilder func openItems(_ paths: [String]) -> some View {
        if let r = model.current {
            let urls = paths.map { r.url.appendingPathComponent($0) }
            // Ten editor windows at most: a select-all must not open thousands.
            if urls.count <= 10 { Button("Open in editor", systemImage: "square.and.pencil") { urls.forEach { model.openEditor($0) } } }
            Button("Reveal in Finder", systemImage: "folder") { NSWorkspace.shared.activateFileViewerSelecting(urls) }
        }
        Button(paths.count == 1 ? "Copy path" : "Copy \(paths.count) paths", systemImage: "doc.on.doc") { model.copyToPasteboard(paths.joined(separator: "\n")) }
    }

    @ViewBuilder func fileMenu(_ t: [FileChange]) -> some View {
        let paths = Array(Set(t.map(\.path))).sorted(), one = t.count == 1 ? t.first : nil
        let unstaged = t.filter { !$0.staged }, staged = t.filter(\.staged)
        let many = { (n: Int) in n == 1 ? "" : " \(n) files" }
        if !unstaged.isEmpty { Button("Stage\(many(unstaged.count))", systemImage: "plus.circle") { model.stage(unstaged) } }
        if !staged.isEmpty { Button("Unstage\(many(staged.count))", systemImage: "minus.circle") { model.unstage(staged) } }
        Button(paths.count == 1 ? "Stash this file…" : "Stash \(paths.count) files…", systemImage: "tray.and.arrow.down") { model.openStash(paths) }
        Button(t.count == 1 ? "Discard changes…" : "Discard changes in \(t.count) files…", systemImage: "arrow.uturn.backward", role: .destructive) { askDiscard(t) }
        if let f = one, model.resolvedConflicts.contains(f.path) {
            Button("Undo resolution", systemImage: "arrow.uturn.backward") { model.undoResolution(f.path) }
        }
        ignoreMenu(t)
        let tracked = Array(Set(t.filter { $0.kind != .untracked && $0.kind != .deleted }.map(\.path))).sorted()
        if let f = one, !tracked.isEmpty {
            Button("Rename or move…", systemImage: "pencil.and.list.clipboard") { model.fileAction = .move(f.path) }
            Button("Delete…", systemImage: "trash") { model.fileAction = .delete(f.path) }
        } else if tracked.count > 1 {
            Button("Delete \(tracked.count) files…", systemImage: "trash") { deleting = tracked }
        }
        if let f = one {
            Divider()
            Button("Show file history…", systemImage: "clock.arrow.circlepath") { model.showFileHistory(f.path) }.disabled(f.kind == .untracked)
            Button("Blame…", systemImage: "person.text.rectangle") { model.showFileHistory(f.path, tab: .blame) }.disabled(f.kind == .untracked || f.kind == .deleted)
        }
        Divider()
        openItems(paths)
    }

    /// Untracked files are ignored by adding a line; tracked ones also have to leave the index.
    @ViewBuilder func ignoreMenu(_ t: [FileChange]) -> some View {
        let new = t.filter { $0.kind == .untracked || $0.kind == .added }
        let tracked = Array(Set(t.filter { $0.kind == .modified }.map(\.path))).sorted()
        let paths = Array(Set(t.map(\.path))).sorted()
        let extensions = Array(Set(paths.compactMap(IgnorePattern.sameExtension))).sorted()
        let folders = Array(Set(paths.map { ($0 as NSString).deletingLastPathComponent }.filter { !$0.isEmpty })).sorted()
        Menu("Ignore", systemImage: "eye.slash") {
            if new.count == t.count && t.allSatisfy({ !$0.staged }) {
                Button(paths.count == 1 ? "Ignore this file" : "Ignore these \(paths.count) files", systemImage: "doc") { model.ignore(paths.map(IgnorePattern.path)) }
            }
            if !extensions.isEmpty && extensions.count <= 5 {
                Button("Ignore all \(extensions.joined(separator: ", ")) files", systemImage: "asterisk") { model.ignore(extensions) }
            }
            if folders.count == 1 { Button("Ignore folder \(folders[0])/", systemImage: "folder") { model.ignore([IgnorePattern.folder(folders[0])]) } }
            if !tracked.isEmpty {
                Divider()
                Button(tracked.count == 1 ? "Stop tracking and ignore (keeps the file)" : "Stop tracking and ignore \(tracked.count) files (keeps them)",
                       systemImage: "eye.slash") { model.stopTracking(tracked) }
            }
        }
    }
}

extension View {
    /// ⌫, ⌘⌫, forward delete and Edit ▸ Delete on a focused list. The ⌫ key arrives as DEL (0x7F), which
    /// `KeyEquivalent.delete` does not match and `onDeleteCommand` does not receive.
    func onDeleteKey(_ action: @escaping () -> Void) -> some View {
        onKeyPress(characters: CharacterSet(charactersIn: "\u{7f}\u{8}\u{F728}")) { _ in action(); return .handled }
            .onDeleteCommand(perform: action)
    }
}
