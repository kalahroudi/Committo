import SwiftUI
import CommittoCore

/// Fork a repository from a provider account (then clone the fork and add `upstream`), or, for a repository that
/// already is a fork, just add the original as `upstream`.
struct ForkSheet: View {
    @Environment(AppModel.self) var model
    @Environment(\.dismiss) var dismiss
    @AppStorage("cloneParent") private var parentPath = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Developer").path
    @State var mode: ForkSheetMode
    @State private var source = ""
    @State private var accountID = ""
    @State private var owner = ""
    @State private var name = ""
    @State private var defaultBranchOnly = false
    @State private var upstreamURL = ""
    @State private var existingUpstream: String?
    @State private var checkedUpstream = false
    @FocusState private var focused: Bool

    var parsed: (host: String?, path: String)? { Fork.parseSource(source) }
    var account: Account? { model.forkAccounts.first { $0.id == accountID } ?? model.forkAccounts.first }
    /// The URL `upstream` will point at: what was pasted if it was a URL, otherwise https on the account's host.
    var sourceURL: String? {
        guard let p = parsed else { return nil }
        let s = source.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.contains("://") || s.contains("@") { return s }
        return "https://\(p.host ?? account?.host ?? "github.com")/\(p.path).git"
    }
    var forkName: String { name.isEmpty ? (parsed?.path.split(separator: "/").last.map(String.init) ?? "") : name }
    var destination: URL { URL(fileURLWithPath: parentPath).appendingPathComponent(forkName) }
    var destinationTaken: Bool { !forkName.isEmpty && FileManager.default.fileExists(atPath: destination.path) }
    var hostMismatch: Bool { if let h = parsed?.host, let a = account { return h != a.host }; return false }

    var forkProblem: String? {
        if model.forkAccounts.isEmpty { return "Add a GitHub or GitLab account in Settings → Accounts to fork from here." }
        if source.isEmpty { return nil }
        if parsed == nil { return "Enter owner/repo or the repository's URL." }
        if hostMismatch { return "That repository is on \(parsed!.host!), but the account is on \(account!.host)." }
        if destinationTaken { return "A folder named \(forkName) already exists there." }
        return nil
    }
    var upstreamProblem: String? {
        let u = upstreamURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if u.isEmpty { return nil }
        if Fork.parseSource(u) == nil && !u.hasPrefix("/") && !u.hasPrefix("file://") { return "Enter the original repository's URL." }
        if let e = existingUpstream, e != u { return "upstream already points to \(e). Remove or rename it first." }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker("", selection: $mode) {
                Text("Fork on \(account?.provider.displayName ?? "provider")").tag(ForkSheetMode.fork)
                Text("Add upstream to this repository").tag(ForkSheetMode.addUpstream)
            }.pickerStyle(.segmented).labelsHidden().disabled(model.current == nil)
            if mode == .fork { forkForm } else { upstreamForm }
        }
        .padding(22).frame(width: 540)
        .task { await prefill() }
    }

    @ViewBuilder var forkForm: some View {
        Text("Creates a copy under your account, clones it, and adds the original as upstream so you can sync later.")
            .font(.callout).foregroundStyle(.secondary)
        TextField("owner/repo or https://github.com/owner/repo", text: $source).textFieldStyle(.roundedBorder).focused($focused)
        if !model.forkAccounts.isEmpty {
            Picker("Account", selection: Binding(get: { account?.id ?? "" }, set: { accountID = $0 })) {
                ForEach(model.forkAccounts) { a in Text("\(a.username) · \(a.host)").tag(a.id) }
            }
        }
        DisclosureGroup("Options") {
            VStack(alignment: .leading, spacing: 8) {
                TextField("Owner or organisation (your account if empty)", text: $owner).textFieldStyle(.roundedBorder)
                TextField("Name of the fork (same name if empty)", text: $name).textFieldStyle(.roundedBorder)
                Toggle("Copy the default branch only", isOn: $defaultBranchOnly)
                HStack {
                    Text("Clone into").foregroundStyle(.secondary)
                    Text(destination.path.replacingOccurrences(of: NSHomeDirectory(), with: "~")).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("Choose…", systemImage: "folder") { choose() }
                }.font(.callout)
            }.padding(.top, 6)
        }
        if let p = forkProblem { Label(p, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange) }
        HStack { Spacer()
            Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            Button("Fork and clone") { startFork() }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                .disabled(parsed == nil || forkProblem != nil || account == nil || model.ops.isRunning("fork:\(parsed?.path ?? "")"))
        }
    }

    @ViewBuilder var upstreamForm: some View {
        Text("Use this when \(model.current?.name ?? "the repository") is your fork: its default branch will pull from the original and keep pushing to origin.")
            .font(.callout).foregroundStyle(.secondary)
        TextField("https://github.com/original-owner/repo.git", text: $upstreamURL).textFieldStyle(.roundedBorder).focused($focused)
        if !checkedUpstream { ProgressView().controlSize(.small) }
        else if let e = existingUpstream { Label("upstream is set to \(e)", systemImage: "checkmark.circle").font(.caption).foregroundStyle(.secondary) }
        if let p = upstreamProblem { Label(p, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange) }
        HStack { Spacer()
            Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            Button(existingUpstream == nil ? "Add upstream" : "Update tracking") { startUpstream() }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                .disabled(upstreamURL.trimmingCharacters(in: .whitespaces).isEmpty || upstreamProblem != nil || model.ops.isRunning("fork-upstream"))
        }
    }

    func prefill() async {
        focused = true
        if accountID.isEmpty { accountID = model.forkAccounts.first?.id ?? "" }
        guard let r = model.current else { checkedUpstream = true; return }
        existingUpstream = await r.remoteURL("upstream")
        if let e = existingUpstream, upstreamURL.isEmpty { upstreamURL = e }
        checkedUpstream = true
        // Offer the open repository's origin as the thing to fork (the common "I want to contribute to this" case).
        if source.isEmpty, let origin = await r.remoteURL(), Fork.parseSource(origin) != nil { source = origin }
    }

    func choose() {
        let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true; p.prompt = "Choose"
        if p.runModal() == .OK, let u = p.url { parentPath = u.path }
    }

    func startFork() {
        guard let p = parsed, let account, let url = sourceURL else { return }
        let opts = ForkOptions(owner: owner.isEmpty ? nil : owner, name: name.isEmpty ? nil : name, defaultBranchOnly: defaultBranchOnly)
        model.forkAndClone(source: p.path, upstreamURL: url, account: account, options: opts,
                           parent: URL(fileURLWithPath: parentPath), cloneOptions: CloneOptions())
        dismiss()
    }

    func startUpstream() {
        model.addUpstream(upstreamURL.trimmingCharacters(in: .whitespacesAndNewlines))
        dismiss()
    }
}

/// Sync with upstream: fetches upstream and shows what would happen before anything moves.
/// Fast-forward when possible; otherwise rebase, merge or reset, each saving a backup ref and pushing only with a lease.
struct SyncForkSheet: View {
    @Environment(AppModel.self) var model
    @Environment(\.dismiss) var dismiss
    @State private var preview: ForkSyncPreview?
    @State private var loadError: String?
    @State private var noUpstream = false
    @State private var strategy: ForkSyncStrategy = .fastForward
    @State private var push = true
    @State private var confirmReset = false

    var onBranch: Bool { preview.map { $0.branch == model.status.branch } ?? false }
    var dirty: Bool { !model.status.isClean }
    /// Why the chosen strategy can't run right now, in the words of the button's tooltip.
    var blocker: String? {
        guard let p = preview else { return nil }
        switch strategy {
        case .fastForward where p.kind == .diverged: return "Both sides have new commits; choose rebase, merge or reset."
        case .rebase, .merge:
            if !onBranch { return "Switch to \(p.branch) first; rebase and merge run on the checked-out branch." }
            if dirty { return "Commit or stash your changes first." }
        case .resetToUpstream where onBranch && dirty: return "Commit or stash your changes first; reset would discard them."
        default: break
        }
        return nil
    }
    var buttonTitle: String {
        guard let p = preview else { return "Sync" }
        switch strategy {
        case .fastForward: return p.behind == 0 ? (push ? "Push to origin" : "Nothing to do") : "Fast-forward \(p.behind) commit\(p.behind == 1 ? "" : "s")"
        case .rebase: return "Rebase \(p.ahead) commit\(p.ahead == 1 ? "" : "s") onto upstream"
        case .merge: return "Merge upstream"
        case .resetToUpstream: return p.ahead > 0 ? "Reset, dropping \(p.ahead) commit\(p.ahead == 1 ? "" : "s")" : "Reset to upstream"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Sync with upstream").font(.title3.weight(.semibold))
            if noUpstream {
                Label("This repository has no upstream remote yet.", systemImage: "info.circle")
                Text("Add the original repository as upstream first; then this brings your default branch level with it.")
                    .font(.callout).foregroundStyle(.secondary)
                HStack { Spacer()
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("Add upstream…", systemImage: "link") { dismiss(); DispatchQueue.main.async { model.forkSheet = .addUpstream } }.buttonStyle(.borderedProminent)
                }
            } else if let loadError {
                Label(GitErrorExplainer.explain(message: loadError).title, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                Text(loadError).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled).lineLimit(6)
                HStack { Spacer(); Button("Close") { dismiss() }.keyboardShortcut(.cancelAction); Button("Try again") { Task { await load() } } }
            } else if let p = preview {
                summary(p)
                if p.kind != .upToDate || strategy == .resetToUpstream { strategyPicker(p) }
                Toggle("Push \(p.branch) to origin afterwards", isOn: $push)
                if let b = blocker { Label(b, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange) }
                HStack { Spacer()
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button(buttonTitle) { strategy == .resetToUpstream && p.ahead > 0 ? (confirmReset = true) : start(p) }
                        .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                        .tint(strategy == .resetToUpstream && p.ahead > 0 ? .red : nil)
                        .disabled(blocker != nil || (p.kind == .upToDate && strategy == .fastForward && !push) || model.ops.isRunning("fork-sync"))
                        .help(blocker ?? buttonTitle)
                }
            } else {
                LoadingState(title: "Fetching upstream…").frame(height: 140)
            }
        }
        .padding(22).frame(width: 520)
        .task { await load() }
        .confirmationDialog("Reset \(preview?.branch ?? "") to upstream?", isPresented: $confirmReset) {
            Button("Reset and drop \(preview?.ahead ?? 0) commit\(preview?.ahead == 1 ? "" : "s")", role: .destructive) { if let p = preview { start(p) } }
        } message: {
            Text("Your \(preview?.ahead ?? 0) local commit\(preview?.ahead == 1 ? "" : "s") leave \(preview?.branch ?? "the branch"). A backup ref is saved first, so you can restore them from Time Machine. Origin is updated only if nobody pushed there since you fetched.")
        }
    }

    func summary(_ p: ForkSyncPreview) -> some View {
        let (symbol, text): (String, String) = switch p.kind {
        case .upToDate: ("checkmark.circle.fill", "\(p.branch) is level with \(p.upstreamRef).")
        case .fastForward: ("arrow.down.circle.fill", "\(p.upstreamRef) has \(p.behind) new commit\(p.behind == 1 ? "" : "s"). \(p.branch) can fast-forward; nothing of yours is touched.")
        case .localAhead: ("arrow.up.circle.fill", "\(p.branch) has \(p.ahead) commit\(p.ahead == 1 ? "" : "s") upstream doesn't have, and nothing new from upstream.")
        case .diverged: ("arrow.triangle.branch", "Both moved: upstream has \(p.behind) new commit\(p.behind == 1 ? "" : "s"), \(p.branch) has \(p.ahead) of its own.")
        }
        return VStack(alignment: .leading, spacing: 6) {
            Label(text, systemImage: symbol).foregroundStyle(p.kind == .diverged ? AnyShapeStyle(.orange) : AnyShapeStyle(.primary))
            HStack(spacing: 14) {
                Text("\(p.branch) \(String(p.localHead.prefix(7)))")
                Image(systemName: "arrow.left.arrow.right")
                Text("\(p.upstreamRef) \(String(p.upstreamHead.prefix(7)))")
            }.font(.caption.monospaced()).foregroundStyle(.secondary)
        }
    }

    func strategyPicker(_ p: ForkSyncPreview) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("How", selection: $strategy) {
                Text("Fast-forward").tag(ForkSyncStrategy.fastForward)
                Text("Rebase").tag(ForkSyncStrategy.rebase)
                Text("Merge").tag(ForkSyncStrategy.merge)
                Text("Reset").tag(ForkSyncStrategy.resetToUpstream)
            }.pickerStyle(.segmented)
            Text(explanation(p)).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    func explanation(_ p: ForkSyncPreview) -> String {
        switch strategy {
        case .fastForward: "Moves \(p.branch) forward to upstream. Only possible when \(p.branch) has nothing of its own."
        case .rebase: "Replays your \(p.ahead) commit\(p.ahead == 1 ? "" : "s") on top of upstream. They get new hashes, so origin is updated with a lease. A backup ref is saved first."
        case .merge: "Adds a merge commit joining upstream into \(p.branch). Nothing is rewritten. A backup ref is saved first."
        case .resetToUpstream: p.ahead > 0
            ? "Makes \(p.branch) exactly upstream, dropping \(p.ahead) local commit\(p.ahead == 1 ? "" : "s"). A backup ref is saved first; origin is updated with a lease."
            : "Makes \(p.branch) exactly upstream."
        }
    }

    func load() async {
        loadError = nil; preview = nil
        guard let r = model.current else { return }
        guard await r.remoteURL("upstream") != nil else { noUpstream = true; return }
        do {
            let p = try await r.forkSyncPreview()
            preview = p
            strategy = p.kind == .diverged ? .rebase : .fastForward
        } catch { loadError = error.localizedDescription }
    }

    func start(_ p: ForkSyncPreview) {
        model.syncFork(strategy: strategy, push: push, preview: p)
        dismiss()
    }
}
