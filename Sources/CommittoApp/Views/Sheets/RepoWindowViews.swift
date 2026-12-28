import SwiftUI
import AppKit
import CommittoCore

// Repository switcher with pins and groups, window titles, and the keyboard shortcut reference (⌘/).

extension AppModel {
    func setPinned(_ path: String, _ pinned: Bool) {
        RepoStore.shared.setPinned(path, pinned)
        Task { await refreshRecents() }
    }
    func setGroup(_ path: String, _ group: String?) {
        RepoStore.shared.setGroup(path, group)
        Task { await refreshRecents() }
    }
    func renameGroup(_ old: String, to new: String) {
        RepoStore.shared.renameGroup(old, to: new)
        Task { await refreshRecents() }
    }
    func dissolveGroup(_ group: String) {
        RepoStore.shared.dissolveGroup(group)
        Task { await refreshRecents() }
    }
    /// Takes a repository off the switcher; the folder on disk is untouched.
    func forgetRepo(_ path: String) {
        guard let r = RepoStore.shared.all().first(where: { $0.path == path }) else { return }
        RepoStore.shared.remove(r)
        ops.post(Notice(kind: .info, title: "Removed \(r.name) from the list", details: "The folder on disk is untouched.",
                        actions: [NoticeAction(title: "Undo") { [weak self] in
                            RepoStore.shared.restore(r)
                            Task { await self?.refreshRecents() }
                        }]))
        Task { await refreshRecents() }
    }
}

struct RepoSwitcherList: View {
    @Environment(AppModel.self) var model
    @State private var q = ""
    @State private var highlighted = 0
    @FocusState private var focused: Bool
    /// Inline name field: filing a repository under a new group, or renaming a group.
    @State private var naming: Naming?
    @State private var name = ""
    @FocusState private var nameFocused: Bool

    enum Naming: Equatable { case newGroup(path: String), rename(String) }

    private var byPath: [String: RepoSummary] { Dictionary(model.recents.map { ($0.repo.url.path, $0) }, uniquingKeysWith: { a, _ in a }) }

    /// Sections as shown: the stored layout, or one flat "Matches" list while searching.
    private var shown: [(title: String, kind: RepoSection.Kind?, rows: [RepoSummary])] {
        let map = byPath
        if !q.isEmpty {
            let hits = model.recents.filter {
                $0.repo.name.localizedCaseInsensitiveContains(q) || $0.branch.localizedCaseInsensitiveContains(q)
                    || ($0.group?.localizedCaseInsensitiveContains(q) ?? false)
            }
            return [("Matches", nil, hits)]
        }
        return model.repoSections.map { sec in (sec.title, sec.kind, sec.repos.compactMap { map[$0.path] }) }.filter { !$0.rows.isEmpty }
    }
    private var flat: [RepoSummary] { shown.flatMap(\.rows) }
    private var groups: [String] { RepoStore.shared.groups() }

    var body: some View {
        VStack(spacing: 0) {
            HStack { Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Find a repository", text: $q).textFieldStyle(.plain).focused($focused)
                    .onSubmit { choose(flat[safe: highlighted]) }
                    .onKeyPress(.downArrow) { highlighted = min(highlighted + 1, max(flat.count - 1, 0)); return .handled }
                    .onKeyPress(.upArrow) { highlighted = max(highlighted - 1, 0); return .handled }
            }.padding(10)
            Divider()
            if let naming { nameField(naming) }
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    let sections = shown
                    if flat.isEmpty { Text(model.recents.isEmpty ? "No repositories yet" : "No matches").font(.callout).foregroundStyle(.secondary).padding(20).frame(maxWidth: .infinity) }
                    ForEach(Array(sections.enumerated()), id: \.offset) { si, sec in
                        if !sec.rows.isEmpty {
                            header(sec.title, kind: sec.kind)
                            let base = sections.prefix(si).reduce(0) { $0 + $1.rows.count }
                            ForEach(Array(sec.rows.enumerated()), id: \.element.id) { i, s in row(s, index: base + i) }
                        }
                    }
                }.padding(6)
            }.frame(maxHeight: 380)
            Divider()
            HStack(spacing: 14) {
                Button { model.showRepoSwitcher = false; model.pickFolderAndOpen() } label: { Label("Open…", systemImage: "folder") }
                Button { model.showRepoSwitcher = false; model.showClone = true } label: { Label("Clone…", systemImage: "square.and.arrow.down") }
                Button { model.showRepoSwitcher = false; model.showNewRepo = true } label: { Label("New…", systemImage: "plus.square.on.square") }
                Button { model.showRepoSwitcher = false; model.pickFolderToAdd() } label: { Label("Add Project…", systemImage: "plus.rectangle.on.folder") }
                Spacer()
                Button { model.showRepoSwitcher = false; model.openNewWindow?(model.current?.url) } label: { Image(systemName: "macwindow.badge.plus") }
                    .help("New window (⌘N)")
            }.buttonStyle(.borderless).font(.caption).padding(10)
        }
        .frame(width: 360)
        .onAppear { focused = true; highlighted = 0 }
        .onChange(of: q) { _, _ in highlighted = 0 }
    }

    @ViewBuilder func header(_ title: String, kind: RepoSection.Kind?) -> some View {
        HStack(spacing: 4) {
            if kind == .pinned { Image(systemName: "pin.fill").font(.system(size: 8)) }
            if case .group = kind { Image(systemName: "folder").font(.system(size: 9)) }
            Text(title.uppercased()).font(.system(size: 10, weight: .semibold))
            Spacer()
        }
        .foregroundStyle(.tertiary).padding(.horizontal, 8).padding(.top, 6).padding(.bottom, 2)
        .contentShape(Rectangle())
        .contextMenu {
            if case .group(let g) = kind {
                Button("Rename Group…", systemImage: "pencil") { startNaming(.rename(g), initial: g) }
                Button("Ungroup", systemImage: "folder.badge.minus") { model.dissolveGroup(g) }
            }
        }
    }

    @ViewBuilder func row(_ s: RepoSummary, index i: Int) -> some View {
        let path = s.repo.url.path
        Button { choose(s) } label: {
            HStack(spacing: 8) {
                Image(systemName: s.repo.url == model.current?.url ? "checkmark" : "shippingbox").frame(width: 16).foregroundStyle(Theme.accent)
                VStack(alignment: .leading, spacing: 0) {
                    Text(s.repo.name).fontWeight(.medium).lineLimit(1)
                    Text(s.branch).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                if s.dirty > 0 { Chip(text: "\(s.dirty)", symbol: "pencil", tint: .orange) }
                SyncBadge(ahead: s.ahead, behind: s.behind)
                if i == highlighted || s.pinned {
                    Button { model.setPinned(path, !s.pinned) } label: {
                        Image(systemName: s.pinned ? "pin.fill" : "pin").font(.system(size: 10)).foregroundStyle(s.pinned ? Theme.accent : .secondary)
                    }.buttonStyle(.borderless).help(s.pinned ? "Unpin" : "Pin to the top")
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(i == highlighted ? Theme.accent.opacity(0.15) : .clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).onHover { if $0 { highlighted = i } }
        .contextMenu {
            Button(s.pinned ? "Unpin" : "Pin", systemImage: s.pinned ? "pin.slash" : "pin") { model.setPinned(path, !s.pinned) }
            Menu("Group") {
                ForEach(groups, id: \.self) { g in
                    Button { model.setGroup(path, g) } label: { if s.group == g { Label(g, systemImage: "checkmark") } else { Text(g) } }
                }
                if !groups.isEmpty { Divider() }
                Button("New Group…", systemImage: "folder.badge.plus") { startNaming(.newGroup(path: path), initial: "") }
                if s.group != nil { Button("Remove from Group", systemImage: "folder.badge.minus") { model.setGroup(path, nil) } }
            }
            Divider()
            Button("Open in New Window", systemImage: "macwindow.badge.plus") { model.showRepoSwitcher = false; model.openNewWindow?(s.repo.url) }
            Button("Show in Finder", systemImage: "folder") { model.reveal(s.repo.url) }
            Divider()
            Button("Remove from List", systemImage: "minus.circle") { model.forgetRepo(path) }
        }
    }

    @ViewBuilder func nameField(_ n: Naming) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "folder.badge.plus").foregroundStyle(Theme.accent)
            TextField(isRename(n) ? "New group name" : "Group name", text: $name)
                .textFieldStyle(.roundedBorder).focused($nameFocused)
                .onSubmit { commitName(n) }
                .onKeyPress(.escape) { naming = nil; return .handled }
            Button("Save") { commitName(n) }.disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            Button { naming = nil } label: { Image(systemName: "xmark") }.buttonStyle(.borderless).help("Cancel")
        }.padding(.horizontal, 10).padding(.vertical, 6).background(.bar)
    }

    private func isRename(_ n: Naming) -> Bool { if case .rename = n { true } else { false } }

    private func startNaming(_ n: Naming, initial: String) {
        name = initial; naming = n
        DispatchQueue.main.async { nameFocused = true }
    }

    private func commitName(_ n: Naming) {
        let v = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !v.isEmpty else { return }
        switch n {
        case .newGroup(let path): model.setGroup(path, v)
        case .rename(let old): model.renameGroup(old, to: v)
        }
        naming = nil; focused = true
    }

    func choose(_ s: RepoSummary?) {
        guard let s else { return }
        model.showRepoSwitcher = false
        Task { await model.open(s.repo.url) }
    }
}

/// Sets the hosting window's title (Window menu, Mission Control) to the open repository.
struct WindowTitle: NSViewRepresentable {
    let title: String
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) {
        let t = title
        DispatchQueue.main.async { view.window?.title = t }
    }
}

/// One shortcut row in the reference sheet.
struct ShortcutItem: Identifiable {
    var id: String { keys + title }
    let keys: String, title: String
}

struct ShortcutGroup: Identifiable {
    var id: String { title }
    let title: String, items: [ShortcutItem]

    static var all: [ShortcutGroup] {
        [
            ShortcutGroup(title: "Go to", items: Pane.allCases.map { ShortcutItem(keys: "⌘\(String($0.shortcut.character))", title: $0.rawValue) }),
            ShortcutGroup(title: "Anywhere", items: [
                .init(keys: "⌘K", title: "Command palette"),
                .init(keys: "⇧⌘O", title: "Switch repository"),
                .init(keys: "⌘O", title: "Open repository…"),
                .init(keys: "⌘N", title: "New window"),
                .init(keys: "⌘T", title: "New tab"),
                .init(keys: "⌃⌘S", title: "Show or hide the sidebar"),
                .init(keys: "⌘R", title: "Refresh"),
                .init(keys: "⌥⌘Z", title: "Undo last action"),
                .init(keys: "⌘,", title: "Settings"),
                .init(keys: "⌘/", title: "This list"),
            ]),
            ShortcutGroup(title: "Sync", items: [
                .init(keys: "⇧⌘F", title: "Fetch"),
                .init(keys: "⇧⌘L", title: "Pull"),
                .init(keys: "⇧⌘P", title: "Push"),
                .init(keys: "⌥⇧⌘P", title: "Push to…"),
            ]),
            ShortcutGroup(title: "Changes and branches", items: [
                .init(keys: "⌘↩", title: "Commit (in the message box)"),
                .init(keys: "⇧⌘B", title: "New branch (Branches)"),
                .init(keys: "Space", title: "Stage or unstage the selected files"),
                .init(keys: "⌫", title: "Discard changes, or delete the selected branches, tags or stashes"),
                .init(keys: "↩", title: "Switch to the selected branch"),
            ]),
            ShortcutGroup(title: "Merge", items: [
                .init(keys: "1 … 4", title: "Pick a merge strategy (merge sheet)"),
                .init(keys: "⌘↩", title: "Start the merge (merge sheet)"),
                .init(keys: "⌥↑  ⌥↓", title: "Previous / next conflict (merge editor)"),
                .init(keys: "⌘S", title: "Mark resolved (merge editor)"),
            ]),
            ShortcutGroup(title: "Lists and sheets", items: [
                .init(keys: "↑  ↓", title: "Move through the palette and switcher"),
                .init(keys: "↩", title: "Run or confirm"),
                .init(keys: "Esc", title: "Close or cancel"),
                .init(keys: "⌘-click  ⇧-click", title: "Select several files, branches or commits"),
                .init(keys: "↑  ↓  ⇧↑  ⇧↓", title: "Move or extend the selection (History)"),
                .init(keys: "⌘C", title: "Copy the selected commit hashes (History)"),
            ]),
        ]
    }
}

struct ShortcutsSheet: View {
    @Environment(\.dismiss) var dismiss
    @State private var q = ""

    private var groups: [ShortcutGroup] {
        guard !q.isEmpty else { return ShortcutGroup.all }
        return ShortcutGroup.all.compactMap { g in
            let items = g.items.filter { $0.title.localizedCaseInsensitiveContains(q) || $0.keys.localizedCaseInsensitiveContains(q) }
            return items.isEmpty ? nil : ShortcutGroup(title: g.title, items: items)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "keyboard").foregroundStyle(Theme.accent)
                Text("Keyboard Shortcuts").font(.headline)
                Spacer()
                TextField("Filter", text: $q).textFieldStyle(.roundedBorder).frame(width: 160)
            }.padding(14)
            Divider()
            ScrollView {
                LazyVGrid(columns: [GridItem(.flexible(), alignment: .top), GridItem(.flexible(), alignment: .top)], alignment: .leading, spacing: 18) {
                    ForEach(groups) { g in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(g.title.uppercased()).font(.system(size: 10, weight: .semibold)).foregroundStyle(.tertiary)
                            ForEach(g.items) { item in
                                HStack(alignment: .firstTextBaseline) {
                                    Text(item.title).font(.callout)
                                    Spacer(minLength: 8)
                                    Text(item.keys).font(.system(.callout, design: .rounded).weight(.medium))
                                        .padding(.horizontal, 6).padding(.vertical, 1)
                                        .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 5))
                                }
                            }
                        }
                    }
                }.padding(16)
                if groups.isEmpty { Text("No shortcut matches “\(q)”").foregroundStyle(.secondary).padding(20) }
            }
            Divider()
            HStack { Text("Hover any button to see its shortcut.").font(.caption).foregroundStyle(.secondary); Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }.padding(12)
        }.frame(width: 620, height: 520)
    }
}
