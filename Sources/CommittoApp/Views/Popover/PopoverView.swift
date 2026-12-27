import SwiftUI
import CommittoCore

struct PopoverView: View {
    @Environment(AppModel.self) var model
    @State private var query = ""
    private var counters: CounterModel { .shared }

    var ranked: [RepoSummary] { counters.ranked(model.recents) }
    /// Only the most active repositories are asked for counts.
    var mostActive: [RepoSummary] { Array(ranked.prefix(CounterModel.watched)) }

    var filtered: [RepoSummary] {
        query.isEmpty ? ranked : ranked.filter { $0.repo.name.localizedCaseInsensitiveContains(query) || $0.branch.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            UpdateBanner()
            ScrollView {
                VStack(spacing: 14) {
                    quickActions
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("MOST ACTIVE")
                            Spacer()
                            let shown = mostActive.compactMap { counters.counts[$0.repo.url.path] }
                            if !shown.isEmpty {
                                Text("\(shown.reduce(0) { $0 + $1.openPRs }) PRs · \(shown.reduce(0) { $0 + $1.openIssues }) issues")
                            }
                        }.font(.system(size: 10, weight: .semibold)).foregroundStyle(.tertiary).padding(.horizontal, 4)
                        if filtered.isEmpty {
                            Text(query.isEmpty ? "No repositories yet — open or clone one." : "No matches").font(.callout).foregroundStyle(.secondary).padding(.vertical, 20).frame(maxWidth: .infinity)
                        }
                        ForEach(filtered) { r in
                            RepoRow(summary: r, counts: counters.counts[r.repo.url.path], activity: counters.sparkline(r.repo.url.path),
                                    ciFailed: AmbientCI.shared.items(in: r.repo.url.path).contains { $0.state == .failure })
                        }
                    }
                    let runs = AmbientCI.shared.items, live = model.lens.filter(\.isLive)
                    if !runs.isEmpty || !live.isEmpty { LiveNowCard(runs: runs, agents: live) }
                    else if !model.lens.isEmpty { lensStrip }
                }.padding(14)
            }
            footer
        }
        .frame(width: 400, height: 560)
        .background(.ultraThinMaterial)
        .onAppear { Task {
            await counters.loadActivity(model.recents)
            await counters.refresh(mostActive, maxAge: 30)
            await AmbientCI.shared.poll(await AppModel.watchedCIPaths(), eager: true)
        } }
        .task(id: mostActive.map(\.id)) {
            while !Task.isCancelled {
                await counters.refresh(mostActive, maxAge: 300)
                try? await Task.sleep(for: .seconds(300))
            }
        }
    }

    var header: some View {
        HStack(spacing: 10) {
            CommittoLogo().frame(width: 30, height: 30)
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Jump to repo or branch", text: $query).textFieldStyle(.plain)
            }.padding(.horizontal, 10).padding(.vertical, 7).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
            if model.busy { ProgressView().controlSize(.small).help(model.busyLabel) }
        }.padding(14).padding(.bottom, -4)
    }

    var quickActions: some View {
        let items: [(String, String, () -> Void)] = [
            ("Open", "folder", { model.pickFolderAndOpen() }),
            ("Clone", "square.and.arrow.down", { model.openMainWindow?(); model.closePopover?(); model.showClone = true }),
            ("New", "plus.square.on.square", { model.openMainWindow?(); model.closePopover?(); model.showNewRepo = true }),
            ("Fetch all", "arrow.triangle.2.circlepath", { model.fetchAll() }),
            ("Lens", "eye.circle", { model.pane = .lens; model.openMainWindow?(); model.closePopover?() }),
            ("Scan", "lock.shield", { model.pane = .security; model.openMainWindow?(); model.closePopover?() }),
            ("CI", "gearshape.2", { model.pane = .ci; model.openMainWindow?(); model.closePopover?() }),
        ]
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
            ForEach(items, id: \.0) { item in QuickTile(title: item.0, symbol: item.1, running: item.0 == "Fetch all" && model.ops.isRunning("fetch-all"), action: item.2) }
        }
    }

    var lensStrip: some View {
        Card(padding: 10) {
            VStack(alignment: .leading, spacing: 6) {
                HStack { Label("Agent Lens", systemImage: "eye.circle.fill").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.accent); Spacer()
                    Text(model.current?.name ?? "").font(.caption).foregroundStyle(.secondary) }
                ForEach(model.lens.prefix(3)) { item in
                    HStack(spacing: 8) {
                        if item.isLive { PulseDot() } else { Image(systemName: item.agent.symbol).font(.system(size: 10)).foregroundStyle(.secondary).frame(width: 7) }
                        Text(item.branch).font(.system(size: 12, weight: .medium)).lineLimit(1)
                        Spacer()
                        Text("+\(item.additions)").font(.system(size: 10, design: .monospaced)).foregroundStyle(.green)
                        Text("−\(item.deletions)").font(.system(size: 10, design: .monospaced)).foregroundStyle(.red)
                    }
                }
            }
        }.onTapGesture { model.pane = .lens; model.openMainWindow?(); model.closePopover?() }
    }

    var footer: some View {
        HStack {
            Button { model.openMainWindow?(); model.closePopover?() } label: { Label("Open Committo", systemImage: "macwindow") }.buttonStyle(.plain)
            Spacer()
            SettingsLink { Image(systemName: "gearshape").frame(width: 24, height: 24).contentShape(Rectangle()) }.buttonStyle(.plain).help("Settings")
            Button { NSApp.terminate(nil) } label: { Image(systemName: "power").frame(width: 24, height: 24).contentShape(Rectangle()) }.buttonStyle(.plain).help("Quit Committo")
        }.font(.system(size: 12)).foregroundStyle(.secondary).padding(.horizontal, 16).padding(.vertical, 10).background(.bar)
    }

}

struct QuickTile: View {
    let title: String, symbol: String
    var running = false
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: { if !running { action() } }) {
            VStack(spacing: 5) {
                ZStack {
                    if running { ProgressView().controlSize(.small) }
                    else { Image(systemName: symbol).font(.system(size: 17, weight: .medium)).foregroundStyle(hover ? AnyShapeStyle(Theme.gradient) : AnyShapeStyle(.primary)) }
                }.frame(height: 20)
                Text(title).font(.system(size: 11, weight: .medium))
            }.frame(maxWidth: .infinity).padding(.vertical, 11)
            .background(hover ? Theme.accent.opacity(0.14) : Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }.buttonStyle(PressableStyle()).onHover { hover = $0 }.animation(.easeOut(duration: 0.12), value: hover)
    }
}

struct RepoRow: View {
    @Environment(AppModel.self) var model
    let summary: RepoSummary
    var counts: RepoCounts?
    var activity: [Int] = []
    var ciFailed = false
    @State private var hover = false
    var body: some View {
        HStack(spacing: 10) {
            ZStack { Circle().fill(Theme.accent.opacity(0.15)); Text(String(summary.repo.name.prefix(1)).uppercased()).font(.system(size: 12, weight: .bold, design: .rounded)).foregroundStyle(Theme.accent) }.frame(width: 30, height: 30)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) { Text(summary.repo.name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    if summary.dirty > 0 { Chip(text: "\(summary.dirty)", symbol: "pencil", tint: .orange) } }
                HStack(spacing: 6) { Image(systemName: "arrow.triangle.branch").font(.system(size: 9)); Text(summary.branch).lineLimit(1)
                    if let d = summary.lastActivity { Text("· \(d.relative)") } }
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Spacer()
            if hover {
                IconButton(symbol: "terminal", help: "Open in Terminal") { model.openTerminal(summary.repo.url) }
                IconButton(symbol: "chevron.left.forwardslash.chevron.right", help: "Open in editor") { model.openEditor(summary.repo.url) }
                IconButton(symbol: "folder", help: "Reveal in Finder") { model.reveal(summary.repo.url) }
            } else {
                SyncBadge(ahead: summary.ahead, behind: summary.behind)
                if !activity.isEmpty { Sparkline(values: activity) }
                if let c = counts {
                    let failing = c.ciFailing || ciFailed
                    counter(c.openPRs, symbol: "arrow.triangle.pull", tint: failing ? .red : c.awaitingReview > 0 ? Theme.accent : .secondary, mode: .pulls,
                            help: "\(c.openPRs) open pull requests" + (c.awaitingReview > 0 ? ", \(c.awaitingReview) awaiting your review" : "") + (failing ? ", CI failing" : ""))
                    counter(c.openIssues, symbol: "smallcircle.filled.circle", tint: .secondary, mode: .issues, help: "\(c.openIssues) open issues")
                }
            }
        }
        .padding(8).background(hover ? Color.primary.opacity(0.07) : .clear, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .contentShape(Rectangle()).onHover { hover = $0 }
        .onTapGesture { Task { await model.open(summary.repo.url, show: true) } }
    }

    func counter(_ n: Int, symbol: String, tint: Color, mode: PRIssueMode, help: String) -> some View {
        Button {
            model.requestedPullMode = mode; model.pane = .pulls
            Task { await model.open(summary.repo.url, show: true) }
        } label: {
            HStack(spacing: 3) { Image(systemName: symbol); Text("\(n)").monospacedDigit() }
                .font(.system(size: 11, weight: .medium)).foregroundStyle(tint).opacity(n == 0 && tint == .secondary ? 0.4 : 1)
        }.buttonStyle(.plain).help(help)
    }
}
