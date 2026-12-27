import SwiftUI
import CommittoCore

/// "Live now" in the popover: CI on every runner, then the agents at work (SPEC §7.9).
struct LiveNowCard: View {
    @Environment(AppModel.self) var model
    let runs: [CIActivity]
    let agents: [AgentWorkItem]

    var body: some View {
        Card(padding: 10) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    if CISummary(runs).isBusy || !agents.isEmpty { PulseDot() }
                    Text("Live now").font(.system(size: 11, weight: .semibold))
                    Spacer()
                    Text(CISummary(runs).text).font(.caption).foregroundStyle(CISummary(runs).failed > 0 ? .red : .secondary)
                }
                ForEach(runs.prefix(5)) { run in
                    Button { model.show(run); model.closePopover?() } label: {
                        HStack(spacing: 7) {
                            CIStateIcon(state: run.state)
                            Text(run.repoName).fontWeight(.semibold).lineLimit(1)
                            Text([run.ref, run.title].filter { !$0.isEmpty }.joined(separator: " · ")).foregroundStyle(.secondary).lineLimit(1)
                            Spacer(minLength: 4)
                            Text(run.runner).font(.system(size: 10)).foregroundStyle(.secondary).padding(.horizontal, 6).padding(.vertical, 1).background(.quaternary.opacity(0.6), in: Capsule()).fixedSize()
                            CITime(run: run)
                        }.font(.system(size: 12)).contentShape(Rectangle())
                    }.buttonStyle(.plain).help("Open this run on the CI screen")
                }
                if runs.count > 5 { Text("\(runs.count - 5) more on the CI screen").font(.caption).foregroundStyle(.tertiary) }
                ForEach(agents.prefix(3)) { item in
                    Button { model.pane = .lens; model.openMainWindow?(); model.closePopover?() } label: {
                        HStack(spacing: 7) {
                            Image(systemName: item.agent.symbol).frame(width: 14).foregroundStyle(Theme.accent)
                            Text(item.branch).fontWeight(.semibold).lineLimit(1)
                            Text("agent working").foregroundStyle(.secondary).fixedSize()
                            Spacer(minLength: 4)
                            Text("+\(item.additions)").foregroundStyle(.green).monospaced()
                            Text("−\(item.deletions)").foregroundStyle(.red).monospaced()
                        }.font(.system(size: 12)).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            }
        }
    }
}

/// Elapsed time of a run this app launched; age of a hosted one.
struct CITime: View {
    let run: CIActivity
    var body: some View {
        Group {
            if run.state == .running && run.hostedRunID == nil { Text(run.date, style: .timer) }
            else { Text(run.date.relative) }
        }.font(.system(size: 10).monospacedDigit()).foregroundStyle(.tertiary).fixedSize()
    }
}

/// The sidebar's foot in every window: what is running or failing, anywhere. Hidden while all is quiet.
struct CIFooter: View {
    @Environment(AppModel.self) var model

    var body: some View {
        let runs = AmbientCI.shared.items
        if let first = runs.first {
            let summary = CISummary(runs)
            VStack(spacing: 0) {
                Divider()
                Button { model.show(first) } label: {
                    HStack(spacing: 7) {
                        CIStateIcon(state: summary.failed > 0 ? .failure : first.state)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("CI: \(summary.text)").font(.system(size: 11, weight: .semibold)).lineLimit(1)
                            Text("\(first.repoName) · \(first.title)").font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }.padding(.horizontal, 12).padding(.vertical, 8).contentShape(Rectangle())
                }.buttonStyle(.plain).help("Open the CI screen")
            }
        }
    }
}

/// Six bars of recent activity (commits, pull requests, issues), tallest = this repository's busiest.
struct Sparkline: View {
    let values: [Int]
    var body: some View {
        let top = CGFloat(max(values.max() ?? 0, 1))
        HStack(alignment: .bottom, spacing: 2) {
            ForEach(Array(values.enumerated()), id: \.offset) { _, v in
                RoundedRectangle(cornerRadius: 1).fill(v == 0 ? Color.secondary.opacity(0.3) : Theme.accent.opacity(0.75))
                    .frame(width: 3, height: max(2, 14 * CGFloat(v) / top))
            }
        }
        .frame(height: 14, alignment: .bottom)
        .help("\(values.reduce(0, +)) commits, pull request and issue updates in 30 days")
        .accessibilityLabel("Activity, oldest to newest: \(values.map(String.init).joined(separator: ", "))")
    }
}
