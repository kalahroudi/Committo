import SwiftUI
import AppKit
import CommittoCore

/// Clone from a URL into a chosen folder. Runs in the background with progress in the activity bar.
struct CloneSheet: View {
    @Environment(AppModel.self) var model
    @Environment(\.dismiss) var dismiss
    @AppStorage("cloneParent") private var parentPath = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Developer").path
    @State private var url = ""
    @State private var branch = ""
    @State private var shallow = false
    @State private var depth = 1
    @State private var filter = ""
    @State private var sparse = ""
    @State private var lfsPaths = ""
    @State private var shallowSubmodules = false
    @State private var jobs = 4
    @State private var submodules = true
    @State private var sshToHTTPS = false
    @State private var lfs = 0
    @FocusState private var focused: Bool
    @State private var fromAccount = false
    @State private var accountID: String?
    @State private var remoteRepos: [RemoteRepo] = []
    @State private var query = ""
    @State private var loadingRepos = false
    @State private var repoError: String?
    @State private var useSSH = false

    var name: String { url.split(separator: "/").last.map { String($0).replacingOccurrences(of: ".git", with: "") } ?? "" }
    var destination: URL { URL(fileURLWithPath: parentPath).appendingPathComponent(name) }
    var exists: Bool { !name.isEmpty && FileManager.default.fileExists(atPath: destination.path) }
    var valid: Bool { url.contains("/") || url.contains(":") }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Clone repository").font(.title3.weight(.semibold))
            if !model.accounts.isEmpty {
                Picker("Source", selection: $fromAccount) { Text("URL").tag(false); Text("My repositories").tag(true) }.pickerStyle(.segmented).labelsHidden()
            }
            if fromAccount { accountPicker } else {
                TextField("https://github.com/owner/repo.git or git@github.com:owner/repo.git", text: $url)
                    .textFieldStyle(.roundedBorder).focused($focused)
            }
            HStack {
                Text("Into").foregroundStyle(.secondary)
                Text(destination.path.replacingOccurrences(of: NSHomeDirectory(), with: "~")).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("Choose…", systemImage: "folder") { choose() }
            }.font(.callout)
            if exists { Label("A folder with that name already exists there.", systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange) }
            DisclosureGroup("Options") {
                VStack(alignment: .leading, spacing: 8) {
                    TextField("Branch (default branch if empty)", text: $branch).textFieldStyle(.roundedBorder)
                    HStack {
                        Toggle("Shallow clone (much faster for big histories)", isOn: $shallow)
                        Spacer()
                        if shallow { Stepper("\(depth) commit\(depth == 1 ? "" : "s")", value: $depth, in: 1...10_000) }
                    }
                    Picker("Partial clone", selection: $filter) {
                        Text("Everything").tag(""); Text("File contents on demand").tag("blob:none"); Text("Trees and files on demand").tag("tree:0")
                    }
                    TextField("Only these folders (comma separated; empty = all)", text: $sparse).textFieldStyle(.roundedBorder)
                    Toggle("Initialise submodules", isOn: $submodules)
                    Toggle("Use HTTPS for SSH submodule URLs", isOn: $sshToHTTPS).disabled(!submodules)
                    HStack {
                        Toggle("Shallow submodules", isOn: $shallowSubmodules)
                        Spacer()
                        Stepper("\(jobs) in parallel", value: $jobs, in: 1...16)
                    }.disabled(!submodules)
                    Picker("Git LFS files", selection: $lfs) { Text("Download now").tag(0); Text("On demand").tag(1); Text("Chosen paths").tag(2) }.pickerStyle(.segmented)
                    if lfs == 2 { TextField("LFS paths to download, e.g. assets/**, *.psd", text: $lfsPaths).textFieldStyle(.roundedBorder) }
                }.padding(.top, 6)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Clone") { start() }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent).disabled(!valid || exists)
            }
        }
        .padding(22).frame(width: 520)
        .onAppear {
            focused = true
            if let s = NSPasteboard.general.string(forType: .string), s.hasPrefix("https://") || s.hasPrefix("git@"), s.count < 300 { url = s.trimmingCharacters(in: .whitespacesAndNewlines) }
        }
    }

    var shown: [RemoteRepo] { RepoList.filter(remoteRepos, query: query) }

    @ViewBuilder var accountPicker: some View {
        HStack {
            Picker("Account", selection: $accountID) {
                ForEach(model.accounts) { Text("\($0.provider.displayName) · \($0.username)").tag(Optional($0.id)) }
            }.labelsHidden()
            Toggle("SSH", isOn: $useSSH).toggleStyle(.checkbox).help("Clone with git@ instead of https")
        }
        TextField("Search by name, owner, description or language", text: $query).textFieldStyle(.roundedBorder).focused($focused)
        Group {
            if loadingRepos { HStack { ProgressView().controlSize(.small); Text("Loading repositories…").foregroundStyle(.secondary) }.frame(maxWidth: .infinity, minHeight: 160) }
            else if let repoError { Text(repoError).font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 160) }
            else if shown.isEmpty { Text(remoteRepos.isEmpty ? "No repositories on this account." : "Nothing matches.").foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 160) }
            else {
                List(shown.prefix(200)) { r in
                    HStack(spacing: 8) {
                        Image(systemName: r.isPrivate ? "lock.fill" : "book.closed").foregroundStyle(.secondary).frame(width: 16)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(r.fullName).lineLimit(1)
                            if let d = r.description, !d.isEmpty { Text(d).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                        }
                        Spacer()
                        Text(r.updatedAt.relative).font(.caption2).foregroundStyle(.tertiary)
                    }
                    .frame(minHeight: 26).contentShape(Rectangle())
                    .listRowBackground(url == address(r) ? Color.accentColor.opacity(0.2) : Color.clear)
                    .onTapGesture { url = address(r) }
                }.listStyle(.plain).frame(height: 200)
            }
        }
        .task(id: accountID) { await loadRepos() }
        .onAppear { if accountID == nil { accountID = model.accounts.first?.id } }
        if !url.isEmpty { Text(url).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
    }

    func address(_ r: RemoteRepo) -> String { useSSH ? (r.sshURL ?? r.cloneURL) : r.cloneURL }

    func loadRepos() async {
        guard let acct = model.accounts.first(where: { $0.id == accountID }) else { return }
        loadingRepos = true; repoError = nil; remoteRepos = []
        defer { loadingRepos = false }
        guard let token = await AccountStore.shared.resolveToken(for: acct), let p = Providers.make(for: acct, token: token) else {
            repoError = "\(acct.provider.displayName) repository lists aren't supported yet. Paste a URL instead."; return
        }
        do { remoteRepos = try await p.repositories(limit: 1000) } catch { repoError = error.localizedDescription }
    }

    func choose() {
        let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true; p.prompt = "Choose"
        if p.runModal() == .OK, let u = p.url { parentPath = u.path }
    }

    func start() {
        let parent = URL(fileURLWithPath: parentPath)
        try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        var o = CloneOptions()
        o.branch = branch.isEmpty ? nil : branch
        o.depth = shallow ? depth : nil
        o.filter = filter.isEmpty ? nil : filter
        func list(_ s: String) -> [String] { s.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }
        o.sparsePaths = list(sparse)
        o.shallowSubmodules = shallowSubmodules; o.jobs = jobs
        o.submodules = submodules; o.sshToHTTPS = sshToHTTPS
        o.lfs = lfs == 0 ? .now : lfs == 1 ? .onDemand : .paths(list(lfsPaths))
        model.clone(url.trimmingCharacters(in: .whitespacesAndNewlines), to: parent, options: o)
        dismiss()
    }
}

/// A one-field sheet for naming things (branch, tag, stash) instead of inventing names.
struct NamePrompt: View {
    @Environment(\.dismiss) var dismiss
    let title: String
    let placeholder: String
    var message: String? = nil
    var action: String = "Create"
    var initial: String = ""
    var toggle: (label: String, isOn: Binding<Bool>)? = nil
    let onSubmit: (String) -> Void
    @State private var text = ""
    @FocusState private var focused: Bool

    var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// The rules of `git check-ref-format`, enough to catch typos before git does.
    var problem: String? {
        if trimmed.isEmpty { return nil }
        if trimmed.contains(" ") { return "No spaces (use - or /)" }
        if trimmed.contains("..") || trimmed.hasSuffix(".lock") || trimmed.hasSuffix("/") || trimmed.hasPrefix("-")
            || trimmed.contains(where: { "~^:?*[\\".contains($0) }) { return "Not a valid git name" }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            if let message { Text(message).font(.callout).foregroundStyle(.secondary) }
            TextField(placeholder, text: $text).textFieldStyle(.roundedBorder).focused($focused).onSubmit(submit)
            if let p = problem { Text(p).font(.caption).foregroundStyle(.orange) }
            if let toggle { Toggle(toggle.label, isOn: toggle.isOn) }
            HStack { Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(action, action: submit).keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent).disabled(trimmed.isEmpty || problem != nil)
            }
        }.padding(20).frame(width: 380).onAppear { text = initial; focused = true }
    }
    func submit() { guard !trimmed.isEmpty, problem == nil else { return }; dismiss(); onSubmit(trimmed) }
}
