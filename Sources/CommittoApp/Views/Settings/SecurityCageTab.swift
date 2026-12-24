import SwiftUI
import CommittoCore

/// Enable, update and roll back SecurityCage (SPEC §7.10). Updates are never installed without asking.
struct SecurityCageTab: View {
    @State private var status: SecurityCageStatus?
    @State private var update: SecurityCageUpdate?
    @State private var progress: String?
    @State private var message: String?
    @State private var removing = false

    var body: some View {
        Form {
            if let s = status {
                LabeledContent("Installed", value: s.pin.map { "\($0.label)\(s.healthy ? "" : " (damaged)")" } ?? "Not installed")
                if let p = s.pin { LabeledContent("Source", value: "\(p.repo) @ \(p.shortSHA)") }
                LabeledContent("Node.js", value: s.node.map { "\($0)\(s.nodeOK ? "" : " (22.18+ required)")" } ?? "Not found")
                LabeledContent("npm", value: s.npm ? "Found" : "Not found")
                LabeledContent("Containers (deep proof)", value: s.container ?? "None")
                if let problem = s.problem { Text(problem).foregroundStyle(.orange) }

                if let u = update {
                    Section("Update available: \(u.commitsBehind) commit\(u.commitsBehind == 1 ? "" : "s")") {
                        ForEach(u.headlines, id: \.self) { Text($0).font(.caption) }
                        Button("Update to \(String(u.remote.sha.prefix(7)))") { install(u.remote.sha) }.disabled(progress != nil || !s.canInstall)
                    }
                }
                HStack {
                    if s.pin == nil {
                        Button("Enable SecurityCage") { install(nil) }.disabled(progress != nil || !s.canInstall)
                    } else {
                        Button("Check for updates") { check() }.disabled(progress != nil)
                        Button("Roll back") { rollback() }.disabled(progress != nil).help("Switch to the previously installed version")
                        if !s.healthy { Button("Reinstall") { install(s.pin?.sha) }.disabled(progress != nil) }
                        Button("Remove", role: .destructive) { removing = true }.disabled(progress != nil)
                    }
                    if progress != nil { ProgressView().controlSize(.small) }
                }
                if let progress { Text(progress).font(.caption).foregroundStyle(.secondary) }
                if let message { Text(message).font(.caption).foregroundStyle(.secondary) }
                Text("Enabling downloads SecurityCage from GitHub at one commit, installs without running install scripts, and activates it only after it flags a known-bad sample.")
                    .font(.caption).foregroundStyle(.secondary)
            } else { ProgressView() }
        }
        .formStyle(.grouped)
        .task { await reload(); if status?.pin != nil { check() } }
        .confirmationDialog("Remove SecurityCage?", isPresented: $removing) {
            Button("Remove", role: .destructive) {
                do { try SecurityCageManager().uninstall(); update = nil } catch { message = error.localizedDescription }
                Task { await reload() }
            }
        } message: { Text("Pull requests are no longer scanned with it. You can enable it again.") }
    }

    func reload() async { status = await SecurityCageManager().status() }

    func install(_ sha: String?) {
        progress = "Starting…"; message = nil
        Task {
            do {
                let pin = try await SecurityCageManager().install(sha: sha) { step in Task { @MainActor in if progress != nil { progress = step } } }
                message = "Installed \(pin.label)."; update = nil
            } catch { message = error.localizedDescription }
            progress = nil
            await reload()
        }
    }

    func check() {
        progress = "Checking…"; message = nil
        Task {
            do {
                update = try await SecurityCageManager().checkForUpdate()
                if update == nil { message = "Up to date." }
            } catch { message = error.localizedDescription }
            progress = nil
        }
    }

    func rollback() {
        do { try SecurityCageManager().rollback(); message = "Rolled back."; update = nil } catch { message = error.localizedDescription }
        Task { await reload() }
    }
}
