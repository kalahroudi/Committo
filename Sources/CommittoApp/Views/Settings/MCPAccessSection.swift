import SwiftUI
import CommittoCore

/// Settings → MCP: which risk tiers agents may use, the tools in each tier, and the audit log of every agent call (SPEC §11.2–11.3).
struct MCPAccessSection: View {
    @State private var policy = MCPPolicyStore.shared.load()
    @State private var entries: [AuditEntry] = []
    @State private var confirmClear = false
    @State private var agents = MCPAgentStore.shared.load()
    @State private var newAgent = ""
    @State private var http = MCPHTTPSettings.load()
    @State private var httpError: String?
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
        SwiftUI.Section("Agents") {
            Text("Limit one agent below the global switches above. An agent is recognised by the name it sends when it connects (for example claude-code); name a scope * to cover every other agent. Over HTTP an agent's own token proves who it is.")
                .font(.caption).foregroundStyle(.secondary)
            ForEach(agents.scopes) { scope in agentRow(scope) }
            HStack {
                TextField("Agent name (e.g. claude-code, or *)", text: $newAgent).textFieldStyle(.roundedBorder)
                Button("Add", systemImage: "plus") { addAgent() }.disabled(newAgent.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        SwiftUI.Section("HTTP transport") {
            Toggle("Allow agents over localhost HTTP", isOn: Binding(get: { http.enabled }, set: { http.enabled = $0; http.save(); MCPHost.shared.applyHTTP(); httpError = MCPHost.shared.httpError }))
            Text("Off by default. Listens on 127.0.0.1 only, and every request needs the bearer token below. Endpoint: http://127.0.0.1:\(String(http.port))/mcp")
                .font(.caption).foregroundStyle(.secondary)
            if let httpError { Text(httpError).font(.caption).foregroundStyle(.red) }
            HStack {
                Button("Copy token", systemImage: "doc.on.doc") { copy(MCPTokens.httpToken()) }
                Button("New token", systemImage: "arrow.triangle.2.circlepath") { copy(MCPTokens.rotateHTTPToken()) }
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
                    Text("\(e.client)\(e.via.map { " (\($0))" } ?? "") · \(e.args)").font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    if !e.result.isEmpty { Text(e.result).font(.caption).lineLimit(2) }
                }.padding(.vertical, 2)
            }
        }
        .onAppear { policy = MCPPolicyStore.shared.load(); agents = MCPAgentStore.shared.load(); http = MCPHTTPSettings.load(); reload() }
        .confirmationDialog("Clear the audit log?", isPresented: $confirmClear) {
            Button("Clear", role: .destructive) { AuditLog.shared.clear(); reload() }
        } message: { Text("This removes the record of what agents did. It cannot be undone.") }
    }

    @ViewBuilder private func agentRow(_ scope: AgentScope) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Toggle(scope.name, isOn: Binding(get: { scope.enabled }, set: { var s = scope; s.enabled = $0; save(s) })).font(.callout.weight(.medium))
                Spacer()
                Picker("Up to", selection: Binding(get: { scope.maxTier }, set: { var s = scope; s.maxTier = $0; save(s) })) {
                    ForEach(ActionTier.allCases, id: \.self) { Text($0.label).tag($0) }
                }.frame(width: 190)
                Button("Remove", systemImage: "trash") { MCPTokens.deleteAgentToken(scope.name); agents.remove(scope.name); MCPAgentStore.shared.save(agents) }.labelStyle(.iconOnly)
            }
            TextField("Allowed repositories (folders, comma separated; empty = any)", text: Binding(
                get: { scope.repos.joined(separator: ", ") },
                set: { var s = scope; s.repos = $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }; save(s) }))
                .textFieldStyle(.roundedBorder).font(.caption)
            HStack {
                Button(scope.hasToken ? "New HTTP token" : "Create HTTP token", systemImage: "key") {
                    var s = scope; s.hasToken = true; save(s); copy(MCPTokens.newAgentToken(scope.name))
                }.font(.caption)
                if scope.hasToken { Text("Token copied when created; it is kept in the Keychain.").font(.caption2).foregroundStyle(.secondary) }
            }
        }.padding(.vertical, 2)
    }
    private func save(_ s: AgentScope) { agents.upsert(s); MCPAgentStore.shared.save(agents) }
    private func addAgent() {
        save(AgentScope(name: newAgent.trimmingCharacters(in: .whitespaces))); newAgent = ""
    }
    private func copy(_ s: String) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(s, forType: .string) }
    private func reload() { entries = AuditLog.shared.recent(limit: 200) }
    private func blurb(_ t: ActionTier) -> String {
        switch t {
        case .read: "Look at repositories, diffs, history, pull requests and issues."
        case .write: "Change things that are easy to undo: stage, commit, branch, push, comment. Turn off to make agents read-only."
        case .destructive: "Can lose work or change the remote: force push, reset, delete branches, scrub history, merge a pull request. Off by default; when on, an agent must pass confirm: true and you approve each call in a Committo prompt (no app running means no)."
        }
    }
    private func icon(_ o: AuditOutcome) -> String {
        switch o { case .ok: "checkmark.circle.fill"; case .error: "exclamationmark.triangle.fill"; case .denied: "hand.raised.fill"; case .needsConfirmation: "questionmark.circle.fill"; case .invalid: "xmark.circle.fill" }
    }
    private func color(_ o: AuditOutcome) -> Color {
        switch o { case .ok: .green; case .error: .orange; case .denied: .red; case .needsConfirmation: .yellow; case .invalid: .gray }
    }
}
