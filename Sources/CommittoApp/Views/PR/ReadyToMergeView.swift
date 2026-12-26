import SwiftUI
import CommittoCore

/// "Ready to merge?" (SPEC §7.2): requirements, Committo's gates, and the merge control with ruleset locks.
struct ReadyToMergeCard: View {
    @Environment(AppModel.self) var model
    let pr: PullRequest, provider: HostingProvider, dive: PRDeepDive
    let review: String
    var cageInstalled = false
    var cage: SecurityCageResult?

    @State private var context: MergeContext?
    @State private var method: MergeMethod?
    @State private var habit: MergeMethod?
    @State private var auto = false
    @State private var merging = false
    @State private var done: String?

    @State private var ciPassed: Bool?
    @State private var ciLog = ""
    @State private var ciTask: Task<Void, Never>?
    @State private var graph: (method: MergeMethod, preview: IntegrationPreview)?
    @State private var test: AgentTestResult?
    @State private var testStatus = ""
    @State private var testTask: Task<Void, Never>?
    @State private var testsAdded = false
    @State private var confirming: Gate?

    enum Gate: Identifiable { case ci, agentTest; var id: Self { self } }

    var readiness: MergeReadiness? {
        context.map { MergeReadiness.evaluate(isDraft: pr.isDraft, checks: dive.checks, context: $0, findings: dive.findings,
                                              local: .init(ciPassed: ciPassed, reviewVerdict: MergeReadiness.reviewVerdict(review), testPassed: test?.passed,
                                                           cageInstalled: cageInstalled, cageFindings: cage?.findings)) }
    }

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("Ready to merge?", systemImage: "checkmark.shield").font(.headline)
                    Spacer()
                    if let r = readiness { Chip(text: r.headline, tint: !r.blockers.isEmpty ? .red : r.warnings.isEmpty ? .green : .orange) }
                    else { ProgressView().controlSize(.small) }
                }
                ForEach(readiness?.items ?? []) { row($0) }
                if let test { testResult(test) }
                if !ciLog.isEmpty { DisclosureGroup("Local CI log") { Text(ciLog).font(.system(size: 11, design: .monospaced)).textSelection(.enabled) } }
                if pr.state == "open", provider.capabilities.contains(.merge), let context { mergeControls(context) }
            }
        }
        .task { await load() }
        .task(id: method) { await loadGraph() }
        .onDisappear {
            ciTask?.cancel(); testTask?.cancel()
            if let test, !testsAdded { discard(test) }
        }
        .confirmationDialog("Run this pull request's code on this Mac?", isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }), presenting: confirming) { gate in
            Button("Run") { gate == .ci ? runCI() : runAgentTest() }
        } message: { gate in
            Text(gate == .ci ? "Its workflows run with act in Docker, in a throwaway checkout."
                 : "The agent builds and runs it with your user's permissions, in a throwaway checkout. Only do this for code you would run yourself.")
        }
    }

    func row(_ i: MergeReadiness.Item) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol(i.state)).foregroundStyle(tint(i.state))
            Text(i.title).fontWeight(.medium)
            if i.required { Chip(text: "Required") }
            Text(i.detail).font(.caption).foregroundStyle(.secondary)
            Spacer()
            if i.gate == .localCI {
                if ciTask != nil { ProgressView().controlSize(.small); Button("Stop") { ciTask?.cancel() } }
                else { Button(ciPassed == nil ? "Run" : "Re-run") { confirming = .ci }.disabled(!ActRunner.isInstalled).help(ActRunner.isInstalled ? "Run this PR's workflows with act" : "Install act to run CI here") }
            }
            if i.gate == .agentTest {
                if testTask != nil { ProgressView().controlSize(.small); Text(testStatus).font(.caption2).lineLimit(1).frame(maxWidth: 160); Button("Stop") { testTask?.cancel() } }
                else if test == nil { Button("Run") { confirming = .agentTest }.disabled(model.agent == nil).help(model.agent == nil ? "Set up an agent in Settings → Agents" : "The agent writes and runs tests for this change") }
            }
        }
    }

    @ViewBuilder func testResult(_ t: AgentTestResult) -> some View {
        DisclosureGroup("Agent test report\(t.files.isEmpty ? "" : " · \(t.files.count) file\(t.files.count == 1 ? "" : "s")")") {
            VStack(alignment: .leading, spacing: 6) {
                Text(LocalizedStringKey(t.report)).textSelection(.enabled)
                ForEach(t.files, id: \.self) { Text($0).font(.system(size: 11, design: .monospaced)) }
                if !t.diff.isEmpty { DisclosureGroup("Diff") { Text(t.diff).font(.system(size: 11, design: .monospaced)).textSelection(.enabled) } }
            }
        }
        HStack {
            if testsAdded { Label("Tests pushed to \(pr.headRef)", systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
            else {
                Button("Add tests to PR") { addTests(t) }.disabled(t.files.isEmpty || merging).help("Commit these files and push them to \(pr.headRef)")
                Button("Discard") { discard(t); test = nil }
            }
        }
    }

    @ViewBuilder func mergeControls(_ c: MergeContext) -> some View {
        Divider()
        let supported = MergeMethod.supported(by: provider.kind)
        ForEach(Array(supported.enumerated()), id: \.element) { index, m in
            let lock = c.rules.locks[m]
            Button { method = m } label: {
                HStack {
                    Image(systemName: lock != nil ? "lock.fill" : method == m ? "largecircle.fill.circle" : "circle")
                    Text(m.label)
                    if habit == m { Chip(text: "Usual here") }
                    if let lock { Text(lock).font(.caption).foregroundStyle(.secondary) }
                }.contentShape(Rectangle())
            }
            .buttonStyle(.plain).disabled(lock != nil)
            .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: [.option])
        }
        ForEach(c.rules.notes, id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary) }
        if let p = graph, p.method == method { mergeGraph(p.preview, p.method) }
        HStack {
            Button(done ?? (merging ? "Merging…" : auto ? "Merge when checks pass" : "Merge")) { merge() }
                .buttonStyle(.borderedProminent).tint(Theme.accent)
                .disabled(merging || done != nil || method == nil || pr.isDraft || testsAdded || (!auto && readiness?.blockers.isEmpty == false))
                .help(testsAdded ? "The branch changed; reload the pull request first" : "Merge on \(provider.kind.displayName)")
            if c.rules.autoMergeAllowed { Toggle("Auto-merge when requirements are met", isOn: $auto).toggleStyle(.checkbox) }
        }
    }

    func mergeGraph(_ p: IntegrationPreview, _ m: MergeMethod) -> some View {
        let base = pr.baseRef, head = pr.headRef
        let before = m == .rebase ? GraphSketch.before(p, current: head, source: base) : GraphSketch.before(p, current: base, source: head)
        let after = m == .rebase ? GraphSketch.providerRebase(p, base: base, head: head) : GraphSketch.after(p, current: base, source: head)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading) { Text("Now").font(.caption.weight(.semibold)); ScrollView(.horizontal) { MiniGraph(sketch: before).frame(width: 260, alignment: .leading) } }
                VStack(alignment: .leading) { Text("After").font(.caption.weight(.semibold)); ScrollView(.horizontal) { MiniGraph(sketch: after).frame(width: 260, alignment: .leading) } }
            }
            if !p.conflicts.isEmpty { Label("Conflicts in \(p.conflicts.map(\.path).prefix(3).joined(separator: ", "))", systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange) }
        }
    }

    /// Computed from the local copy; no graph is shown when the commits aren't available.
    func loadGraph() async {
        graph = nil
        guard let method, let repo = model.current else { return }
        if await repo.syncedPullRequestHead(pr.number) == nil { try? await repo.syncPullRequest(pr, kind: provider.kind) }
        if let p = try? await repo.previewPullRequestMerge(pr, method: method), !Task.isCancelled { graph = (method, p) }
    }

    func symbol(_ s: MergeReadiness.State) -> String {
        switch s { case .passed: "checkmark.circle.fill"; case .failed: "xmark.circle.fill"; case .pending: "clock"; case .notRun: "circle.dashed"; case .info: "info.circle" }
    }
    func tint(_ s: MergeReadiness.State) -> Color {
        switch s { case .passed: .green; case .failed: .red; case .pending: .yellow; case .notRun, .info: .secondary }
    }

    func load() async {
        var c = (try? await provider.mergeContext(repo: pr.repo, number: pr.number, base: pr.baseRef))
        if c == nil { var unknown = MergeContext(); unknown.rulesKnown = false; c = unknown }
        habit = await model.current?.mergeHabit(base: pr.baseRef)
        context = c
        method = c?.rules.defaultMethod(on: provider.kind, habit: habit)
    }

    func merge() {
        guard let method else { return }
        merging = true
        let auto = auto
        Task { defer { merging = false }
            do {
                try await provider.merge(repo: pr.repo, number: pr.number, method: method.rawValue, sha: pr.headSHA, whenChecksPass: auto)
                done = auto ? "Auto-merge on ✓" : "Merged ✓"
                if !auto { model.offerCleanupAfterMerge(headRef: pr.headRef) }
            } catch { model.report(error) }
        }
    }

    func runCI() {
        guard let repo = model.current else { return }
        ciPassed = nil; ciLog = ""
        ciTask = Task {
            defer { ciTask = nil }
            do {
                try await repo.fetchPullRequestHead(number: pr.number, headRef: pr.headRef, sha: pr.headSHA, kind: provider.kind)
                let dir = try await repo.scratchWorktree(at: pr.headSHA)
                var lines: [String] = []
                do {
                    for try await e in ActRunner().run(ActRunner.mapped(CIRunRequest(repoPath: dir.path, event: "pull_request"), macOnHost: false)) {
                        switch e {
                        case .log(let l): lines.append(l); if lines.count > 200 { lines.removeFirst() }
                        case .finished(let ok): if !Task.isCancelled { ciPassed = ok }
                        }
                        ciLog = lines.joined(separator: "\n")
                    }
                } catch { await repo.removeScratchWorktree(dir); throw error }
                await repo.removeScratchWorktree(dir)
            } catch is CancellationError {} catch { model.report(error) }
        }
    }

    func runAgentTest() {
        guard let repo = model.current, let agent = model.agent else { return }
        testStatus = "Starting…"; testsAdded = false
        testTask = Task {
            defer { testTask = nil }
            do {
                try await repo.fetchPullRequestHead(number: pr.number, headRef: pr.headRef, sha: pr.headSHA, kind: provider.kind, base: pr.baseRef)
                let result = try await repo.runAgentTest(agent, prompt: AgentTest.prompt(dive, base: "origin/\(pr.baseRef)"), headSHA: pr.headSHA) { e in
                    if case .toolUse(let name, let summary) = e { Task { @MainActor in testStatus = "\(name) \(summary)" } }
                }
                if Task.isCancelled { await repo.removeScratchWorktree(result.worktree) } else { test = result }
            } catch is CancellationError {} catch { model.report(error) }
        }
    }

    func addTests(_ t: AgentTestResult) {
        guard let repo = model.current else { return }
        Task {
            do { try await repo.addTestsToPullRequest(t, branch: pr.headRef, message: "Add tests for #\(pr.number)"); testsAdded = true }
            catch { model.report(error) }
        }
    }

    func discard(_ t: AgentTestResult) {
        guard let repo = model.current else { return }
        Task { await repo.removeScratchWorktree(t.worktree) }
    }
}
