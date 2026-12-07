import SwiftUI
import CommittoCore

/// Switching with uncommitted changes: bring them along, stash them, or discard them (snapshot first).
/// Each file says what happens to it under the chosen option, and which files conflict with the other branch.
struct SwitchSheet: View {
    @Environment(AppModel.self) var model
    @Environment(\.dismiss) var dismiss
    let request: SwitchRequest
    @State private var policy: SwitchPolicy = .carry

    var p: SwitchPreview { request.preview }
    var name: String { p.target.localName }
    var from: String { p.from ?? "the detached HEAD" }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "arrow.triangle.branch").font(.title2).foregroundStyle(Theme.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline)
                    Text("\(p.changes.count) uncommitted change\(p.changes.count == 1 ? "" : "s") on \(from).\(conflictLine)")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            if p.hasUnresolvedConflicts {
                Label("Some files are still conflicted. Resolve them, or discard them, before switching.", systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(.orange)
            }
            HStack(spacing: 8) {
                option(.carry, symbol: "arrow.right.doc.on.clipboard", title: "Bring along", detail: carryDetail, why: carryBlocked)
                option(.stash, symbol: "tray.and.arrow.down", title: "Stash", detail: "All changes, new files included, go into a stash you can apply later.", why: p.canStash ? nil : "Conflicted files can't be stashed.")
                option(.discard, symbol: "trash", title: "Discard", detail: "Tracked changes are thrown away. A snapshot is kept 30 days.", why: discardBlocked, destructive: true)
            }
            List(p.changes, id: \.path) { c in fileRow(c) }
                .listStyle(.bordered(alternatesRowBackgrounds: true))
                .frame(minHeight: 140, maxHeight: 260)
            HStack {
                Text(footnote).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(actionTitle, role: policy == .discard ? .destructive : nil) { dismiss(); model.performSwitch(p.target, policy: policy) }
                    .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                    .tint(policy == .discard ? .red : Theme.accent)
                    .disabled(!allowed(policy))
            }
        }
        .padding(20).frame(width: 620)
        .onAppear { policy = p.suggested }
    }

    var title: String {
        if case .remoteBranch(let r) = p.target { return "Check out \(r) as \(name)" }
        return "Switch to \(name)"
    }
    var conflictLine: String {
        let n = p.conflicting.count + p.untrackedInTheWay.count
        return n == 0 ? " None of them conflict with \(name)." : " \(n) conflict\(n == 1 ? "s" : "") with \(name)."
    }
    var carryDetail: String { "Changes stay in your working copy and come with you to \(name)." }
    var carryBlocked: String? {
        if p.hasUnresolvedConflicts { return "Resolve conflicts first." }
        let n = p.conflicting.count
        if n > 0 { return "\(n) file\(n == 1 ? " is" : "s are") also changed on \(name): git would have to merge \(n == 1 ? "it" : "them")." }
        let u = p.untrackedInTheWay.count
        if u > 0 { return "\(u) new file\(u == 1 ? "" : "s") would be overwritten by \(name)'s version." }
        return nil
    }
    var discardBlocked: String? {
        let u = p.untrackedInTheWay.count
        return u > 0 ? "\(u) new file\(u == 1 ? " is" : "s are") in the way of \(name)'s files and can't be discarded safely. Stash instead." : nil
    }
    func allowed(_ x: SwitchPolicy) -> Bool {
        switch x { case .carry: p.canCarry; case .stash: p.canStash; case .discard: p.canDiscard }
    }
    var actionTitle: String {
        switch policy {
        case .carry: "Switch"
        case .stash: "Stash and Switch"
        case .discard: "Discard \(p.discarded) Change\(p.discarded == 1 ? "" : "s") and Switch"
        }
    }
    var footnote: String {
        switch policy {
        case .carry: "Nothing is lost; git refuses if anything changed since this check."
        case .stash: "Stash: “before switching from \(p.from ?? "detached") to \(name)”."
        case .discard: "Undo: the notice after switching offers Go back and restore, or use Time Machine."
        }
    }

    func option(_ x: SwitchPolicy, symbol: String, title: String, detail: String, why: String?, destructive: Bool = false) -> some View {
        let on = policy == x, ok = why == nil
        let tint: Color = destructive ? .red : Theme.accent
        return Button { if ok { policy = x } } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack { Image(systemName: symbol).foregroundStyle(ok ? tint : .secondary); Text(title).fontWeight(.semibold); Spacer()
                    if on { Image(systemName: "checkmark.circle.fill").foregroundStyle(tint) } }
                Text(why ?? detail).font(.caption).foregroundStyle(why == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
                    .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(10).frame(maxWidth: .infinity, minHeight: 92, alignment: .topLeading)
            .background(on ? tint.opacity(0.12) : Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(on ? tint.opacity(0.6) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).opacity(ok ? 1 : 0.6)
        .help(why ?? detail)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    func fileRow(_ c: SwitchChange) -> some View {
        let (outcome, symbol, color) = fate(c)
        return HStack(spacing: 8) {
            Image(systemName: kindSymbol(c.kind)).foregroundStyle(.secondary).frame(width: 16).help(kindHelp(c.kind))
            Text(c.path).lineLimit(1).truncationMode(.middle)
            Spacer()
            Label(outcome, systemImage: symbol).font(.caption).foregroundStyle(color).labelStyle(.titleAndIcon)
        }.frame(minHeight: 24)
    }

    /// What the chosen option does to this file.
    func fate(_ c: SwitchChange) -> (String, String, Color) {
        switch policy {
        case .carry:
            if c.kind == .conflicted { return ("unresolved conflict", "exclamationmark.triangle.fill", .orange) }
            if c.conflicts { return (c.kind == .untracked ? "\(name) has this file" : "also changed on \(name)", "exclamationmark.triangle.fill", .orange) }
            return ("comes along", "arrow.right", .secondary)
        case .stash:
            return ("stashed", "tray.and.arrow.down", .secondary)
        case .discard:
            if c.kind == .untracked { return c.conflicts ? ("in the way", "exclamationmark.triangle.fill", .orange) : ("stays", "doc", .secondary) }
            return ("discarded, in snapshot", "trash", .red)
        }
    }
    func kindSymbol(_ k: SwitchChange.Kind) -> String {
        switch k { case .staged: "plus.circle.fill"; case .unstaged: "pencil.circle"; case .stagedAndUnstaged: "circle.lefthalf.filled"
        case .untracked: "doc.badge.plus"; case .conflicted: "exclamationmark.triangle" }
    }
    func kindHelp(_ k: SwitchChange.Kind) -> String {
        switch k { case .staged: "Staged"; case .unstaged: "Modified"; case .stagedAndUnstaged: "Staged and modified"; case .untracked: "New file"; case .conflicted: "Conflicted" }
    }
}
