import SwiftUI
import CommittoCore

struct HistoryView: View {
    @Environment(AppModel.self) var model
    @State private var selected: GraphRow?
    /// Author, path and content filters, folded away unless in use.
    @State private var showFilters = false
    @State private var search: String
    @State private var author: String
    @State private var path: String
    @State private var scope: HistoryFilter.Scope
    @State private var content: String
    @State private var contentMode: HistoryFilter.ContentMode
    @State private var namePrompt: NameTarget?
    @State var rebase: RebaseRequest?
    @FocusState private var listFocused: Bool
    /// ⌘/⇧-click multi-selection for cherry-pick / revert of several commits (`MultiPickSheet.swift`).
    @State var picked = CommitSelection()

    enum NameTarget: Identifiable { case tag(Commit)
        var id: String { switch self { case .tag(let c): "t\(c.hash)" } } }

    init(filter f: HistoryFilter) {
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
    /// Selected commits, which a memory-pressure trim of the list must keep.
    var pinnedHashes: Set<String> { Set(picked.hashes + (selected.map { [$0.id] } ?? [])) }
    var draft: HistoryFilter { HistoryFilter(scope: scope, search: search, author: author, path: path, content: content, contentMode: contentMode) }
    var laneWidth: CGFloat { CGFloat(min(max(history.maxLanes, 1), 12)) * 16 + 12 }

    var body: some View {
        ListDetailSplit(key: "history", listIdeal: 420, listMax: 640) {
            VStack(spacing: 0) {
                filterBar
                list
                if picked.count > 1 { MultiSelectionBar(commits: pickedCommits, clear: { picked.clear() }, more: { selectionMenu() }) }
            }
        } detail: {
            detail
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
        .onChange(of: pinnedHashes, initial: true) { _, p in history.pinned = p }
        .onDisappear { history.pinned = []; history.lastShown = nil }
        .task(id: history.rows.first?.id) { if let r = model.current { await model.loadSignatures(r) } }
        .onAppear { showFilters = !author.isEmpty || !path.isEmpty || !content.isEmpty }
        .sheet(item: $namePrompt) { t in
            switch t {
            case .tag(let c): NamePrompt(title: "Tag \(c.shortHash)", placeholder: "v1.2.0", message: c.subject, action: "Create Tag") { n in
                model.perform("Tagging", key: "tag", success: "Tagged \(n)") { try await $0.tag(n, at: c.hash) } }
            }
        }
        .sheet(item: $rebase) { RebaseSheet(request: $0) }
    }

    var scopeLabel: String {
        switch scope {
        case .all: "All branches"
        case .current: model.status.branch.isEmpty ? "Current branch" : "Current (\(model.status.branch))"
        case .ref(let r): r
        }
    }

    var filterBar: some View {
        VStack(spacing: 0) {
            ColumnHeader(title: "History", subtitle: countLabel, symbol: Pane.history.symbol) {
                if history.loadingFirst && !history.rows.isEmpty { ProgressView().controlSize(.small).help("Searching history…") }
                Menu {
                    Button("All branches", systemImage: "arrow.triangle.branch") { scope = .all }
                    Button("Current branch", systemImage: "point.topleft.down.to.point.bottomright.curvepath") { scope = .current }
                    let local = model.branches.filter { !$0.isRemote }, remote = model.branches.filter(\.isRemote)
                    if !local.isEmpty { Section("Branches") { ForEach(local) { b in Button(b.name) { scope = .ref(b.name) } } } }
                    if !remote.isEmpty { Section("Remote branches") { ForEach(remote) { b in Button(b.name) { scope = .ref(b.name) } } } }
                } label: { Label(scopeLabel, systemImage: "arrow.triangle.branch").lineLimit(1) }
                .menuStyle(.borderlessButton).fixedSize().font(.caption)
                .help("Which branches to show (remembered for this repository)")
                IconButton(symbol: "arrow.left.arrow.right", help: "Compare two branches: commits and files that differ") { model.showCompare() }
                IconButton(symbol: showFilters || hasExtraFilters ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle",
                           help: "Filter by author, file or changed code") { withAnimation(.snappy(duration: 0.2)) { showFilters.toggle() } }
            }
            VStack(spacing: 6) {
                HStack(spacing: 6) {
                    ColumnSearchField(prompt: "Search messages or a commit hash", text: $search)
                    if !draft.isDefault {
                        IconButton(symbol: "xmark.circle", help: "Clear all filters") { search = ""; author = ""; path = ""; scope = .all; content = "" }
                    }
                }
                if showFilters {
                    HStack(spacing: 6) {
                        filterField("person", "Author", $author)
                        filterField("doc", "File or folder", $path)
                    }
                    HStack(spacing: 6) {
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
                            .textFieldStyle(.plain)
                            .padding(.horizontal, 8).padding(.vertical, 5)
                            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        if let problem = draft.contentProblem {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).help(problem)
                        }
                    }
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .font(.callout)
            .padding(.horizontal, 10).padding(.vertical, 8)
            .overlay(alignment: .bottom) { Divider() }
        }
    }

    var hasExtraFilters: Bool { !author.isEmpty || !path.isEmpty || !content.isEmpty }

    func filterField(_ symbol: String, _ prompt: String, _ text: Binding<String>) -> some View {
        HStack(spacing: 5) {
            Image(systemName: symbol).font(.caption).foregroundStyle(.secondary)
            TextField(prompt, text: text).textFieldStyle(.plain)
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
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
            ScrollViewReader { scroller in ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(rows) { row in
                        let isSelected = selected?.id == row.id || picked.contains(row.commit.hash)
                        HStack(spacing: 0) {
                            GraphLane(row: row).frame(width: laneWidth, height: 46)
                            CommitLine(row: row, signature: model.signatures[row.commit.hash])
                        }.frame(height: 46)
                        .background {
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(isSelected ? Theme.accent.opacity(0.18) : .clear)
                                .padding(.horizontal, 4).padding(.vertical, 1)
                        }
                        .contentShape(Rectangle()).onTapGesture { picked.click(row.commit.hash, in: rows.map(\.commit.hash)); selected = row; listFocused = true }
                        .id(row.id)
                        .contextMenu { menu(row.commit) }
                        .onAppear { history.lastShown = row.id; if row.id == trigger { history.loadMore() } }
                    }
                    if !history.isEnd {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Loading more commits…").font(.caption).foregroundStyle(.secondary)
                        }.frame(maxWidth: .infinity).frame(height: 46)
                        .onAppear { history.loadMore() }
                    }
                }
            }
            .focusable().focused($listFocused).focusEffectDisabled()
            .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                move(press.key == .upArrow ? -1 : 1, extend: press.modifiers.contains(.shift), in: rows, scroller)
                return .handled
            }
            .onKeyPress(.escape) { picked.clear(); selected = nil; return .handled }
            .onCopyCommand { picked.hashes.isEmpty ? [] : [NSItemProvider(object: picked.hashes.joined(separator: "\n") as NSString)] }
            }
            .opacity(history.loadingFirst ? 0.55 : 1)
            .animation(.easeOut(duration: 0.15), value: history.loadingFirst)
        }
    }

    /// ↑ / ↓ move the selection; with ⇧ they grow it, like any list.
    func move(_ by: Int, extend: Bool, in rows: [GraphRow], _ scroller: ScrollViewProxy) {
        let order = rows.map(\.commit.hash)
        guard let next = picked.move(by, extend: extend, in: order), let row = rows.first(where: { $0.commit.hash == next }) else { return }
        selected = row
        scroller.scrollTo(row.id)
    }

    var pickedCommits: [Commit] { history.rows.map(\.commit).filter { picked.contains($0.hash) } }
    /// Hands a fixup / squash target to the commit composer under Changes.
    func composeFor(_ c: Commit, squash: Bool) {
        model.composerTarget = ComposerTarget(squash: squash, hash: c.hash, subject: c.subject)
        model.pane = .changes
    }

    @ViewBuilder func menu(_ c: Commit) -> some View {
        // Right-clicking inside a selection acts on all of it.
        if picked.count > 1 && picked.contains(c.hash) { selectionMenu() } else { commitMenu(c) }
    }

    @ViewBuilder func commitMenu(_ c: Commit) -> some View {
        Button("Check out this commit", systemImage: "arrow.right.circle") { model.checkoutDetached(c.hash, label: c.shortHash) }
        Button("Copy hash", systemImage: "number") { model.copyToPasteboard(c.hash) }
        Button("Copy message", systemImage: "text.quote") { model.copyToPasteboard(c.subject) }
        Divider()
        Button("New branch here…", systemImage: "arrow.triangle.branch") { model.branchPrompt = .new(start: c.hash, label: c.shortHash, track: false) }
        Button("Tag here…", systemImage: "tag") { namePrompt = .tag(c) }
        Button("Note…", systemImage: "note.text") { model.repoTool = .note(c) }
        Menu("Export", systemImage: "square.and.arrow.up") {
            Button("ZIP of the files at this commit…") { model.exportZip(c.hash, label: c.shortHash) }
            ForEach(branchTips(c).filter { b in model.branches.contains { $0.name == b && !$0.isRemote } }, id: \.self) { b in
                Button("Bundle of \(b)…") { model.exportBundle(branch: b) }
            }
            Button("Bundle of every branch and tag…") { model.exportBundle() }
        }
        Divider()
        tagMenus(c)
        // Every branch pointing here gets its full menu.
        ForEach(branchesAt(c)) { b in
            Menu(b.name, systemImage: b.isRemote ? "cloud" : "arrow.triangle.branch") { BranchMenuItems(model: model, branch: b) }
        }
        if branchTips(c).isEmpty, !c.refs.contains(where: { $0.hasPrefix("HEAD") }) {
            Button("Merge this commit into \(model.status.branch)…", systemImage: "arrow.triangle.merge") { model.showMerge(c.hash) }
        }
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
        rewriteItem("Edit commit message…", "pencil", .reword, [c])
        rewriteItem("Squash into parent…", "square.stack", .squash, [c])
        rewriteItem("Drop commit…", "trash", .drop, [c])
        Button("Interactive rebase from here…", systemImage: "list.number") { rebase = RebaseRequest(base: c.hash, baseSubject: c.subject) }.disabled(!canRewrite)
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
        Button("Reset \(model.status.branch) to here…", role: .destructive) { model.requestReset(to: c.hash, label: c.shortHash) }
    }

    /// Every branch, current included, whose tip is this commit (local first).
    func branchesAt(_ c: Commit) -> [Branch] {
        let names = Set(c.refs.filter { !$0.hasPrefix("tag: ") }.map { $0.replacingOccurrences(of: "HEAD -> ", with: "") })
        return model.branches.filter { names.contains($0.name) }.sorted { ($0.isRemote ? 1 : 0, $0.name) < ($1.isRemote ? 1 : 0, $1.name) }
    }

    /// Branches (local first) whose tip is this commit, other than the current one.
    func branchTips(_ c: Commit) -> [String] {
        let names = c.refs.map { $0.hasPrefix("HEAD -> ") ? "" : $0 }.filter { !$0.isEmpty && !$0.hasPrefix("tag: ") && $0 != "HEAD" && !$0.hasSuffix("/HEAD") }
        let known = Set(model.branches.filter { !$0.isCurrent }.map(\.name))
        return names.filter { known.contains($0) }.sorted { ($0.contains("/") ? 1 : 0, $0) < ($1.contains("/") ? 1 : 0, $1) }
    }

    @ViewBuilder var detail: some View {
        if let c = selected?.commit { CommitDetailView(commit: c) }
        else { EmptyState(symbol: "point.topleft.down.curvedto.point.bottomright.up", title: "Select a commit", message: "Its files and changes show here.") }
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
        let c = row.commit
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(c.subject).font(.system(size: 13, weight: c.refs.contains { $0.contains("HEAD") } ? .semibold : .regular)).lineLimit(1)
                if let sig = signature, sig.status.isSigned {
                    Image(systemName: sig.status.isVerified ? "checkmark.seal.fill" : "exclamationmark.seal")
                        .font(.system(size: 11)).foregroundStyle(sig.status.isVerified ? .green : .orange)
                        .help(sig.status.isVerified ? "Verified signature\(sig.signer.map { " from \($0)" } ?? "")" : "Signed, but not verified (\(sig.status))")
                }
                Spacer(minLength: 4)
                Text(c.date.relative).font(.caption).foregroundStyle(.tertiary).lineLimit(1)
            }
            HStack(spacing: 5) {
                let kind = AgentKind.detect(author: c.author, email: c.email, coAuthors: c.coAuthors)
                if kind != .human { Image(systemName: kind.symbol).font(.system(size: 10)).foregroundStyle(Theme.accent2).help(kind.displayName) }
                Text(c.author).lineLimit(1)
                Text(c.shortHash).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.tertiary)
                ForEach(c.refs.prefix(3), id: \.self) { BranchRefChip(ref: $0) }
                Spacer(minLength: 0)
            }.font(.caption).foregroundStyle(.secondary)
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
