import SwiftUI
import CommittoCore

/// "Remotes" section of the Branches list: the current branch's upstream, then each remote with its URLs.
struct RemotesSection: View {
    @Environment(AppModel.self) var model
    @State private var removing: Remote?
    @State private var impact: RemoteImpact?

    var body: some View {
        SwiftUI.Section {
            if !model.status.branch.isEmpty && model.detached == nil { UpstreamRow() }
            ForEach(model.remotes) { r in row(r) }
            if model.remotes.isEmpty {
                Text("No remotes. Add one to push and pull.").font(.caption).foregroundStyle(.secondary).frame(minHeight: 26)
            }
        } header: {
            HStack {
                Text("Remotes"); Spacer()
                Button("Add remote…", systemImage: "plus") { model.remoteSheet = RemoteSheetRequest(remote: nil) }
                    .buttonStyle(.borderless).labelStyle(.iconOnly).help("Add remote…")
            }
        }
        .confirmationDialog("Remove remote \(removing?.name ?? "")?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil; impact = nil } }),
                            titleVisibility: .visible, presenting: removing) { r in
            Button("Remove \(r.name)", role: .destructive) { model.removeRemote(r) }
        } message: { r in Text(removeMessage(r)) }
    }

    func removeMessage(_ r: Remote) -> String {
        var s = "Nothing on \(r.name) itself changes."
        guard let i = impact else { return "Checking which branches track \(r.name)… " + s }
        if i.remoteTrackingRefs > 0 { s += " Its \(i.remoteTrackingRefs) remote branch\(i.remoteTrackingRefs == 1 ? "" : "es") disappear from this list." }
        if i.trackingBranches.isEmpty { s += " No local branch tracks it." }
        else {
            let names = i.trackingBranches.prefix(6).joined(separator: ", ") + (i.trackingBranches.count > 6 ? " and \(i.trackingBranches.count - 6) more" : "")
            s += " \(names) stop\(i.trackingBranches.count == 1 ? "s" : "") tracking it (the local branches stay)."
        }
        return s + " Add it again with the same URL to undo: \(r.fetchURL)"
    }

    func row(_ r: Remote) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "server.rack").foregroundStyle(.secondary).frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(r.name).fontWeight(.medium)
                    if r.pruneOnFetch == true { Image(systemName: "scissors").font(.caption2).foregroundStyle(.secondary).help("Fetching prunes branches deleted on \(r.name)") }
                }
                urlLine(r.hasSeparatePushURL ? "arrow.down" : "arrow.up.arrow.down", r.fetchURL, help: r.hasSeparatePushURL ? "Fetch URL" : "Fetch and push URL")
                if r.hasSeparatePushURL { urlLine("arrow.up", r.pushURL, help: "Push URL") }
            }
            Spacer()
            RowAction(symbol: "arrow.triangle.2.circlepath", help: "Fetch \(r.name)", key: "remote-fetch:\(r.name)") { model.fetchRemote(r) }
            if model.ops.isRunning("remote:\(r.name)") { ProgressView().controlSize(.mini) }
            Menu { menu(r) } label: { Image(systemName: "ellipsis.circle").frame(width: 26, height: 26).contentShape(Rectangle()) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width: 30).help("Remote actions")
        }
        .frame(minHeight: 32)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { model.remoteSheet = RemoteSheetRequest(remote: r) }
        .contextMenu { menu(r) }
    }

    func urlLine(_ symbol: String, _ url: String, help: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: symbol).font(.system(size: 9))
            Text(url).lineLimit(1).truncationMode(.middle)
        }.font(.caption).foregroundStyle(.secondary).help("\(help): \(url)")
    }

    @ViewBuilder func menu(_ r: Remote) -> some View {
        Button("Fetch \(r.name)", systemImage: "arrow.triangle.2.circlepath") { model.fetchRemote(r) }
        Toggle(isOn: Binding(get: { r.pruneOnFetch == true }, set: { model.setPruneOnFetch(r, $0) })) {
            Label("Prune on Fetch", systemImage: "scissors")
        }
        Divider()
        Button("Edit…", systemImage: "pencil") { model.remoteSheet = RemoteSheetRequest(remote: r) }
        Button("Copy URL", systemImage: "doc.on.doc") { model.copyToPasteboard(r.fetchURL) }
        Divider()
        Button("Remove…", systemImage: "trash", role: .destructive) { askRemove(r) }
    }

    func askRemove(_ r: Remote) {
        impact = nil; removing = r
        guard let repo = model.current else { return }
        Task { let i = try? await repo.remoteImpact(r.name); if removing?.name == r.name { impact = i } }
    }
}

/// The current branch's upstream: change it to any fetched remote branch, or stop tracking.
struct UpstreamRow: View {
    @Environment(AppModel.self) var model
    var remoteBranches: [Branch] { model.branches.filter { $0.isRemote && !$0.name.hasSuffix("/HEAD") } }
    var current: String? { model.status.upstream }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "link").foregroundStyle(current == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(Theme.accent)).frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(model.status.branch).fontWeight(.medium)
                Text(current.map { "tracks \($0)" } ?? "tracks nothing (Push publishes it)").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if model.ops.isRunning("upstream") { ProgressView().controlSize(.mini) }
            Menu {
                if remoteBranches.isEmpty { Text("No remote branches fetched") }
                ForEach(remoteBranches) { b in
                    Button { model.setUpstream(b.name) } label: {
                        if b.name == current { Label(b.name, systemImage: "checkmark") } else { Text(b.name) }
                    }.disabled(b.name == current)
                }
                if current != nil {
                    Divider()
                    Button("Stop Tracking", systemImage: "xmark.circle") { model.unsetUpstream() }
                }
            } label: { Image(systemName: "arrow.triangle.swap").frame(width: 26, height: 26).contentShape(Rectangle()) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width: 30)
                .help("Set upstream of \(model.status.branch)")
                .disabled(model.ops.isRunning("upstream"))
        }
        .frame(minHeight: 32)
    }
}

/// Add a remote, or rename it and change its URLs. Validates as you type.
struct RemoteSheet: View {
    @Environment(AppModel.self) var model
    @Environment(\.dismiss) var dismiss
    let request: RemoteSheetRequest
    @State private var name = ""
    @State private var url = ""
    @State private var pushURL = ""
    @State private var separatePush = false
    @State private var fetchNow = true

    var editing: Remote? { request.remote }
    var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    var nameProblem: String? {
        if trimmedName.isEmpty { return nil }
        if let p = GitRepository.remoteNameProblem(trimmedName) { return "Not a valid name: \(p)" }
        if trimmedName != editing?.name, model.remotes.contains(where: { $0.name == trimmedName }) { return "\(trimmedName) already exists" }
        return nil
    }
    func urlProblem(_ u: String) -> String? {
        let t = u.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : GitRepository.remoteURLProblem(t).map { "Not usable: \($0)" }
    }
    var canSave: Bool {
        !trimmedName.isEmpty && nameProblem == nil && !url.trimmingCharacters(in: .whitespaces).isEmpty && urlProblem(url) == nil
            && (!separatePush || (!pushURL.trimmingCharacters(in: .whitespaces).isEmpty && urlProblem(pushURL) == nil))
    }
    var renameNote: String? {
        guard let e = editing, trimmedName != e.name, nameProblem == nil, !trimmedName.isEmpty else { return nil }
        return "Its remote branches become \(trimmedName)/…, and branches tracking \(e.name) follow."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(editing.map { "Edit \($0.name)" } ?? "Add remote").font(.headline)
            field("Name", text: $name, placeholder: "upstream", problem: nameProblem, note: renameNote)
            field(separatePush ? "Fetch URL" : "URL", text: $url, placeholder: "git@github.com:owner/repo.git", problem: urlProblem(url), note: nil)
            Toggle("Push to a different URL", isOn: $separatePush)
            if separatePush { field("Push URL", text: $pushURL, placeholder: "git@github.com:me/repo.git", problem: urlProblem(pushURL), note: nil) }
            if editing == nil { Toggle("Fetch it now", isOn: $fetchNow) }
            HStack { Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(editing == nil ? "Add Remote" : "Save", action: save).keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent).disabled(!canSave)
            }
        }
        .padding(20).frame(width: 460)
        .onAppear {
            if let e = editing { name = e.name; url = e.fetchURL; separatePush = e.hasSeparatePushURL; pushURL = e.hasSeparatePushURL ? e.pushURL : "" }
            else if !model.remotes.contains(where: { $0.name == "origin" }) { name = "origin" }
        }
    }

    func field(_ label: String, text: Binding<String>, placeholder: String, problem: String?, note: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            TextField(placeholder, text: text).textFieldStyle(.roundedBorder)
            if let problem { Text(problem).font(.caption).foregroundStyle(.orange) }
            else if let note { Text(note).font(.caption).foregroundStyle(.secondary) }
        }
    }

    func save() {
        guard canSave else { return }
        let u = url.trimmingCharacters(in: .whitespacesAndNewlines), pu = pushURL.trimmingCharacters(in: .whitespacesAndNewlines)
        dismiss()
        if let e = editing { model.editRemote(e, name: trimmedName, fetchURL: u, pushURL: separatePush ? pu : nil) }
        else {
            model.addRemote(trimmedName, url: u, fetch: fetchNow)
            if separatePush { let n = trimmedName; model.perform("Setting push URL", key: "remote:\(n)") { try await $0.setRemoteURL(n, url: pu, push: true) } }
        }
    }
}
