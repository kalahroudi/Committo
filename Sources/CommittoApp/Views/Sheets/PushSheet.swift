import SwiftUI
import CommittoCore

/// Push with options: remote, remote branch, upstream, tags, and force-with-lease.
/// The remote branch is fetched and compared first; a lease push only enables once the commits the remote will lose are shown.
/// The lease names the exact remote SHA reviewed here. Plain `--force` is under Advanced and is refused on protected branches.
struct PushSheet: View {
    @Environment(AppModel.self) var model
    @Environment(\.dismiss) var dismiss
    let request: PushRequest

    @State private var remotes: [String] = []
    @State private var remote = ""
    @State private var remoteBranch = ""
    @State private var remoteBranches: [String] = []
    @State private var localBranch = ""
    @State private var setUpstream = true
    @State private var skipHooks = false
    @State private var tags = false
    @State private var lease = false
    @State private var plainForce = false
    @State private var protected = true
    /// SHA from the request (e.g. the remote tip before a rebase). Cleared by "Use the remote as it is now".
    @State private var expected: String?
    @State private var preview: PushPreview?
    @State private var previewError: String?
    @State private var checking = false
    @State private var ready = false
    @State private var setupError: String?

    var previewKey: String { "\(remote)|\(remoteBranch)" }
    /// The request's expected SHA no longer matches the remote: a lease on it would be refused.
    var remoteMoved: Bool { lease && expected != nil && preview != nil && preview?.remoteHead != expected }
    var canPush: Bool {
        guard ready, !remote.isEmpty, !remoteBranch.trimmingCharacters(in: .whitespaces).isEmpty, !checking, let p = preview else { return false }
        if plainForce { return !protected }
        if lease { return !remoteMoved }
        return !p.needsForce
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Push \(localBranch.isEmpty ? "" : "“\(localBranch)”")").font(.title3.weight(.semibold))
            if let setupError {
                Label(setupError, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            } else if !ready {
                LoadingState(title: "Reading remotes…").frame(height: 120)
            } else {
                form
                summary
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(plainForce ? "Force push" : lease ? "Push with lease" : "Push") { push() }
                    .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                    .tint(plainForce ? .red : lease ? .orange : nil)
                    .disabled(!canPush)
            }
        }
        .padding(22).frame(width: 560)
        .task { await setup() }
        .task(id: previewKey) {
            guard ready else { return }
            try? await Task.sleep(for: .milliseconds(350))      // typing in the branch field
            guard !Task.isCancelled else { return }
            await loadPreview()
        }
    }

    @ViewBuilder var form: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
            GridRow {
                Text("Remote").foregroundStyle(.secondary)
                Picker("", selection: $remote) { ForEach(remotes, id: \.self) { Text($0).tag($0) } }.labelsHidden().frame(maxWidth: 220, alignment: .leading)
            }
            GridRow {
                Text("Remote branch").foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    TextField("branch", text: $remoteBranch).textFieldStyle(.roundedBorder)
                    if !remoteBranches.isEmpty {
                        Menu { ForEach(remoteBranches, id: \.self) { b in Button(b) { remoteBranch = b } } } label: { Image(systemName: "chevron.down") }
                            .menuIndicator(.hidden).fixedSize().help("Existing branches on \(remote)")
                    }
                }
            }
            GridRow {
                Color.clear.frame(width: 1, height: 1)
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("Track this remote branch (set upstream)", isOn: $setUpstream)
                    Toggle("Push all tags", isOn: $tags)
                    Toggle("Force with lease", isOn: $lease).disabled(plainForce)
                        .help("Replace the remote branch, but only if it is still where it was when checked here. Never a plain --force.")
                    if model.hooksInfo?.pushHooks.isEmpty == false {
                        Toggle("Skip the pre-push hook this time", isOn: $skipHooks)
                            .help("git push --no-verify: the repository's pre-push hook does not run for this push")
                    }
                    DisclosureGroup("Advanced") {
                        VStack(alignment: .leading, spacing: 4) {
                            Toggle("Plain force (--force)", isOn: $plainForce).disabled(protected)
                            Text(protected ? "Not available: \(remoteBranch) is protected."
                                 : "Overwrites the remote even if someone pushed since you looked. Their commits can be lost. Prefer the lease.")
                                .font(.caption).foregroundStyle(protected ? Color.secondary : .red).fixedSize(horizontal: false, vertical: true)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
    }

    @ViewBuilder var summary: some View {
        VStack(alignment: .leading, spacing: 8) {
            if checking {
                HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Checking \(remote)/\(remoteBranch)…") }.font(.callout).foregroundStyle(.secondary)
            } else if let previewError {
                Label(previewError, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.callout)
            } else if let p = preview {
                if p.remoteHead == nil {
                    Label("\(remote)/\(p.remoteBranch) doesn't exist yet: it will be created with \(count(p.outgoing.count)).", systemImage: "plus.circle").font(.callout)
                } else {
                    Label(p.outgoing.isEmpty ? "Nothing new to send." : "Sends \(count(p.outgoing.count)).", systemImage: "arrow.up.circle").font(.callout)
                }
                if remoteMoved {
                    VStack(alignment: .leading, spacing: 4) {
                        Label("\(remote)/\(p.remoteBranch) moved since you rewrote it (expected \(String(expected?.prefix(7) ?? "")), now \(String(p.remoteHead?.prefix(7) ?? "gone"))). A lease push would be refused.",
                              systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.callout)
                        Button("Review the remote as it is now", systemImage: "arrow.clockwise") { expected = nil; Task { await loadPreview() } }.buttonStyle(.link).font(.callout)
                    }
                } else if p.needsForce {
                    if lease || plainForce {
                        Label("The remote will lose \(count(p.lost.count)):", systemImage: "trash.circle.fill").foregroundStyle(.red).font(.callout.weight(.semibold))
                        lostList(p.lost)
                        if !plainForce { Text("Only replaces \(remote)/\(p.remoteBranch) if it is still at \(String(p.remoteHead?.prefix(7) ?? "")). The old tip is kept as a backup ref.")
                            .font(.caption).foregroundStyle(.secondary) }
                    } else {
                        Label(p.rewrittenLocally
                              ? "\(remote)/\(p.remoteBranch) still has \(count(p.lost.count)) you rewrote here. Turn on Force with lease to replace them."
                              : "\(remote)/\(p.remoteBranch) has \(count(p.lost.count)) you don't have. Pull first, or use Force with lease to discard them.",
                              systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.callout)
                    }
                } else if lease {
                    Text("Nothing on the remote will be lost; a normal push would do.").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    func lostList(_ commits: [Commit]) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(commits) { c in
                    HStack(spacing: 8) {
                        Text(c.shortHash).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                        Text(c.subject).lineLimit(1)
                        Spacer()
                        Text(c.author).font(.caption).foregroundStyle(.tertiary).lineLimit(1)
                    }.font(.callout)
                }
            }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: min(160, CGFloat(commits.count) * 21 + 16))   // a ScrollView in a sheet otherwise collapses to nothing
        .background(Color.red.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
    }

    func count(_ n: Int) -> String { "\(n) commit\(n == 1 ? "" : "s")" }

    func setup() async {
        guard let r = model.current else { return }
        do {
            localBranch = try await r.currentBranch()
            remotes = try await r.remotes()
            guard !remotes.isEmpty else { setupError = "This repository has no remotes. Add one first (git remote add origin <url>)."; return }
            let target = try await r.pushTarget()
            remote = request.remote.flatMap { remotes.contains($0) ? $0 : nil } ?? target.remote
            remoteBranch = request.branch ?? target.branch
            let up = await r.upstream()
            setUpstream = up == nil || up?.remote != remote || up?.branch != remoteBranch
            lease = request.lease
            expected = request.expected
            ready = true
            await loadPreview()
        } catch {
            setupError = GitErrorExplainer.explain(error).title
        }
    }

    func loadPreview() async {
        guard let r = model.current, !remote.isEmpty else { return }
        let branch = remoteBranch.trimmingCharacters(in: .whitespaces)
        guard !branch.isEmpty else { preview = nil; return }
        checking = true; previewError = nil; plainForce = false; protected = true
        defer { checking = false }
        remoteBranches = (try? await r.remoteBranchNames(remote)) ?? []
        do {
            let p = try await r.pushPreview(remote: remote, remoteBranch: branch)
            guard branch == remoteBranch.trimmingCharacters(in: .whitespaces) else { return }
            preview = p
            protected = await r.isProtectedRemoteBranch(branch, remote: remote, patterns: model.cleanupPolicy.protectedPatterns)
            remoteBranches = (try? await r.remoteBranchNames(remote)) ?? remoteBranches
        } catch {
            preview = nil; previewError = GitErrorExplainer.explain(error).title
        }
    }

    func push() {
        guard let p = preview else { return }
        let branch = remoteBranch.trimmingCharacters(in: .whitespaces)
        // The lease names the tip shown above (or "" = the branch must still not exist).
        let leaseOn: String? = lease && !plainForce ? (p.remoteHead ?? "") : nil
        dismiss()
        model.push(remote: remote, branch: branch, setUpstream: setUpstream, tags: tags, leaseOn: leaseOn, skipHooks: skipHooks, plainForce: plainForce)
    }
}
