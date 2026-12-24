import SwiftUI
import CommittoCore

struct NewPullRequestSheet: View {
    @Environment(AppModel.self) var model
    @Environment(\.dismiss) var dismiss
    let provider: HostingProvider
    let slug: String
    var initialHead: String? = nil
    let onCreated: (PullRequest) -> Void
    @State private var head = ""
    @State private var base = ""
    @State private var branches: [String] = []
    @State private var draft = PullRequestDraft(title: "", body: "", head: "", base: "", commitSubjects: [])
    @State private var pushState: PRPushState = .pushed
    @State private var loading = true
    @State private var working = false
    @State private var failure: String?

    var needsPush: Bool { if case .pushed = pushState { false } else { true } }
    var pushNote: String? {
        switch pushState {
        case .noUpstream: "\(head) isn't on the remote yet. It will be pushed first."
        case .ahead(let n): "\(n) commit\(n == 1 ? "" : "s") not pushed yet. They will be pushed first."
        case .pushed: nil
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("New pull request", systemImage: "arrow.triangle.pull").font(.headline)
            HStack {
                Picker("From", selection: $head) { ForEach(branches, id: \.self) { Text($0).tag($0) } }
                Image(systemName: "arrow.right").foregroundStyle(.secondary)
                Picker("Into", selection: $base) { ForEach(branches, id: \.self) { Text($0).tag($0) } }
            }.labelsHidden()
            TextField("Title", text: $draft.title).textFieldStyle(.roundedBorder)
            TextEditor(text: $draft.body).frame(height: 120)
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.primary.opacity(0.15)))
            Toggle("Open as draft", isOn: $draft.draft)
            if let note = pushNote { Label(note, systemImage: "arrow.up.circle").font(.caption).foregroundStyle(.secondary) }
            if let b = draft.blocker, !loading { Text(b).font(.caption).foregroundStyle(.orange) }
            if let failure { Text(failure).font(.caption).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                if loading || working { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(needsPush ? "Push and create" : "Create") { create() }
                    .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                    .disabled(loading || working || !draft.canCreate).help(draft.blocker ?? "")
            }
        }
        .padding(18).frame(width: 520)
        .task { await start() }
        .onChange(of: head) { _, _ in Task { await reload() } }
        .onChange(of: base) { _, _ in Task { await reload() } }
    }

    func start() async {
        guard let r = model.current else { return }
        branches = ((try? await r.branches()) ?? []).filter { !$0.isRemote }.map(\.name)
        let current = (try? await r.currentBranch()) ?? ""
        head = initialHead.flatMap { branches.contains($0) ? $0 : nil } ?? current
        base = await r.defaultBaseBranch() ?? branches.first(where: { $0 != head }) ?? head
    }

    func reload() async {
        guard let r = model.current, !head.isEmpty, !base.isEmpty else { return }
        loading = true; defer { loading = false }
        let wasDraft = draft.draft
        var d = (try? await r.pullRequestDraft(head: head, base: base)) ?? PullRequestDraft(title: "", body: "", head: head, base: base, commitSubjects: [])
        d.draft = wasDraft
        draft = d
        pushState = await r.pushState(of: head)
    }

    func create() {
        guard let r = model.current else { return }
        working = true; failure = nil
        let d = draft
        Task {
            defer { working = false }
            do {
                if needsPush { try await r.push(branch: d.head, localBranch: d.head, setUpstream: pushState == .noUpstream) }
                let pr = try await provider.createPullRequest(repo: slug, title: d.title, body: d.body, head: d.head, base: d.base, draft: d.draft)
                onCreated(pr); dismiss()
            } catch { failure = error.localizedDescription }
        }
    }
}
