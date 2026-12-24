import SwiftUI
import CommittoCore

/// GitHub Actions / GitLab CI runs of the current repository (SPEC §7.9).
@MainActor @Observable
final class HostedCIModel {
    private(set) var name: String?
    private var ci: HostedCI?
    private(set) var slug = ""
    var runs: [HostedRun] = []
    var jobs: [HostedJob] = []
    var log: [String] = []
    var runID: String?
    var jobID: String?
    var error: String?
    var busy = false
    /// Bumped after re-run or cancel so polling starts again at its shortest interval.
    var generation = 0

    var run: HostedRun? { runs.first { $0.id == runID } }
    var job: HostedJob? { jobs.first { $0.id == jobID } }
    var hasLiveLog: Bool { ci?.hasLiveLog ?? false }

    func resolve(_ repo: GitRepository) async {
        let found = await RemoteContext.resolve(repo)
        ci = found?.provider as? HostedCI; slug = found?.slug ?? ""; name = ci?.ciName
        runs = []; jobs = []; log = []; runID = nil; jobID = nil; error = nil
    }

    /// Polls until the view's task is cancelled, slower while nothing changes.
    func poll() async {
        var backoff = PollBackoff()
        while !Task.isCancelled {
            let changed = await refresh()
            try? await Task.sleep(for: .seconds(backoff.next(changed: changed)))
        }
    }

    private func refresh() async -> Bool {
        guard let ci else { return false }
        let before = (runs, jobs, log)
        do {
            let fresh = try await ci.runs(repo: slug, branch: nil, limit: 30)
            guard !Task.isCancelled else { return false }
            runs = fresh
            if runID == nil || run == nil { runID = runs.first?.id }
            if let id = runID {
                let fresh = try await ci.jobs(repo: slug, runID: id)
                guard !Task.isCancelled, id == runID else { return false }
                jobs = fresh
                if job == nil { jobID = (jobs.first { $0.state == .failure || $0.state == .running } ?? jobs.first)?.id; log = [] }
                await loadLog()
            }
            error = nil
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
            return false
        }
        return before != (runs, jobs, log)
    }

    private func loadLog() async {
        guard let ci, let job, ci.hasLiveLog ? job.state != .queued : !job.state.isActive else { log = []; return }
        // A finished job's log no longer changes.
        if !log.isEmpty && !job.state.isActive { return }
        guard let raw = try? await ci.jobLog(repo: slug, jobID: job.id), job.id == jobID else { return }
        log = CILog.tail(raw)
    }

    func select(run id: String?) { guard id != runID else { return }; runID = id; jobID = nil; jobs = []; log = []; generation += 1 }
    func select(job id: String) { jobID = id; log = []; Task { await loadLog() } }

    func rerun(failedOnly: Bool) { act { try await $0.rerun(repo: $1, runID: $2, failedOnly: failedOnly) } }
    func cancel() { act { try await $0.cancel(repo: $1, runID: $2) } }
    private func act(_ work: @escaping @Sendable (HostedCI, String, String) async throws -> Void) {
        guard let ci, let id = runID, !busy else { return }
        busy = true
        Task {
            do { try await work(ci, slug, id); error = nil; log = []; generation += 1 } catch { self.error = error.localizedDescription }
            busy = false
        }
    }
}

struct HostedCIView<Runners: View>: View {
    let hosted: HostedCIModel
    @ViewBuilder var picker: Runners

    var body: some View {
        ListDetailSplit(key: "ci", listMin: 360, listIdeal: 440, listMax: 620) {
            VStack(spacing: 0) {
                ColumnHeader(title: "CI Runners", subtitle: "\(hosted.runs.count) run\(hosted.runs.count == 1 ? "" : "s")", symbol: Pane.ci.symbol) { picker }
                if let error = hosted.error { Label(error, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange).padding(8) }
                List(hosted.runs, selection: Binding(get: { hosted.runID }, set: { hosted.select(run: $0) })) { r in
                    HStack(spacing: 8) {
                        CIStateIcon(state: r.state)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(r.name).fontWeight(.medium).lineLimit(1)
                            Text("\(r.ref) · \(r.sha.prefix(7)) · \(r.updatedAt.relative)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            if !r.title.isEmpty { Text(r.title).font(.caption).foregroundStyle(.tertiary).lineLimit(1) }
                        }
                    }.tag(r.id).padding(.vertical, 2)
                }.listStyle(.inset).scrollContentBackground(.hidden)
            }
        } detail: {
            VStack(spacing: 0) {
                if let run = hosted.run {
                    HStack {
                        CIStateIcon(state: run.state)
                        Text(run.name).font(.headline).lineLimit(1)
                        Spacer()
                        if run.state.isActive {
                            Button("Cancel", systemImage: "stop.fill") { hosted.cancel() }
                        } else {
                            if run.state == .failure { Button("Re-run failed", systemImage: "arrow.clockwise") { hosted.rerun(failedOnly: true) } }
                            Button("Re-run", systemImage: "arrow.clockwise") { hosted.rerun(failedOnly: false) }
                        }
                        if let url = URL(string: run.url) { Link(destination: url) { Image(systemName: "arrow.up.right.square") }.help("Open in the browser") }
                    }.disabled(hosted.busy).padding(12)
                    Divider()
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(hosted.jobs) { job in
                                Button { hosted.select(job: job.id) } label: {
                                    HStack { CIStateIcon(state: job.state); Text(job.name); Spacer(); if let r = job.runner { Text(r).font(.caption).foregroundStyle(.secondary) } }
                                        .padding(6).background(job.id == hosted.jobID ? Theme.accent.opacity(0.15) : .clear, in: RoundedRectangle(cornerRadius: 6))
                                        .contentShape(Rectangle())
                                }.buttonStyle(.plain)
                                if job.id == hosted.jobID {
                                    ForEach(Array(job.steps.enumerated()), id: \.offset) { _, step in
                                        HStack { CIStateIcon(state: step.state); Text(step.name) }.font(.caption).padding(.leading, 24)
                                    }
                                }
                            }
                        }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(maxHeight: 260)
                    Divider()
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 1) {
                                if hosted.log.isEmpty {
                                    Text(hosted.job?.state.isActive == true && !hosted.hasLiveLog ? "GitHub provides the log when the job ends." : "No log.")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                ForEach(Array(hosted.log.enumerated()), id: \.offset) { i, line in
                                    Text(line).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).id(i)
                                }
                            }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
                        }.onChange(of: hosted.log) { _, log in proxy.scrollTo(log.count - 1, anchor: .bottom) }
                    }.background(Color.black.opacity(0.25))
                } else {
                    EmptyState(symbol: "gearshape.2", title: "No runs", message: "Nothing has run on \(hosted.name ?? "the provider") for this repository yet.")
                }
            }
        }
        .task(id: "\(hosted.slug)|\(hosted.name ?? "")|\(hosted.generation)") { await hosted.poll() }
    }
}

struct CIStateIcon: View {
    let state: CIState
    var body: some View {
        Image(systemName: symbol).foregroundStyle(tint).accessibilityLabel(state.rawValue).help(state.rawValue)
    }
    var symbol: String {
        switch state {
        case .queued: "clock"
        case .running: "arrow.triangle.2.circlepath"
        case .success: "checkmark.circle.fill"
        case .failure: "xmark.octagon.fill"
        case .cancelled: "slash.circle"
        case .skipped: "minus.circle"
        }
    }
    var tint: Color {
        switch state {
        case .success: .green
        case .failure: .red
        case .running: .orange
        default: .secondary
        }
    }
}
