import SwiftUI
import AppKit
import CommittoCore

/// The sheets of the repository tools: add / remove submodule, orphan branch, maintenance, sparse checkout, LFS clean-up.
enum RepoToolSheet: Identifiable {
    case addSubmodule, removeSubmodule(Submodule), orphan, maintenance, sparse, lfsPrune
    var id: String {
        switch self {
        case .addSubmodule: "add-submodule"; case .removeSubmodule(let s): "remove-\(s.path)"; case .orphan: "orphan"
        case .maintenance: "maintenance"; case .sparse: "sparse"; case .lfsPrune: "lfs-prune"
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
