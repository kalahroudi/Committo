import SwiftUI
import CommittoCore

/// Interactive rebase: the commits after `base` as a plan (drag to reorder, pick an action per row),
/// with a plain summary of what will change. A backup ref is saved before anything runs.
struct RebaseSheet: View {
    @Environment(AppModel.self) var model
    @Environment(\.dismiss) var dismiss
    let request: RebaseRequest
    var base: String { request.base }
    var baseSubject: String { request.baseSubject }
    @State private var plan: [RebaseStep] = []
    @State private var original: [String] = []
    @State private var loadError: String?
    @State private var loaded = false

    var preview: RebasePreview { InteractiveRebase.preview(original: original, plan: plan) }
    var problem: String? {
        if let first = plan.first(where: { $0.action != .drop }), first.action == .squash || first.action == .fixup {
            return "The first kept commit can't be squash or fixup — there's nothing before it to fold into."
        }
        if plan.contains(where: { $0.action == .reword && ($0.message ?? "").trimmingCharacters(in: .whitespaces).isEmpty }) {
            return "Every reworded commit needs a message."
        }
        if plan.allSatisfy({ $0.action == .drop }) { return "Dropping every commit — use Reset instead if that's what you want." }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Interactive rebase").font(.title3.weight(.semibold))
            Text("Rewrite the commits after \(String(base.prefix(7))) “\(baseSubject)”. Oldest at the top; drag rows to reorder.")
                .font(.callout).foregroundStyle(.secondary)
            if let loadError { Label(request.hashes.isSubset(of: original) ? GitErrorExplainer.explain(message: loadError).title : loadError, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
            else if !loaded { LoadingState(title: "Reading commits…").frame(height: 200) }
            else {
                List {
                    ForEach($plan) { $step in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 10) {
                                Image(systemName: "line.3.horizontal").foregroundStyle(.tertiary)
                                Picker("", selection: $step.action) { ForEach(RebaseAction.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) } }
                                    .labelsHidden().frame(width: 100)
                                Text(String(step.hash.prefix(7))).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                                Text(step.subject).lineLimit(1).strikethrough(step.action == .drop).foregroundStyle(step.action == .drop ? .secondary : .primary)
                            }
                            if step.action == .reword {
                                TextField("New message", text: Binding(get: { step.message ?? step.subject }, set: { step.message = $0 }))
                                    .textFieldStyle(.roundedBorder).padding(.leading, 30)
                            }
                        }.padding(.vertical, 2)
                    }
                    .onMove { plan.move(fromOffsets: $0, toOffset: $1) }
                }
                .frame(minHeight: 220, maxHeight: 360)
                HStack(spacing: 14) {
                    Label("\(preview.rewritten.count) rewritten", systemImage: "pencil.circle")
                    Label("\(preview.dropped.count) dropped", systemImage: "trash.circle").foregroundStyle(preview.dropped.isEmpty ? Color.secondary : Color.orange)
                    Label("\(preview.unchanged.count) unchanged", systemImage: "checkmark.circle")
                    Spacer()
                    Button("Autosquash fixup!/squash!", systemImage: "wand.and.stars") { plan = InteractiveRebase.autosquash(plan) }.buttonStyle(.borderless).labelStyle(.iconOnly).help("Autosquash fixup!/squash!")
                }.font(.caption).foregroundStyle(.secondary)
                if let problem { Text(problem).font(.caption).foregroundStyle(.orange) }
                Text("A backup is saved first. If the branch was already pushed you'll need to force-push (with lease) afterwards.")
                    .font(.caption).foregroundStyle(.tertiary)
            }
            HStack { Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Start rebase") { start() }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                    .disabled(!loaded || problem != nil || preview.rewritten.isEmpty && preview.dropped.isEmpty)
            }
        }
        .padding(22).frame(width: 640)
        .task {
            guard let r = model.current else { return }
            do {
                let steps = try await r.rebasePlan(onto: base); original = steps.map(\.hash)
                if request.hashes.isSubset(of: original) { plan = request.apply(steps); loaded = true }
                else { loadError = "Those commits are not on the current branch. Switch to their branch first." }
            }
            catch { loadError = error.localizedDescription }
        }
    }

    func start() {
        let steps = plan, onto = base
        dismiss()
        model.perform("Rebasing", key: "rebase") { r in
            switch try await r.interactiveRebase(onto: onto, plan: steps) {
            case .completed(_, let backup, let needsForce, let expected):
                let details = backup.map { "Backup saved as \($0)" }
                var compare: [NoticeAction] = []
                if let backup { compare = [await model.compareAction(oldBase: onto, oldTip: backup, newBase: onto)] }
                if needsForce {
                    // Offer the lease push on the remote SHA seen before the rebase; the push sheet shows what the remote loses.
                    await model.offerLeasePushIfRewritten(r, expected: expected, title: "Rebase finished", details: details, extraActions: compare)
                }
                if !model.ops.notices.contains(where: { $0.title == "Rebase finished" }) {
                    model.ops.post(Notice(kind: .success, title: "Rebase finished", details: details, actions: compare))
                }
            case .stopped(let state):
                await MainActor.run {
                    model.ops.post(Notice(kind: .info, title: state.conflictedFiles.isEmpty ? "Rebase paused at an edit step" : "Rebase stopped on a conflict",
                                          suggestion: "Use the banner at the top to Continue, Skip or Abort."))
                }
            }
        }
    }
}
