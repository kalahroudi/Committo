import SwiftUI
import CommittoCore

struct PullRequestsView: View {
    @Environment(AppModel.self) var model
    @State private var prs: [PullRequest] = []
    @State private var selected: PullRequest?
    @State private var loading = false
    @State private var message: String?
    @State private var slug: String?
    @State private var provider: HostingProvider?
    @State private var creating = false
    @State private var mode: PRIssueMode = .pulls

    var body: some View {
        if mode == .issues, let provider, let slug, provider.capabilities.contains(.issues) {
            IssuesView(provider: provider, slug: slug, mode: $mode)
        } else { pullRequests }
    }

    var pullRequests: some View {
        ListDetailSplit(key: "pulls", listMin: 300, listIdeal: 360, listMax: 520) {
            VStack(spacing: 0) {
                ColumnHeader(title: "Pull Requests", subtitle: slug.map { "\($0) · \(prs.count) open" }, symbol: Pane.pulls.symbol) {
                    if loading { ProgressView().controlSize(.small) }
                    if provider?.capabilities.contains(.issues) == true { PRIssueModePicker(mode: $mode) }
                    if provider?.capabilities.contains(.createPullRequest) == true { IconButton(symbol: "plus", help: "New pull request") { creating = true } }
                    IconButton(symbol: "arrow.clockwise", help: "Reload") { Task { await load() } }
                }
                if let message { EmptyState(symbol: "person.badge.key", title: "Connect an account", message: message) }
                else { List(prs, selection: Binding(get: { selected?.id }, set: { id in selected = prs.first { $0.id == id } })) { pr in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack { Text("#\(pr.number)").foregroundStyle(.secondary); Text(pr.title).fontWeight(.medium).lineLimit(1); if pr.isDraft { Chip(text: "Draft") } }
                        HStack { Text("@\(pr.author)"); Text("· \(pr.updatedAt.relative)"); Spacer()
                            let k = AgentKind.detect(branch: pr.headRef, author: pr.author); if k != .human { Chip(text: k.displayName, symbol: k.symbol, tint: Theme.accent2) } }
                            .font(.caption).foregroundStyle(.secondary)
                    }.tag(pr.id).padding(.vertical, 2)
                }.listStyle(.inset).scrollContentBackground(.hidden) }
            }
        } detail: {
            Group {
                if let pr = selected, let provider { PRDeepDiveView(pr: pr, provider: provider).id(pr.id) }
                else { EmptyState(symbol: "arrow.triangle.pull", title: "Deep dive", message: "Select a PR for risk scoring, a security scan and an agent review.") }
            }
        }
        .task(id: model.current?.id) { await load() }
        .sheet(isPresented: $creating) {
            if let provider, let slug {
                NewPullRequestSheet(provider: provider, slug: slug) { pr in
                    prs.insert(pr, at: 0); selected = pr
                    NSWorkspace.shared.open(URL(string: pr.url)!)
                }
            }
        }
    }

    func load() async {
        guard let repo = model.current, let remote = await repo.remoteURL() else { message = "This repo has no remote."; return }
        guard let (kind, host, path) = Self.parse(remote) else { message = "Unrecognised remote: \(remote)"; return }
        guard let acct = model.accounts.first(where: { $0.provider == kind && $0.host == host }) else { message = "Add a \(kind.displayName) account in Settings → Accounts (OAuth, token, or gh CLI)."; return }
        guard let token = await AccountStore.shared.resolveToken(for: acct), let p = Providers.make(for: acct, token: token) else { message = "\(kind.displayName) pull requests aren't supported yet; auth and clone still work."; return }
        message = nil; slug = path; provider = p; loading = true
        defer { loading = false }
        do { prs = try await p.pullRequests(repo: path, state: "open") } catch { model.report(error) }
    }

    static func parse(_ remote: String) -> (ProviderKind, String, String)? {
        var host = "", path = ""
        if remote.hasPrefix("git@") { let r = remote.dropFirst(4).split(separator: ":", maxSplits: 1); guard r.count == 2 else { return nil }; host = String(r[0]); path = String(r[1]) }
        else if let u = URL(string: remote), let h = u.host { host = h; path = String(u.path.dropFirst()) } else { return nil }
        path = path.replacingOccurrences(of: ".git", with: "")
        let kind: ProviderKind = host.contains("github") ? .github : host.contains("gitlab") ? .gitlab : host.contains("bitbucket") ? .bitbucket : host.contains("azure") || host.contains("visualstudio") ? .azureDevOps : .gitea
        return (kind, host, path)
    }
}

struct PRDeepDiveView: View {
    @Environment(AppModel.self) var model
    let pr: PullRequest, provider: HostingProvider
    @State private var dive: PRDeepDive?
    @State private var review = ""
    @State private var reviewing = false
    @State private var posted = false
    @State private var method: MergeMethod = .merge
    @State private var merging = false
    @State private var merged = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(pr.title).font(.title2.bold())
                    Text("#\(pr.number) · \(pr.headRef) → \(pr.baseRef) · @\(pr.author)").foregroundStyle(.secondary)
                }
                if let u = URL(string: pr.url) { Link(destination: u) { Label("Open on \(provider.kind.displayName)", systemImage: "arrow.up.forward.square") }.font(.callout) }
                if provider.capabilities.contains(.editPullRequest) && provider.capabilities.contains(.issues) && pr.state == "open" { LinkIssueButton(pr: pr, provider: provider) }
                if pr.state == "open" && provider.capabilities.contains(.merge) {
                    HStack {
                        Picker("Method", selection: $method) { ForEach(MergeMethod.supported(by: provider.kind), id: \.self) { Text($0.label).tag($0) } }.frame(width: 190)
                        Button(merged ? "Merged ✓" : merging ? "Merging…" : "Merge") { merge() }
                            .buttonStyle(.borderedProminent).tint(Theme.accent)
                            .disabled(merging || merged || pr.isDraft || MergeMethod.supported(by: provider.kind).isEmpty)
                            .help(pr.isDraft ? "Mark the pull request ready for review first" : "Merge on \(provider.kind.displayName)")
                    }
                }
                Button("Compare with an earlier version…", systemImage: "arrow.left.arrow.right") { model.showPullRequestRangeDiff(head: pr.headRef, base: pr.baseRef) }
                    .help("Range-diff: what changed in each commit since you last fetched this branch")
                if let d = dive {
                    HStack(alignment: .top, spacing: 12) {
                        RiskGauge(risk: d.risk).frame(width: 150)
                        Card { VStack(alignment: .leading, spacing: 6) { Text("Why").font(.subheadline.weight(.semibold))
                            ForEach(d.risk.reasons.isEmpty ? ["Nothing notable"] : d.risk.reasons, id: \.self) { Label($0, systemImage: "circle.fill").font(.caption).labelStyle(BulletStyle()) } } }
                    }
                    Card {
                        VStack(alignment: .leading, spacing: 8) {
                            Label("Security scan", systemImage: "lock.shield").font(.headline)
                            if d.findings.isEmpty { Label("No findings in added lines", systemImage: "checkmark.seal.fill").foregroundStyle(.green) }
                            ForEach(d.findings.prefix(40)) { FindingRow(f: $0) }
                        }
                    }
                    if !d.checks.isEmpty {
                        Card { VStack(alignment: .leading, spacing: 6) { Label("Checks", systemImage: "checklist").font(.headline)
                            ForEach(d.checks, id: \.name) { c in HStack { Image(systemName: icon(c)).foregroundStyle(tint(c)); Text(c.name); Spacer(); Text(c.conclusion ?? c.status).font(.caption).foregroundStyle(.secondary) } } } }
                    }
                    Card {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack { Label("Agent review", systemImage: "sparkles").font(.headline); Spacer()
                                if !review.isEmpty && !reviewing { Button(posted ? "Posted ✓" : "Post as comment") { post() }.disabled(posted) }
                                Button { run(d) } label: { Text(reviewing ? "Reviewing…" : review.isEmpty ? "Run review" : "Re-run") }.buttonStyle(.borderedProminent).tint(Theme.accent).disabled(reviewing || model.agent == nil) }
                            if model.agent == nil { Text("Install Claude Code or add an API key in Settings → Agents.").font(.caption).foregroundStyle(.secondary) }
                            if reviewing { ProgressView().controlSize(.small) }
                            if !review.isEmpty { Text(LocalizedStringKey(review)).textSelection(.enabled) }
                        }
                    }
                    ReviewVerdictCard(pr: pr, provider: provider)
                    PRFilesReview(pr: pr, provider: provider, files: d.files)
                } else { ProgressView("Analysing…") }
            }.padding(18)
        }
        .task {
            async let files = try? provider.files(repo: pr.repo, number: pr.number)
            async let checks = try? provider.checks(repo: pr.repo, sha: pr.headSHA)
            dive = PRAnalyzer.analyze(pr: pr, files: await files ?? [], checks: await checks ?? [])
        }
    }
    func icon(_ c: CheckRun) -> String { c.conclusion == "success" ? "checkmark.circle.fill" : c.conclusion == nil ? "clock" : "xmark.circle.fill" }
    func tint(_ c: CheckRun) -> Color { c.conclusion == "success" ? .green : c.conclusion == nil ? .yellow : .red }
    func run(_ d: PRDeepDive) {
        guard let agent = model.agent, let repo = model.current else { return }
        reviewing = true; review = ""; posted = false
        Task { defer { reviewing = false }
            do { review = try await agent.complete(AgentTask(prompt: PRAnalyzer.reviewPrompt(d), workingDirectory: repo.url, maxTurns: 8)).text } catch { review = "Review failed: \(error.localizedDescription)" } }
    }
    func merge() {
        merging = true
        Task { defer { merging = false }
            do { try await provider.merge(repo: pr.repo, number: pr.number, method: method.rawValue); merged = true; model.offerCleanupAfterMerge(headRef: pr.headRef) } catch { model.report(error) } }
    }
    func post() { Task { do { try await provider.comment(repo: pr.repo, number: pr.number, body: review + "\n\n---\n_Reviewed with Committo_"); posted = true } catch { model.report(error) } } }
}

struct BulletStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View { HStack(alignment: .top, spacing: 6) { configuration.icon.font(.system(size: 4)).padding(.top, 5); configuration.title } }
}

struct RiskGauge: View {
    let risk: PRRisk
    var color: Color { risk.score >= 60 ? .red : risk.score >= 30 ? .orange : .green }
    var body: some View {
        Card { VStack {
            ZStack {
                Circle().trim(from: 0, to: 0.75).stroke(.quaternary, style: StrokeStyle(lineWidth: 10, lineCap: .round)).rotationEffect(.degrees(135))
                Circle().trim(from: 0, to: 0.75 * CGFloat(risk.score) / 100).stroke(color, style: StrokeStyle(lineWidth: 10, lineCap: .round)).rotationEffect(.degrees(135))
                VStack(spacing: 0) { Text("\(risk.score)").font(.system(size: 28, weight: .bold, design: .rounded)); Text(risk.level + " risk").font(.caption).foregroundStyle(.secondary) }
            }.frame(width: 110, height: 110)
        }.frame(maxWidth: .infinity) }
    }
}

struct FindingRow: View {
    let f: Finding
    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Chip(text: f.severity.label, tint: Theme.color(f.severity)).frame(width: 62, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(f.title).font(.system(size: 13, weight: .medium))
                Text("\(f.file):\(f.line)").font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                if !f.snippet.isEmpty { Text(f.snippet).font(.system(size: 11, design: .monospaced)).foregroundStyle(.tertiary).lineLimit(1) }
                Text(f.advice).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
