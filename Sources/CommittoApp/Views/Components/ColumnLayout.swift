import SwiftUI
import AppKit
import CommittoCore

// The window is three columns: the navigation sidebar (collapsible, `MainWindow`), the references of the
// current pane (commits, files, branches, runs…) and the details of what is selected there.

/// Columns two and three. The list keeps the width the user drags it to, remembered per pane
/// (`listWidth.<key>`); double-click the divider to go back to the default. The details take the rest.
struct ListDetailSplit<ListContent: View, Detail: View>: View {
    let listMin: CGFloat, listIdeal: CGFloat, listMax: CGFloat
    let list: ListContent
    let detail: Detail
    static var detailMin: CGFloat { 420 }

    @AppStorage private var saved: Double
    /// Width while dragging; written to `saved` when the drag ends.
    @State private var live: CGFloat?
    @State private var dragStart: CGFloat?
    @State private var hoverDivider = false

    init(key: String, listMin: CGFloat = 280, listIdeal: CGFloat = 360, listMax: CGFloat = 560,
         @ViewBuilder list: () -> ListContent, @ViewBuilder detail: () -> Detail) {
        self.listMin = listMin; self.listIdeal = listIdeal; self.listMax = listMax
        self.list = list(); self.detail = detail()
        _saved = AppStorage(wrappedValue: Double(listIdeal), "listWidth.\(key)")
    }

    func clamp(_ w: CGFloat, in total: CGFloat) -> CGFloat {
        let upper = max(listMin, min(listMax, total - Self.detailMin))
        return min(max(w, listMin), upper)
    }

    var body: some View {
        GeometryReader { g in
            let width = clamp(live ?? CGFloat(saved), in: g.size.width)
            HStack(spacing: 0) {
                list
                    .frame(width: width)
                    .frame(maxHeight: .infinity)
                    .background(Color(nsColor: .controlBackgroundColor))
                divider(width: width, total: g.size.width)
                detail
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(nsColor: .textBackgroundColor))
            }
        }
    }

    func divider(width: CGFloat, total: CGFloat) -> some View {
        Rectangle()
            .fill(hoverDivider || dragStart != nil ? Theme.accent.opacity(0.6) : Color(nsColor: .separatorColor))
            .frame(width: 1)
            .frame(maxHeight: .infinity)
            .overlay {
                // A wider, invisible grab area centred on the line.
                Color.clear.frame(width: 9).contentShape(Rectangle())
                    .onHover { inside in
                        hoverDivider = inside
                        if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
                    }
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .onChanged { v in
                            if dragStart == nil { dragStart = width }
                            live = clamp((dragStart ?? width) + v.translation.width, in: total)
                        }
                        .onEnded { _ in
                            if let live { saved = Double(live) }
                            live = nil; dragStart = nil
                        })
                    .onTapGesture(count: 2) { withAnimation(.snappy(duration: 0.2)) { saved = Double(listIdeal) } }
                    .help("Drag to resize; double-click for the default width")
            }
            .zIndex(1)
    }
}

/// Two stacked panes; the top one keeps the height the user drags it to, remembered by `key`
/// (`splitHeight.<key>`). Double-click the divider for the default. The bottom keeps at least 200pt.
struct TopBottomSplit<Top: View, Bottom: View>: View {
    let topMin: CGFloat, topIdeal: CGFloat, topMax: CGFloat
    let top: Top
    let bottom: Bottom
    static var bottomMin: CGFloat { 200 }

    @AppStorage private var saved: Double
    @State private var live: CGFloat?
    @State private var dragStart: CGFloat?
    @State private var hover = false

    init(key: String, topMin: CGFloat = 120, topIdeal: CGFloat = 240, topMax: CGFloat = 600,
         @ViewBuilder top: () -> Top, @ViewBuilder bottom: () -> Bottom) {
        self.topMin = topMin; self.topIdeal = topIdeal; self.topMax = topMax
        self.top = top(); self.bottom = bottom()
        _saved = AppStorage(wrappedValue: Double(topIdeal), "splitHeight.\(key)")
    }

    func clamp(_ h: CGFloat, in total: CGFloat) -> CGFloat {
        min(max(h, topMin), max(topMin, min(topMax, total - Self.bottomMin)))
    }

    var body: some View {
        GeometryReader { g in
            let height = clamp(live ?? CGFloat(saved), in: g.size.height)
            VStack(spacing: 0) {
                top.frame(height: height).frame(maxWidth: .infinity)
                Rectangle()
                    .fill(hover || dragStart != nil ? Theme.accent.opacity(0.6) : Color(nsColor: .separatorColor))
                    .frame(height: 1)
                    .overlay {
                        Color.clear.frame(height: 9).contentShape(Rectangle())
                            .onHover { inside in
                                hover = inside
                                if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() }
                            }
                            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                                .onChanged { v in
                                    if dragStart == nil { dragStart = height }
                                    live = clamp((dragStart ?? height) + v.translation.height, in: g.size.height)
                                }
                                .onEnded { _ in
                                    if let live { saved = Double(live.rounded()) }
                                    live = nil; dragStart = nil
                                })
                            .onTapGesture(count: 2) { withAnimation(.snappy(duration: 0.2)) { saved = Double(topIdeal) } }
                            .help("Drag to resize; double-click for the default height")
                    }
                    .zIndex(1)
                bottom.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

/// The title strip on top of a column: what it shows, how many, and the column's own actions.
struct ColumnHeader<Accessory: View>: View {
    let title: String
    var subtitle: String? = nil
    var symbol: String? = nil
    @ViewBuilder var accessory: Accessory

    var body: some View {
        HStack(spacing: 8) {
            if let symbol {
                Image(systemName: symbol).font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.accent)
                    .frame(width: 22, height: 22)
                    .background(Theme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            VStack(alignment: .leading, spacing: 0) {
                Text(title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                if let subtitle, !subtitle.isEmpty { Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1).monospacedDigit() }
            }
            Spacer(minLength: 6)
            accessory
        }
        .padding(.horizontal, 12).frame(height: 46)
        .overlay(alignment: .bottom) { Divider() }
    }
}

extension ColumnHeader where Accessory == EmptyView {
    init(title: String, subtitle: String? = nil, symbol: String? = nil) {
        self.init(title: title, subtitle: subtitle, symbol: symbol) { EmptyView() }
    }
}

/// A rounded search field for the top of a list column.
struct ColumnSearchField: View {
    let prompt: String
    @Binding var text: String
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
            TextField(prompt, text: $text).textFieldStyle(.plain)
            if !text.isEmpty {
                Button { text = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary) }
                    .buttonStyle(.plain).help("Clear")
            }
        }
        .font(.callout)
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
}

/// Round initials badge for an author.
struct AuthorAvatar: View {
    let name: String
    var size: CGFloat = 28
    var initials: String {
        let parts = name.split(separator: " ").prefix(2)
        let s = parts.compactMap(\.first).map(String.init).joined()
        return s.isEmpty ? "?" : s.uppercased()
    }
    var tint: Color { Theme.lane(abs(name.hashValue) % Theme.lanes.count) }
    var body: some View {
        Text(initials).font(.system(size: size * 0.38, weight: .semibold, design: .rounded))
            .foregroundStyle(tint)
            .frame(width: size, height: size)
            .background(tint.opacity(0.16), in: Circle())
    }
}

/// Small letter badge for a changed file: A, M, D, R.
struct FileKindBadge: View {
    let diff: FileDiff
    var letter: String {
        if diff.isNewFile { return "A" }
        if diff.isDeletedFile { return "D" }
        if diff.header.contains("\nrename from") { return "R" }
        return "M"
    }
    var tint: Color { ["A": Color.green, "D": .red, "R": .blue][letter] ?? .orange }
    var body: some View {
        Text(letter).font(.system(size: 9, weight: .bold, design: .monospaced))
            .frame(width: 16, height: 16)
            .foregroundStyle(tint)
            .background(tint.opacity(0.15), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
    }
}

/// Column three for a commit: its message and metadata, the files it changed, and the diff of the chosen file.
struct CommitDetailView: View {
    @Environment(AppModel.self) var model
    let commit: Commit
    @State private var files: [FileDiff] = []
    @State private var loading = false
    @State private var selectedPath: String?

    var place: ImageDiff.Place { .commit(commit.hash, parent: commit.parents.first) }
    var selected: FileDiff? { files.first { $0.path == selectedPath } }

    var body: some View {
        TopBottomSplit(key: "commitFiles", topMin: 150, topIdeal: 240, topMax: 520) {
            VStack(spacing: 0) {
                header
                Divider()
                fileList
            }
        } bottom: {
            Group {
                if let f = selected { DiffView(diff: f.readOnly, staged: false, imagePlace: place) }
                else if loading { LoadingState(title: "Loading files…") }
                else { EmptyState(symbol: "doc.text.magnifyingglass", title: files.isEmpty ? "No file changes" : "Select a file",
                                  message: files.isEmpty ? "This commit changes no files." : "Pick a file to see what this commit changed in it.") }
            }
        }
        .task(id: commit.hash) {
            guard let r = model.current else { return }
            loading = true; files = []
            // A merge shows what it brought into its first parent (git show prints no diff for merges).
            let got = (try? await (commit.isMerge ? r.diff(base: commit.parents[0], head: commit.hash) : r.show(commit.hash))) ?? []
            guard !Task.isCancelled else { return }
            files = got; loading = false
            if selectedPath == nil || !got.contains(where: { $0.path == selectedPath }) { selectedPath = got.first?.path }
        }
    }

    var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                AuthorAvatar(name: commit.author, size: 34)
                VStack(alignment: .leading, spacing: 3) {
                    Text(commit.subject).font(.system(size: 15, weight: .semibold)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 6) {
                        Text(commit.author).fontWeight(.medium)
                        Text("·").foregroundStyle(.tertiary)
                        Text(commit.date.formatted(date: .abbreviated, time: .shortened))
                        let kind = AgentKind.detect(author: commit.author, email: commit.email, coAuthors: commit.coAuthors)
                        if kind != .human { Chip(text: kind.displayName, symbol: kind.symbol, tint: Theme.accent2) }
                    }.font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Button { model.copyToPasteboard(commit.hash) } label: {
                    HStack(spacing: 4) { Image(systemName: "number"); Text(commit.shortHash) }
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(Theme.accent.opacity(0.12), in: Capsule()).foregroundStyle(Theme.accent)
                }.buttonStyle(.plain).help("Copy full hash")
            }
            if !commit.refs.isEmpty || !commit.parents.isEmpty {
                HStack(spacing: 6) {
                    ForEach(commit.refs.prefix(4), id: \.self) { BranchRefChip(ref: $0) }
                    if commit.isMerge { Chip(text: "merge · changes vs first parent", symbol: "arrow.triangle.merge", tint: .purple) }
                    Spacer()
                    if !files.isEmpty {
                        let adds = files.reduce(0) { $0 + $1.additions }, dels = files.reduce(0) { $0 + $1.deletions }
                        Text("\(files.count) file\(files.count == 1 ? "" : "s")").foregroundStyle(.secondary)
                        Text("+\(adds)").foregroundStyle(Theme.added); Text("−\(dels)").foregroundStyle(Theme.removed)
                    }
                }.font(.caption.monospacedDigit())
            }
        }.padding(14)
    }

    var fileList: some View {
        List(files, selection: $selectedPath) { f in
            HStack(spacing: 8) {
                FileKindBadge(diff: f)
                Text((f.path as NSString).lastPathComponent).lineLimit(1)
                let dir = (f.path as NSString).deletingLastPathComponent
                if !dir.isEmpty { Text(dir).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.head) }
                Spacer(minLength: 6)
                Text("+\(f.additions)").foregroundStyle(Theme.added)
                Text("−\(f.deletions)").foregroundStyle(Theme.removed)
            }
            .font(.system(size: 12).monospacedDigit())
            .tag(f.path).help(f.path)
            .contextMenu { fileMenu(f) }
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
        .overlay { if loading && files.isEmpty { ProgressView().controlSize(.small) } }
    }

    @ViewBuilder func fileMenu(_ f: FileDiff) -> some View {
        let c = commit
        Button("Show file history…", systemImage: "clock.arrow.circlepath") { model.showFileHistory(f.path) }
        Button("Blame…", systemImage: "person.text.rectangle") { model.showFileHistory(f.path, tab: .blame, rev: c.hash) }
            .disabled(f.header.contains("\ndeleted file mode"))
        Button("Restore this version…", systemImage: "clock.arrow.2.circlepath") {
            model.restoreFile = RestoreFileTarget(path: f.path, commit: c.hash, label: "\(c.shortHash) “\(c.subject)”") }
            .disabled(f.header.contains("\ndeleted file mode"))
        Button("Restore version before this commit…", systemImage: "clock.arrow.circlepath") {
            model.restoreFile = RestoreFileTarget(path: f.path, commit: c.hash + "^", label: "before \(c.shortHash)") }
            .disabled(f.header.contains("\nnew file mode") || c.parents.isEmpty)
        if let url = model.current?.url.appendingPathComponent(f.path), FileManager.default.fileExists(atPath: url.path) {
            Button("Open in editor", systemImage: "square.and.pencil") { model.openEditor(url) }
            Button("Reveal in Finder", systemImage: "folder") { model.reveal(url) }
        }
        Button("Copy path", systemImage: "doc.on.doc") { model.copyToPasteboard(f.path) }
    }
}

/// A branch, tag or HEAD decoration on a commit.
struct RefChip: View {
    let ref: String
    var body: some View {
        Chip(text: ref.replacingOccurrences(of: "HEAD -> ", with: "").replacingOccurrences(of: "tag: ", with: ""),
             symbol: ref.contains("HEAD") ? "location.fill" : ref.hasPrefix("tag:") ? "tag" : "arrow.triangle.branch",
             tint: ref.contains("HEAD") ? Theme.accent : ref.hasPrefix("tag:") ? .orange : .teal)
    }
}

/// Loads one commit by hash or ref, then shows `CommitDetailView` (Time Machine entries, branch tips).
struct CommitDetailLoader: View {
    @Environment(AppModel.self) var model
    let rev: String
    @State private var commit: Commit?
    @State private var failed = false
    var body: some View {
        Group {
            if let commit { CommitDetailView(commit: commit) }
            else if failed { EmptyState(symbol: "questionmark.circle", title: "Commit not found", message: "It may have been garbage-collected.") }
            else { LoadingState(title: "Reading commit…") }
        }
        .task(id: rev) {
            commit = nil; failed = false
            guard let r = model.current else { return }
            let got = try? await r.log(limit: 1, all: false, ref: rev).first
            guard !Task.isCancelled else { return }
            if let got { commit = got } else { failed = true }
        }
    }
}
