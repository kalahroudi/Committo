import SwiftUI
import AppKit
import CommittoCore

/// The sheets of the repository tools: add / remove submodule, orphan branch, maintenance, sparse checkout, LFS clean-up,
/// commit notes, mailmap / attributes and the partial-clone filter.
enum RepoToolSheet: Identifiable {
    case addSubmodule, removeSubmodule(Submodule), orphan, maintenance, sparse, lfsPrune, note(Commit), repoFiles, partialClone
    var id: String {
        switch self {
        case .addSubmodule: "add-submodule"; case .removeSubmodule(let s): "remove-\(s.path)"; case .orphan: "orphan"
        case .maintenance: "maintenance"; case .sparse: "sparse"; case .lfsPrune: "lfs-prune"
        case .note(let c): "note-\(c.hash)"; case .repoFiles: "repo-files"; case .partialClone: "partial-clone"
        }
    }
}

extension AppModel {
    // MARK: Submodules

    func addSubmodule(url: String, path: String, branch: String?) {
        perform("Adding submodule \(path)", key: "submodule-add", cancellable: false, onSuccess: { [weak self] in
            self?.ops.post(Notice(kind: .success, title: "Submodule \(path) added",
                                  suggestion: "It's staged with .gitmodules. Commit them to share it; Undo before committing with “git rm -f \(path)”."))
        }) { try await $0.addSubmodule(url: url, path: path, branch: branch) }
    }

    func removeSubmodule(_ s: Submodule, force: Bool) {
        perform("Removing submodule \(s.path)", key: "submodule-remove:\(s.path)", onSuccess: { [weak self] in
            self?.ops.post(Notice(kind: .success, title: "Submodule \(s.path) removed",
                                  suggestion: "The removal is staged; commit it to share it. Its history stays in .git/modules, so adding it back is quick."))
        }) { try await $0.removeSubmodule(s.path, force: force) }
    }

    func setSubmodulesFollow(_ on: Bool) {
        perform(on ? "Keeping submodules in step" : "Not following submodules", key: "submodule-follow",
                success: on ? "Pull and switch now move submodules to the commit this repository records"
                            : "Pull and switch leave submodules where they are") { try await $0.setSubmodulesFollow(on) }
    }

    // MARK: Branches

    func createOrphanBranch(_ name: String, removeFiles: Bool) {
        perform("Creating \(name)", key: "orphan") { [weak self] r in
            let from = await r.detachedHead() == nil ? (try? await r.currentBranch()) : nil
            let snap = try await r.createOrphanBranch(name, removeFiles: removeFiles)
            var actions: [NoticeAction] = []
            if let from {
                actions.append(NoticeAction(title: "Go back to \(from)") { [weak self] in
                    self?.perform("Leaving \(name)", key: "orphan-leave", success: "Back on \(from)") { try await $0.leaveOrphan(backTo: from, snapshot: snap) }
                })
            }
            let note = removeFiles ? "Files were removed from the folder; they're saved in a snapshot (Time Machine, 30 days)."
                                   : "Your files are still in the folder as new files. Stage and commit them to make the first commit."
            await MainActor.run { self?.ops.post(Notice(kind: .success, title: "On new branch \(name) with no history", suggestion: note, actions: actions)) }
        }
    }

    // MARK: Maintenance

    func runMaintenance(_ task: MaintenanceTask) {
        ops.run("maintenance:\(task.rawValue)", task.title, cancellable: true, onFinish: { [weak self] in await self?.refresh() }) { [weak self] _ in
            guard let r = self?.current else { return }
            let report = try await r.runMaintenance(task)
            guard let self, self.current?.url == r.url else { return }
            self.maintenanceReports[task] = report
        }
    }

    // MARK: Sparse checkout

    func setSparse(_ dirs: [String]) {
        perform("Limiting the working folder", key: "sparse", success: "Working folder limited to \(dirs.count) folder\(dirs.count == 1 ? "" : "s")") { try await $0.setSparse(directories: dirs) }
    }
    func disableSparse() {
        perform("Bringing every file back", key: "sparse", success: "Every file is back in the working folder") { try await $0.disableSparse() }
    }

    // MARK: Notes, mailmap, attributes

    func saveNote(_ text: String, for c: Commit) {
        perform("Saving note", key: "note", success: text.isEmpty ? "Note removed from \(c.shortHash)" : "Note saved on \(c.shortHash)") {
            try await $0.setNote(text, for: c.hash)
        }
    }

    func syncNotes(push: Bool) {
        perform(push ? "Pushing notes" : "Fetching notes", key: "notes-sync", success: push ? "Notes pushed" : "Notes fetched", cancellable: true) { r in
            let remote = try await r.pushTarget().remote
            if push { try await r.pushNotes(remote: remote) } else { try await r.fetchNotes(remote: remote) }
        }
    }

    func saveRepoFile(_ file: RepoTextFile, _ text: String) {
        perform("Saving \(file.rawValue)", key: "repo-file", success: "\(file.rawValue) saved; commit it in Changes to share it") {
            try await $0.writeRepoFile(file, text)
        }
    }

    // MARK: Partial clone

    func setPartialFilter(_ filter: String?, remote: String) {
        perform(filter == nil ? "Downloading everything from \(remote)" : "Setting partial-clone filter", key: "partial-clone",
                success: filter == nil ? "Every object from \(remote) is here" : "Later fetches from \(remote) use \(filter ?? "")", cancellable: true) {
            try await $0.setPartialCloneFilter(filter, remote: remote)
        }
    }

    // MARK: Export

    func exportZip(_ ref: String, label: String) {
        guard let r = current, let file = chooseExportFile("\(r.name)-\(label).zip") else { return }
        perform("Exporting ZIP", key: "export", onSuccess: { [weak self] in self?.postExported(file) }) {
            try await $0.exportZip(ref, to: file, prefix: "\(r.name)-\(label)")
        }
    }

    func exportBundle(branch: String? = nil) {
        guard let r = current else { return }
        let label = branch?.replacingOccurrences(of: "/", with: "-") ?? "all"
        guard let file = chooseExportFile("\(r.name)-\(label).bundle") else { return }
        perform("Saving bundle", key: "export", cancellable: true, onSuccess: { [weak self] in self?.postExported(file) }) {
            try await $0.exportBundle(to: file, branch: branch)
        }
    }

    private func chooseExportFile(_ name: String) -> URL? {
        let panel = NSSavePanel()
        panel.title = "Export"
        panel.nameFieldStringValue = name
        panel.canCreateDirectories = true
        return panel.runModal() == .OK ? panel.url : nil
    }

    private func postExported(_ file: URL) {
        ops.post(Notice(kind: .success, title: "Exported \(file.lastPathComponent)",
                        actions: [NoticeAction(title: "Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([file]) }]))
    }

    // MARK: LFS clean-up

    func lfsPrune(verifyRemote: Bool, expected: LFSPruneReport?) {
        ops.run("lfs-prune", "Cleaning up old LFS files", cancellable: false, onFinish: { [weak self] in await self?.refresh() }) { [weak self] _ in
            guard let r = self?.current else { return }
            let done = try await r.lfsPrune(verifyRemote: verifyRemote)
            let n = done.prunable > 0 ? done.prunable : (expected?.prunable ?? 0)
            self?.ops.post(Notice(kind: .success, title: n == 0 ? "Nothing to clean up" : "Removed \(n) old LFS file\(n == 1 ? "" : "s") from this computer",
                                  suggestion: n == 0 ? nil : "Git LFS downloads them again when you check out a commit that needs them."))
        }
    }

    // MARK: Stash hunks

    func stashHunks(_ picks: [StashHunkSelection], message: String? = nil) {
        let n = picks.count
        perform("Stashing \(n == 1 ? "hunk" : "\(n) hunks")", key: "stash-hunks", success: "Stashed \(n == 1 ? "the selection" : "\(n) selections"); the rest of your changes stay",
                onSuccess: nil) { try await $0.stashHunks(picks, message: message) }
    }
}
