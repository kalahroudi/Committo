import SwiftUI
import CommittoCore

/// Rename / move / delete prompt for one tracked file (`FileActionSheet`).
enum FileActionTarget: Identifiable, Equatable {
    case move(String), delete(String)
    var id: String { switch self { case .move(let p): "m:\(p)"; case .delete(let p): "d:\(p)" } }
    var path: String { switch self { case .move(let p), .delete(let p): p } }
}

/// Restore one file as it was in a commit (`RestoreFileSheet`).
struct RestoreFileTarget: Identifiable, Equatable {
    let path: String
    /// The commit whose version is restored (for "before this commit", the parent).
    let commit: String
    /// Shown in the sheet: "a1b2c3d “Fix parser”" or "before a1b2c3d".
    let label: String
    var id: String { path + "@" + commit }
}

/// Multi-commit cherry-pick or revert (`MultiPickSheet`). `commits` are newest first, as History lists them.
struct MultiPickRequest: Identifiable {
    let id = UUID()
    let commits: [Commit]
    let kind: PickKind
}

private func name(_ p: String) -> String { (p as NSString).lastPathComponent }
private func plural(_ n: Int, _ w: String) -> String { "\(n.formatted()) \(w)\(n == 1 ? "" : "s")" }

extension AppModel {
    /// Opens a sheet once the ⌘K palette has closed (two sheets can't be up at once).
    func afterPalette(_ open: @escaping @MainActor () -> Void) {
        Task { try? await Task.sleep(for: .milliseconds(300)); open() }
    }

    // MARK: Clean

    func clean(_ items: [CleanCandidate], options: CleanOptions, onSuccess: (@MainActor () -> Void)? = nil) {
        let paths = items.map(\.path), files = items.reduce(0) { $0 + $1.fileCount }
        perform("Cleaning \(plural(items.count, "item"))", key: "clean", onSuccess: onSuccess) { [weak self] r in
            let res = try await r.clean(paths, options: options)
            await MainActor.run {
                self?.ops.post(Notice(kind: .success, title: "Removed \(plural(files, "untracked file"))",
                    suggestion: res.snapshot == nil ? nil : "A copy is saved; Undo puts the files back (also in Time Machine for 30 days).",
                    details: res.snapshot.map { "Snapshot: \($0.ref)" },
                    actions: res.snapshot.map { s in [NoticeAction(title: "Undo") { [weak self] in self?.restoreSnapshot(s, title: "Restored cleaned files") }] } ?? []))
            }
        }
    }

    func restoreSnapshot(_ s: FileSnapshot, title: String) {
        perform("Restoring \(plural(s.paths.count, "file"))", key: "restore-snapshot:\(s.ref)", success: title) { try await $0.restoreFiles(s) }
    }

    // MARK: Rename, move, delete

    func moveFile(_ from: String, to: String) {
        perform("Moving \(name(from))", key: "move:\(from)") { [weak self] r in
            try await r.moveFile(from, to: to)
            await MainActor.run {
                self?.ops.post(Notice(kind: .success, title: "Moved \(name(from)) to \(to)",
                    actions: [NoticeAction(title: "Undo") { [weak self] in
                        self?.perform("Moving \(name(to)) back", key: "move:\(to)", success: "Moved back to \(from)") { try await $0.moveFile(to, to: from) } }]))
            }
        }
    }

    func deleteFile(_ path: String) {
        perform("Deleting \(name(path))", key: "delete:\(path)") { [weak self] r in
            let snap = try await r.deleteFile(path)
            await MainActor.run {
                self?.ops.post(Notice(kind: .success, title: "Deleted \(name(path))",
                    suggestion: "The deletion is staged. Undo brings the file back with any uncommitted edits.",
                    actions: [NoticeAction(title: "Undo") { [weak self] in
                        self?.perform("Restoring \(name(path))", key: "delete:\(path)", success: "\(name(path)) is back") { try await $0.undoDelete(path, snapshot: snap) } }]))
            }
        }
    }

    // MARK: Restore a file from a commit

    func restoreFile(_ t: RestoreFileTarget, asNewFile: String?) {
        let label = asNewFile.map { "Saving \(name(t.path)) as \(name($0))" } ?? "Restoring \(name(t.path))"
        perform(label, key: "restore-file:\(t.path)") { [weak self] r in
            let snap = try await r.restoreFile(t.path, from: t.commit, asNewFile: asNewFile)
            await MainActor.run {
                if let asNewFile {
                    self?.ops.post(Notice(kind: .success, title: "Saved \(t.label) of \(name(t.path)) as \(asNewFile)"))
                    return
                }
                self?.ops.post(Notice(kind: .success, title: "Restored \(name(t.path)) from \(t.label)",
                    suggestion: snap == nil ? "It shows as a change in Changes." : "Your uncommitted version was saved first; Undo puts it back.",
                    actions: [NoticeAction(title: "Undo") { [weak self] in
                        self?.perform("Undoing restore of \(name(t.path))", key: "restore-file:\(t.path)", success: "\(name(t.path)) is as it was") {
                            try await $0.undoRestoreFile(t.path, snapshot: snap) } }]))
            }
        }
    }

    // MARK: Multi-commit cherry-pick / revert

    func pick(_ commits: [Commit], kind: PickKind, options: PickOptions) {
        let n = commits.count, verb = kind == .cherryPick ? "Cherry-pick" : "Revert"
        let what = n == 1 ? commits[0].shortHash : plural(n, "commit")
        perform("\(verb == "Revert" ? "Reverting" : "Cherry-picking") \(what)", key: kind.rawValue) { [weak self] r in
            let outcome = try await r.pick(commits.map(\.hash), kind: kind, options: options)
            await MainActor.run {
                guard let model = self else { return }
                let undo = { (s: OperationSnapshot) in
                    NoticeAction(title: "Undo") { [weak self] in
                        self?.perform("Undoing \(verb.lowercased())", key: "undo", success: "Back to before the \(verb.lowercased())") { r in
                            if let op = await r.operationInProgress() { try await r.abortOperation(op) }
                            try await r.restore(s)
                        } }
                }
                switch outcome {
                case .finished(let s):
                    model.ops.post(Notice(kind: .success, title: options.noCommit ? "\(verb) of \(what) applied, not committed" : "\(verb == "Revert" ? "Reverted" : "Cherry-picked") \(what)",
                                         suggestion: options.noCommit ? "The changes are staged in Changes." : nil, actions: [undo(s)]))
                case .stopped(let s, let conflicts):
                    model.ops.post(Notice(kind: .info, title: "\(verb) stopped on \(conflicts.isEmpty ? "a problem" : plural(conflicts.count, "conflict"))",
                        suggestion: "Resolve in Changes, then Continue in the banner. Abort or Undo puts everything back.",
                        details: conflicts.joined(separator: "\n"),
                        actions: (conflicts.first.map { f in [NoticeAction(title: "Resolve…") { [weak self] in self?.pane = .changes; self?.openMergeEditor(f) }] } ?? []) + [undo(s)]))
                }
            }
        }
    }
}
