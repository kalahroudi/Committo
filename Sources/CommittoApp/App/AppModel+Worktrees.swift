import Foundation
import AppKit
import UniformTypeIdentifiers
import CommittoCore

/// A patch to preview and apply: its text and where it came from.
struct PatchRequest: Identifiable {
    let id = UUID()
    let text: String
    let source: String
}

/// Opens the bisect start sheet, optionally with the good commit filled in.
struct BisectStartRequest: Identifiable {
    let id = UUID()
    var good: String?
}

/// Worktrees, patch files and bisect.
extension AppModel {
    // MARK: Worktrees

    func addWorktree(at path: URL, checkout: WorktreeCheckout, open: Bool) {
        perform("Adding worktree", key: "worktree-add", success: "Worktree ready at \(path.path)", onSuccess: { [weak self] in
            if open { Task { await self?.open(path) } }
        }) { try await $0.addWorktree(at: path, checkout: checkout) }
    }

    func removeWorktree(_ w: Worktree, force: Bool) {
        perform("Removing worktree", key: "worktree:\(w.path)",
                success: "Removed the worktree at \(w.path). \(w.branch.map { "Branch \($0) is kept." } ?? "")") {
            try await $0.removeWorktree(w.path, force: force)
        }
    }

    func setWorktreeLocked(_ w: Worktree, _ locked: Bool, reason: String? = nil) {
        perform(locked ? "Locking worktree" : "Unlocking worktree", key: "worktree:\(w.path)",
                success: locked ? "Locked: prune and remove leave it alone" : "Unlocked") {
            if locked { try await $0.lockWorktree(w.path, reason: reason) } else { try await $0.unlockWorktree(w.path) }
        }
    }

    func moveWorktree(_ w: Worktree) {
        let panel = NSSavePanel()
        panel.title = "Move worktree"
        panel.nameFieldStringValue = URL(fileURLWithPath: w.path).lastPathComponent
        panel.directoryURL = URL(fileURLWithPath: w.path).deletingLastPathComponent()
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        perform("Moving worktree", key: "worktree:\(w.path)", success: "Moved to \(dest.path)") { try await $0.moveWorktree(w.path, to: dest) }
    }

    func pruneWorktrees() {
        perform("Pruning worktrees", key: "worktree-prune", success: "Removed records of worktrees whose folders are gone") { try await $0.pruneWorktrees() }
    }

    // MARK: Patches

    func choosePatchFile() {
        let panel = NSOpenPanel()
        panel.title = "Apply patch"
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = ["patch", "diff", "eml", "mbox", "txt"].compactMap { UTType(filenameExtension: $0) } + [.plainText, .data]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try Data(contentsOf: url)
            guard data.count < 32 << 20 else { throw EngineError(message: "\(url.lastPathComponent) is larger than 32 MB.") }
            patchRequest = PatchRequest(text: String(decoding: data, as: UTF8.self), source: url.lastPathComponent)
        } catch { report(error) }
    }

    func applyPatchFromClipboard() {
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else {
            ops.post(Notice(kind: .info, title: "The clipboard has no text", suggestion: "Copy a patch or diff first."))
            return
        }
        patchRequest = PatchRequest(text: text, source: "Clipboard")
    }

    func applyPatch(_ r: PatchRequest, mode: PatchApplyMode, threeWay: Bool) {
        perform(mode == .commits ? "Applying patches" : "Applying patch", key: "patch-apply",
                success: mode == .commits ? "Patches committed" : threeWay ? "Patch applied with a 3-way merge" : "Patch applied") {
            try await $0.applyPatchFile(r.text, mode: mode, threeWay: threeWay)
        }
    }

    func savePatches(_ hashes: [String]) {
        let panel = NSOpenPanel()
        panel.title = "Save patches into folder"
        panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.canCreateDirectories = true
        panel.prompt = "Save Here"
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        perform("Saving patches", key: "patch-save") { [weak self] r in
            let files = try await r.exportPatches(hashes, to: folder)
            await MainActor.run {
                self?.ops.post(Notice(kind: .success, title: "Saved \(files.count) patch file\(files.count == 1 ? "" : "s")", details: folder.path,
                                      actions: [NoticeAction(title: "Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(files) }]))
            }
        }
    }

    /// This commit and every commit after it on the current branch, oldest first.
    func savePatches(since hash: String) {
        guard let r = current else { return }
        Task {
            let later = (try? await Shell.check("git", ["rev-list", "--reverse", "\(hash)..HEAD"], cwd: r.url))?.split(separator: "\n").map(String.init) ?? []
            savePatches([hash] + later)
        }
    }

    // MARK: Bisect

    func showBisectStart(good: String? = nil, afterDismiss: Bool = false) {
        let req = BisectStartRequest(good: good)
        guard afterDismiss else { bisectStart = req; return }
        afterPalette { self.bisectStart = req }
    }

    func startBisect(bad: String, good: String) {
        perform("Starting bisect", key: "bisect", success: "Bisect started. Test this commit, then mark it good or bad.") {
            try await $0.startBisect(bad: bad, good: [good])
        }
    }

    func markBisect(_ mark: BisectMark, commit: String? = nil) {
        perform("Marking \(mark.rawValue)", key: "bisect") { [weak self] r in
            if let found = try await r.markBisect(mark, commit: commit) {
                await MainActor.run { self?.postFirstBad(found) }
            }
        }
    }

    func runBisect(command: String) {
        perform("Running “\(command)” on each step", key: "bisect", cancellable: true) { [weak self] r in
            let result = try await r.runBisect(command: command)
            await MainActor.run {
                if let h = result.firstBad { self?.postFirstBad(h) }
                else { self?.ops.post(Notice(kind: .info, title: "Bisect run finished without a single answer", details: String(result.output.suffix(2_000)))) }
            }
        }
    }

    /// The agent judges each step in a scratch worktree (SPEC §7.3).
    func runBisect(symptom: String) {
        guard let agent else { return }
        perform("\(agent.displayName) is testing each step", key: "bisect", cancellable: true) { [weak self] r in
            let found = try await r.runBisect(agent: agent, symptom: symptom)
            await MainActor.run {
                if let found { self?.postFirstBad(found) }
                else { self?.ops.post(Notice(kind: .info, title: "Bisect could not narrow it to one commit", details: "Only skipped commits are left.")) }
            }
        }
    }

    func resetBisect() {
        perform("Ending bisect", key: "bisect", success: "Bisect ended. Back where you started.") { try await $0.resetBisect() }
    }

    private func postFirstBad(_ hash: String) {
        ops.post(Notice(kind: .success, title: "First bad commit: \(String(hash.prefix(7)))",
                        suggestion: "End the bisect to go back to where you started.",
                        actions: [NoticeAction(title: "Copy hash") { [weak self] in self?.copyToPasteboard(hash) },
                                  NoticeAction(title: "End bisect") { [weak self] in self?.resetBisect() }]))
    }
}
