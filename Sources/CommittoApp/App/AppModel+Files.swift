import SwiftUI
import CommittoCore

/// Actions on any number of working-copy files at once. Destructive ones save a copy first and offer Undo.
extension AppModel {
    static func files(_ n: Int) -> String { "\(n.formatted()) file\(n == 1 ? "" : "s")" }

    func stage(_ changes: [FileChange]) {
        let paths = changes.filter { !$0.staged && $0.kind != .conflicted }.map(\.path)
        guard !paths.isEmpty else { return }
        perform("Staging \(Self.files(paths.count))", key: "stage-selected") { try await $0.stage(paths) }
    }

    func unstage(_ changes: [FileChange]) {
        let staged = changes.filter(\.staged)
        guard !staged.isEmpty else { return }
        perform("Unstaging \(Self.files(staged.count))", key: "unstage-selected") { try await $0.unstageChanges(staged) }
    }

    func discard(_ changes: [FileChange]) {
        let n = Set(changes.map(\.path)).count
        perform("Discarding \(Self.files(n))", key: "discard") { [weak self] r in
            let snap = try await r.discardChanges(changes)
            await MainActor.run {
                self?.ops.post(Notice(kind: .success, title: "Discarded changes in \(Self.files(n))",
                    suggestion: snap == nil ? nil : "A copy is saved; Undo puts the content back (also in Time Machine for 30 days).",
                    actions: snap.map { s in [NoticeAction(title: "Undo") { [weak self] in self?.restoreSnapshot(s, title: "Restored discarded changes") }] } ?? []))
            }
        }
    }

    func ignore(_ patterns: [String]) {
        perform("Ignoring", key: "ignore", success: "Added \(patterns.count == 1 ? patterns[0] : "\(patterns.count) lines") to .gitignore") { try $0.ignore(patterns) }
    }

    func stopTracking(_ paths: [String]) {
        perform("Removing \(Self.files(paths.count)) from git", key: "ignore",
                success: "\(Self.files(paths.count)) stay on disk and are now ignored. Commit to finish.") { try await $0.stopTracking(paths) }
    }

    func resolve(_ paths: [String], using side: ConflictSide?) {
        perform("Resolving \(Self.files(paths.count))", key: "resolve-selected") { r in
            for p in paths { if let side { try await r.resolve(p, using: side) } else { try await r.markResolved(p) } }
        }
    }

    /// `git rm` of several tracked files, each saved first; one Undo brings them all back.
    func deleteFiles(_ paths: [String]) {
        perform("Deleting \(Self.files(paths.count))", key: "delete") { [weak self] r in
            var done: [(String, FileSnapshot?)] = []
            for p in paths { done.append((p, try await r.deleteFile(p))) }
            let gone = done
            await MainActor.run {
                self?.ops.post(Notice(kind: .success, title: "Deleted \(Self.files(gone.count))", suggestion: "The deletions are staged.",
                    actions: [NoticeAction(title: "Undo") { [weak self] in
                        self?.perform("Restoring \(Self.files(gone.count))", key: "delete", success: "Restored \(Self.files(gone.count))") { r in
                            for (p, s) in gone { try await r.undoDelete(p, snapshot: s) }
                        } }]))
            }
        }
    }

    func checkoutDetached(_ rev: String, label: String) {
        perform("Checking out \(label)", key: "checkout-detached", success: "Looking at \(label); no branch is checked out") { try await $0.checkoutDetached(rev) }
    }
}
