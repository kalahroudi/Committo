import SwiftUI
import CommittoCore

/// Stash actions. Each runs as an operation keyed `stash:<hash>` (or `stash` for saving), so rows and buttons show
/// a spinner and ignore repeat clicks. Writes resolve the stash by hash, since `stash@{n}` shifts.
extension AppModel {
    func stashKey(_ s: Stash) -> String { "stash:\(s.hash)" }

    /// Opens the stash sheet, with only `paths` ticked when given.
    func openStash(_ paths: [String] = []) {
        stashPreselect = Set(paths)
        showStash = true
    }

    func saveStash(message: String? = nil, includeUntracked: Bool = true, keepIndex: Bool = false, paths: [String] = [], onSuccess: (@MainActor () -> Void)? = nil) {
        let what = paths.isEmpty ? "Changes stashed" : "Stashed \(paths.count) file\(paths.count == 1 ? "" : "s")"
        perform("Stashing", key: "stash", success: what, onSuccess: onSuccess) {
            try await $0.stashPush(message: message, includeUntracked: includeUntracked, keepIndex: keepIndex, paths: paths)
        }
    }

    func applyStash(_ s: Stash, pop: Bool) {
        perform(pop ? "Popping stash" : "Applying stash", key: stashKey(s)) { [weak self] r in
            let result = pop ? try await r.stashPop(s.hash) : try await r.stashApply(s.hash)
            self?.stashApplied(result, pop: pop)
        }
    }

    func stashToBranch(_ s: Stash, name: String) {
        perform("Creating \(name) from stash", key: stashKey(s), success: "On new branch \(name) with the stash applied") {
            try await $0.stashBranch(name, hash: s.hash)
        }
    }

    func dropStash(_ s: Stash) {
        perform("Dropping stash", key: stashKey(s), success: "Stash dropped") { try await $0.stashDrop(s.hash) }
    }

    private func stashApplied(_ result: StashApplyResult, pop: Bool) {
        switch result {
        case .clean:
            ops.post(Notice(kind: .success, title: pop ? "Stash applied and removed" : "Stash applied"))
        case .conflicts(let files):
            let n = files.count
            ops.post(Notice(kind: .info, title: "Stash applied with \(n) conflicted file\(n == 1 ? "" : "s")",
                            suggestion: "Resolve \(n == 1 ? "it" : "them") in Changes (“Use theirs” takes the stash's version). "
                                + (pop ? "The stash was kept; drop it once you're done." : "The stash is still in the list."),
                            details: files.joined(separator: "\n")))
            pane = .changes
        }
    }
}
