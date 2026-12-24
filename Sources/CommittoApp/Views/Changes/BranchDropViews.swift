import SwiftUI
import CommittoCore

/// A branch dropped onto another (a Branches row or a History label): the choices (merge, rebase) are shown before anything happens.
struct BranchDropRequest: Identifiable {
    let id = UUID()
    let dragged: String, target: String
    let options: [BranchDropOption]
}

extension AppModel {
    /// Drop `dragged` on `target`. Nothing runs yet: a dialog offers merge and rebase, each leading to the usual preview sheet.
    func dropBranch(_ dragged: String, onto target: String) -> Bool {
        guard let d = branches.first(where: { $0.name == dragged }), let t = branches.first(where: { $0.name == target }) else { return false }
        let options = BranchDrop.options(dragged: dragged, target: target, current: status.branch, draggedIsRemote: d.isRemote, targetIsRemote: t.isRemote)
        guard !options.isEmpty else { return false }
        branchDrop = BranchDropRequest(dragged: dragged, target: target, options: options)
        return true
    }

    /// Runs a chosen drop option: switch first when needed (through the usual switch flow), then open the preview.
    func choose(_ o: BranchDropOption) {
        let mode: MergeMode = o.kind == .merge ? .mergeCommit : .rebase
        // Merge brings `branch` into `into`; rebase moves `branch` onto `into`. Either way HEAD is the branch that changes.
        let source = o.kind == .merge ? o.branch : o.into
        guard let target = o.switchFirst else { showMerge(source, mode: mode); return }
        requestSwitch(branches.first(where: { $0.name == target })?.isRemote == true ? .remoteBranch(target) : .branch(target))
        // The switch may ask what to do with local changes first; open the preview once HEAD is on the branch.
        Task { @MainActor in
            var idle = 0
            for _ in 0..<400 {
                try? await Task.sleep(for: .milliseconds(300))
                if status.branch == target { showMerge(source, mode: mode); return }
                // Give up when nothing is switching and no sheet is asking about local changes.
                let busy = switchRequest != nil || ops.isRunning(Self.switchKey(.branch(target))) || ops.isRunning(Self.switchKey(.remoteBranch(target)))
                idle = busy ? 0 : idle + 1
                if idle > 6 { return }
            }
        }
    }
}

extension View {
    /// Highlights a drop target and offers the merge / rebase dialog.
    func branchDropDialog(_ model: AppModel) -> some View {
        confirmationDialog(model.branchDrop.map { "\($0.dragged) onto \($0.target)" } ?? "",
                           isPresented: Binding(get: { model.branchDrop != nil }, set: { if !$0 { model.branchDrop = nil } }),
                           titleVisibility: .visible, presenting: model.branchDrop) { r in
            ForEach(r.options) { o in
                Button(o.title, role: o.rewritesHistory ? .destructive : nil) { model.choose(o) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { r in
            Text(r.options.map { "\($0.title): \($0.detail)" }.joined(separator: "\n"))
        }
    }
}
