import SwiftUI
import AppKit
import CommittoCore

/// Multi-selection in the History list: click selects one, ⌘-click toggles, ⇧-click extends from the last click.
/// Hashes are kept in list order (newest first).
struct CommitSelection: Equatable {
    private(set) var hashes: [String] = []
    private var anchor: String?
    private var cursor: String?

    var count: Int { hashes.count }
    func contains(_ h: String) -> Bool { hashes.contains(h) }
    mutating func clear() { hashes = []; anchor = nil; cursor = nil }

    /// Arrow keys: moves the cursor `by` rows from where it is, extending from the anchor with ⇧. Returns the new cursor.
    mutating func move(_ by: Int, extend: Bool, in order: [String]) -> String? {
        guard !order.isEmpty else { return nil }
        let from = cursor.flatMap { order.firstIndex(of: $0) }
        let i = from.map { min(max($0 + by, 0), order.count - 1) } ?? 0
        let next = order[i]
        if extend, let a = anchor, let j = order.firstIndex(of: a) { hashes = Array(order[min(i, j)...max(i, j)]) }
        else { hashes = [next]; anchor = next }
        cursor = next
        return next
    }

    /// Applies a click on `hash`, reading ⌘/⇧ from the current event. Returns true when it was a plain click.
    @discardableResult
    mutating func click(_ hash: String, in order: [String]) -> Bool {
        let flags = NSEvent.modifierFlags
        cursor = hash
        if flags.contains(.shift), let a = anchor, let i = order.firstIndex(of: a), let j = order.firstIndex(of: hash) {
            let range = Set(order[min(i, j)...max(i, j)])
            hashes = order.filter { range.contains($0) || hashes.contains($0) }
            return false
        }
        if flags.contains(.command) {
            if let i = hashes.firstIndex(of: hash) { hashes.remove(at: i) } else { hashes = order.filter { $0 == hash || hashes.contains($0) } }
            anchor = hash
            return false
        }
        hashes = [hash]; anchor = hash
        return true
    }
}

/// Shown under the History list while more than one commit is selected.
struct MultiSelectionBar<More: View>: View {
    @Environment(AppModel.self) var model
    let commits: [Commit]
    let clear: () -> Void
    @ViewBuilder var more: () -> More
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "checklist").foregroundStyle(Theme.accent)
            Text("\(commits.count) commits selected").font(.callout.weight(.medium))
            Text("⌘-click to add or remove, ⇧-click for a range").font(.caption).foregroundStyle(.tertiary)
            Spacer()
            ActionButton(title: "Cherry-pick…", symbol: "arrow.down.right.and.arrow.up.left", key: PickKind.cherryPick.rawValue,
                         help: "Cherry-pick these commits onto \(model.status.branch)", enabled: model.inProgress == nil, showTitle: false) {
                model.multiPick = MultiPickRequest(commits: commits, kind: .cherryPick) }
            ActionButton(title: "Revert…", symbol: "arrow.uturn.left", key: PickKind.revert.rawValue,
                         help: "Revert these commits on \(model.status.branch)", enabled: model.inProgress == nil, showTitle: false) {
                model.multiPick = MultiPickRequest(commits: commits, kind: .revert) }
            Menu { more() } label: { Image(systemName: "ellipsis.circle") }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("Squash, drop, compare, export…")
            Button("Clear selection", systemImage: "xmark.circle") { clear() }.buttonStyle(.borderless).labelStyle(.iconOnly).help("Clear selection")
        }.padding(.horizontal, 12).padding(.vertical, 6).background(.bar)
    }
}

/// Cherry-pick or revert several commits as one git sequence: order, `-x`, no-commit, and the mainline parent for merges.
/// Conflicts stop the sequence and show the usual banner (Continue / Skip / Abort) and merge editor.
struct MultiPickSheet: View {
    @Environment(AppModel.self) var model
    @Environment(\.dismiss) var dismiss
    let request: MultiPickRequest
    @State private var order: [Commit] = []
    @State private var recordOrigin = false
    @State private var noCommit = false
    @State private var mainline = 1

    var isPick: Bool { request.kind == .cherryPick }
    var verb: String { isPick ? "Cherry-pick" : "Revert" }
    var merges: [Commit] { order.filter(\.isMerge) }
    var maxParents: Int { merges.map(\.parents.count).max() ?? 0 }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("\(verb) \(order.count) commit\(order.count == 1 ? "" : "s") \(isPick ? "onto" : "on") \(model.status.branch)",
                  systemImage: isPick ? "arrow.down.right.and.arrow.up.left" : "arrow.uturn.left").font(.title3.weight(.semibold))
            Text(isPick ? "Applied top to bottom (oldest first by default). Drag to change the order."
                        : "Reverted top to bottom (newest first by default, so later changes are undone before the ones they build on). Drag to change the order.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            List {
                ForEach(Array(order.enumerated()), id: \.element.hash) { i, c in
                    HStack(spacing: 8) {
                        Image(systemName: "line.3.horizontal").foregroundStyle(.tertiary)
                        Text("\(i + 1)").font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(width: 18)
                        Text(c.shortHash).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                        if c.isMerge { Chip(text: "merge", symbol: "arrow.triangle.merge", tint: .purple) }
                        Text(c.subject).lineLimit(1)
                        Spacer()
                        Text(c.author).font(.caption).foregroundStyle(.tertiary).lineLimit(1)
                    }.frame(minHeight: 24)
                }.onMove { order.move(fromOffsets: $0, toOffset: $1) }
            }.frame(minHeight: 140, maxHeight: 300)
            HStack(spacing: 8) {
                Button("Oldest first", systemImage: "arrow.down") { order = sorted(oldestFirst: true) }.help("Oldest first")
                Button("Newest first", systemImage: "arrow.up") { order = sorted(oldestFirst: false) }.help("Newest first")
            }.buttonStyle(.borderless).labelStyle(.iconOnly)
            VStack(alignment: .leading, spacing: 6) {
                if isPick {
                    Toggle("Record where each commit came from (-x)", isOn: $recordOrigin).help("Adds “(cherry picked from commit …)” to each message")
                }
                Toggle("Apply without committing (--no-commit)", isOn: $noCommit).help("Leave the combined changes staged so you can commit them yourself")
                if !merges.isEmpty {
                    HStack {
                        Text("Mainline for merge commits")
                        Picker("", selection: $mainline) {
                            ForEach(1...max(maxParents, 2), id: \.self) { n in Text(parentLabel(n)).tag(n) }
                        }.labelsHidden().fixedSize()
                    }
                    Text(isPick ? "The changes the merge brought in relative to this parent are applied." : "The changes the merge brought in relative to this parent are undone.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }.toggleStyle(.checkbox)
            Label("A snapshot is saved first; Undo in the notice puts the branch back. On a conflict, resolve in Changes and Continue.", systemImage: "clock.arrow.circlepath")
                .font(.caption).foregroundStyle(.secondary)
            if model.inProgress != nil { Label("Finish or abort the operation in progress first.", systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange) }
            HStack { Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("\(verb) \(order.count)") {
                    model.pick(order, kind: request.kind, options: PickOptions(recordOrigin: isPick && recordOrigin, noCommit: noCommit, mainline: merges.isEmpty ? nil : mainline))
                    dismiss()
                }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent).disabled(order.isEmpty || model.inProgress != nil)
            }
        }
        .padding(22).frame(width: 620)
        .onAppear { order = sorted(oldestFirst: isPick) }
    }

    /// `request.commits` are newest first (History order).
    func sorted(oldestFirst: Bool) -> [Commit] { oldestFirst ? request.commits.reversed() : request.commits }

    func parentLabel(_ n: Int) -> String {
        guard let m = merges.first, n <= m.parents.count else { return "Parent \(n)" }
        let p = String(m.parents[n - 1].prefix(7))
        return n == 1 ? "Parent 1 (\(p), the branch merged into)" : "Parent \(n) (\(p), the merged branch)"
    }
}
