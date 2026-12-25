import SwiftUI
import CommittoCore

enum FileHistoryTab: String, CaseIterable, Identifiable { case history = "History", blame = "Blame"; var id: String { rawValue } }

/// What the file-history sheet opens on. `rev` blames that commit instead of the working copy
/// (used from a commit's file list in History, where the file may no longer exist).
struct FileHistoryTarget: Identifiable, Equatable {
    let path: String
    var tab: FileHistoryTab = .history
    var rev: String? = nil
    var id: String { path + "#" + (rev ?? "") }
}

extension AppModel {
    /// Opens the file history / blame sheet. `afterDismiss` waits for another sheet (the palette) to close first.
    func showFileHistory(_ path: String, tab: FileHistoryTab = .history, rev: String? = nil, afterDismiss: Bool = false) {
        let target = FileHistoryTarget(path: path, tab: tab, rev: rev)
        guard afterDismiss else { fileHistory = target; return }
        Task { try? await Task.sleep(for: .milliseconds(300)); fileHistory = target }
    }
}

/// History of one file (following renames) and line-by-line blame, in one sheet.
struct FileHistorySheet: View {
    @Environment(AppModel.self) var model
    @Environment(\.dismiss) var dismiss
    let target: FileHistoryTarget
    @State private var tab: FileHistoryTab = .history

    // History tab
    @State private var revisions: [FileRevision]?
    @State private var historyError: ExplainedError?
    @State private var expanded: Set<String> = []
    @State private var diffs: [String: FileDiff] = [:]
    @State private var diffErrors: [String: String] = [:]
    @State private var focusHash: String?

    // Blame tab
    @State private var blameAt: [BlameAnchor] = []          // stack: last is what's shown; empty = working copy / target.rev
    @State private var blame: BlameDisplay?
    @AppStorage("blameIgnoreWhitespace") private var ignoreWS = false
    @AppStorage("blameDetectMoves") private var detectMoves = false
    @AppStorage("blameDetectCopies") private var detectCopies = false
    @AppStorage("blameUseIgnoreRevs") private var useIgnoreRevs = false
    @State private var blameError: ExplainedError?
    @State private var selectedCommit: Int?

    static let historyLimit = 2_000

    init(target: FileHistoryTarget) { self.target = target; _tab = State(initialValue: target.tab) }

    struct BlameAnchor: Equatable { let rev: String; let path: String; let label: String }
    var blameRev: String? { blameAt.last?.rev ?? target.rev }
    var blamePath: String { blameAt.last?.path ?? target.path }
    var blameOptions: BlameOptions { BlameOptions(ignoreWhitespace: ignoreWS, detectMoves: detectMoves, detectCopies: detectCopies, useIgnoreRevsFile: useIgnoreRevs) }
    var blameKey: String { "\(blameRev ?? "WORKTREE")#\(blamePath)#\(ignoreWS)\(detectMoves)\(detectCopies)\(useIgnoreRevs)" }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            Group {
                switch tab {
                case .history: historyTab
                case .blame: blameTab
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 820, idealWidth: 1040, minHeight: 540, idealHeight: 720)
        .task(id: target.path) { await loadHistory() }
        .task(id: tab == .blame ? blameKey : nil) { if tab == .blame { await loadBlame() } }
        // Memory pressure: keep only what is on screen. Expanding a row or opening Blame reads it again.
        .onChange(of: model.memoryPressureCount) {
            if tab == .history { diffs = diffs.filter { expanded.contains($0.key) }; blame = nil }
            else { diffs = [:] }
        }
    }

    var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "doc.text").foregroundStyle(Theme.accent)
            VStack(alignment: .leading, spacing: 1) {
                Text((target.path as NSString).lastPathComponent).font(.headline)
                let dir = (target.path as NSString).deletingLastPathComponent
                if !dir.isEmpty { Text(dir).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head) }
            }
            Spacer()
            Picker("", selection: $tab) { ForEach(FileHistoryTab.allCases) { Text($0.rawValue).tag($0) } }
                .pickerStyle(.segmented).frame(width: 200).labelsHidden()
            Spacer()
            Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
        }.padding(.horizontal, 16).padding(.vertical, 10)
    }

    // MARK: History

    @ViewBuilder var historyTab: some View {
        if let historyError { errorState(historyError) }
        else if let revisions {
            if revisions.isEmpty { EmptyState(symbol: "clock", title: "No history yet", message: "This file hasn't been committed.") }
            else {
                VStack(spacing: 0) {
                    if revisions.count >= Self.historyLimit { note("Showing the newest \(Self.historyLimit.formatted()) commits.") }
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(spacing: 0) {
                                ForEach(revisions) { rev in revisionRow(rev).id(rev.commit.hash); Divider() }
                            }
                        }
                        .task(id: focusHash) {
                            guard let h = focusHash else { return }
                            try? await Task.sleep(for: .milliseconds(80))
                            withAnimation { proxy.scrollTo(h, anchor: .top) }
                        }
                    }
                }
            }
        } else { LoadingState(title: "Reading history of \((target.path as NSString).lastPathComponent)…") }
    }

    @ViewBuilder func revisionRow(_ rev: FileRevision) -> some View {
        let c = rev.commit, open = expanded.contains(c.hash)
        VStack(alignment: .leading, spacing: 0) {
            Button { toggle(rev) } label: { HStack(spacing: 8) {
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                    .rotationEffect(.degrees(open ? 90 : 0)).frame(width: 14)
                Text(c.subject).lineLimit(1)
                if rev.change == .renamed || rev.change == .copied, let old = rev.oldPath {
                    Chip(text: "\(rev.change == .renamed ? "renamed from" : "copied from") \(old)", symbol: "arrow.right", tint: .blue)
                } else if rev.change == .added { Chip(text: "added", tint: .green) }
                else if rev.change == .deleted { Chip(text: "deleted", tint: .red) }
                Spacer(minLength: 8)
                Text(c.author).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Text(c.date.relative).font(.caption).foregroundStyle(.tertiary).frame(width: 96, alignment: .trailing)
                Text(c.shortHash).font(.system(size: 11, design: .monospaced)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14).frame(minHeight: 32)
            .background(focusHash == c.hash ? Theme.accent.opacity(0.18) : .clear)
            .contentShape(Rectangle()) }
            .buttonStyle(.plain)
            .accessibilityLabel("\(c.subject), \(c.author), \(c.shortHash)")
            .accessibilityHint(open ? "Hide this commit's diff" : "Show this commit's diff of the file")
            .contextMenu {
                Button("Copy hash", systemImage: "number") { model.copyToPasteboard(c.hash) }
                Button("Copy message", systemImage: "text.quote") { model.copyToPasteboard(c.subject) }
                Divider()
                Button("Blame at this commit", systemImage: "person.text.rectangle") { blameAt = [BlameAnchor(rev: c.hash, path: rev.path, label: c.shortHash)]; selectedCommit = nil; tab = .blame }
                    .disabled(rev.change == .deleted)
                Button("Restore this version…", systemImage: "clock.arrow.2.circlepath") {
                    let t = RestoreFileTarget(path: rev.path, commit: c.hash, label: "\(c.shortHash) “\(c.subject)”")
                    dismiss(); model.afterPalette { model.restoreFile = t }
                }.disabled(rev.change == .deleted)
            }
            if open {
                Group {
                    if let d = diffs[c.hash] { FileDiffContent(diff: d, place: .commit(c.hash, parent: c.parents.first)) }
                    else if let e = diffErrors[c.hash] { Text(e).font(.caption).foregroundStyle(.secondary).padding(8) }
                    else { HStack { ProgressView().controlSize(.small); Text("Loading diff…").font(.caption).foregroundStyle(.secondary) }.padding(8) }
                }
                .padding(.leading, 36).padding(.trailing, 14).padding(.bottom, 10)
                .task { await loadDiff(rev) }
            }
        }
    }

    func toggle(_ rev: FileRevision) {
        if expanded.contains(rev.commit.hash) { expanded.remove(rev.commit.hash) } else { expanded.insert(rev.commit.hash) }
    }

    func loadHistory() async {
        guard let r = model.current else { return }
        do {
            var got = try await r.fileHistory(target.path, limit: Self.historyLimit)
            if got.isEmpty, let rev = target.rev { got = try await r.fileHistory(target.path, ref: rev, limit: Self.historyLimit) }
            if Task.isCancelled { return }
            revisions = got
            if got.count == 1 { expanded.insert(got[0].commit.hash) }
        } catch { if !Task.isCancelled { historyError = GitErrorExplainer.explain(error) } }
    }

    func loadDiff(_ rev: FileRevision) async {
        guard diffs[rev.commit.hash] == nil, let r = model.current else { return }
        do {
            if let d = try await r.fileDiff(rev) { diffs[rev.commit.hash] = d }
            else { diffErrors[rev.commit.hash] = "No changes to this file's content in this commit." }
        } catch { diffErrors[rev.commit.hash] = GitErrorExplainer.explain(error).title }
    }

    /// From blame: show this commit in the History tab, expanded and scrolled into view.
    func jumpToHistory(_ hash: String) {
        tab = .history
        guard let revisions else { return }
        if revisions.contains(where: { $0.commit.hash == hash }) {
            expanded.insert(hash); focusHash = hash
        } else {
            model.ops.post(Notice(kind: .info, title: "That commit isn't in this file's history list",
                                  suggestion: "It may be past the newest \(Self.historyLimit.formatted()) commits, or reached through a rename git didn't follow."))
        }
    }

    // MARK: Blame

    @ViewBuilder var blameTab: some View {
        VStack(spacing: 0) {
            blameBar
            if let blameError { errorState(blameError) }
            else if let blame, blame.key == blameKey {
                if blame.result.lines.isEmpty { EmptyState(symbol: "doc", title: "Empty file", message: "There are no lines to blame.") }
                else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(blame.result.lines) { line in blameRow(line, blame) }
                        }.padding(.vertical, 4)
                    }
                    if let i = selectedCommit, i < blame.result.commits.count { commitPanel(blame.result.commits[i]) }
                }
            } else { LoadingState(title: "Blaming \((blamePath as NSString).lastPathComponent)… large files can take a few seconds") }
        }
    }

    var blameBar: some View {
        HStack(spacing: 8) {
            if let a = blameAt.last {
                Button { blameAt.removeLast(); selectedCommit = nil } label: { Label("Back", systemImage: "chevron.left") }
                    .buttonStyle(.borderless).help("Go back to the previous blame")
                Text("At \(a.label)").font(.callout.weight(.medium))
                if a.path != target.path { Chip(text: a.path, symbol: "arrow.left", tint: .blue) }
            } else if let rev = target.rev {
                Text("At \(String(rev.prefix(7)))").font(.callout.weight(.medium))
            } else { Text("Working copy").font(.callout.weight(.medium)) }
            Spacer()
            Menu {
                Toggle("Ignore whitespace changes", isOn: $ignoreWS)
                Toggle("Follow lines moved within the file", isOn: $detectMoves)
                Toggle("Follow lines copied from other files", isOn: $detectCopies)
                Toggle("Skip commits in .git-blame-ignore-revs", isOn: $useIgnoreRevs).disabled(!(model.current?.hasIgnoreRevsFile ?? false))
            } label: { Image(systemName: blameOptions.isDefault ? "slider.horizontal.3" : "slider.horizontal.below.square.filled.and.square") }
                .menuStyle(.borderlessButton).fixedSize().help("Blame options")
            if let b = blame, b.key == blameKey {
                Text("\(b.result.lines.count.formatted()) lines · \(b.result.commits.count.formatted()) commits").font(.caption).foregroundStyle(.secondary)
                if b.result.isTruncated { Chip(text: "first \(b.result.lines.count.formatted()) lines", symbol: "scissors", tint: .orange) }
            }
        }.padding(.horizontal, 14).padding(.vertical, 6).background(.bar)
    }

    @ViewBuilder func blameRow(_ line: BlameLine, _ b: BlameDisplay) -> some View {
        let c = b.result.commits[line.commit]
        let selected = selectedCommit == line.commit
        Button { selectedCommit = selected ? nil : line.commit } label: { HStack(spacing: 0) {
            Rectangle().fill(Theme.accent.opacity(0.15 + 0.85 * b.age[line.commit])).frame(width: 3)
            HStack(spacing: 6) {
                if line.startsRun {
                    Text(c.isUncommitted ? "•••••••" : c.shortHash).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                    Text(c.isUncommitted ? "Not committed" : c.author).lineLimit(1)
                    Spacer(minLength: 4)
                    Text(b.relative[line.commit]).foregroundStyle(.secondary).lineLimit(1)
                } else { Spacer(minLength: 0) }
            }
            .font(.system(size: 11)).padding(.horizontal, 6)
            .frame(width: 250, alignment: .leading).frame(maxHeight: .infinity)
            .background(Theme.lane(line.commit).opacity(selected ? 0.34 : b.parity[line.number0] ? 0.09 : 0.18))
            Text(String(line.line)).font(.system(size: 11, design: .monospaced)).foregroundStyle(.tertiary)
                .frame(width: 52, alignment: .trailing).padding(.trailing, 8)
            Text(line.text.isEmpty ? " " : line.text).font(.system(size: 12, design: .monospaced)).lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: 18)
        .background(selected ? Theme.accent.opacity(0.10) : .clear)
        .contentShape(Rectangle()) }
        .buttonStyle(.plain)
        .help(c.isUncommitted ? "Not committed yet" : "\(c.shortHash) \(c.summary)\n\(c.author) · \(b.relative[line.commit])")
    }

    @ViewBuilder func commitPanel(_ c: BlameCommit) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider()
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                if c.isUncommitted {
                    Label("Not committed yet", systemImage: "pencil").font(.headline)
                    Text("These lines are changed in the working copy.").font(.callout).foregroundStyle(.secondary)
                    Spacer()
                } else {
                    Text(c.summary).font(.headline).lineLimit(2)
                    Spacer()
                    Chip(text: c.shortHash, tint: Theme.accent)
                }
            }
            if !c.isUncommitted {
                HStack(spacing: 14) {
                    Label(c.author, systemImage: "person"); Label(c.date.formatted(date: .abbreviated, time: .shortened), systemImage: "calendar")
                    if c.path != blamePath { Label(c.path, systemImage: "arrow.left").help("The file's name in this commit") }
                    Spacer()
                    Button("Copy hash", systemImage: "number") { model.copyToPasteboard(c.hash) }
                    if let p = c.previous {
                        Button("Blame before this change", systemImage: "clock.arrow.circlepath") {
                            blameAt.append(BlameAnchor(rev: p.hash, path: p.path, label: "\(String(p.hash.prefix(7))) (before \(c.shortHash))")); selectedCommit = nil
                        }.help("Blame the parent of \(c.shortHash) to see where these lines came from")
                    }
                    Button("Show in History", systemImage: "clock") { jumpToHistory(c.hash) }.buttonStyle(.borderedProminent)
                }.font(.caption).foregroundStyle(.secondary)
            }
        }.padding(.horizontal, 14).padding(.bottom, 10).background(.bar)
    }

    func loadBlame() async {
        guard let r = model.current else { return }
        let key = blameKey, path = blamePath, rev = blameRev
        blameError = nil
        do {
            let result = try await r.blame(path, at: rev, options: blameOptions)
            let display = await Task.detached(priority: .userInitiated) { BlameDisplay(key: key, result: result) }.value
            if Task.isCancelled || key != blameKey { return }
            blame = display
        } catch { if !Task.isCancelled { blameError = GitErrorExplainer.explain(error) } }
    }

    // MARK: Shared

    func errorState(_ e: ExplainedError) -> some View {
        EmptyState(symbol: "exclamationmark.triangle", title: e.title, message: e.suggestion ?? "")
    }
    func note(_ s: String) -> some View {
        Text(s).font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(6).background(Color.orange.opacity(0.1))
    }
}

/// Blame plus what the gutter needs, computed once off the main actor (cheap per row even for 100k lines).
struct BlameDisplay: Sendable {
    let key: String
    let result: BlameResult
    /// Alternates at each run so neighbouring blocks stay distinct even when their colours repeat.
    let parity: [Bool]
    /// Per commit.
    let relative: [String]
    /// Per commit: 0 = oldest in this file, 1 = newest.
    let age: [Double]

    init(key: String, result: BlameResult) {
        self.key = key; self.result = result
        var p: [Bool] = [], flip = false
        p.reserveCapacity(result.lines.count)
        for l in result.lines { if l.startsRun { flip.toggle() }; p.append(flip) }
        parity = p
        let f = RelativeDateTimeFormatter(); f.unitsStyle = .short
        let now = Date()
        relative = result.commits.map { $0.isUncommitted ? "now" : f.localizedString(for: $0.date, relativeTo: now) }
        let times = result.commits.map { $0.isUncommitted ? now.timeIntervalSince1970 : $0.date.timeIntervalSince1970 }
        let lo = times.min() ?? 0, hi = times.max() ?? 0
        age = times.map { hi > lo ? ($0 - lo) / (hi - lo) : 1 }
    }
}

extension BlameLine { var number0: Int { line - 1 } }

/// One file's diff with line numbers; capped so a huge commit can't stall the sheet.
struct FileDiffBody: View {
    let diff: FileDiff
    static let maxLines = 3_000

    enum Row: Identifiable {
        case hunk(Int, String), line(Int, DiffLine)
        var id: String { switch self { case .hunk(let h, _): "h\(h)"; case .line(let h, let l): "\(h).\(l.id)" } }
    }
    var rows: [Row] {
        var out: [Row] = []
        for h in diff.hunks {
            out.append(.hunk(h.id, h.header))
            for l in h.lines where l.kind != .header { out.append(.line(h.id, l)) }
        }
        return out
    }

    var body: some View {
        let all = rows
        let decoration = DiffDecoration(diff)
        VStack(alignment: .leading, spacing: 0) {
            if diff.isBinary { Text("Binary file").font(.caption).foregroundStyle(.secondary).padding(6) }
            else if diff.hunks.isEmpty { Text("Renamed without content changes").font(.caption).foregroundStyle(.secondary).padding(6) }
            ForEach(all.prefix(Self.maxLines)) { row in
                switch row {
                case .hunk(_, let header):
                    Text(header).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 2).padding(.leading, 6).background(Color.blue.opacity(0.07))
                case .line(_, let l):
                    HStack(spacing: 0) {
                        Text(l.oldLine.map(String.init) ?? "").frame(width: 40, alignment: .trailing)
                        Text(l.newLine.map(String.init) ?? "").frame(width: 40, alignment: .trailing)
                        Text(AttributedString(l.kind == .added ? " +" : l.kind == .removed ? " -" : "  ") + decoration.text(l)).foregroundStyle(.primary).lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .font(.system(size: 11, design: .monospaced)).foregroundStyle(.tertiary)
                    .background(decoration.background(l))
                }
            }
            if all.count > Self.maxLines || diff.isTruncated {
                Text("This diff is long; showing the first \(Self.maxLines.formatted()) lines.").font(.caption).foregroundStyle(.secondary).padding(6)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
    }
}
