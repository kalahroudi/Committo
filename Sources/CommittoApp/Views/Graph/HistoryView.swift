import SwiftUI
import CommittoCore

struct HistoryView: View {
    @Environment(AppModel.self) var model
    @State private var selected: GraphRow?
    @State private var files: [FileDiff] = []
    @State private var loadingFiles = false
    @State private var search: String
    @State private var author: String
    @State private var path: String
    @State private var scope: HistoryFilter.Scope
    @State private var content: String
    @State private var contentMode: HistoryFilter.ContentMode
    @State private var namePrompt: NameTarget?
    @State private var resetTarget: Commit?
    @State private var rebaseBase: Commit?
    /// ⌘/⇧-click multi-selection for cherry-pick / revert of several commits (`MultiPickSheet.swift`).
    @State private var picked = CommitSelection()

    enum NameTarget: Identifiable { case branch(Commit), tag(Commit)
        var id: String { switch self { case .branch(let c): "b\(c.hash)"; case .tag(let c): "t\(c.hash)" } } }

    init() {
        let f = AppModel.shared.history.filter
        _search = State(initialValue: f.search); _author = State(initialValue: f.author)
        _path = State(initialValue: f.path); _scope = State(initialValue: f.scope)
        _content = State(initialValue: f.content); _contentMode = State(initialValue: f.contentMode)
    }

    /// Takes the store's filter into the bar (a repository opened with its remembered filter).
    func syncFromStore() {
        let f = history.filter
        search = f.search; author = f.author; path = f.path; scope = f.scope; content = f.content; contentMode = f.contentMode
    }

    var history: HistoryStore { model.history }
    var draft: HistoryFilter { HistoryFilter(scope: scope, search: search, author: author, path: path, content: content, contentMode: contentMode) }
    var laneWidth: CGFloat { CGFloat(min(max(history.maxLanes, 1), 12)) * 16 + 12 }

    var body: some View {
        VSplitView {
            VStack(spacing: 0) {
                filterBar
                list
                if picked.count > 1 { MultiSelectionBar(commits: pickedCommits) { picked.clear() } }
            }.frame(minHeight: 260)
            detail.frame(minHeight: 160, idealHeight: 280)
        }
        // Debounced: typing restarts the wait, and the store cancels any query this one replaces.
        .task(id: draft) {
            let d = draft
            guard d != history.filter, d.contentProblem == nil else { return }
            if d.scope == history.filter.scope { try? await Task.sleep(for: .milliseconds(300)) }
            guard !Task.isCancelled else { return }
            history.setFilter(d)
        }
        .onChange(of: model.current?.url) { selected = nil; picked.clear() }
        .onChange(of: history.restored) { syncFromStore() }
        .task(id: history.rows.first?.id) { if let r = model.current { await model.loadSignatures(r) } }
        .task(id: selected?.id) {
            guard let h = selected?.commit.hash, let r = model.current else { files = []; return }
            loadingFiles = true; files = []
            let got = (try? await r.show(h)) ?? []
            if !Task.isCancelled { files = got; loadingFiles = false }
        }
        .sheet(item: $namePrompt) { t in
            switch t {
            case .branch(let c): NamePrompt(title: "New branch at \(c.shortHash)", placeholder: "feature/from-\(c.shortHash)", message: c.subject, action: "Create and Switch") { n in
                model.perform("Creating \(n)", key: "create-branch", success: "On new branch \(n)") { try await $0.createBranch(n, from: c.hash) } }
            case .tag(let c): NamePrompt(title: "Tag \(c.shortHash)", placeholder: "v1.2.0", message: c.subject, action: "Create Tag") { n in
                model.perform("Tagging", key: "tag", success: "Tagged \(n)") { try await $0.tag(n, at: c.hash) } }
            }
        }
        .sheet(item: $rebaseBase) { c in RebaseSheet(base: c.hash, baseSubject: c.subject) }
        .confirmationDialog("Reset \(model.status.branch) to \(resetTarget?.shortHash ?? "")?", isPresented: Binding(get: { resetTarget != nil }, set: { if !$0 { resetTarget = nil } }),
                            titleVisibility: .visible, presenting: resetTarget) { c in
            Button("Keep changes, unstaged (mixed)", systemImage: "arrow.uturn.backward") { reset(c, "--mixed") }
            Button("Keep changes, staged (soft)", systemImage: "arrow.uturn.backward.square") { reset(c, "--soft") }
            Button("Discard all changes (hard)", role: .destructive) { reset(c, "--hard") }
        } message: { c in Text("Commits after “\(c.subject)” leave the branch. A backup is in Time Machine, and ⌥⌘Z undoes it.") }
    }

    var scopeLabel: String {
        switch scope {
        case .all: "All branches"
        case .current: model.status.branch.isEmpty ? "Current branch" : "Current (\(model.status.branch))"
        case .ref(let r): r
        }
    }

    var filterBar: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search messages or a commit hash", text: $search).textFieldStyle(.plain)
                Divider().frame(height: 14)
                Menu {
                    Picker("Match", selection: $contentMode) {
                        Label("Text added or removed (-S)", systemImage: "plusminus").tag(HistoryFilter.ContentMode.occurrences)
                        Label("Changed lines matching a regex (-G)", systemImage: "asterisk").tag(HistoryFilter.ContentMode.regex)
                    }.pickerStyle(.inline)
                } label: { Image(systemName: contentMode == .regex ? "asterisk" : "text.magnifyingglass") }
                .menuStyle(.borderlessButton).fixedSize()
                .help(contentMode == .regex ? "Search changes: commits whose changed lines match a regular expression (git log -G)"
                                            : "Search changes: commits that add or remove this text (git log -S)")
                TextField(contentMode == .regex ? "Changed lines matching (regex)" : "Code added or removed", text: $content)
                    .textFieldStyle(.plain).frame(maxWidth: 240)
                if let problem = draft.contentProblem {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).help(problem)
                }
                if history.loadingFirst && !history.rows.isEmpty { ProgressView().controlSize(.small).help("Searching history…") }
                Text(countLabel).font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            HStack(spacing: 8) {
                Menu {
                    Button("All branches", systemImage: "arrow.triangle.branch") { scope = .all }
                    Button("Current branch", systemImage: "point.topleft.down.to.point.bottomright.curvepath") { scope = .current }
                    let local = model.branches.filter { !$0.isRemote }, remote = model.branches.filter(\.isRemote)
                    if !local.isEmpty { Section("Branches") { ForEach(local) { b in Button(b.name) { scope = .ref(b.name) } } } }
                    if !remote.isEmpty { Section("Remote branches") { ForEach(remote) { b in Button(b.name) { scope = .ref(b.name) } } } }
                } label: { Label(scopeLabel, systemImage: "arrow.triangle.branch") }
                .menuStyle(.borderlessButton).fixedSize().help("Which branches to show (remembered for this repository)")
                Button("Compare branches…", systemImage: "arrow.left.arrow.right") { model.showCompare() }
                    .buttonStyle(.borderless).labelStyle(.iconOnly).help("Compare two branches: commits and files that differ")
                Divider().frame(height: 14)
                Image(systemName: "person").foregroundStyle(.secondary).font(.caption)
                TextField("Author", text: $author).textFieldStyle(.plain).frame(maxWidth: 180)
                Divider().frame(height: 14)
                Image(systemName: "doc").foregroundStyle(.secondary).font(.caption)
                TextField("File or folder", text: $path).textFieldStyle(.plain).frame(maxWidth: 220)
                Spacer()
                if !draft.isDefault {
                    Button("Clear", systemImage: "xmark.circle") { search = ""; author = ""; path = ""; scope = .all; content = "" }.buttonStyle(.borderless).labelStyle(.iconOnly).help("Clear")
                }
            }.font(.callout)
        }.padding(.horizontal, 10).padding(.vertical, 8).background(.bar)
    }

    var countLabel: String {
        let n = history.rows.count
        if n == 0 { return "" }
        return "\(n.formatted())\(history.isEnd ? "" : "+") commit\(n == 1 ? "" : "s")"
    }

    @ViewBuilder var list: some View {
        let rows = history.rows
        if rows.isEmpty && (history.loadingFirst || model.loading) {
            LoadingState(title: history.filter.isDefault ? "Reading history…" : "Searching history…")
        } else if rows.isEmpty, let e = history.error {
            EmptyState(symbol: "exclamationmark.triangle", title: e.title, message: e.suggestion ?? String(e.details.prefix(200)))
        } else if rows.isEmpty {
            EmptyState(symbol: "magnifyingglass", title: history.filter.isDefault ? "No commits yet" : "No matching commits",
                       message: history.filter.isDefault ? "Make the first commit in Changes." : "Try a different branch, author, path or search. Filters are remembered per repository; Clear resets them.")
        } else {
            // Start the next page while ~100 rows are still ahead, so scrolling rarely reaches the loading row.
            let trigger = rows[max(rows.count - 100, 0)].id
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(rows) { row in
                        HStack(spacing: 0) {
                            GraphLane(row: row).frame(width: laneWidth, height: 30)
                            CommitLine(row: row, signature: model.signatures[row.commit.hash])
                        }.frame(height: 30)
                        .background(selected?.id == row.id || picked.contains(row.commit.hash) ? Theme.accent.opacity(0.18) : .clear)
                        .contentShape(Rectangle()).onTapGesture { picked.click(row.commit.hash, in: rows.map(\.commit.hash)); selected = row }
                        .contextMenu { menu(row.commit) }
                        .onAppear { if row.id == trigger { history.loadMore() } }
                    }
                    if !history.isEnd {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Loading more commits…").font(.caption).foregroundStyle(.secondary)
                        }.frame(maxWidth: .infinity).frame(height: 30)
                        .onAppear { history.loadMore() }
                    }
                }
            }
            .opacity(history.loadingFirst ? 0.55 : 1)
            .animation(.easeOut(duration: 0.15), value: history.loadingFirst)
        }
    }

    func reset(_ c: Commit, _ mode: String) {
        model.perform("Resetting to \(c.shortHash)", key: "reset", success: "Reset to \(c.shortHash)") { r in
            _ = try await Shell.check("git", ["reset", mode, c.hash], cwd: r.url)
        }
    }

    var pickedCommits: [Commit] { history.rows.map(\.commit).filter { picked.contains($0.hash) } }
    /// Hands a fixup / squash target to the commit composer under Changes.
    func composeFor(_ c: Commit, squash: Bool) {
        model.composerTarget = ComposerTarget(squash: squash, hash: c.hash, subject: c.subject)
        model.pane = .changes
    }

    @ViewBuilder func menu(_ c: Commit) -> some View {
        if picked.count > 1 && picked.contains(c.hash) {
            let n = picked.count
            Button("Cherry-pick \(n) commits…", systemImage: "arrow.down.right.and.arrow.up.left") { model.multiPick = MultiPickRequest(commits: pickedCommits, kind: .cherryPick) }
                .disabled(model.inProgress != nil)
            Button("Revert \(n) commits…", systemImage: "arrow.uturn.left") { model.multiPick = MultiPickRequest(commits: pickedCommits, kind: .revert) }
                .disabled(model.inProgress != nil)
            Divider()
        }
        Button("Copy hash", systemImage: "number") { model.copyToPasteboard(c.hash) }
        Button("Copy message", systemImage: "text.quote") { model.copyToPasteboard(c.subject) }
        Divider()
        Button("New branch here…", systemImage: "arrow.triangle.branch") { namePrompt = .branch(c) }
        Button("Tag here…", systemImage: "tag") { namePrompt = .tag(c) }
        Divider()
        let tips = branchTips(c)
        ForEach(tips, id: \.self) { b in
            Button("Merge \(b) into \(model.status.branch)…", systemImage: "arrow.triangle.merge") { model.showMerge(b) }
        }
        if tips.isEmpty, !c.refs.contains(where: { $0.hasPrefix("HEAD") }) {
            Button("Merge this commit into \(model.status.branch)…", systemImage: "arrow.triangle.merge") { model.showMerge(c.hash) }
        }
        if let b = tips.first { Button("Rebase \(model.status.branch) onto \(b)…", systemImage: "arrow.triangle.capsulepath") { model.showMerge(b, mode: .rebase) } }
        if let b = tips.first { Button("Compare \(b) with \(model.status.branch)…", systemImage: "arrow.left.arrow.right") { model.showCompare(base: model.status.branch, head: b) } }
        Divider()
        Button("Cherry-pick onto \(model.status.branch)") { model.perform("Cherry-picking \(c.shortHash)", key: "cherry-pick", success: "Cherry-picked \(c.shortHash)") { try await $0.cherryPick(c.hash) } }
        Button("Revert", systemImage: "arrow.uturn.left") { model.perform("Reverting \(c.shortHash)", key: "revert", success: "Reverted \(c.shortHash)") { try await $0.revert(c.hash) } }
        Button("Cherry-pick with options…", systemImage: "slider.horizontal.3") { model.multiPick = MultiPickRequest(commits: [c], kind: .cherryPick) }
            .disabled(model.inProgress != nil)
        Button("Revert with options…", systemImage: "slider.horizontal.3") { model.multiPick = MultiPickRequest(commits: [c], kind: .revert) }
            .disabled(model.inProgress != nil)
        Menu("Fixup / squash", systemImage: "wrench.adjustable") {
            Button("Fixup commit with staged changes", systemImage: "wrench.adjustable") {
                model.perform("Fixup commit for \(c.shortHash)", key: "commit", success: "Fixup commit created for \(c.shortHash)") {
                    try await $0.commit("", options: CommitOptions(target: .fixup(c.hash)))
                }
            }.disabled(model.status.stagedTotal == 0 || model.status.hasConflicts)
            Button("Fixup in the commit composer…", systemImage: "square.and.pencil") { composeFor(c, squash: false) }
            Button("Squash commit in the commit composer…", systemImage: "square.stack") { composeFor(c, squash: true) }
        }.help(model.status.stagedTotal == 0 ? "Stage the changes that belong in this commit first" : "Make a commit that rebase --autosquash folds into this one")
        Button("Interactive rebase from here…", systemImage: "list.number") { rebaseBase = c }.disabled(model.inProgress != nil || !model.status.isClean)
        Menu("Patch", systemImage: "doc.plaintext") {
            Button("Copy as patch", systemImage: "doc.on.doc") { model.perform("Exporting patch", key: "patch:\(c.hash)", success: "Patch copied") { r in let p = try await r.exportPatch(c.hash); await MainActor.run { model.copyToPasteboard(p) } } }
            Button("Save as patch file…", systemImage: "square.and.arrow.down") { model.savePatches([c.hash]) }
            Button("Save patches from here to \(model.status.branch)…", systemImage: "square.and.arrow.down.on.square") { model.savePatches(since: c.hash) }
        }
        Menu("Bisect", systemImage: "scope") {
            if model.bisect == nil {
                Button("Start bisect: this commit works", systemImage: "checkmark.circle") { model.showBisectStart(good: c.hash) }
            } else {
                Button("Mark this commit good", systemImage: "checkmark.circle") { model.markBisect(.good, commit: c.hash) }
                Button("Mark this commit bad", systemImage: "xmark.octagon") { model.markBisect(.bad, commit: c.hash) }
            }
        }.disabled(model.inProgress != nil)
        Divider()
        Button("Reset \(model.status.branch) to here…", role: .destructive) { resetTarget = c }
    }

    /// Branches (local first) whose tip is this commit, other than the current one.
    func branchTips(_ c: Commit) -> [String] {
        let names = c.refs.map { $0.hasPrefix("HEAD -> ") ? "" : $0 }.filter { !$0.isEmpty && !$0.hasPrefix("tag: ") && $0 != "HEAD" && !$0.hasSuffix("/HEAD") }
        let known = Set(model.branches.filter { !$0.isCurrent }.map(\.name))
        return names.filter { known.contains($0) }.sorted { ($0.contains("/") ? 1 : 0, $0) < ($1.contains("/") ? 1 : 0, $1) }
    }

    @ViewBuilder var detail: some View {
        if let c = selected?.commit {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    HStack { Text(c.subject).font(.headline); Spacer(); Chip(text: c.shortHash, tint: Theme.accent) }
                    HStack { Label(c.author, systemImage: "person"); Label(c.date.formatted(date: .abbreviated, time: .shortened), systemImage: "calendar")
                        let kind = AgentKind.detect(author: c.author, email: c.email, coAuthors: c.coAuthors); if kind != .human { Chip(text: kind.displayName, symbol: kind.symbol, tint: Theme.accent2) } }
                        .font(.caption).foregroundStyle(.secondary)
                    if loadingFiles { HStack { ProgressView().controlSize(.small); Text("Loading files…").font(.caption).foregroundStyle(.secondary) } }
                    ForEach(files) { f in
                        DisclosureGroup { FileDiffContent(diff: f, place: .commit(c.hash, parent: c.parents.first)) } label: { HStack { Text(f.path).font(.system(size: 12, design: .monospaced)); Spacer(); Text("+\(f.additions)").foregroundStyle(.green); Text("−\(f.deletions)").foregroundStyle(.red)
                            ExternalDiffButton(diff: f, place: .commit(c.hash, parent: c.parents.first)) }.font(.caption) }
                        .contextMenu {
                            Button("Show file history…", systemImage: "clock.arrow.circlepath") { model.showFileHistory(f.path) }
                            Button("Blame…", systemImage: "person.text.rectangle") { model.showFileHistory(f.path, tab: .blame, rev: c.hash) }
                                .disabled(f.header.contains("\ndeleted file mode"))
                            Button("Restore this version…", systemImage: "clock.arrow.2.circlepath") {
                                model.restoreFile = RestoreFileTarget(path: f.path, commit: c.hash, label: "\(c.shortHash) “\(c.subject)”") }
                                .disabled(f.header.contains("\ndeleted file mode"))
                            Button("Restore version before this commit…", systemImage: "clock.arrow.circlepath") {
                                model.restoreFile = RestoreFileTarget(path: f.path, commit: c.hash + "^", label: "before \(c.shortHash)") }
                                .disabled(f.header.contains("\nnew file mode") || c.parents.isEmpty)
                            Button("Copy path", systemImage: "doc.on.doc") { model.copyToPasteboard(f.path) }
                        }
                    }
                }.padding(14)
            }
        } else { EmptyState(symbol: "point.topleft.down.curvedto.point.bottomright.up", title: "Select a commit", message: "See its files and diffs here.") }
    }
}

struct DiffMini: View {
    let diff: FileDiff
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(diff.hunks.flatMap(\.lines).prefix(200)) { l in
                Text((l.kind == .added ? "+" : l.kind == .removed ? "-" : " ") + l.text).font(.system(size: 11, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading).background(l.kind == .added ? Color.green.opacity(0.14) : l.kind == .removed ? Color.red.opacity(0.14) : .clear)
            }
        }
    }
}

struct CommitLine: View {
    let row: GraphRow
    var signature: SignatureInfo?
    var body: some View {
        HStack(spacing: 8) {
            ForEach(row.commit.refs.prefix(3), id: \.self) { r in
                Chip(text: r.replacingOccurrences(of: "HEAD -> ", with: ""), symbol: r.contains("HEAD") ? "location.fill" : r.hasPrefix("tag:") ? "tag" : "arrow.triangle.branch",
                     tint: r.contains("HEAD") ? Theme.accent : r.hasPrefix("tag:") ? .orange : .teal)
            }
            let kind = AgentKind.detect(author: row.commit.author, email: row.commit.email, coAuthors: row.commit.coAuthors)
            if kind != .human { Image(systemName: kind.symbol).font(.system(size: 10)).foregroundStyle(Theme.accent2).help(kind.displayName) }
            Text(row.commit.subject).font(.system(size: 13)).lineLimit(1)
            if let sig = signature, sig.status.isSigned {
                Image(systemName: sig.status.isVerified ? "checkmark.seal.fill" : "exclamationmark.seal")
                    .font(.system(size: 11)).foregroundStyle(sig.status.isVerified ? .green : .orange)
                    .help(sig.status.isVerified ? "Verified signature\(sig.signer.map { " from \($0)" } ?? "")" : "Signed, but not verified (\(sig.status))")
            }
            Spacer(minLength: 8)
            Text(row.commit.author).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            Text(row.commit.date.relative).font(.caption).foregroundStyle(.tertiary).frame(width: 90, alignment: .trailing)
            Text(row.commit.shortHash).font(.system(size: 11, design: .monospaced)).foregroundStyle(.tertiary)
        }.padding(.trailing, 12)
    }
}

/// Draws one row of the commit graph from `CommitGraph.segments`.
struct GraphLane: View {
    let row: GraphRow
    var body: some View {
        Canvas { ctx, size in
            let lw: CGFloat = 16
            func x(_ l: Int) -> CGFloat { CGFloat(l) * lw + 14 }
            func y(_ v: Double) -> CGFloat { CGFloat(v) * size.height }
            for s in CommitGraph.segments(for: row) {
                var p = Path()
                p.move(to: CGPoint(x: x(s.x0), y: y(s.y0)))
                if s.x0 == s.x1 { p.addLine(to: CGPoint(x: x(s.x1), y: y(s.y1))) }
                else { p.addCurve(to: CGPoint(x: x(s.x1), y: y(s.y1)), control1: CGPoint(x: x(s.x0), y: y((s.y0 + s.y1) / 2)), control2: CGPoint(x: x(s.x1), y: y((s.y0 + s.y1) / 2))) }
                ctx.stroke(p, with: .color(Theme.lane(s.lane)), style: StrokeStyle(lineWidth: 2, lineCap: .round))
            }
            let c = CGPoint(x: x(row.nodeLane), y: size.height / 2)
            let r: CGFloat = row.commit.isMerge ? 4 : 5
            let dot = Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2))
            ctx.fill(dot, with: .color(Theme.lane(row.nodeLane)))
            ctx.stroke(dot, with: .color(.black.opacity(0.35)), lineWidth: 1)
            if row.commit.isMerge { ctx.fill(Path(ellipseIn: CGRect(x: c.x - 1.5, y: c.y - 1.5, width: 3, height: 3)), with: .color(.white)) }
        }
    }
}
