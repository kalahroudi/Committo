import SwiftUI
import CommittoCore

/// A button for network work: spinner while it runs, a second click is ignored, disabled with a reason when it can't run.
struct BusyButton: View {
    let title: String, symbol: String
    var help = ""
    var prominent = false
    var disabledReason: String? = nil
    let action: () async -> Void
    @State private var busy = false
    var body: some View {
        Button {
            guard !busy else { return }
            busy = true
            Task { await action(); busy = false }
        } label: {
            HStack(spacing: 5) { if busy { ProgressView().controlSize(.small) } else { Image(systemName: symbol) }; Text(title) }
        }
        .buttonStyle(.bordered).tint(prominent ? Theme.accent : nil)
        .controlSize(.regular)
        .disabled(busy || disabledReason != nil)
        .help(disabledReason ?? help)
    }
}

enum PRIssueMode: String, CaseIterable { case pulls = "Pull requests", issues = "Issues" }

struct PRIssueModePicker: View {
    @Binding var mode: PRIssueMode
    var body: some View {
        Picker("", selection: $mode) { ForEach(PRIssueMode.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
            .pickerStyle(.segmented).labelsHidden().frame(width: 190)
    }
}

struct IssuesView: View {
    @Environment(AppModel.self) var model
    let provider: HostingProvider, slug: String
    @Binding var mode: PRIssueMode
    @State private var issues: [Issue] = []
    @State private var selected: Issue?
    @State private var loading = true
    @State private var filter = IssueFilter()
    @State private var creating = false

    var shown: [Issue] { filter.apply(issues) }
    var labels: [String] { IssueFilter.allLabels(issues) }

    var body: some View {
        ListDetailSplit(key: "issues", listMin: 300, listIdeal: 360, listMax: 520) {
            VStack(spacing: 0) {
                ColumnHeader(title: "Issues", subtitle: "\(slug) · \(shown.count) shown", symbol: "exclamationmark.circle") {
                    if loading { ProgressView().controlSize(.small) }
                    PRIssueModePicker(mode: $mode)
                    IconButton(symbol: "plus", help: "New issue") { creating = true }
                    IconButton(symbol: "arrow.clockwise", help: "Reload") { Task { await load() } }
                }
                HStack(spacing: 8) {
                    Picker("State", selection: $filter.state) { ForEach(IssueFilter.State.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) } }
                        .pickerStyle(.segmented).labelsHidden().frame(width: 170)
                    Menu {
                        Button("Any label") { filter.labels = [] }
                        Divider()
                        ForEach(labels, id: \.self) { l in
                            Button { toggle(l) } label: { Label(l, systemImage: filter.labels.contains(l) ? "checkmark" : "tag") }
                        }
                    } label: { Label(filter.labels.isEmpty ? "Labels" : filter.labels.joined(separator: ", "), systemImage: "tag") }
                        .menuStyle(.borderlessButton).fixedSize().help(labels.isEmpty ? "This repository has no labelled issues" : "Filter by label")
                    TextField("Filter", text: $filter.query).textFieldStyle(.roundedBorder)
                }.padding(.horizontal, 10).padding(.vertical, 6)
                if loading && issues.isEmpty { ProgressView("Loading issues…").frame(maxWidth: .infinity, maxHeight: .infinity) }
                else if shown.isEmpty { EmptyState(symbol: "checkmark.circle", title: "No issues", message: issues.isEmpty ? "Nothing here for this filter." : "No issue matches the text or labels.") }
                else {
                    List(shown, selection: Binding(get: { selected?.id }, set: { id in selected = shown.first { $0.id == id } })) { i in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Image(systemName: i.state == "open" ? "circle.dotted" : "checkmark.circle.fill").foregroundStyle(i.state == "open" ? .green : .purple)
                                Text("#\(i.number)").foregroundStyle(.secondary); Text(i.title).fontWeight(.medium).lineLimit(1)
                            }
                            HStack {
                                Text("@\(i.author)"); Text("· \(i.updatedAt.relative)")
                                ForEach(i.labels.prefix(3), id: \.self) { Chip(text: $0, tint: Theme.accent2) }
                                Spacer()
                                if i.comments > 0 { Label("\(i.comments)", systemImage: "text.bubble").labelStyle(.titleAndIcon) }
                            }.font(.caption).foregroundStyle(.secondary)
                        }.tag(i.id).padding(.vertical, 2).frame(minHeight: 34)
                    }.listStyle(.inset).scrollContentBackground(.hidden)
                }
            }
        } detail: {
            if let i = selected { IssueDetailView(issue: i, provider: provider).id(i.id) }
            else { EmptyState(symbol: "exclamationmark.circle", title: "Pick an issue", message: "Read it, comment, or hand it to an agent on its own branch.") }
        }
        .task(id: filter.state) { await load() }
        .task(id: filter.labels) { await load() }
        .sheet(isPresented: $creating) {
            NewIssueSheet(provider: provider, slug: slug, knownLabels: labels) { i in issues.insert(i, at: 0); selected = i }
        }
    }

    func toggle(_ l: String) { if let ix = filter.labels.firstIndex(of: l) { filter.labels.remove(at: ix) } else { filter.labels.append(l) } }

    func load() async {
        loading = true; defer { loading = false }
        // State and labels go to the provider; the text filter runs here on what came back.
        do { issues = try await provider.issues(repo: slug, filter: IssueFilter(state: filter.state, labels: filter.labels)) } catch { model.report(error) }
        if let s = selected, let fresh = issues.first(where: { $0.id == s.id }) { selected = fresh }
    }
}

struct IssueDetailView: View {
    @Environment(AppModel.self) var model
    let issue: Issue, provider: HostingProvider
    @State private var comments: [IssueComment] = []
    @State private var loading = true
    @State private var draft = ""

    var branch: String { IssueWork.branchName(number: issue.number, title: issue.title) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(issue.title).font(.title2.bold())
                    HStack(spacing: 6) {
                        Chip(text: issue.state == "open" ? "Open" : "Closed", tint: issue.state == "open" ? .green : .purple)
                        Text("#\(issue.number) · @\(issue.author) · \(issue.updatedAt.relative)").foregroundStyle(.secondary)
                    }
                    if !issue.labels.isEmpty || !issue.assignees.isEmpty {
                        HStack { ForEach(issue.labels, id: \.self) { Chip(text: $0, symbol: "tag", tint: Theme.accent2) }
                            ForEach(issue.assignees, id: \.self) { Chip(text: "@\($0)", symbol: "person") } }
                    }
                }
                HStack {
                    BusyButton(title: "Issue to agent", symbol: "sparkles", help: "Create \(branch) in its own worktree and start the agent with this issue", prominent: true,
                               disabledReason: model.agent == nil ? "Install Claude Code or add an API key in Settings → Agents" : model.current == nil ? "Open a repository first" : nil) { await toAgent() }
                    Button { if let u = URL(string: issue.url) { NSWorkspace.shared.open(u) } } label: { Label("Open on \(provider.kind.displayName)", systemImage: "arrow.up.forward.square") }
                        .help(issue.url)
                }
                Card { Text(issue.body.isEmpty ? "No description." : issue.body).foregroundStyle(issue.body.isEmpty ? .secondary : .primary).textSelection(.enabled) }
                Text("Comments · \(comments.count)").font(.headline)
                if loading { ProgressView().controlSize(.small) }
                ForEach(comments) { c in
                    Card { VStack(alignment: .leading, spacing: 4) {
                        HStack { Text("@\(c.author)").fontWeight(.medium); Text(c.createdAt.relative).foregroundStyle(.secondary); Spacer() }.font(.caption)
                        Text(c.body).textSelection(.enabled)
                    } }
                }
                VStack(alignment: .leading, spacing: 6) {
                    TextEditor(text: $draft).frame(height: 80).overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.primary.opacity(0.15)))
                    HStack { Spacer()
                        BusyButton(title: "Comment", symbol: "text.bubble", prominent: true,
                                   disabledReason: draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Write something first" : nil) { await post() }
                    }
                }
            }.padding(18)
        }
        .task { await loadComments() }
    }

    func loadComments() async {
        loading = true; defer { loading = false }
        do { comments = try await provider.issueComments(repo: issue.repo, number: issue.number) } catch { model.report(error) }
    }
    func post() async {
        do { try await provider.commentOnIssue(repo: issue.repo, number: issue.number, body: draft); draft = ""; await loadComments() } catch { model.report(error) }
    }
    func toAgent() async {
        guard let agent = model.agent, let repo = model.current else { return }
        let loaded = (try? await provider.issueComments(repo: issue.repo, number: issue.number)) ?? comments
        model.agentRun.start(agent: agent, prompt: IssueWork.prompt(issue: issue, comments: loaded), repo: repo, isolate: true, readOnly: false, branch: branch) { Task { await model.refresh() } }
        model.pane = .lens
    }
}

struct NewIssueSheet: View {
    @Environment(AppModel.self) var model
    @Environment(\.dismiss) var dismiss
    let provider: HostingProvider, slug: String, knownLabels: [String]
    let onCreated: (Issue) -> Void
    @State private var title = ""
    @State private var text = ""
    @State private var labels: Set<String> = []
    @State private var working = false
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("New issue in \(slug)", systemImage: "exclamationmark.circle").font(.headline)
            TextField("Title", text: $title).textFieldStyle(.roundedBorder)
            TextEditor(text: $text).frame(height: 140).overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.primary.opacity(0.15)))
            if !knownLabels.isEmpty {
                Menu { ForEach(knownLabels, id: \.self) { l in
                    Button { if labels.contains(l) { labels.remove(l) } else { labels.insert(l) } } label: { Label(l, systemImage: labels.contains(l) ? "checkmark" : "tag") } } }
                label: { Label(labels.isEmpty ? "Labels" : labels.sorted().joined(separator: ", "), systemImage: "tag") }.menuStyle(.borderlessButton).fixedSize()
            }
            if let failure { Text(failure).font(.caption).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                if working { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Create") { create() }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                    .disabled(working || title.trimmingCharacters(in: .whitespaces).isEmpty).help(title.isEmpty ? "An issue needs a title" : "")
            }
        }.padding(18).frame(width: 520)
    }

    func create() {
        working = true; failure = nil
        Task {
            defer { working = false }
            do { let i = try await provider.createIssue(repo: slug, title: title, body: text, labels: labels.sorted()); onCreated(i); dismiss() }
            catch { failure = "Couldn't create the issue: \(error.localizedDescription)" }
        }
    }
}
