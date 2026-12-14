import Foundation

// Drag a branch onto another in Branches: which integrations that offers, and whether HEAD has to move first.

public struct BranchDropOption: Sendable, Equatable, Identifiable {
    public enum Kind: Sendable, Equatable { case merge, rebase }
    public var id: String { "\(kind)-\(branch)-\(into)" }
    public let kind: Kind
    /// The branch whose commits move (rebase) or are brought in (merge).
    public let branch: String
    /// The branch that receives (merge) or the new base (rebase).
    public let into: String
    /// The branch to switch to before the integration runs; nil when it is already checked out.
    public let switchFirst: String?
    public let title: String
    public let detail: String
    public var rewritesHistory: Bool { kind == .rebase }
}

public enum BranchDrop {
    /// Options for dropping `dragged` on `target`. Remote branches can be merged from but never rewritten or merged into.
    public static func options(dragged: String, target: String, current: String, draggedIsRemote: Bool = false, targetIsRemote: Bool = false) -> [BranchDropOption] {
        guard dragged != target, !targetIsRemote else { return [] }
        var out: [BranchDropOption] = [
            BranchDropOption(kind: .merge, branch: dragged, into: target, switchFirst: target == current ? nil : target,
                             title: "Merge \(dragged) into \(target)",
                             detail: target == current ? "Preview first; nothing changes until you run it." : "Switches to \(target), then previews the merge."),
        ]
        if !draggedIsRemote {
            out.append(BranchDropOption(kind: .rebase, branch: dragged, into: target, switchFirst: dragged == current ? nil : dragged,
                                        title: "Rebase \(dragged) onto \(target)",
                                        detail: (dragged == current ? "" : "Switches to \(dragged), then previews. ") + "Replays \(dragged)'s commits with new hashes; a backup is saved."))
        }
        return out
    }
}
