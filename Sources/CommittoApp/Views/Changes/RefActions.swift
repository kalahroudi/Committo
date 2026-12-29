import SwiftUI
import CommittoCore

/// Actions for tags, and for several branches, tags or stashes selected together.
extension AppModel {
    func showTagInHistory(_ t: Tag) {
        var f = history.filter; f.scope = .ref(t.name)
        history.setFilter(f); pane = .history
    }

    func pushTags(_ tags: [Tag], to remote: String) {
        perform("Pushing \(tags.count) tag\(tags.count == 1 ? "" : "s") to \(remote)", key: "tags-push",
                success: "Pushed to \(remote)", cancellable: true) { r in for t in tags { try await r.pushTag(t.name, remote: remote) } }
    }

    func deleteTags(_ tags: [Tag]) {
        perform("Deleting tags", key: "tags-delete", success: "Deleted \(tags.map(\.name).joined(separator: ", "))") { r in
            for t in tags { try await r.deleteTag(t.name) }
        }
    }

    /// Each tip is kept; unmerged ones are skipped unless `force`, and the notice offers to delete them too.
    func deleteBranches(_ names: [String], force: Bool = false) {
        perform("Deleting \(names.count) branches", key: "branches-delete") { [weak self] r in
            var deleted: [(String, String)] = [], unmerged: [String] = []
            for name in names {
                do { deleted.append((name, try await r.deleteBranchKeepingBackup(name, force: force))) }
                catch where !force && "\(error)".contains("not fully merged") { unmerged.append(name) }
            }
            let gone = deleted, kept = unmerged
            await MainActor.run {
                var actions: [NoticeAction] = []
                if !kept.isEmpty { actions.append(NoticeAction(title: "Delete Unmerged Too") { [weak self] in self?.deleteBranches(kept, force: true) }) }
                if !gone.isEmpty { actions.append(NoticeAction(title: "Restore") { [weak self] in
                    self?.perform("Restoring branches", key: "branches-delete", success: "Restored \(gone.count)") { r in
                        for (n, backup) in gone { try await r.restoreBranch(n, from: backup) } } }) }
                self?.ops.post(Notice(kind: kept.isEmpty ? .success : .info, title: "Deleted \(gone.count) branch\(gone.count == 1 ? "" : "es")",
                    suggestion: kept.isEmpty ? nil : "Kept, because their commits aren't merged anywhere: \(kept.joined(separator: ", "))",
                    actions: actions))
            }
        }
    }

    func dropStashes(_ stashes: [Stash]) {
        perform("Dropping \(stashes.count) stashes", key: "stash", success: "Dropped \(stashes.count) stashes") { r in
            for s in stashes { try await r.stashDrop(s.hash) }
        }
    }
}

/// The one menu for a tag, on the Tags rows and on tag labels in History.
struct TagMenuItems: View {
    let model: AppModel
    let tag: Tag

    var body: some View {
        Button("Check out \(tag.name)", systemImage: "arrow.right.circle") { model.checkoutDetached("refs/tags/\(tag.name)", label: tag.name) }
        Button("New branch from \(tag.name)…", systemImage: "arrow.triangle.branch") { model.branchPrompt = .new(start: "refs/tags/\(tag.name)", label: tag.name, track: false) }
        Button("Merge into \(model.status.branch)…", systemImage: "arrow.triangle.merge") { model.showMerge(tag.name) }.disabled(model.inProgress != nil)
        Button("Show in History", systemImage: "clock") { model.showTagInHistory(tag) }
        Divider()
        ForEach(model.remotes) { r in
            Button("Push to \(r.name)", systemImage: "arrow.up.to.line") { model.pushTags([tag], to: r.name) }
        }
        ForEach(model.remotes) { r in
            Button("Push all tags to \(r.name)", systemImage: "arrow.up.to.line.compact") {
                model.perform("Pushing all tags", key: "tags-push", success: "Pushed all tags to \(r.name)", cancellable: true) { try await $0.pushAllTags(remote: r.name) }
            }
        }
        Button("Move…", systemImage: "arrow.right.to.line") { model.tagSheet = TagSheetRequest(mode: .move(tag)) }
        Button("Copy name", systemImage: "doc.on.doc") { model.copyToPasteboard(tag.name) }
        Divider()
        Button("Delete…", systemImage: "trash", role: .destructive) { model.tagsToDelete = [tag] }
        ForEach(model.remotes) { r in
            Button("Delete on \(r.name)…", systemImage: "trash", role: .destructive) { model.remoteTagToDelete = RemoteTag(name: tag.name, remote: r.name) }
        }
    }
}

struct RemoteTag: Equatable { let name: String; let remote: String }
