import SwiftUI
import CommittoCore

// Range-diff, remove from history, rerere (Tower parity: history tools).

// MARK: Range-diff

/// Two versions of a series: fixed ranges (after a rebase), or a pull request's branch against its earlier tips.
struct RangeDiffRequest: Identifiable {
    let id = UUID()
    var title: String
    var oldBase: String?, oldTip: String?
    var newBase: String, newTip: String
    /// Pull request mode: the old version is picked from these earlier tips of `newTip` (newest first).
    var candidates: [String] = []
}

extension AppModel {
    func showRangeDiff(_ r: RangeDiffRequest) { rangeDiffRequest = r }

    /// Notice action after a rebase: compare the old tip (backup) with the new one.
    func compareAction(oldBase: String, oldTip: String, newBase: String, title: String = "Before and after the rebase") -> NoticeAction {
        NoticeAction(title: "Compare before/after…") { [weak self] in
            self?.showRangeDiff(RangeDiffRequest(title: title, oldBase: oldBase, oldTip: oldTip, newBase: newBase, newTip: "HEAD"))
        }
    }

    /// Pull request view: fetch, then compare the branch with its earlier tips from the reflog.
    func showPullRequestRangeDiff(head: String, base: String) {
        guard let r = current else { return }
        ops.run("range-diff-pr", "Reading earlier versions of \(head)", serial: false, quiet: true) { [weak self] _ in
            try? await r.fetch(prune: false)
            let remote = (try? await r.pushTarget())?.remote ?? "origin"
            let tip = "refs/remotes/\(remote)/\(head)"
            let earlier = await r.earlierTips(of: tip)
            await MainActor.run {
                guard let self else { return }
                if earlier.isEmpty {
                    self.ops.post(Notice(kind: .info, title: "No earlier version of \(head) here",
                                         suggestion: "Range-diff compares with versions you fetched before. After the next force-push and fetch there will be one."))
                } else {
                    self.showRangeDiff(RangeDiffRequest(title: "\(head) before and after the last push", oldBase: nil, oldTip: nil,
                                                        newBase: "refs/remotes/\(remote)/\(base)", newTip: tip, candidates: earlier))
                }
            }
        }
    }
}

struct RangeDiffSheet: View {
    @Environment(AppModel.self) var model
    @Environment(\.dismiss) var dismiss
    let request: RangeDiffRequest
    @State private var old: String = ""
    @State private var result: RangeDiffResult?
    @State private var error: String?
    @State private var selected: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Range-diff").font(.title3.weight(.semibold))
            Text(request.title).font(.callout).foregroundStyle(.secondary)
            if !request.candidates.isEmpty {
                Picker("Earlier version", selection: $old) {
                    ForEach(request.candidates, id: \.self) { Text(String($0.prefix(7))).font(.system(.body, design: .monospaced)).tag($0) }
                }.frame(width: 260)
            }
            if let error { Label(GitErrorExplainer.explain(message: error).title, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
            else if let result {
                Label(result.summary, systemImage: result.identical ? "checkmark.circle" : "arrow.triangle.2.circlepath").font(.callout)
                    .foregroundStyle(result.identical ? .green : .primary)
                List(result.entries, selection: $selected) { e in
                    HStack(spacing: 8) {
                        Image(systemName: symbol(e.kind)).foregroundStyle(tint(e.kind)).frame(width: 16).help(help(e.kind))
                        Text("\(e.oldIndex.map(String.init) ?? "–") → \(e.newIndex.map(String.init) ?? "–")").font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary).frame(width: 52, alignment: .leading)
                        Text("\(e.oldHash.map { String($0.prefix(7)) } ?? "·······") \(e.newHash.map { String($0.prefix(7)) } ?? "·······")")
                            .font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                        Text(e.subject).lineLimit(1)
                    }.padding(.vertical, 1).tag(e.id)
                }.frame(minHeight: 140, maxHeight: 220)
                if let i = selected, let e = result.entries.first(where: { $0.id == i }) {
                    ScrollView {
                        if e.patchDiff.isEmpty { Text(e.kind == .same ? "The patch is identical." : e.kind == .removed ? "This commit is not in the new version." : "This commit is new.")
                            .foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading) }
                        else { Text(colored(e.patchDiff)).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                    }.frame(height: 160).padding(8).background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
                    Text("Lines starting with + or - show what changed between the two versions of this commit's patch.").font(.caption).foregroundStyle(.tertiary)
                }
            } else { LoadingState(title: "Comparing…").frame(height: 160) }
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }
        }
        .padding(22).frame(width: 720)
        .task { old = request.candidates.first ?? ""; await load() }
        .onChange(of: old) { _, _ in Task { await load() } }
    }

    func load() async {
        guard let r = model.current else { return }
        result = nil; error = nil
        do {
            if request.candidates.isEmpty, let ob = request.oldBase, let ot = request.oldTip {
                result = try await r.rangeDiff(oldBase: ob, oldTip: ot, newBase: request.newBase, newTip: request.newTip)
            } else if !old.isEmpty {
                let ob = await r.mergeBase(old, request.newBase) ?? request.newBase
                result = try await r.rangeDiff(oldBase: ob, oldTip: old, newBase: request.newBase, newTip: request.newTip)
            }
        } catch { self.error = error.localizedDescription }
    }

    func symbol(_ k: RangeDiffKind) -> String { switch k { case .same: "equal.circle"; case .changed: "pencil.circle.fill"; case .removed: "minus.circle.fill"; case .added: "plus.circle.fill" } }
    func tint(_ k: RangeDiffKind) -> Color { switch k { case .same: .secondary; case .changed: .orange; case .removed: Theme.removed; case .added: Theme.added } }
    func help(_ k: RangeDiffKind) -> String { switch k { case .same: "Same patch"; case .changed: "Patch or message changed"; case .removed: "Only in the old version"; case .added: "Only in the new version" } }
    func colored(_ text: String) -> AttributedString {
        var out = AttributedString()
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            var a = AttributedString(String(line) + "\n")
            if line.hasPrefix("+") && !line.hasPrefix("+++") { a.foregroundColor = Theme.added } else if line.hasPrefix("-") && !line.hasPrefix("---") { a.foregroundColor = Theme.removed }
            else if line.hasPrefix("@@") { a.foregroundColor = .secondary }
            out += a
        }
        return out
    }
}

// MARK: Remove from history

struct ScrubRequest: Identifiable {
    let id = UUID()
    var paths: String = ""
}

struct ScrubSheet: View {
    @Environment(AppModel.self) var model
    @Environment(\.dismiss) var dismiss
    @State var paths: String
    @State private var preview: ScrubPreview?
    @State private var result: ScrubResult?
    @State private var error: String?
    @State private var checking = false
    @State private var keepLocal = true
    @State private var understood = false
    @State private var confirming = false

    init(request: ScrubRequest) { _paths = State(initialValue: request.paths) }

    var list: [String] { paths.split(whereSeparator: \.isNewline).map(String.init) }
    var running: Bool { model.ops.isRunning("scrub") }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Remove from all history").font(.title3.weight(.semibold))
            if let result { done(result) } else { form }
        }.padding(22).frame(width: 600)
    }

    @ViewBuilder var form: some View {
        Text("Rewrites every branch and tag so these files were never committed. One path per line; a folder removes everything in it.")
            .font(.callout).foregroundStyle(.secondary)
        TextEditor(text: $paths).font(.system(size: 12, design: .monospaced)).frame(height: 64)
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
            .onChange(of: paths) { _, _ in preview = nil; understood = false; error = nil }
        HStack {
            Button("Check what would change", systemImage: "magnifyingglass") { check() }.disabled(list.isEmpty || checking)
            if checking { ProgressView().controlSize(.small) }
            Spacer()
        }
        if let error { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.callout) }
        if let p = preview {
            if p.nothingToDo {
                Label("These paths are not in any commit on a branch or tag, so there is nothing to remove.", systemImage: "checkmark.circle").foregroundStyle(.green)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Label("\(p.commits.count) commit\(p.commits.count == 1 ? "" : "s") touch \(p.paths.joined(separator: ", "))", systemImage: "clock.arrow.circlepath").font(.callout.weight(.semibold))
                    ForEach(p.commits.prefix(5)) { c in Text("\(c.hash.prefix(7))  \(c.subject)").font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1) }
                    if p.commits.count > 5 { Text("and \(p.commits.count - 5) more").font(.caption).foregroundStyle(.secondary) }
                    Text("Rewritten: \(p.localBranches.count) branch\(p.localBranches.count == 1 ? "" : "es")\(p.tags.isEmpty ? "" : ", \(p.tags.count) tag\(p.tags.count == 1 ? "" : "s")")"
                         + (p.remoteBranches.isEmpty ? "" : "; still on the remote: \(p.remoteBranches.count)")).font(.caption)
                }.padding(10).frame(maxWidth: .infinity, alignment: .leading).background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
                ForEach(p.warnings, id: \.self) { Label($0, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange).labelStyle(.titleAndIcon) }
                if !p.inCurrentTree.isEmpty { Toggle("Keep \(p.inCurrentTree.count == 1 ? "the file" : "the files") in my working folder (untracked and excluded)", isOn: $keepLocal) }
                Toggle("I understand this changes every commit after the first one touched, and the remote must be force-pushed.", isOn: $understood)
                Text("Before anything changes Committo saves a bundle of all branches and tags and a backup ref, so you can put everything back.").font(.caption).foregroundStyle(.tertiary)
            }
        }
        HStack { Spacer()
            Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            Button(role: .destructive) { confirming = true } label: { Text(preview.map { "Rewrite \($0.commits.count) commit\($0.commits.count == 1 ? "" : "s")" } ?? "Rewrite history") }
                .buttonStyle(.borderedProminent).tint(.red)
                .disabled(preview == nil || preview?.nothingToDo == true || preview?.hasUncommittedChanges == true || !understood || running)
                .help(preview?.hasUncommittedChanges == true ? "Commit, stash or discard your changes first" : "Rewrite history without these files")
        }
        .confirmationDialog("Rewrite history without \(list.joined(separator: ", "))?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Rewrite \(preview?.commits.count ?? 0) commits", role: .destructive) { run() }
        } message: { Text("Every branch and tag that contains these files gets new commit ids. A bundle and a backup ref are saved first, so you can undo this from this sheet's result or Time Machine.") }
    }

    @ViewBuilder func done(_ r: ScrubResult) -> some View {
        Label("History rewritten: \(r.commitsRewritten) commit\(r.commitsRewritten == 1 ? "" : "s") touched.", systemImage: "checkmark.seal.fill").foregroundStyle(.green)
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if !r.pushCommands.isEmpty {
                    Text("Push guidance").font(.headline)
                    ForEach(r.pushCommands, id: \.self) { c in copyRow(c) }
                }
                ForEach(r.guidance, id: \.self) { Label($0, systemImage: "info.circle").font(.callout) }
                Text("Put everything back").font(.headline)
                Text("The old history is in the bundle \((r.bundle as NSString).lastPathComponent) inside .git/committo-backups and in \(r.backupRef).").font(.caption).foregroundStyle(.secondary)
                copyRow(r.restoreCommand)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.frame(height: 240)
        HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent) }
    }

    func copyRow(_ text: String) -> some View {
        HStack(alignment: .top) {
            Text(text).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            IconButton(symbol: "doc.on.doc", help: "Copy") { model.copyToPasteboard(text) }
        }.padding(8).background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
    }

    func check() {
        guard let r = model.current else { return }
        checking = true; error = nil; understood = false
        let p = list
        Task {
            defer { checking = false }
            do { preview = try await r.scrubPreview(paths: p) } catch { self.error = error.localizedDescription; preview = nil }
        }
    }

    func run() {
        let p = list, keep = keepLocal
        model.perform("Removing \(p.joined(separator: ", ")) from history", key: "scrub") { r in
            let res = try await r.scrubHistory(paths: p, keepLocalCopy: keep)
            await MainActor.run { self.result = res }
        }
    }
}

// MARK: Settings: rerere

struct RerereSetting: View {
    @Environment(AppModel.self) var model
    @State private var global = false
    @State private var repoOn = false
    @State private var stats = RerereStats(resolved: 0, pending: 0)
    @State private var loaded = false
    @State private var confirmClear = false
    @State private var error: String?

    var body: some View {
        Toggle("Reuse recorded conflict resolutions (rerere)", isOn: Binding(get: { global }, set: { setGlobal($0) }))
            .help("git config --global rerere.enabled")
        Text(Rerere.note).font(.caption).foregroundStyle(.secondary)
        if let r = model.current {
            LabeledContent(r.name) {
                HStack(spacing: 8) {
                    Text(repoOn ? "On" : "Off").foregroundStyle(.secondary)
                    Text("\(stats.resolved) recorded resolution\(stats.resolved == 1 ? "" : "s")\(stats.pending > 0 ? ", \(stats.pending) waiting for a resolution" : "")").foregroundStyle(.secondary)
                    Button("Forget all…", systemImage: "trash") { confirmClear = true }.disabled(stats.resolved + stats.pending == 0).help("Forget this repository's recorded resolutions")
                }
            }
        }
        if let error { Text(error).font(.caption).foregroundStyle(.orange) }
        Color.clear.frame(height: 0).task(id: model.current?.url) { await load() }
            .confirmationDialog("Forget all recorded resolutions in \(model.current?.name ?? "this repository")?", isPresented: $confirmClear, titleVisibility: .visible) {
                Button("Forget \(stats.resolved) resolution\(stats.resolved == 1 ? "" : "s")", role: .destructive) { clear() }
            } message: { Text("Git will ask you to resolve those conflicts again the next time they happen. Resolved files already committed are not touched. This can't be undone.") }
    }

    func load() async {
        global = await Rerere.globalEnabled()
        if let r = model.current { repoOn = await r.rerereEnabled(); stats = await r.rerereStats() }
        loaded = true
    }
    func setGlobal(_ on: Bool) {
        global = on
        Task { do { try await Rerere.setGlobal(on); error = nil } catch { self.error = error.localizedDescription; global = !on }
            if let r = model.current { repoOn = await r.rerereEnabled() } }
    }
    func clear() {
        guard let r = model.current else { return }
        Task { do { try await r.clearRerere(); error = nil } catch { self.error = error.localizedDescription }; stats = await r.rerereStats() }
    }
}
