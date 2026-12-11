import SwiftUI
import CommittoCore

struct PushBranchesSheet: View {
    @Environment(AppModel.self) var model
    @Environment(\.dismiss) var dismiss
    @State private var candidates: [BranchPushCandidate] = []
    @State private var chosen: Set<String> = []
    @State private var loading = true
    @State private var pushing = false
    @State private var outcomes: [BranchPushOutcome] = []

    var pushable: [BranchPushCandidate] { candidates.filter { $0.state.isPushable } }
    var others: [BranchPushCandidate] { candidates.filter { !$0.state.isPushable } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Push branches", systemImage: "arrow.up.to.line").font(.headline)
            if loading { ProgressView().frame(maxWidth: .infinity, minHeight: 120) }
            else if candidates.isEmpty { Text("No local branches, or no remote to push to.").foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 80) }
            else {
                List {
                    if !pushable.isEmpty {
                        SwiftUI.Section("Ready to push") { ForEach(pushable) { row($0, selectable: true) } }
                    }
                    if !others.isEmpty {
                        SwiftUI.Section("Not pushed here") { ForEach(others) { row($0, selectable: false) } }
                    }
                }.frame(height: 280)
            }
            if !outcomes.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(outcomes, id: \.name) { o in
                        Label(o.error.map { "\(o.name): \($0)" } ?? "\(o.name) pushed", systemImage: o.error == nil ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .font(.caption).foregroundStyle(o.error == nil ? Color.green : Color.red)
                    }
                }
            }
            Text("Plain pushes only: nothing is forced. Branches that are behind or diverged need a pull or a lease push from their own branch.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                if pushing { ProgressView().controlSize(.small) }
                Spacer()
                Button(outcomes.isEmpty ? "Cancel" : "Done") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Push \(chosen.count) branch\(chosen.count == 1 ? "" : "es")") { push() }
                    .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                    .disabled(chosen.isEmpty || pushing)
            }
        }
        .padding(18).frame(width: 520)
        .task { await load() }
    }

    func row(_ c: BranchPushCandidate, selectable: Bool) -> some View {
        HStack(spacing: 8) {
            if selectable {
                Toggle("", isOn: Binding(get: { chosen.contains(c.name) }, set: { if $0 { chosen.insert(c.name) } else { chosen.remove(c.name) } })).labelsHidden()
            } else { Image(systemName: "minus").foregroundStyle(.tertiary).frame(width: 18) }
            Text(c.name).lineLimit(1)
            Spacer()
            Text(c.state.label).font(.caption).foregroundStyle(.secondary)
            Text("→ \(c.remote)/\(c.remoteBranch)").font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
        }.frame(minHeight: 24)
    }

    func load() async {
        guard let r = model.current else { return }
        candidates = (try? await r.pushCandidates()) ?? []
        chosen = Set(pushable.map(\.name))
        loading = false
    }

    func push() {
        guard let r = model.current else { return }
        let picked = candidates.filter { chosen.contains($0.name) }
        pushing = true
        Task {
            outcomes = await r.pushBranches(picked)
            pushing = false
            await model.refresh()
            await load()
            chosen = []
        }
    }
}
