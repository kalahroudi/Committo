import SwiftUI
import CommittoCore

struct SecurityView: View {
    @Environment(AppModel.self) var model
    @State private var findings: [Finding] = []
    @State private var scanning = false
    @State private var scanned = false

    @State private var selected: Finding.ID?
    @State private var note: String?
    @State private var job: Task<Void, Never>?
    var shown: Finding? { findings.first { $0.id == selected } }

    var body: some View {
        ListDetailSplit(key: "security", listMin: 320, listIdeal: 400, listMax: 580) {
            VStack(spacing: 0) {
                ColumnHeader(title: "Security", subtitle: scanning || !scanned ? "Scanning…" : note ?? "\(findings.count) finding\(findings.count == 1 ? "" : "s") in uncommitted changes", symbol: Pane.security.symbol) {
                    if scanning { ProgressView().controlSize(.small) }
                    IconButton(symbol: "eraser", help: "Remove a file or secret from all history…") { model.scrubRequest = ScrubRequest() }
                    IconButton(symbol: "doc.text.magnifyingglass", help: "Scan all files for secrets (not history)") { model.secretScanRequested = true }.disabled(scanning)
                    IconButton(symbol: "arrow.clockwise", help: "Scan uncommitted changes again") { start(all: false) }.disabled(scanning)
                }
                if !findings.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(Severity.allCases.reversed(), id: \.self) { s in
                            let n = findings.filter { $0.severity == s }.count
                            if n > 0 { Chip(text: "\(s.label) \(n)", tint: Theme.color(s)) }
                        }
                        Spacer()
                    }.padding(.horizontal, 12).padding(.vertical, 8)
                    Divider()
                }
                List(findings, selection: $selected) { f in
                    HStack(alignment: .top, spacing: 8) {
                        Circle().fill(Theme.color(f.severity)).frame(width: 8, height: 8).padding(.top, 5)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(f.title).font(.system(size: 13, weight: .medium)).lineLimit(1)
                            Text("\(f.file):\(f.line)").font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                        }
                    }.padding(.vertical, 2).tag(f.id)
                }
                .listStyle(.inset).scrollContentBackground(.hidden)
                .overlay {
                    if scanned && findings.isEmpty {
                        EmptyState(symbol: "checkmark.seal", title: "No findings", message: note == nil ? "Secrets, risky patterns and CI red flags in your uncommitted changes show up here. Runs fully offline." : note?.hasPrefix("Scan failed") == true ? note! : "No secrets in the files of the working tree. History was not read.")
                    }
                }
            }
        } detail: {
            if let f = shown {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        HStack(spacing: 8) {
                            Chip(text: f.severity.label, tint: Theme.color(f.severity))
                            if let c = f.certainty { Chip(text: c, tint: .secondary) }
                            Spacer()
                            Text(f.rule).font(.system(size: 11, design: .monospaced)).foregroundStyle(.tertiary)
                        }
                        Text(f.title).font(.title3.weight(.semibold))
                        Button { model.showFileHistory(f.file) } label: {
                            Label("\(f.file):\(f.line)", systemImage: "doc.text").font(.system(size: 12, design: .monospaced))
                        }.buttonStyle(.link).help("Show file history")
                        if !f.snippet.isEmpty {
                            Text(f.snippet).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                                .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                        Card { Label(f.advice, systemImage: "lightbulb").font(.callout) }
                        Button("Remove \(f.file) from all history…", systemImage: "eraser") { model.scrubRequest = ScrubRequest(paths: f.file) }
                            .help("Rewrites history so this file was never committed (a backup is saved first)")
                        if let prompt = f.fixPrompt {
                            Button("Copy fix prompt for an agent", systemImage: "doc.on.doc") { model.copyToPasteboard(prompt) }
                        }
                    }.padding(18)
                }
            } else {
                EmptyState(symbol: "lock.shield", title: findings.isEmpty ? "Nothing to review" : "Select a finding", message: "Its location, the matching code and how to fix it show here.")
            }
        }
        .onAppear { start(all: model.secretScanRequested) }
        .onChange(of: model.secretScanRequested) { _, wanted in if wanted { start(all: true) } }
        .onDisappear { job?.cancel() }
    }

    /// One scan at a time: a new one cancels the last.
    func start(all: Bool) {
        model.secretScanRequested = false
        job?.cancel()
        job = Task { if all { await scanAll() } else { await scan() } }
    }

    func scan() async {
        guard let r = model.current else { return }
        scanning = true; note = nil
        let found = (try? await SecurityScanner().scanWorkingTree(r)) ?? []
        guard !Task.isCancelled else { return }
        findings = found
        scanning = false; scanned = true
    }

    func scanAll() async {
        guard let r = model.current else { return }
        scanning = true; findings = []; note = nil
        do {
            let result = try await SecurityScanner().scanTree(r)
            guard !Task.isCancelled else { return }
            findings = result.findings
            let shown = result.total > result.findings.count ? "first \(result.findings.count) of \(result.total)" : "\(result.total)"
            note = "\(shown) secret finding\(result.total == 1 ? "" : "s") in \(result.files) files" + (result.skipped > 0 ? ", \(result.skipped) skipped" : "")
        } catch {
            guard !Task.isCancelled else { return }
            note = "Scan failed: \(error.localizedDescription)"
        }
        scanning = false; scanned = true
    }
}
