import SwiftUI
import CommittoCore

/// A rewrite of history asked for from the commit menu: the rebase sheet opens with it already filled in.
struct RebaseRequest: Identifiable {
    enum Preset { case none, reword, squash, drop }
    var preset = Preset.none
    let base: String
    let baseSubject: String
    var hashes: Set<String> = []
    var id: String { "\(base)-\(preset)-\(hashes.sorted().joined())" }

    func apply(_ steps: [RebaseStep]) -> [RebaseStep] {
        switch preset {
        case .none: steps
        case .reword: InteractiveRebase.setting(.reword, on: hashes, in: steps)
        case .squash: InteractiveRebase.squashing(hashes, in: steps)
        case .drop: InteractiveRebase.setting(.drop, on: hashes, in: steps)
        }
    }
}

extension HistoryView {
    /// The rebase stashes uncommitted changes and puts them back, so a dirty working copy is fine.
    var canRewrite: Bool { model.inProgress == nil }

    /// Rewrites `commits` (newest first): the plan starts below the oldest one. Squashing a single commit
    /// folds it into its parent. Nil when there is nothing below to start from.
    func rebaseRequest(_ preset: RebaseRequest.Preset, _ commits: [Commit]) -> RebaseRequest? {
        guard let oldest = commits.last, var base = oldest.parents.first, !commits.contains(where: \.isMerge) else { return nil }
        var hashes = Set(commits.map(\.hash))
        if preset == .squash && commits.count == 1 {
            guard let parent = history.rows.first(where: { $0.commit.hash == base })?.commit, !parent.isMerge, let below = parent.parents.first else { return nil }
            hashes.insert(base); base = below
        }
        return RebaseRequest(preset: preset, base: base, baseSubject: history.rows.first { $0.commit.hash == base }?.commit.subject ?? "", hashes: hashes)
    }

    @ViewBuilder func rewriteItem(_ title: String, _ symbol: String, _ preset: RebaseRequest.Preset, _ commits: [Commit]) -> some View {
        let request = rebaseRequest(preset, commits)
        Button(title, systemImage: symbol) { rebase = request }.disabled(!canRewrite || request == nil)
    }

    /// Entries that apply to every selected commit.
    @ViewBuilder func selectionMenu() -> some View {
        let commits = pickedCommits, n = commits.count
        Button("Cherry-pick \(n) commits…", systemImage: "arrow.down.right.and.arrow.up.left") { model.multiPick = MultiPickRequest(commits: commits, kind: .cherryPick) }
            .disabled(model.inProgress != nil)
        Button("Revert \(n) commits…", systemImage: "arrow.uturn.left") { model.multiPick = MultiPickRequest(commits: commits, kind: .revert) }
            .disabled(model.inProgress != nil)
        rewriteItem("Squash \(n) commits…", "square.stack", .squash, commits)
        rewriteItem("Drop \(n) commits…", "trash", .drop, commits)
        Divider()
        if n == 2 {
            Button("Compare these two commits", systemImage: "arrow.left.arrow.right") { model.showCompare(base: commits[1].hash, head: commits[0].hash) }
        }
        Button("Save \(n) patches…", systemImage: "square.and.arrow.down") { model.savePatches(commits.reversed().map(\.hash)) }
        Button("Copy \(n) hashes", systemImage: "number") { model.copyToPasteboard(commits.map(\.hash).joined(separator: "\n")) }
        Button("Copy \(n) messages", systemImage: "text.quote") { model.copyToPasteboard(commits.map(\.subject).joined(separator: "\n")) }
    }

    @ViewBuilder func tagMenus(_ c: Commit) -> some View {
        ForEach(c.refs.filter { $0.hasPrefix("tag: ") }.map { String($0.dropFirst(5)) }, id: \.self) { name in
            Menu(name, systemImage: "tag") {
                if let t = model.tags.first(where: { $0.name == name }) { TagMenuItems(model: model, tag: t) }
            }
        }
    }
}
