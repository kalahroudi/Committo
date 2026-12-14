import SwiftUI
import CommittoCore

/// Branches whose pull requests merged (SPEC §7.12): safe ones are checked and deleted together; the rest say why they need a look.
struct BranchCleanupSheet: View {
    @Environment(AppModel.self) var model
    @Environment(\.dismiss) var dismiss
    @State private var loaded = false
    @State private var chosen: Set<String> = []
    @State private var deleteRemote = false
    @State private var keepPrompt: CleanupItem?
    @State private var movePrompt: CleanupItem?
    @State private var forceDelete: CleanupItem?

    var plan: BranchCleanupPlan? { model.cleanupPlan }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack { Text("Clean up merged branches").font(.title3.weight(.semibold)); Spacer()
                IconButton(symbol: "arrow.clockwise", help: "Check again") { Task { await reload() } } }
            if !loaded { LoadingState(title: "Checking branches…").frame(height: 200) }
            else if let plan, plan.items.isEmpty {
                EmptyState(symbol: "checkmark.circle", title: "Nothing to clean up", message: "No local branch looks merged into \(plan.defaultBranch).").frame(height: 200)
            } else if let plan {
                ScrollView { VStack(alignment: .leading, spacing: 14) {
                    if !plan.safe.isEmpty { section("Safe to delete", plan.safe, plan: plan) }
                    if !plan.needsLook.isEmpty { section("Needs a look", plan.needsLook, plan: plan) }
                    if !plan.waiting.isEmpty { section("Waiting", plan.waiting, plan: plan) }
                } }.frame(minHeight: 220, maxHeight: 420)
                Toggle("Also delete the remote branches the provider hasn't", isOn: $deleteRemote)
                    .help("Off by default. Removes the branch for everyone using the remote; the pull request keeps its head.")
                Label("Each branch is saved first. Time Machine → Deleted branches restores it for 30 days.", systemImage: "clock.arrow.circlepath")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack { Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                ActionButton(title: "Delete \(chosen.count)", symbol: "trash", key: "cleanup", help: chosen.isEmpty ? "Check at least one branch" : "Delete the checked branches", prominent: true, enabled: !chosen.isEmpty) {
                    if let plan { model.cleanUp(plan, names: Array(chosen), deleteRemote: deleteRemote); dismiss() }
                }
            }
        }
        .padding(22).frame(width: 640)
        .task { await reload() }
        .sheet(item: $keepPrompt) { i in
            NamePrompt(title: "Keep \(i.name) as a new branch", placeholder: "\(i.name)-2", message: "Renames it and cuts it loose from the merged pull request.", action: "Keep", initial: "\(i.name)-2") { n in
                model.keepAsNewBranch(i.name, newName: n) }
        }
        .sheet(item: $movePrompt) { i in
            NamePrompt(title: "Move the extra commits", placeholder: "\(i.name)-followup",
                       message: "Starts a new branch from \(plan?.defaultBranch ?? "the default branch") with the \(i.extraCommits) commit\(i.extraCommits == 1 ? "" : "s") added after the merge. Your working copy isn't touched.",
                       action: "Create Branch", initial: "\(i.name)-followup") { n in model.moveExtraCommits(i, newName: n, defaultBranch: plan?.defaultBranch ?? "main") }
        }
        .confirmationDialog("Delete \(forceDelete?.name ?? "")?", isPresented: Binding(get: { forceDelete != nil }, set: { if !$0 { forceDelete = nil } }), titleVisibility: .visible, presenting: forceDelete) { i in
            Button("Delete \(i.name) anyway", role: .destructive) { if let plan { model.cleanUp(plan, names: [i.name], deleteRemote: false, explicit: [i.name]) } }
        } message: { i in Text("\(i.reasons.joined(separator: ". ")). It is saved first and Time Machine restores it for 30 days.") }
    }

    func reload() async {
        _ = await model.loadCleanupPlan()
        chosen = Set(model.cleanupPlan?.safe.map(\.name) ?? []); loaded = true
    }

    func section(_ title: String, _ items: [CleanupItem], plan: BranchCleanupPlan) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            ForEach(items) { i in row(i, plan: plan) }
        }
    }

    func row(_ i: CleanupItem, plan: BranchCleanupPlan) -> some View {
        HStack(alignment: .top, spacing: 10) {
            if i.classification == .safe {
                Toggle("", isOn: Binding(get: { chosen.contains(i.name) }, set: { if $0 { chosen.insert(i.name) } else { chosen.remove(i.name) } })).labelsHidden()
            } else { Image(systemName: i.classification == .waiting ? "hourglass" : "eye").foregroundStyle(.orange).frame(width: 20) }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) { Text(i.name).fontWeight(.medium)
                    if i.isCurrent { Chip(text: "current", tint: Theme.accent) }
                    if i.isProbable { Chip(text: "probably merged", tint: .orange) } }
                Text(i.primary?.label ?? "").font(.caption).foregroundStyle(.secondary)
                ForEach(i.reasons, id: \.self) { Label($0, systemImage: "exclamationmark.circle").font(.caption).foregroundStyle(.orange) }
            }
            Spacer()
            if i.classification == .needsLook {
                Menu {
                    ForEach(i.options, id: \.self) { o in
                        switch o {
                        case .keepAsNewBranch: Button(o.label, systemImage: "arrow.triangle.branch") { keepPrompt = i }
                        case .cherryPickExtras: Button(o.label, systemImage: "arrow.turn.down.right") { movePrompt = i }
                        case .reviewDiff: Button(o.label, systemImage: "arrow.left.arrow.right") { dismiss(); model.showCompare(base: plan.defaultBranch, head: i.name, afterDismiss: true) }
                        case .keep: Button(o.label, systemImage: "hand.raised") { chosen.remove(i.name) }
                        }
                    }
                    if i.reasons.contains(where: { $0.contains("stacked") }) {
                        Divider(); Button("Restack the branches on it…", systemImage: "square.stack.3d.up") { dismiss(); model.requestRestack(after: i, plan: plan) }
                    }
                    Divider(); Button("Delete anyway…", systemImage: "trash", role: .destructive) { forceDelete = i }
                } label: { Image(systemName: "ellipsis.circle").frame(width: 26, height: 26).contentShape(Rectangle()) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width: 30).help("What to do with \(i.name)")
            }
        }
        .padding(.vertical, 4).frame(minHeight: 32)
    }
}

/// Confirms a restack (Rebase --onto): which branches move, how many commits, and that old tips are saved first.
struct RestackSheet: View {
    @Environment(AppModel.self) var model
    @Environment(\.dismiss) var dismiss
    @State var request: RestackRequest

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(request.title).font(.title3.weight(.semibold))
            Text("Each branch keeps only its own commits and moves onto its new base, bottom of the stack first.").font(.callout).foregroundStyle(.secondary)
            List(request.plan.steps) { s in
                HStack(spacing: 8) {
                    Image(systemName: "arrow.triangle.branch").foregroundStyle(Theme.accent)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(s.branch).fontWeight(.medium)
                        Text("\(s.commits) commit\(s.commits == 1 ? "" : "s") from \(s.oldBase.prefix(7)) onto \(s.newBase)").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if s.remote != nil { Chip(text: "pushed", tint: .secondary) }
                }.frame(minHeight: 30)
            }.frame(minHeight: 120, maxHeight: 260)
            Toggle("Push with lease afterwards", isOn: $request.push)
                .help("Replaces each pushed branch only if nobody pushed to it since this plan was made")
            Label("Old tips are saved as backup refs first (Time Machine, 30 days). A conflict stops here and opens the merge tool.", systemImage: "clock.arrow.circlepath")
                .font(.caption).foregroundStyle(.secondary)
            HStack { Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Restack \(request.plan.steps.count)") { model.runRestack(request); dismiss() }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
            }
        }.padding(22).frame(width: 560)
    }
}

/// Time Machine strip: branches cleaned up in the last 30 days, each restorable.
struct DeletedBranchesStrip: View {
    @Environment(AppModel.self) var model
    var body: some View {
        Group {
            if !model.deletedBranches.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.triangle.branch").foregroundStyle(.secondary)
                    Text("Deleted branches").font(.callout.weight(.semibold))
                    Menu {
                        ForEach(model.deletedBranches.prefix(30)) { e in
                            Button("\(e.name)\(e.prNumber.map { " · #\($0)" } ?? "") · \(e.deletedAt.relative)", systemImage: "arrow.uturn.backward") { model.restoreDeleted(e) }
                        }
                    } label: { Text("\(model.deletedBranches.count) branch\(model.deletedBranches.count == 1 ? "" : "es")") }
                    .menuStyle(.borderlessButton).fixedSize().help("Bring a cleaned-up branch back at its old tip")
                    Spacer()
                    Text("Kept 30 days").font(.caption).foregroundStyle(.tertiary)
                }.padding(.horizontal, 12).padding(.vertical, 8).background(.bar)
            }
        }
        .task(id: "\(model.current?.url.path ?? "")#\(model.statusVersion)") { model.deletedBranches = await model.current?.deletedBranches() ?? [] }
    }
}
