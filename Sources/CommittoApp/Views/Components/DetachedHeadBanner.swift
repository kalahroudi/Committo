import SwiftUI
import CommittoCore

/// HEAD is not on a branch: say where it is, save it to a branch, or go back to the last branch.
/// Leaving with commits made here asks first, since no branch keeps them.
struct DetachedHeadBanner: View {
    @Environment(AppModel.self) var model
    let head: DetachedHead
    @State private var confirmLeave = false

    var unsaved: Int { head.unsaved.count }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "point.topleft.down.to.point.bottomright.curvepath").foregroundStyle(.purple)
            VStack(alignment: .leading, spacing: 1) {
                Text("Detached HEAD at \(String(head.sha.prefix(7)))").font(.callout.weight(.semibold))
                Text(unsaved > 0 ? "\(unsaved)\(unsaved >= 50 ? "+" : "") commit\(unsaved == 1 ? "" : "s") made here \(unsaved == 1 ? "isn't" : "aren't") on any branch. Save to keep \(unsaved == 1 ? "it" : "them")."
                                 : "“\(head.subject)”. New commits here belong to no branch until you save them.")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            ActionButton(title: "Save to Branch…", symbol: "plus.square.on.square", key: "head-save",
                         help: "Create a branch here and switch to it", prominent: unsaved > 0) { model.namingDetached = true }
            if let last = head.lastBranch {
                ActionButton(title: "Back to \(last)", symbol: "arrow.uturn.backward", key: AppModel.switchKey(.branch(last)),
                             help: "Switch back to \(last)") {
                    if unsaved > 0 { confirmLeave = true } else { model.goBackFromDetached() }
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(Color.purple.opacity(0.10))
        .overlay(alignment: .bottom) { Divider() }
        .sheet(isPresented: Binding(get: { model.namingDetached }, set: { model.namingDetached = $0 })) {
            NamePrompt(title: "Save detached HEAD to a branch", placeholder: "feature/rescued",
                       message: "The branch starts at \(String(head.sha.prefix(7))) and you switch to it. Uncommitted changes come along.",
                       action: "Create Branch") { model.saveDetachedHead(as: $0) }
        }
        .confirmationDialog("Leave \(unsaved) commit\(unsaved == 1 ? "" : "s") behind?", isPresented: $confirmLeave, titleVisibility: .visible) {
            Button("Save to Branch First…") { model.namingDetached = true }
            Button("Leave and Switch to \(head.lastBranch ?? "")", role: .destructive) { model.goBackFromDetached() }
        } message: {
            Text("No branch has \(head.unsaved.prefix(3).map { "“\($0.subject)”" }.joined(separator: ", "))\(unsaved > 3 ? " and \(unsaved - 3) more" : ""). After switching they're only in Time Machine (reflog), which git clears after about 30 days.")
        }
    }
}
