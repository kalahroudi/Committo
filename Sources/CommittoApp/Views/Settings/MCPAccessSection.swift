import SwiftUI
import CommittoCore

/// Settings → MCP: which risk tiers agents may use, the tools in each tier, and the audit log of every agent call (SPEC §11.2–11.3).
struct MCPAccessSection: View {
    @State private var policy = MCPPolicyStore.shared.load()
    @State private var entries: [AuditEntry] = []
    @State private var confirmClear = false
    private let registry = ActionRegistry.standard

    var body: some View {
        SwiftUI.Section("What agents may do") {
            ForEach(ActionTier.allCases, id: \.self) { tier in
                VStack(alignment: .leading, spacing: 4) {
                    Toggle(isOn: Binding(get: { policy.allows(tier) }, set: { policy.set(tier, $0); MCPPolicyStore.shared.save(policy) })) {
                        Text("\(tier.label) tools (\(registry.actions(in: tier).count))")
                    }
                    Text(blurb(tier)).font(.caption).foregroundStyle(.secondary)
                    DisclosureGroup("Show tools") {
                        Text(registry.actions(in: tier).map(\.id).joined(separator: "  ·  ")).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary).textSelection(.enabled)
                    }.font(.caption)
                }
            }
        }
        SwiftUI.Section("Audit log") {
            HStack {
                Text("\(entries.count) recent call\(entries.count == 1 ? "" : "s")").foregroundStyle(.secondary)
                Spacer()
                Button("Refresh", systemImage: "arrow.clockwise") { reload() }
                Button("Clear", systemImage: "trash") { confirmClear = true }.disabled(entries.isEmpty)
            }
            if entries.isEmpty { Text("Nothing yet. Every call an agent makes is listed here, newest first.").font(.caption).foregroundStyle(.secondary) }
            ForEach(entries.prefix(100)) { e in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Image(systemName: icon(e.outcome)).foregroundStyle(color(e.outcome))
                        Text(e.tool).font(.system(.callout, design: .monospaced).weight(.medium))
                        if let t = e.tier { Text(t.label).font(.caption2).padding(.horizontal, 5).background(.quaternary, in: Capsule()) }
                        Spacer()
                        Text(e.time, style: .relative).font(.caption).foregroundStyle(.secondary)
                    }
                    Text("\(e.client) · \(e.args)").font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    if !e.result.isEmpty { Text(e.result).font(.caption).lineLimit(2) }
                }.padding(.vertical, 2)
            }
        }
        .onAppear { policy = MCPPolicyStore.shared.load(); reload() }
        .confirmationDialog("Clear the audit log?", isPresented: $confirmClear) {
            Button("Clear", role: .destructive) { AuditLog.shared.clear(); reload() }
        } message: { Text("This removes the record of what agents did. It cannot be undone.") }
    }

    private func reload() { entries = AuditLog.shared.recent(limit: 200) }
    private func blurb(_ t: ActionTier) -> String {
        switch t {
        case .read: "Look at repositories, diffs, history, pull requests and issues."
        case .write: "Change things that are easy to undo: stage, commit, branch, push, comment. Turn off to make agents read-only."
        case .destructive: "Can lose work or change the remote: force push, reset, delete branches, scrub history, merge a pull request. Off by default; when on, an agent still has to confirm each call."
        }
    }
    private func icon(_ o: AuditOutcome) -> String {
        switch o { case .ok: "checkmark.circle.fill"; case .error: "exclamationmark.triangle.fill"; case .denied: "hand.raised.fill"; case .needsConfirmation: "questionmark.circle.fill"; case .invalid: "xmark.circle.fill" }
    }
    private func color(_ o: AuditOutcome) -> Color {
        switch o { case .ok: .green; case .error: .orange; case .denied: .red; case .needsConfirmation: .yellow; case .invalid: .gray }
    }
}
