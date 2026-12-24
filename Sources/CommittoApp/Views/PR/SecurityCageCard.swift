import SwiftUI
import CommittoCore

/// The PR scan card (SPEC §7.10): scans on its own when SecurityCage is installed, otherwise offers to enable it.
struct SecurityCageCard: View {
    @Environment(AppModel.self) var model
    let pr: PullRequest, provider: HostingProvider, changed: [String]
    /// Read by the merge gate.
    @Binding var installed: Bool
    @Binding var result: SecurityCageResult?

    @State private var status: SecurityCageStatus?
    @State private var progress: String?
    @State private var failure: String?

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("SecurityCage", systemImage: "shield.lefthalf.filled").font(.headline)
                    Spacer()
                    if let pin = status?.pin { Text(pin.label).font(.caption2.monospaced()).foregroundStyle(.secondary) }
                    if progress != nil { ProgressView().controlSize(.small) }
                    else if installed { Button("Scan again") { Task { await scan() } } }
                }
                if let progress { Text(progress).font(.caption).foregroundStyle(.secondary) }
                if let failure { Label(failure, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange) }
                if let status, status.pin == nil {
                    Text("Scan pull requests for unguarded endpoints and risky agent changes. The code is read, never run.").font(.caption).foregroundStyle(.secondary)
                    if let problem = status.problem { Text("\(problem) to enable it.").font(.caption).foregroundStyle(.orange) }
                    else { Button("Enable SecurityCage") { enable() }.disabled(progress != nil).help("Downloads it from GitHub, pinned to a commit, and self-tests it") }
                }
                if let r = result {
                    if r.findings.isEmpty { Label("No items · \(r.surfaces) entry point(s) checked", systemImage: "checkmark.seal.fill").foregroundStyle(.green) }
                    ForEach(r.findings.prefix(10)) { f in
                        VStack(alignment: .leading, spacing: 4) {
                            FindingRow(f: f)
                            HStack {
                                if let c = f.certainty { Chip(text: c) }
                                if let fix = f.fixPrompt { Button("Copy fix prompt") { model.copyToPasteboard(fix) }.buttonStyle(.link).font(.caption) }
                            }
                        }
                    }
                    if r.findings.count > 10 { Text("\(r.findings.count - 10) more in the report.").font(.caption).foregroundStyle(.secondary) }
                    ForEach(r.notes, id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary) }
                }
            }
        }
        .task {
            let st = await SecurityCageManager().status()
            status = st; installed = st.pin != nil
            if installed, result == nil { await scan() }
        }
    }

    func enable() {
        progress = "Starting…"; failure = nil
        Task {
            do {
                _ = try await SecurityCageManager().install { step in Task { @MainActor in if progress != nil { progress = step } } }
                status = await SecurityCageManager().status(); installed = status?.pin != nil
                progress = nil
                await scan()
            } catch { progress = nil; failure = error.localizedDescription }
        }
    }

    func scan() async {
        guard let repo = model.current else { return }
        progress = "Scanning the pull request…"; failure = nil
        defer { progress = nil }
        do { result = try await SecurityCageManager().scanPullRequest(in: repo, number: pr.number, headRef: pr.headRef, sha: pr.headSHA, kind: provider.kind, changed: changed) }
        catch is CancellationError {} catch { result = nil; failure = error.localizedDescription }
    }
}
