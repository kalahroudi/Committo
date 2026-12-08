import SwiftUI
import CommittoCore

/// What the compare sheet opens with; nil sides pick a sensible default.
struct CompareRequest: Identifiable {
    let id = UUID()
    var base: String?
    var head: String?
}

extension BranchComparison.Mode {
    var title: String { self == .sinceForkPoint ? "Since fork point" : "Tip to tip" }
    var help: String {
        self == .sinceForkPoint
            ? "Only what the second branch changed since it split off (base...head), like a pull request"
            : "Every difference between the two tips, including what the base gained since"
    }
}

extension AppModel {
    /// Opens the branch comparison. `afterDismiss` waits for another sheet (the palette) to close first.
    func showCompare(base: String? = nil, head: String? = nil, afterDismiss: Bool = false) {
        let r = CompareRequest(base: base, head: head)
        guard afterDismiss else { compareRequest = r; return }
        afterPalette { self.compareRequest = r }
    }

    /// The branch most work is compared against: main, master or develop if present, else the upstream.
    var defaultCompareBase: String? {
        let locals = Set(branches.filter { !$0.isRemote }.map(\.name))
        if let b = ["main", "master", "develop", "trunk"].first(where: { locals.contains($0) && $0 != status.branch }) { return b }
        return status.upstream
    }
}

/// Compare two branches (or any revisions): commits each has that the other lacks, and the files that differ, with diffs.
struct CompareSheet: View {
    @Environment(AppModel.self) var model
    @Environment(\.dismiss) var dismiss
    let request: CompareRequest
    @State private var base = ""
    @State private var head = ""
    @State private var mode: BranchComparison.Mode = .sinceForkPoint
    @State private var result: BranchComparison?
    @State private var problem: String?
    @State private var unrelated = false
    @State private var loading = false
    @State private var selection: Selection?

    enum Selection: Hashable { case commit(String), file(String) }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let problem {
                VStack(spacing: 10) {
                    EmptyState(symbol: "exclamationmark.triangle", title: "Can't compare", message: problem)
                    if unrelated { Button("Compare tip to tip", systemImage: "arrow.left.arrow.right") { mode = .tips } }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let result {
                HSplitView {
                    sidebar(result).frame(minWidth: 280, idealWidth: 340, maxWidth: 480)
                    detail(result).frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
                }.opacity(loading ? 0.55 : 1)
            } else {
                LoadingState(title: "Comparing…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            footer
        }
        .frame(minWidth: 900, idealWidth: 1100, minHeight: 560, idealHeight: 720)
        .onAppear {
            base = request.base ?? model.defaultCompareBase ?? model.status.branch
            head = request.head ?? model.status.branch
            if base == head, let other = model.branches.first(where: { !$0.isRemote && $0.name != head })?.name { base = other }
        }
        .task(id: "\(base)\u{1f}\(head)\u{1f}\(mode.rawValue)") { await load() }
    }

    var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Compare branches", systemImage: "arrow.left.arrow.right").font(.headline)
                Spacer()
                Picker("Mode", selection: $mode) {
                    ForEach(BranchComparison.Mode.allCases, id: \.self) { m in Text(m.title).tag(m).help(m.help) }
                }.pickerStyle(.segmented).labelsHidden().fixedSize().help(mode.help)
            }
            HStack(spacing: 8) {
                RefField(title: "Base", text: $base)
                Button("Swap", systemImage: "arrow.left.arrow.right") { (base, head) = (head, base) }
                    .buttonStyle(.borderless).labelStyle(.iconOnly).help("Swap base and compared branch")
                RefField(title: "Compare", text: $head)
                if loading { ProgressView().controlSize(.small) }
            }
            if let r = result, problem == nil { summary(r) }
        }.padding(14)
    }

    @ViewBuilder func summary(_ r: BranchComparison) -> some View {
        HStack(spacing: 12) {
            if r.isIdentical {
                Label("\(r.head) and \(r.base) point at the same history.", systemImage: "equal.circle").foregroundStyle(.secondary)
            } else {
                Label("\(r.head) has \(r.aheadCount) commit\(r.aheadCount == 1 ? "" : "s") not on \(r.base)", systemImage: "arrow.up.circle").foregroundStyle(.green)
                Label("\(r.behindCount) on \(r.base) not on \(r.head)", systemImage: "arrow.down.circle").foregroundStyle(r.behindCount > 0 ? .orange : .secondary)
                Label("\(r.files.count) file\(r.files.count == 1 ? "" : "s") differ", systemImage: "doc.on.doc").foregroundStyle(.secondary)
            }
            Spacer()
            if let mb = r.mergeBase { Chip(text: "fork point \(mb.prefix(7))", symbol: "arrow.triangle.branch", tint: Theme.accent) }
        }.font(.callout)
    }

    func sidebar(_ r: BranchComparison) -> some View {
        List(selection: $selection) {
            Section("Files (\(r.files.count))") {
                ForEach(r.files) { f in
                    HStack(spacing: 6) {
                        Image(systemName: f.isImage ? "photo" : f.isNewFile ? "plus.circle" : f.isDeletedFile ? "minus.circle" : "doc").foregroundStyle(.secondary).frame(width: 16)
                        Text(f.path).font(.system(size: 12, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                            .help(f.oldPath != f.path ? "Renamed from \(f.oldPath)" : f.path)
                        Spacer()
                        Text("+\(f.additions)").foregroundStyle(.green).font(.caption)
                        Text("−\(f.deletions)").foregroundStyle(.red).font(.caption)
                    }.tag(Selection.file(f.path)).frame(minHeight: 24)
                }
            }
            commitSection("On \(r.head), not on \(r.base)", r.ahead, total: r.aheadCount)
            commitSection("On \(r.base), not on \(r.head)", r.behind, total: r.behindCount)
        }.listStyle(.sidebar)
    }

    @ViewBuilder func commitSection(_ title: String, _ commits: [Commit], total: Int) -> some View {
        Section("\(title) (\(total))") {
            ForEach(commits) { c in
                HStack(spacing: 6) {
                    Text(c.subject).lineLimit(1)
                    Spacer()
                    Text(c.shortHash).font(.system(size: 11, design: .monospaced)).foregroundStyle(.tertiary)
                }.tag(Selection.commit(c.hash)).frame(minHeight: 24)
                .contextMenu { Button("Copy hash", systemImage: "number") { model.copyToPasteboard(c.hash) } }
            }
            if total > commits.count { Text("\(total - commits.count) more not listed").font(.caption).foregroundStyle(.secondary) }
        }
    }

    @ViewBuilder func detail(_ r: BranchComparison) -> some View {
        switch selection {
        case .file(let p):
            if let f = r.files.first(where: { $0.path == p }) {
                ScrollView([.vertical, .horizontal]) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack { Text(f.path).font(.system(.headline, design: .monospaced)); Spacer()
                            ExternalDiffButton(diff: f, place: .between(r.oldSide, r.newSide))
                            if !f.hunks.isEmpty { DiffLayoutToggle() } }
                        FileDiffContent(diff: f, place: .between(r.oldSide, r.newSide))
                    }.padding(14).frame(minWidth: 400, alignment: .leading)
                }
            } else { EmptyState(symbol: "doc", title: "File not in this comparison", message: "Pick another file.") }
        case .commit(let h):
            CommitFilesView(hash: h)
        case nil:
            EmptyState(symbol: "arrow.left.arrow.right", title: r.isIdentical ? "Nothing differs" : "Select a file or commit",
                       message: r.isIdentical ? "Both sides have the same commits." : "See the file's diff between the two sides, or what one commit changed.")
        }
    }

    var footer: some View {
        HStack {
            Text(mode.help).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            Spacer()
            if let r = result, problem == nil, r.base == model.status.branch, r.aheadCount > 0, model.detached == nil {
                Button("Merge \(r.head) into \(r.base)…", systemImage: "arrow.triangle.merge") {
                    let h = r.head; dismiss(); model.showMerge(h, afterDismiss: true)
                }.help("Open the merge preview")
            }
            Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
        }.padding(12)
    }

    func load() async {
        guard let repo = model.current else { return }
        let b = base.trimmingCharacters(in: .whitespaces), h = head.trimmingCharacters(in: .whitespaces)
        guard !b.isEmpty, !h.isEmpty else { return }
        if result != nil { try? await Task.sleep(for: .milliseconds(250)) }    // typing in a ref field: wait for a pause
        guard !Task.isCancelled else { return }
        loading = true
        defer { if !Task.isCancelled { loading = false } }
        do {
            let r = try await repo.compare(base: b, head: h, mode: mode)
            guard !Task.isCancelled else { return }
            result = r; problem = nil; unrelated = false
            if case .file(let p) = selection, !r.files.contains(where: { $0.path == p }) { selection = nil }
            if selection == nil, let f = r.files.first { selection = .file(f.path) }
        } catch is CancellationError {
        } catch let e as GitRepository.CompareError {
            guard !Task.isCancelled else { return }
            problem = e.errorDescription; unrelated = { if case .unrelated = e { true } else { false } }()
        } catch {
            guard !Task.isCancelled else { return }
            let x = GitErrorExplainer.explain(error)
            problem = x.suggestion.map { "\(x.title). \($0)" } ?? x.title; unrelated = false
        }
    }
}

/// A revision field with a menu of branches and tags.
struct RefField: View {
    @Environment(AppModel.self) var model
    let title: String
    @Binding var text: String
    var body: some View {
        HStack(spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            TextField(title, text: $text).textFieldStyle(.roundedBorder).font(.system(.body, design: .monospaced)).frame(minWidth: 160, maxWidth: 260)
            Menu {
                let local = model.branches.filter { !$0.isRemote }, remote = model.branches.filter(\.isRemote)
                if !local.isEmpty { Section("Branches") { ForEach(local) { b in Button(b.name) { text = b.name } } } }
                if !remote.isEmpty { Section("Remote branches") { ForEach(remote.prefix(50)) { b in Button(b.name) { text = b.name } } } }
                if !model.tags.isEmpty { Section("Tags") { ForEach(model.tags.prefix(30)) { t in Button(t.name) { text = t.name } } } }
            } label: { Image(systemName: "chevron.down.circle") }
            .menuStyle(.borderlessButton).fixedSize().help("Pick a branch or tag")
        }
    }
}

/// What one commit changed, read-only (used in the compare sheet).
struct CommitFilesView: View {
    @Environment(AppModel.self) var model
    let hash: String
    @State private var files: [FileDiff]?
    @State private var commit: Commit?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if let c = commit {
                    HStack { Text(c.subject).font(.headline); Spacer(); Chip(text: c.shortHash, tint: Theme.accent) }
                    HStack { Label(c.author, systemImage: "person"); Label(c.date.formatted(date: .abbreviated, time: .shortened), systemImage: "calendar") }
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let files {
                    ForEach(files) { f in
                        DisclosureGroup {
                            FileDiffContent(diff: f, place: .commit(hash, parent: commit?.parents.first))
                        } label: {
                            HStack { Text(f.path).font(.system(size: 12, design: .monospaced)); Spacer(); Text("+\(f.additions)").foregroundStyle(.green); Text("−\(f.deletions)").foregroundStyle(.red) }.font(.caption)
                        }
                    }
                } else { HStack { ProgressView().controlSize(.small); Text("Loading files…").font(.caption).foregroundStyle(.secondary) } }
            }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
        }
        .task(id: hash) {
            guard let r = model.current else { return }
            files = nil
            async let c = try? r.log(limit: 1, all: false, ref: hash).first
            async let f = try? r.show(hash)
            let (cc, ff) = await (c, f)
            if !Task.isCancelled { commit = cc; files = ff ?? [] }
        }
    }
}
