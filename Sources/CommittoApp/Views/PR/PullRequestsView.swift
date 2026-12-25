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
    @State private var newHead: String?
    @State private var mode: PRIssueMode = .pulls
    @State private var host: String?
    @State private var offline = false

    var body: some View {
        Group {
            if mode == .issues, let provider, let slug, provider.capabilities.contains(.issues) {
                IssuesView(provider: provider, slug: slug, mode: $mode)
            } else { pullRequests }
        }
        .onChange(of: model.requestedPullMode, initial: true) { _, new in
            if let new { mode = new; model.requestedPullMode = nil }
        }
        .onChange(of: model.requestedPRHead, initial: true) { _, new in
            if new != nil { mode = .pulls; openRequestedPR() }
        }
    }

    var pullRequests: some View {
        ListDetailSplit(key: "pulls", listMin: 300, listIdeal: 360, listMax: 520) {
            VStack(spacing: 0) {
                ColumnHeader(title: "Pull Requests", subtitle: slug.map { "\($0) · \(prs.count) open" }, symbol: Pane.pulls.symbol) {
                    if loading { ProgressView().controlSize(.small) }
                    if provider?.capabilities.contains(.issues) == true { PRIssueModePicker(mode: $mode) }
                    if provider?.capabilities.contains(.createPullRequest) == true { IconButton(symbol: "plus", help: "New pull request") { newHead = nil; creating = true } }
                    IconButton(symbol: "arrow.clockwise", help: "Reload") { Task { await load() } }
                }
                if offline { Label("Offline: showing the last synced list", systemImage: "wifi.slash").font(.caption).foregroundStyle(.secondary).padding(.vertical, 4) }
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
                if let pr = selected, let provider, let host { PRDeepDiveView(pr: pr, provider: provider, host: host).id(pr.id) }
                else { EmptyState(symbol: "arrow.triangle.pull", title: "Deep dive", message: "Select a PR for risk scoring, a security scan and an agent review.") }
            }
        }
        .task(id: model.current?.id) { await load() }
        .sheet(isPresented: $creating) {
            if let provider, let slug {
                NewPullRequestSheet(provider: provider, slug: slug, initialHead: newHead) { pr in
                    prs.insert(pr, at: 0); selected = pr
                    NSWorkspace.shared.open(URL(string: pr.url)!)
                }
            }
        }
    }

    /// "Create pull request" on a branch: opens the sheet once the provider is known.
    func openRequestedPR() {
        guard let head = model.requestedPRHead, let provider, slug != nil else { return }
        model.requestedPRHead = nil
        guard provider.capabilities.contains(.createPullRequest) else { return }
        newHead = head; creating = true
    }

    func load() async {
        // Without a usable account the empty state says why; don't keep the request for later.
        defer { if provider == nil { model.requestedPRHead = nil } else { openRequestedPR() } }
        guard let repo = model.current, let remote = await repo.remoteURL() else { message = "This repo has no remote."; return }
        guard let (kind, host, path) = Self.parse(remote) else { message = "Unrecognised remote: \(remote)"; return }
        guard let acct = model.accounts.first(where: { $0.provider == kind && $0.host == host }) else { message = "Add a \(kind.displayName) account in Settings → Accounts (OAuth, token, or gh CLI)."; return }
        guard let token = await AccountStore.shared.resolveToken(for: acct), let p = Providers.make(for: acct, token: token) else { message = "\(kind.displayName) pull requests aren't supported yet; auth and clone still work."; return }
        message = nil; slug = path; self.host = host; provider = p; loading = true
        defer { loading = false }
        let cache = PullRequestCache()
        do {
            prs = try await p.pullRequests(repo: path, state: "open"); offline = false
            cache.save(prs, host: host, slug: path)
        } catch {
            // Only a connection failure falls back to the cache; a refused token or a missing repository is reported.
            let cached = error is URLError ? cache.pullRequests(host: host, slug: path) : []
            offline = !cached.isEmpty
            if offline { prs = cached } else { model.report(error) }
        }
    }

    static func parse(_ remote: String) -> (ProviderKind, String, String)? {
        var host = "", path = ""
        if remote.hasPrefix("git@") { let r = remote.dropFirst(4).split(separator: ":", maxSplits: 1); guard r.count == 2 else { return nil }; host = String(r[0]); path = String(r[1]) }
        else if let u = URL(string: remote), let h = u.host { host = u.scheme?.hasPrefix("http") == true ? u.port.map { "\(h):\($0)" } ?? h : h; path = String(u.path.dropFirst()) } else { return nil }
        path = path.replacingOccurrences(of: ".git", with: "")
        let kind: ProviderKind = host.contains("github") ? .github : host.contains("gitlab") ? .gitlab : host.contains("bitbucket") ? .bitbucket : host.contains("azure") || host.contains("visualstudio") ? .azureDevOps : .gitea
        return (kind, host, path)
    }
}

struct PRDeepDiveView: View {
    @Environment(AppModel.self) var model
    let pr: PullRequest, provider: HostingProvider, host: String
    @State private var checkout: PullRequestCheckout?
    @State private var checkingOut = false
    @State private var dive: PRDeepDive?
    @State private var review = ""
    @State private var reviewing = false
    @State private var posted = false
    @State private var cageInstalled = false
    @State private var cage: SecurityCageResult?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(pr.title).font(.title2.bold())
                    Text("#\(pr.number) · \(pr.headRef) → \(pr.baseRef) · @\(pr.author)").foregroundStyle(.secondary)
                }
                if let u = URL(string: pr.url) { Link(destination: u) { Label("Open on \(provider.kind.displayName)", systemImage: "arrow.up.forward.square") }.font(.callout) }
                if provider.capabilities.contains(.editPullRequest) && provider.capabilities.contains(.issues) && pr.state == "open" { LinkIssueButton(pr: pr, provider: provider) }
                HStack {
                    Button(checkingOut ? "Checking out…" : "Check out", systemImage: "arrow.down.to.line") { checkOut() }
                        .disabled(checkingOut)
                        .help("Put this pull request on branch pr/\(pr.number) in its own folder next to the repository. Works offline once synced.")
                    if let c = checkout {
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([c.path]) }
                        Text(c.outcome == .keptLocalWork ? "\(c.branch) has your own work, so it was not moved." : "\(c.branch) is ready.").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Button("Compare with an earlier version…", systemImage: "arrow.left.arrow.right") { model.showPullRequestRangeDiff(head: pr.headRef, base: pr.baseRef) }
                    .help("Range-diff: what changed in each commit since you last fetched this branch")
                if let d = dive {
                    ReadyToMergeCard(pr: pr, provider: provider, dive: d, review: review, cageInstalled: cageInstalled, cage: cage)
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
                    SecurityCageCard(pr: pr, provider: provider, changed: d.files.filter { $0.status != "removed" }.map(\.filename),
                                     installed: $cageInstalled, result: $cage)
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
            let cache = PullRequestCache(), repo = model.current
            async let fetched = try? provider.files(repo: pr.repo, number: pr.number)
            async let checks = try? provider.checks(repo: pr.repo, sha: pr.headSHA)
            var files = await fetched
            if let files { cache.save(files, number: pr.number, host: host, slug: pr.repo) }
            else {
                files = cache.files(number: pr.number, host: host, slug: pr.repo)
                if files == nil { files = try? await repo?.pullRequestFiles(pr) }
            }
            dive = PRAnalyzer.analyze(pr: pr, files: files ?? [], checks: await checks ?? [])
            // Keep the commits for offline use; a failure only means this one isn't available offline.
            try? await repo?.syncPullRequest(pr, kind: provider.kind)
        }
    }
    func checkOut() {
        guard let repo = model.current else { return }
        checkingOut = true
        Task {
            defer { checkingOut = false }
            // Offline the sync fails and the last synced copy is used.
            var syncError: Error?
            do { try await repo.syncPullRequest(pr, kind: provider.kind) } catch { syncError = error }
            do { checkout = try await repo.checkOutPullRequest(pr.number) }
            catch { model.report(syncError ?? error) }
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
