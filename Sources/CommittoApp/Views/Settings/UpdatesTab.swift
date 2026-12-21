import SwiftUI
import CommittoCore

/// Settings → Updates (mock "Updates and signing"): channel, automatic check and download, install without asking, release notes.
struct UpdatesTab: View {
    @State private var u = UpdateModel.shared

    var body: some View {
        Form {
            SwiftUI.Section {
                LabeledContent("Version") { Text(u.currentVersion).monospaced() }
                if let v = u.available { LabeledContent("Available") { Text(v).monospaced() } }
                if let c = u.configuration { Label(c, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary).font(.callout) }
                if u.state == .blocked { ForEach(u.reasons, id: \.self) { Label($0, systemImage: "pause.circle").font(.callout).foregroundStyle(.orange) } }
                if let e = u.lastError, u.configuration == nil { Text(e).font(.caption).foregroundStyle(.red) }
                if let d = u.lastCheck { LabeledContent("Last checked") { Text(d, style: .relative) } }
            } header: { Text("Updates") }
            SwiftUI.Section {
                Toggle("Check automatically (on launch and every 24 hours)", isOn: $u.settings.checkAutomatically)
                Toggle("Download in the background", isOn: $u.settings.downloadInBackground)
                Toggle("Install without asking", isOn: $u.settings.installWithoutAsking)
                Picker("Channel", selection: $u.settings.channel) { ForEach(UpdateChannel.allCases, id: \.self) { Text($0.label).tag($0) } }
                Text("Updates never install during a merge, rebase, agent run or other git job. Archives must carry a valid EdDSA signature, and older versions are never installed.").font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button("Check now") { u.checkNow() }.disabled(!u.isReady)
                Button("Install & relaunch") { Task { await u.installIfSafe() } }.buttonStyle(.borderedProminent).disabled(u.state != .ready && u.state != .blocked)
                if let n = u.notesURL, let url = URL(string: n) { Link("Release notes", destination: url) }
            }
            if let notes = u.releaseNotes { ScrollView { Text(AttributedString(htmlSnippet: notes)).font(.callout).frame(maxWidth: .infinity, alignment: .leading) }.frame(maxHeight: 120) }
        }.formStyle(.grouped)
    }
}

private extension AttributedString {
    /// Release notes come from the signed appcast as HTML; show them as plain text rather than rendering web content.
    init(htmlSnippet s: String) {
        let stripped = s.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        self.init(stripped.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

/// The popover's update banner: only when a signed update is available or ready (mock note 3).
struct UpdateBanner: View {
    @State private var u = UpdateModel.shared
    var body: some View {
        if u.bannerVisible {
            HStack(spacing: 8) {
                Image(systemName: u.state == .blocked ? "pause.circle.fill" : "arrow.down.circle.fill").foregroundStyle(Theme.accent)
                VStack(alignment: .leading, spacing: 1) {
                    Text(u.available.map { "Committo \($0) is \(u.state == .ready ? "ready" : "available")" } ?? "Update available").font(.system(size: 12, weight: .semibold))
                    if u.state == .blocked { Text(u.reasons.first ?? "Waiting for your work to finish").font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                }
                Spacer()
                Button(u.state == .ready ? "Install & relaunch" : u.state == .blocked ? "Install when done" : "Update") { Task { await u.installIfSafe() } }.controlSize(.small)
            }.padding(.horizontal, 14).padding(.vertical, 8).background(Theme.accent.opacity(0.12))
        }
    }
}
