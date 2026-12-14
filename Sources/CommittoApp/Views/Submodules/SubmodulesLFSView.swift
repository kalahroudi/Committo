import SwiftUI
import AppKit
import CommittoCore

/// "Submodules" section of the Branches list: each top-level submodule with its URL, recorded vs checked-out commit
/// and state; update (recursive), sync URLs, open in Committo, reveal in Finder. Hidden when there are none.
struct SubmodulesSection: View {
    @Environment(AppModel.self) var model
    @State private var follows = false

    var body: some View {
        if !model.submodules.isEmpty {
            SwiftUI.Section {
                ForEach(model.submodules) { row($0) }
            } header: {
                HStack(spacing: 2) {
                    Text("Submodules"); Spacer()
                    if model.submodules.contains(where: \.needsSync) {
                        RowAction(symbol: "link.badge.plus", help: "Sync URLs: copy .gitmodules URLs into this clone", key: "submodule-sync") { model.syncSubmodules() }
                    }
                    RowAction(symbol: "arrow.down.circle", help: "Init and update all submodules (recursive)", key: AppModel.submoduleKey(nil)) { model.updateSubmodules() }
                    RowAction(symbol: "plus", help: "Add a submodule…", key: "submodule-add") { model.repoTool = .addSubmodule }
                    RowAction(symbol: follows ? "link.circle.fill" : "link.circle", help: follows ? "Pull and switch keep submodules in step (click to turn off)" : "Keep submodules in step when you pull or switch (click to turn on)", key: "submodule-follow") { model.setSubmodulesFollow(!follows) }
                }
            }
            .task(id: model.current?.url.path ?? "") { await loadFollow() }
            .onChange(of: model.ops.isRunning("submodule-follow")) { _, r in if !r { Task { await loadFollow() } } }
        }
    }

    func loadFollow() async { follows = await model.current?.submodulesFollow() ?? false }

    func row(_ s: Submodule) -> some View {
        HStack(spacing: 8) {
            Image(systemName: s.initialised ? "shippingbox" : "shippingbox.circle").foregroundStyle(color(s)).frame(width: 16)
                .help(stateText(s))
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(s.path).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    badge(s)
                }
                if let u = s.url {
                    Text(u).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        .help(s.needsSync ? "In .gitmodules: \(u)\nThis clone uses: \(s.activeURL ?? "")" : "URL: \(u)")
                }
                commits(s)
            }
            Spacer()
            RowAction(symbol: "arrow.down.circle", help: s.initialised ? "Update \(s.path) to the recorded commit (recursive)" : "Initialise and check out \(s.path)",
                      key: AppModel.submoduleKey(s.path)) { model.updateSubmodules([s.path]) }
            if s.initialised {
                RowAction(symbol: "arrow.up.forward.app", help: "Open \(s.path) as a repository", key: "open-submodule:\(s.path)") { model.openSubmodule(s) }
            }
            Menu { menu(s) } label: { Image(systemName: "ellipsis.circle").frame(width: 26, height: 26).contentShape(Rectangle()) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width: 30).help("Submodule actions")
        }
        .frame(minHeight: 34)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { if s.initialised { model.openSubmodule(s) } else { model.updateSubmodules([s.path]) } }
        .contextMenu { menu(s) }
    }

    @ViewBuilder func badge(_ s: Submodule) -> some View {
        switch s.state {
        case .uninitialised: tag("not initialised", .secondary)
        case .outOfDate: tag("different commit", .orange)
        case .conflicting: tag("conflict", .red)
        case .clean: EmptyView()
        }
        if s.modified { tag("modified", .orange) } else if s.untracked { tag("untracked files", .secondary) }
        if s.needsSync { tag("URL changed", .orange) }
    }

    func tag(_ text: String, _ c: Color) -> some View {
        Text(text).font(.system(size: 10, weight: .medium)).foregroundStyle(c)
            .padding(.horizontal, 5).padding(.vertical, 1).background(c.opacity(0.12), in: Capsule())
    }

    @ViewBuilder func commits(_ s: Submodule) -> some View {
        let rec = s.recorded.map { String($0.prefix(7)) }, out = s.checkedOut.map { String($0.prefix(7)) }
        HStack(spacing: 4) {
            Image(systemName: "pin").font(.system(size: 9))
            Text(rec ?? "—").monospaced().help("Commit recorded by this repository")
            if s.state == .outOfDate, let out {
                Image(systemName: "arrow.right").font(.system(size: 9))
                Text(out).monospaced().help("Commit checked out in the submodule")
            }
            if let b = s.branch { Text("· follows \(b)").help("submodule.\(s.name).branch") }
        }.font(.caption).foregroundStyle(.secondary)
    }

    func color(_ s: Submodule) -> Color {
        switch s.state { case .clean: s.dirty ? .orange : Theme.accent; case .outOfDate: .orange; case .conflicting: .red; case .uninitialised: .secondary }
    }
    func stateText(_ s: Submodule) -> String {
        switch s.state {
        case .clean: s.dirty ? "Checked out at the recorded commit, with local changes" : "Checked out at the recorded commit"
        case .outOfDate: "Checked out at a different commit than recorded: Update goes back to the recorded one, or commit here to record the new one"
        case .conflicting: "The submodule commit is in conflict"
        case .uninitialised: "Not initialised: Update clones and checks it out"
        }
    }

    @ViewBuilder func menu(_ s: Submodule) -> some View {
        Button(s.initialised ? "Update" : "Initialise and Update", systemImage: "arrow.down.circle") { model.updateSubmodules([s.path]) }
        Button("Sync URL", systemImage: "link") { model.syncSubmodules([s.path]) }.disabled(!s.initialised)
        Divider()
        Button("Open in Committo", systemImage: "arrow.up.forward.app") { model.openSubmodule(s) }.disabled(!s.initialised)
        Button("Reveal in Finder", systemImage: "folder") { model.revealSubmodule(s) }
        Button("Remove…", systemImage: "trash", role: .destructive) { model.repoTool = .removeSubmodule(s) }
        Divider()
        if let u = s.url { Button("Copy URL", systemImage: "doc.on.doc") { model.copyToPasteboard(u) } }
        if let c = s.recorded { Button("Copy Recorded Commit", systemImage: "number") { model.copyToPasteboard(c) } }
    }
}

/// "Git LFS" section of the Branches list: install/setup state, tracked patterns, missing files, and locks.
struct LFSSection: View {
    @Environment(AppModel.self) var model
    @State private var forceUnlock: LFSLock?

    var lfs: LFSOverview? { model.lfs }
    var installed: Bool { lfs?.installed ?? GitLFS.isInstalled }

    var body: some View {
        SwiftUI.Section {
            if let lfs {
                if !lfs.installed { NotInstalledRow(usesLFS: !lfs.patterns.isEmpty) }
                else {
                    if !lfs.filterConfigured && !lfs.patterns.isEmpty { setUpRow }
                    if !lfs.missing.isEmpty { missingRow(lfs) }
                }
                ForEach(lfs.patterns) { patternRow($0) }
                if lfs.patterns.isEmpty {
                    Text(lfs.installed ? "No files go through LFS. Track a pattern to store big files outside git history." : "No files go through LFS.")
                        .font(.caption).foregroundStyle(.secondary).frame(minHeight: 26)
                }
                if lfs.installed && !lfs.patterns.isEmpty { locks }
            } else {
                Text("Reading LFS state…").font(.caption).foregroundStyle(.secondary).frame(minHeight: 26)
            }
        } header: {
            HStack(spacing: 2) {
                Text("Git LFS"); Spacer()
                if installed {
                    RowAction(symbol: "trash.slash", help: "Clean up old local LFS files…", key: "lfs-prune") { model.repoTool = .lfsPrune }
                    RowAction(symbol: "lock", help: "Lock a file…", key: "lfs-lock-pick") { model.pickFileToLock() }
                    RowAction(symbol: "plus", help: "Track files with LFS…", key: "lfs-track") { model.lfsTrackRequest = LFSTrackRequest() }
                }
            }
        }
        .task(id: "\(model.current?.url.path ?? "")|\(model.lfs?.patterns.contains(where: \.lockable) == true)") {
            // Locks are a server call: read them on their own only where a pattern is lockable.
            if model.lfs?.patterns.contains(where: \.lockable) == true && model.lfsLocks == nil { model.loadLFSLocks(silent: true) }
        }
        .confirmationDialog("Break \(forceUnlock?.owner ?? "")'s lock on \(forceUnlock?.path ?? "")?",
                            isPresented: Binding(get: { forceUnlock != nil }, set: { if !$0 { forceUnlock = nil } }),
                            titleVisibility: .visible, presenting: forceUnlock) { l in
            Button("Force Unlock", role: .destructive) { model.lfsUnlock(l, force: true) }
        } message: { l in
            Text("\(l.owner) may be editing \(l.path). Their changes can conflict with yours, and only one version can win. Ask them first if you can; they can lock it again afterwards.")
        }
    }

    var setUpRow: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange).frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text("LFS isn't set up in this clone").fontWeight(.medium)
                Text("New files matching the patterns would be committed whole, and downloads show as pointer files.").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            ActionButton(title: "Set Up", symbol: "wrench.and.screwdriver", key: "lfs-setup", help: "git lfs install --local: LFS filter and hooks for this repository") { model.lfsSetUp() }
        }.frame(minHeight: 34)
    }

    func missingRow(_ lfs: LFSOverview) -> some View {
        let n = lfs.missing.count
        return HStack(spacing: 8) {
            Image(systemName: "icloud.and.arrow.down").foregroundStyle(Theme.accent).frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text("\(n) file\(n == 1 ? "" : "s") not downloaded").fontWeight(.medium)
                Text(lfs.missingBytes > 0 ? "\(ByteCountFormatter.string(fromByteCount: lfs.missingBytes, countStyle: .file)); the working copy has small pointer files for now" : "The working copy has small pointer files for now")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            ActionButton(title: "Download", symbol: "arrow.down.circle", key: "lfs-pull", help: "git lfs pull: download and check out the missing files") { model.lfsDownloadMissing() }
        }
        .frame(minHeight: 34)
        .help(lfs.missing.prefix(12).map(\.path).joined(separator: "\n") + (n > 12 ? "\n…and \(n - 12) more" : ""))
    }

    func patternRow(_ p: LFSPattern) -> some View {
        HStack(spacing: 8) {
            Image(systemName: p.lockable ? "lock.doc" : "doc.zipper").foregroundStyle(.secondary).frame(width: 16)
                .help(p.lockable ? "Lockable: checked out read-only until you lock it" : "Stored in LFS")
            VStack(alignment: .leading, spacing: 1) {
                Text(p.pattern).monospaced()
                Text(p.file + (p.lockable ? " · lockable" : "")).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if installed {
                RowAction(symbol: "minus.circle", help: "Stop tracking \(p.pattern) with LFS (files already in LFS stay there)", key: "lfs-untrack:\(p.id)") { model.lfsUntrack(p) }
            }
        }
        .frame(minHeight: 30)
        .contextMenu {
            Button("Download Only These Files", systemImage: "arrow.down.circle") { model.lfsDownloadMissing(include: [p.pattern]) }.disabled(!installed)
            Button("Copy Pattern", systemImage: "doc.on.doc") { model.copyToPasteboard(p.pattern) }
            Divider()
            Button("Untrack", systemImage: "minus.circle") { model.lfsUntrack(p) }.disabled(!installed)
        }
    }

    @ViewBuilder var locks: some View {
        HStack(spacing: 8) {
            Image(systemName: "lock.rectangle.stack").foregroundStyle(.secondary).frame(width: 16)
            Text("Locks").fontWeight(.medium)
            if let l = model.lfsLocks { Text(l.isEmpty ? "none" : "\(l.count)").font(.caption).foregroundStyle(.secondary) }
            Spacer()
            RowAction(symbol: "arrow.clockwise", help: model.lfsLocks == nil ? "Load locks from the LFS server" : "Reload locks", key: "lfs-locks") { model.loadLFSLocks() }
        }.frame(minHeight: 28)
        ForEach(model.lfsLocks ?? []) { lockRow($0) }
    }

    func lockRow(_ l: LFSLock) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "lock.fill").foregroundStyle(l.ours == false ? .orange : Theme.accent).frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(l.path).lineLimit(1).truncationMode(.middle)
                Text((l.ours == true ? "you" : l.owner) + (l.lockedAt.map { " · \($0.relative)" } ?? "")).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if l.ours == false {
                RowAction(symbol: "lock.slash", help: "Force unlock \(l.owner)'s lock…", key: "lfs-lock:\(l.path)") { forceUnlock = l }
            } else {
                RowAction(symbol: "lock.open", help: "Unlock \(l.path)", key: "lfs-lock:\(l.path)") { model.lfsUnlock(l, force: false) }
            }
        }
        .frame(minHeight: 30)
        .contextMenu {
            if l.ours != false { Button("Unlock", systemImage: "lock.open") { model.lfsUnlock(l, force: false) } }
            Button("Force Unlock…", systemImage: "lock.slash", role: .destructive) { forceUnlock = l }
            Button("Copy Path", systemImage: "doc.on.doc") { model.copyToPasteboard(l.path) }
        }
    }
}

/// git-lfs is missing: say what that means here and offer the install.
struct NotInstalledRow: View {
    @Environment(AppModel.self) var model
    let usesLFS: Bool
    let hint = LFSInstallHint.current()

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(usesLFS ? .orange : .secondary).frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text("git-lfs isn't installed").fontWeight(.medium)
                Text(usesLFS ? "This repository stores big files in LFS; without git-lfs you only get small pointer files, and committing them can damage the files for others."
                             : "Install it to store big files outside git history.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            if hint.command != nil {
                ActionButton(title: "Install", symbol: "arrow.down.app", key: "lfs-install", help: "Run \(hint.commandText.components(separatedBy: " && ").first ?? "") (Homebrew), then set it up here") { model.installGitLFS() }
            }
            RowAction(symbol: "doc.on.doc", help: "Copy install command: \(hint.commandText)", key: "lfs-copy-install") { model.copyToPasteboard(hint.commandText) }
            RowAction(symbol: "safari", help: "Open \(LFSInstallHint.downloadPage)", key: "lfs-site") {
                if let u = URL(string: LFSInstallHint.downloadPage) { NSWorkspace.shared.open(u) }
            }
        }.frame(minHeight: 40)
    }
}

/// Track a pattern with LFS (`git lfs track`), optionally lockable.
struct LFSTrackSheet: View {
    @Environment(AppModel.self) var model
    @Environment(\.dismiss) var dismiss
    let request: LFSTrackRequest
    @State private var pattern = ""
    @State private var lockable = false

    var trimmed: String { pattern.trimmingCharacters(in: .whitespaces) }
    var problem: String? { trimmed.isEmpty ? nil : GitLFS.patternProblem(trimmed) }
    var duplicate: Bool { model.lfs?.patterns.contains { $0.pattern == trimmed && $0.file == ".gitattributes" } ?? false }
    /// Binary-looking extensions among the current changes, as one-click suggestions.
    var suggestions: [String] {
        let have = Set(model.lfs?.patterns.map(\.pattern) ?? [])
        let exts = model.status.changes.prefix(2_000).map { ($0.path as NSString).pathExtension.lowercased() }.filter { !$0.isEmpty }
        var seen = Set<String>()
        return exts.map { "*.\($0)" }.filter { !have.contains($0) && GitLFS.likelyBinary($0) && seen.insert($0).inserted }.prefix(6).map { $0 }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Track files with Git LFS").font(.headline)
            Text("Matching files are stored on the LFS server, and the repository keeps small pointers. This edits .gitattributes; commit it to share.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextField("*.psd or assets/video/**", text: $pattern).textFieldStyle(.roundedBorder).onSubmit(save)
            if let problem { Text("Not usable: \(problem)").font(.caption).foregroundStyle(.orange) }
            else if duplicate { Text("\(trimmed) is already tracked").font(.caption).foregroundStyle(.orange) }
            if !suggestions.isEmpty {
                HStack(spacing: 6) {
                    Text("From your changes:").font(.caption).foregroundStyle(.secondary)
                    ForEach(suggestions, id: \.self) { s in Button(s) { pattern = s }.buttonStyle(.bordered).controlSize(.small) }
                }
            }
            Toggle("Lockable (checked out read-only until someone locks it)", isOn: $lockable)
            HStack { Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Track", action: save).keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                    .disabled(trimmed.isEmpty || problem != nil || duplicate)
            }
        }
        .padding(20).frame(width: 460)
        .onAppear { pattern = request.pattern }
    }

    func save() {
        guard !trimmed.isEmpty, problem == nil, !duplicate else { return }
        dismiss(); model.lfsTrack(trimmed, lockable: lockable)
    }
}
