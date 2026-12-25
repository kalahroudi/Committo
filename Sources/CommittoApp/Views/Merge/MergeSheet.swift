import SwiftUI
import CommittoCore

/// What the merge sheet opens with: a source branch (or commit) and a mode; nil picks a sensible default.
struct MergeRequest: Identifiable {
    let id = UUID()
    var source: String?
    var mode: MergeMode?
}

extension MergeMode {
    var symbol: String {
        switch self { case .mergeCommit: "arrow.triangle.merge"; case .fastForward: "forward.fill"; case .squash: "square.stack.3d.down.forward"; case .rebase: "arrow.triangle.capsulepath" }
    }
    var caption: String {
        switch self {
        case .mergeCommit: "Joins both histories with a merge commit."
        case .fastForward: "Moves the branch forward; no new commit."
        case .squash: "One new commit with all the changes."
        case .rebase: "Replays your commits on top. New hashes."
        }
    }
    var verb: String { switch self { case .mergeCommit: "Merge"; case .fastForward: "Fast-forward"; case .squash: "Squash"; case .rebase: "Rebase" } }
}

extension AppModel {
    /// Opens the merge preview sheet. `afterDismiss` waits for another sheet (the palette) to close first.
    func showMerge(_ source: String? = nil, mode: MergeMode? = nil, afterDismiss: Bool = false) {
        let r = MergeRequest(source: source, mode: mode)
        guard afterDismiss else { mergeRequest = r; return }
        Task { try? await Task.sleep(for: .milliseconds(300)); mergeRequest = r }
    }

    /// Runs the previewed integration. Conflicts become a notice that opens the merge editor; the banner takes over.
    func runMerge(_ source: String, mode: MergeMode, squashMessage: String?) {
        let name = source.count == 40 ? String(source.prefix(7)) : source
        let title = mode == .rebase ? "Rebasing onto \(name)" : "\(mode.verb == "Merge" ? "Merging" : mode.verb == "Squash" ? "Squashing" : "Fast-forwarding to") \(name)"
        perform(title, key: "merge") { [weak self] r in
            let oldTip = mode == .rebase ? await r.revParse("HEAD") : nil
            let oldBase = mode == .rebase ? await r.mergeBase("HEAD", source) : nil
            do { try await r.integrate(source, mode: mode) }
            catch {
                let conflicted = ((try? await r.status())?.changes ?? []).filter { $0.kind == .conflicted }.map(\.path)
                guard !conflicted.isEmpty, let self else { throw error }
                if mode == .squash, let squashMessage { self.preparedMessage = squashMessage }
                let n = conflicted.count
                throw NoticeError(notice: Notice(kind: .info, title: "\(mode.verb) stopped on \(n) conflicted file\(n == 1 ? "" : "s")",
                                                 suggestion: mode == .squash ? "Resolve them, then commit the squash." : "Resolve them, then Continue from the banner.",
                                                 actions: [NoticeAction(title: "Resolve") { [weak self] in self?.openMergeEditor(conflicted[0]) }]))
            }
            guard let self else { return }
            switch mode {
            case .squash:
                if let squashMessage { self.preparedMessage = squashMessage }
                self.pane = .changes
                self.ops.post(Notice(kind: .success, title: "Squashed \(name): review and commit"))
            case .rebase:
                let compare = (oldTip != nil && oldBase != nil) ? [self.compareAction(oldBase: oldBase!, oldTip: oldTip!, newBase: source)] : []
                await self.offerLeasePushIfRewritten(r, title: "Rebased onto \(name)", extraActions: compare)
                if !self.ops.notices.contains(where: { $0.title == "Rebased onto \(name)" }) { self.ops.post(Notice(kind: .success, title: "Rebased onto \(name)", actions: compare)) }
            case .mergeCommit: self.ops.post(Notice(kind: .success, title: "Merged \(name)"))
            case .fastForward: self.ops.post(Notice(kind: .success, title: "Fast-forwarded to \(name)"))
            }
        }
    }
}

/// Merge preview (SPEC §7.6, mock 14): pick a branch and a mode, see how the commits land before anything runs.
/// Everything shown is computed with `git merge-tree`; HEAD, the index and the work tree are untouched until Run.
struct MergeSheet: View {
    @Environment(AppModel.self) var model
    @Environment(\.dismiss) var dismiss
    let request: MergeRequest
    @State private var source = ""
    @State private var mode: MergeMode = .mergeCommit
    @State private var modeChosen = false
    @State private var preview: IntegrationPreview?
    @State private var error: String?
    @State private var computing = false
    @State private var selectedFile: PreviewFile?
    @State private var fileDiff: FileDiff?

    var current: String { model.status.branch }
    var candidates: [String] {
        var names = model.branches.filter { !$0.isCurrent && !$0.name.hasSuffix("/HEAD") }.sorted { ($0.isRemote ? 1 : 0, $0.name) < ($1.isRemote ? 1 : 0, $1.name) }.map(\.name)
        if !source.isEmpty && !names.contains(source) { names.insert(source, at: 0) }
        return names
    }
    var sourceLabel: String { source.count == 40 && !model.branches.contains { $0.name == source } ? String(source.prefix(7)) : source }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            modes
            if let error { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.callout) }
            if let p = preview, p.source == source, p.mode == mode {
                graphs(p)
                summary(p)
                tiles(p)
                files(p)
            } else if error == nil {
                LoadingState(title: "Previewing…").frame(height: 420)
            }
            footer
        }
        .padding(20).frame(width: 820)
        .onAppear(perform: setUp)
        .task(id: "\(source)#\(mode.rawValue)#\(model.statusVersion)") { await compute() }
        .task(id: selectedFile) { await loadDiff() }
    }

    // MARK: Pieces

    var header: some View {
        HStack(spacing: 8) {
            Image(systemName: mode.symbol).font(.title2).foregroundStyle(Theme.gradient)
            Picker("", selection: $source) { ForEach(candidates, id: \.self) { Text($0 == source ? sourceLabel : $0).tag($0) } }
                .labelsHidden().frame(maxWidth: 260).help("Branch to bring in")
            Image(systemName: mode == .rebase ? "arrow.left" : "arrow.right").foregroundStyle(.secondary)
                .help(mode == .rebase ? "\(current) is replayed on top of \(sourceLabel)" : "\(sourceLabel) lands on \(current)")
            Chip(text: current, symbol: "location.fill", tint: Theme.accent)
            Spacer()
            if computing { ProgressView().controlSize(.small).help("Recomputing the preview") }
        }
    }

    var modes: some View {
        HStack(spacing: 8) {
            ForEach(Array(MergeMode.allCases.enumerated()), id: \.element) { i, m in
                let locked = m == .fastForward && preview.map { $0.source == source && $0.mode == .fastForward && $0.blocked != nil } == true
                Button { mode = m; modeChosen = true } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 5) {
                            Image(systemName: locked ? "lock.fill" : m.symbol)
                            Text(m.title).fontWeight(.semibold)
                            Spacer(); Text("\(i + 1)").font(.caption2.monospaced()).foregroundStyle(.tertiary)
                        }
                        Text(m.caption).font(.caption).foregroundStyle(.secondary).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(9).frame(maxWidth: .infinity, minHeight: 58, alignment: .topLeading)
                    .background(mode == m ? Theme.accent.opacity(0.14) : Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(mode == m ? Theme.accent : .clear, lineWidth: 1.5))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(KeyEquivalent(Character("\(i + 1)")), modifiers: [])
                .help("\(m.title) (\(i + 1))")
            }
        }
    }

    func graphs(_ p: IntegrationPreview) -> some View {
        HStack(spacing: 10) {
            panel("Now", chip: "\(current) + \(sourceLabel)") { MiniGraph(sketch: .before(p, current: current, source: sourceLabel)) }
            Image(systemName: "arrow.right").font(.title3).foregroundStyle(Theme.accent)
            panel("After", chip: afterChip(p)) { MiniGraph(sketch: .after(p, current: current, source: sourceLabel)) }
        }
    }

    func panel(_ title: String, chip: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack { Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary); Chip(text: chip) }
            content().frame(maxWidth: .infinity, minHeight: 86, alignment: .leading)
        }
        .padding(10).background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
    }

    func afterChip(_ p: IntegrationPreview) -> String {
        if !p.canRun { return "unchanged" }
        switch p.mode {
        case .fastForward: return "+\(p.behindCount) commit\(p.behindCount == 1 ? "" : "s")"
        case .mergeCommit: return "+\(p.behindCount + 1) commits"
        case .squash: return "+1 commit"
        case .rebase: return p.isFastForward ? "+\(p.behindCount) commits" : "\(p.rewritten.count) rewritten"
        }
    }

    func summary(_ p: IntegrationPreview) -> some View {
        HStack(spacing: 8) {
            Image(systemName: !p.canRun ? (p.isUpToDate ? "checkmark.circle" : "lock.fill") : p.conflicts.isEmpty ? "checkmark.seal" : "exclamationmark.triangle.fill")
                .foregroundStyle(!p.canRun ? Color.secondary : p.conflicts.isEmpty ? Color.green : Color.orange)
            Text(p.summary).font(.headline)
            Spacer()
            SyncBadge(ahead: p.aheadCount, behind: p.behindCount).help("\(current) has \(p.aheadCount) commits \(sourceLabel) lacks; \(sourceLabel) has \(p.behindCount) \(current) lacks")
        }
    }

    func tiles(_ p: IntegrationPreview) -> some View {
        HStack(alignment: .top, spacing: 8) {
            tile("Lands", symbol: "tray.and.arrow.down", text: landsText(p))
            tile("Hashes", symbol: "number", text: hashesText(p), warn: p.mode == .rebase && !p.rewritten.isEmpty)
            tile("Undo", symbol: "arrow.uturn.backward", text: undoText(p))
        }
    }

    func tile(_ title: String, symbol: String, text: String, warn: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Label(title, systemImage: symbol).font(.caption2.weight(.semibold)).foregroundStyle(warn ? .orange : .secondary)
            Text(text).font(.caption).fixedSize(horizontal: false, vertical: true)
        }
        .padding(8).frame(maxWidth: .infinity, alignment: .topLeading)
        .background((warn ? Color.orange : Color.secondary).opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
    }

    func landsText(_ p: IntegrationPreview) -> String {
        if !p.canRun { return "Nothing." }
        switch p.mode {
        case .fastForward: return "\(current) moves to \(sourceLabel): \(p.behindCount) commit\(p.behindCount == 1 ? "" : "s") added as they are."
        case .mergeCommit: return "\(p.behindCount) commit\(p.behindCount == 1 ? "" : "s") from \(sourceLabel), joined by one merge commit."
        case .squash: return "All changes of \(p.behindCount) commit\(p.behindCount == 1 ? "" : "s"), staged as one commit for you to write."
        case .rebase: return p.isFastForward ? "\(current) moves to \(sourceLabel)." : "\(sourceLabel)'s \(p.behindCount) commit\(p.behindCount == 1 ? "" : "s") go under \(current)'s own."
        }
    }

    func hashesText(_ p: IntegrationPreview) -> String {
        if !p.canRun { return "No change." }
        switch p.mode {
        case .fastForward: return "Every hash stays the same."
        case .mergeCommit: return "Existing hashes kept; one new merge commit."
        case .squash: return "\(sourceLabel)'s commits stay on \(sourceLabel); one new commit on \(current)."
        case .rebase:
            if p.isFastForward { return "Every hash stays the same." }
            var s = "\(p.rewritten.count) commit\(p.rewritten.count == 1 ? "" : "s") get new hashes; a pushed branch needs a force push (with lease)."
            if !p.skipped.isEmpty { s += " \(p.skipped.count) already upstream, dropped." }
            return s
        }
    }

    func undoText(_ p: IntegrationPreview) -> String {
        if !p.canRun { return "Nothing to undo." }
        if !p.conflicts.isEmpty { return "Stops on conflicts: Abort in the banner puts everything back." }
        if p.mode == .squash { return "Nothing is committed: unstage the changes to undo." }
        return "⌥⌘Z, or git reset --keep ORIG_HEAD."
    }

    func files(_ p: IntegrationPreview) -> some View {
        HSplitView {
            List(selection: $selectedFile) {
                if !p.conflicts.isEmpty {
                    SwiftUI.Section {
                        ForEach(p.conflicts) { c in conflictRow(c).tag(conflictTag(c, p)) }
                    } header: {
                        Label("Conflicts open in the merge editor after you run it", systemImage: "arrow.triangle.merge").font(.caption)
                    }
                }
                SwiftUI.Section("Files · \(p.files.count)") {
                    ForEach(p.files) { f in fileRow(f).tag(f) }
                    if p.files.isEmpty { Text(p.canRun ? "No file changes." : "Nothing would change.").font(.caption).foregroundStyle(.secondary) }
                }
            }
            .frame(minWidth: 280)
            Group {
                if let fileDiff { ScrollView([.vertical, .horizontal]) { DiffMini(diff: fileDiff).padding(8) } }
                else if selectedFile != nil { LoadingState(title: "Reading diff…") }
                else { EmptyState(symbol: "doc.text.magnifyingglass", title: "Result diff", message: "Pick a file to see it after the \(mode.verb.lowercased()), against \(current) now.") }
            }.frame(minWidth: 340)
        }
        .frame(height: 280)
    }

    func conflictTag(_ c: PreviewConflict, _ p: IntegrationPreview) -> PreviewFile {
        p.files.first { $0.path == c.path } ?? PreviewFile(path: c.path, oldPath: nil, kind: .conflicted, additions: nil, deletions: nil)
    }

    func conflictRow(_ c: PreviewConflict) -> some View {
        let tip = c.regions == 0 ? "The file itself conflicts (changed on one side, deleted or added on the other)" : "\(c.regions) conflicting region\(c.regions == 1 ? "" : "s")"
        return HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(c.path).font(.system(size: 12, design: .monospaced)).lineLimit(1).truncationMode(.middle)
            Spacer()
            Chip(text: c.regions == 0 ? "whole file" : "\(c.regions)", tint: .orange).help(tip)
        }
    }

    func fileRow(_ f: PreviewFile) -> some View {
        HStack(spacing: 6) {
            Text(f.kind.rawValue).font(.caption.monospaced().weight(.bold)).foregroundStyle(kindColor(f.kind)).frame(width: 14)
            Text(f.path).font(.system(size: 12, design: .monospaced)).lineLimit(1).truncationMode(.middle).help(f.oldPath.map { "Renamed from \($0)" } ?? f.path)
            Spacer()
            if let a = f.additions, let d = f.deletions {
                Text("+\(a)").foregroundStyle(.green)
                Text("−\(d)").foregroundStyle(.red)
            } else { Image(systemName: "doc.zipper").foregroundStyle(.secondary).help("Binary") }
        }.font(.caption)
    }

    func kindColor(_ k: ChangeKind) -> Color {
        switch k { case .added: .green; case .deleted: .red; case .renamed, .copied: .blue; case .conflicted: .orange; default: .secondary }
    }

    var footer: some View {
        HStack(spacing: 10) {
            if !model.status.isClean {
                Label(mode == .rebase ? "Uncommitted changes are stashed and put back" : "Uncommitted changes: git stops if the merge touches them",
                      systemImage: "tray.full").font(.caption).foregroundStyle(.secondary)
            }
            if model.inProgress != nil { Label("Finish the operation in progress first", systemImage: "exclamationmark.octagon").font(.caption).foregroundStyle(.orange) }
            Spacer()
            Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            Button { run() } label: { Label(runTitle, systemImage: mode.symbol) }
                .buttonStyle(.borderedProminent).keyboardShortcut(.return, modifiers: .command)
                .disabled(!canRun).help(canRun ? "\(runTitle) (⌘↩)" : preview?.summary ?? "Computing the preview…")
        }
    }

    var runTitle: String {
        let c = preview?.conflicts.isEmpty == false ? " with conflicts" : ""
        return mode == .rebase ? "Rebase onto \(sourceLabel)\(c)" : "\(mode.verb) \(sourceLabel)\(c)"
    }
    var canRun: Bool {
        guard let p = preview, p.source == source, p.mode == mode, !computing else { return false }
        return p.canRun && model.inProgress == nil && !model.ops.isRunning("merge")
    }

    // MARK: Work

    func setUp() {
        guard source.isEmpty else { return }
        if let m = request.mode { mode = m; modeChosen = true }
        if let s = request.source { source = s; return }
        let local = model.branches.filter { !$0.isRemote && !$0.isCurrent }
        source = local.first { ["main", "master", "develop"].contains($0.name) }?.name
            ?? local.max { $0.lastCommit < $1.lastCommit }?.name
            ?? candidates.first ?? ""
    }

    /// `.task(id:)` cancels the previous run when the source or mode changes, so superseded previews never land.
    func compute() async {
        guard let r = model.current, !source.isEmpty else { return }
        computing = true; error = nil
        defer { computing = false }
        do {
            let p = try await r.previewIntegration(source, mode: mode)
            try Task.checkCancellation()
            // Default to a fast-forward when one is possible and no mode was picked.
            if !modeChosen && p.isFastForward && mode == .mergeCommit { modeChosen = true; mode = .fastForward; return }
            preview = p
            if let s = selectedFile, !p.files.contains(s) && !p.conflicts.contains(where: { $0.path == s.path }) { selectedFile = nil }
        } catch is CancellationError {
        } catch {
            if Task.isCancelled { return }
            self.error = GitErrorExplainer.explain(error).title
        }
    }

    func loadDiff() async {
        fileDiff = nil
        guard let f = selectedFile, let p = preview, let r = model.current else { return }
        fileDiff = try? await r.previewDiff(p, file: f)
    }

    func run() {
        guard canRun, let p = preview else { return }
        dismiss()
        model.runMerge(source, mode: mode, squashMessage: mode == .squash ? p.squashMessage : nil)
    }
}

// MARK: - Mini before/after graph

/// A tiny lane drawing: dots on rows (lanes), edges between them; new commits highlighted, ones left behind faded.
struct GraphSketch {
    enum Style { case normal, new, faded }
    struct Node { var col: Int; var lane: Int; var style: Style; var help: String; var label: String? = nil }
    struct Edge { var from: Int; var to: Int; var style: Style }
    var nodes: [Node] = []
    var edges: [Edge] = []
    /// Branch name drawn after the last node of a lane.
    var tips: [(node: Int, name: String)] = []

    static let maxDots = 4

    @discardableResult mutating func add(_ n: Node) -> Int { nodes.append(n); return nodes.count - 1 }

    /// Adds a run of commits (newest first in `commits`) after `from` on `lane`, capped with a "+N" dot.
    mutating func run(_ commits: [Commit], total: Int, from: Int, lane: Int, startCol: Int, style: Style, edge: Style? = nil, label: ((Commit) -> String?)? = nil) -> (last: Int, col: Int) {
        var prev = from, col = startCol
        let ordered = Array(commits.reversed())
        let shown = total > Self.maxDots ? Array(ordered.suffix(Self.maxDots - 1)) : ordered
        if total > Self.maxDots {
            let i = add(Node(col: col, lane: lane, style: style, help: "\(total - shown.count) more commits", label: "+\(total - shown.count)"))
            edges.append(Edge(from: prev, to: i, style: edge ?? style)); prev = i; col += 1
        }
        for c in shown {
            let i = add(Node(col: col, lane: lane, style: style, help: "\(c.shortHash) \(c.subject)", label: label?(c)))
            edges.append(Edge(from: prev, to: i, style: edge ?? style)); prev = i; col += 1
        }
        return (prev, col)
    }

    static func before(_ p: IntegrationPreview, current: String, source: String) -> GraphSketch {
        var g = GraphSketch()
        let base = g.add(Node(col: 0, lane: 0, style: .normal, help: p.mergeBase.map { "Common ancestor \($0.prefix(7))" } ?? "Common ancestor"))
        let ours = g.run(p.ours, total: p.aheadCount, from: base, lane: 0, startCol: 1, style: .normal)
        let theirs = g.run(p.theirs, total: p.behindCount, from: base, lane: 1, startCol: 1, style: .normal)
        g.tips = [(ours.last, current), (theirs.last, source)]
        if theirs.last == base { g.tips = [(base, "\(current), \(source)")] }
        return g
    }

    static func after(_ p: IntegrationPreview, current: String, source: String) -> GraphSketch {
        var g = GraphSketch()
        let base = g.add(Node(col: 0, lane: 0, style: .normal, help: "Common ancestor"))
        guard p.canRun else { return before(p, current: current, source: source) }
        switch p.mode {
        case .fastForward:
            let t = g.run(p.theirs, total: p.behindCount, from: base, lane: 0, startCol: 1, style: .new)
            g.tips = [(t.last, "\(current), \(source)")]
        case .mergeCommit:
            let o = g.run(p.ours, total: p.aheadCount, from: base, lane: 0, startCol: 1, style: .normal)
            let t = g.run(p.theirs, total: p.behindCount, from: base, lane: 1, startCol: 1, style: .new)
            let m = g.add(Node(col: max(o.col, t.col), lane: 0, style: .new, help: "Merge \(source) into \(current)", label: "M"))
            g.edges += [GraphSketch.Edge(from: o.last, to: m, style: .new), GraphSketch.Edge(from: t.last, to: m, style: .new)]
            g.tips = [(m, current), (t.last, source)]
        case .squash:
            let o = g.run(p.ours, total: p.aheadCount, from: base, lane: 0, startCol: 1, style: .normal)
            let t = g.run(p.theirs, total: p.behindCount, from: base, lane: 1, startCol: 1, style: .faded)
            let s = g.add(Node(col: max(o.col, t.col), lane: 0, style: .new, help: "One commit with all of \(source)'s changes", label: "S"))
            g.edges.append(GraphSketch.Edge(from: o.last, to: s, style: .new))
            g.tips = [(s, current), (t.last, source)]
        case .rebase:
            let t = g.run(p.theirs, total: p.behindCount, from: base, lane: 0, startCol: 1, style: .normal)
            if p.isFastForward { g.tips = [(t.last, "\(current), \(source)")]; break }
            let o = g.run(p.ours, total: p.aheadCount, from: base, lane: 1, startCol: 1, style: .faded)
            let n = g.run(Array(p.rewritten.reversed()), total: p.rewritten.count, from: t.last, lane: 0, startCol: t.col, style: .new, label: { _ in "′" })
            g.tips = [(n.last, current), (o.last, "old \(current)")]
            if n.last == t.last { g.tips = [(t.last, "\(current), \(source)")] }
        }
        return g
    }
}

extension GraphSketch {
    /// "Rebase and merge" on a provider: the base moves forward over copies of the pull request's commits.
    /// The preview was computed the other way round (head rebased onto base), so `ours` is the pull request.
    static func providerRebase(_ p: IntegrationPreview, base: String, head: String) -> GraphSketch {
        var g = GraphSketch()
        let root = g.add(Node(col: 0, lane: 0, style: .normal, help: "Common ancestor"))
        let t = g.run(p.theirs, total: p.behindCount, from: root, lane: 0, startCol: 1, style: .normal)
        let old = g.run(p.ours, total: p.aheadCount, from: root, lane: 1, startCol: 1, style: .faded)
        let new = g.run(p.ours, total: p.aheadCount, from: t.last, lane: 0, startCol: t.col, style: .new, label: { _ in "′" })
        g.tips = [(new.last, base), (old.last, head)]
        return g
    }
}

struct MiniGraph: View {
    let sketch: GraphSketch
    let step: CGFloat = 30, laneGap: CGFloat = 32, r: CGFloat = 6

    func point(_ n: GraphSketch.Node) -> CGPoint { CGPoint(x: 12 + CGFloat(n.col) * step, y: 14 + CGFloat(n.lane) * laneGap) }

    func color(_ s: GraphSketch.Style) -> Color { switch s { case .normal: .secondary; case .new: Theme.accent; case .faded: .secondary.opacity(0.35) } }

    var body: some View {
        let lanes = (sketch.nodes.map(\.lane).max() ?? 0) + 1
        ZStack(alignment: .topLeading) {
            Canvas { ctx, _ in
                for e in sketch.edges {
                    let a = point(sketch.nodes[e.from]), b = point(sketch.nodes[e.to])
                    var path = Path(); path.move(to: a)
                    if a.y == b.y { path.addLine(to: b) }
                    else { path.addCurve(to: b, control1: CGPoint(x: a.x + step * 0.6, y: a.y), control2: CGPoint(x: b.x - step * 0.6, y: b.y)) }
                    ctx.stroke(path, with: .color(color(e.style)), style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: e.style == .faded ? [3, 3] : []))
                }
            }
            ForEach(sketch.nodes.indices, id: \.self) { i in
                let n = sketch.nodes[i], p = point(n)
                ZStack {
                    Circle().fill(n.style == .new ? Theme.accent : Color(nsColor: .windowBackgroundColor))
                    Circle().strokeBorder(color(n.style), style: StrokeStyle(lineWidth: 2, dash: n.style == .faded ? [2, 2] : []))
                    if let l = n.label, l.count <= 1 { Text(l).font(.system(size: 7, weight: .bold)).foregroundStyle(n.style == .new ? .white : .secondary) }
                }
                .frame(width: r * 2 + (n.label.map { $0.count > 1 ? 14 : 0 } ?? 0), height: r * 2)
                .overlay { if let l = n.label, l.count > 1 { Text(l).font(.system(size: 8, weight: .semibold)).foregroundStyle(.secondary) } }
                .position(p).help(n.help)
            }
            ForEach(sketch.tips.indices, id: \.self) { i in
                let t = sketch.tips[i], p = point(sketch.nodes[t.node])
                Text(t.name).font(.caption2.weight(.medium)).lineLimit(1).fixedSize()
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(Color.secondary.opacity(0.12), in: Capsule())
                    .offset(x: p.x + r + 6 + (sketch.nodes[t.node].label.map { $0.count > 1 ? 7 : 0 } ?? 0), y: p.y - 8)
            }
        }
        .frame(height: CGFloat(lanes) * laneGap + 4, alignment: .topLeading)
    }
}
