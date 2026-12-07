import SwiftUI
import CommittoCore

/// A button bound to an operation key: shows a spinner while that work runs, ignores clicks meanwhile,
/// and has a generous hit area (the whole capsule is clickable, not just the glyph).
struct ActionButton: View {
    @Environment(AppModel.self) var model
    let title: String
    let symbol: String
    var key: String
    var badge: Int = 0
    var help: String = ""
    var prominent = false
    var enabled = true
    var showTitle = true
    let action: () -> Void
    @State private var hover = false

    var running: Bool { model.ops.isRunning(key) }

    var body: some View {
        Button(action: { if !running { action() } }) {
            HStack(spacing: 5) {
                ZStack {
                    Image(systemName: symbol).opacity(running ? 0 : 1)
                    if running { ProgressView().controlSize(.small).scaleEffect(0.7) }
                }.frame(width: 16, height: 16)
                if showTitle { Text(title).lineLimit(1) }
                if badge > 0 && !running {
                    Text("\(badge)").font(.system(size: 10, weight: .bold, design: .rounded)).monospacedDigit()
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(prominent ? Color.white.opacity(0.25) : Theme.accent.opacity(0.2), in: Capsule())
                }
            }
            .font(.system(size: 12, weight: .medium))
            .padding(.horizontal, showTitle ? 10 : 7).frame(minHeight: 28)
            .foregroundStyle(prominent ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
            .background(background, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(PressableStyle())
        .disabled(!enabled || model.current == nil)
        .opacity(enabled ? 1 : 0.45)
        .onHover { hover = $0 }
        .help(running ? "\(title) is running…" : help.isEmpty ? title : help)
        .accessibilityLabel(running ? "\(title), running" : title)
        .animation(.easeOut(duration: 0.12), value: running)
    }

    var background: Color {
        if prominent { return Theme.accent.opacity(hover ? 1 : 0.9) }
        return Color.primary.opacity(hover ? 0.12 : 0.06)
    }
}

/// Immediate press feedback (scale + dim) so every click visibly registers.
struct PressableStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.scaleEffect(configuration.isPressed ? 0.96 : 1).opacity(configuration.isPressed ? 0.8 : 1)
            .animation(.easeOut(duration: 0.08), value: configuration.isPressed)
    }
}

/// Bottom bar: what is running right now (with progress, elapsed time and Cancel), else a quiet summary.
struct ActivityBar: View {
    @Environment(AppModel.self) var model

    var body: some View {
        HStack(spacing: 10) {
            if let a = model.ops.current {
                ActivityRow(activity: a)
                if model.ops.queuedCount > 0 { Text("+\(model.ops.queuedCount) queued").font(.caption).foregroundStyle(.secondary) }
            } else {
                idle
            }
        }
        .padding(.horizontal, 12).frame(height: 30)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
        .animation(.easeOut(duration: 0.15), value: model.ops.current?.id)
    }

    @ViewBuilder var idle: some View {
        if model.refreshing && !model.loading {
            ProgressView().controlSize(.mini); Text("Refreshing…").font(.caption).foregroundStyle(.secondary)
        } else if model.current != nil {
            Image(systemName: "checkmark.circle").font(.caption).foregroundStyle(.green)
            Text(summary).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        Spacer()
        if model.current != nil {
            TimelineView(.periodic(from: .now, by: 30)) { _ in
                Text(model.lastFetch.map { "Fetched \($0.relative)" } ?? "Not fetched yet").font(.caption).foregroundStyle(.tertiary)
            }
        }
    }

    var summary: String {
        let s = model.status
        var parts = [s.isClean ? "Working tree clean" : "\(s.totalCount.formatted()) change\(s.totalCount == 1 ? "" : "s")"]
        if let up = s.upstream { parts.append(s.ahead == 0 && s.behind == 0 ? "in sync with \(up)" : "↑\(s.ahead) ↓\(s.behind) vs \(up)") }
        else if model.current != nil && !model.loading { parts.append("not published") }
        return parts.joined(separator: " · ")
    }
}

struct ActivityRow: View {
    let activity: Activity
    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.mini)
            Text(activity.title).font(.caption.weight(.medium)).lineLimit(1)
            if !activity.detail.isEmpty { Text(activity.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            if let p = activity.progress { ProgressView(value: p).progressViewStyle(.linear).frame(width: 120) }
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                // Elapsed time appears only once something is slow, so quick actions stay calm.
                if let s = activity.started, ctx.date.timeIntervalSince(s) >= 2 {
                    Text(Duration.seconds(ctx.date.timeIntervalSince(s)).formatted(.time(pattern: .minuteSecond)))
                        .font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
                }
            }
            Spacer(minLength: 4)
            if activity.cancellable {
                Button("Cancel") { activity.cancel() }.buttonStyle(.borderless).font(.caption).keyboardShortcut(.cancelAction)
            }
        }
    }
}

/// Non-blocking notices (bottom-right). Errors stay until dismissed and offer the raw git output.
struct NoticeStack: View {
    @Environment(AppModel.self) var model
    var body: some View {
        VStack(alignment: .trailing, spacing: 8) {
            ForEach(model.ops.notices) { n in NoticeCard(notice: n) { model.ops.dismiss(n.id) } }
        }
        .padding(14).frame(maxWidth: 380)
        .animation(.spring(duration: 0.25), value: model.ops.notices)
    }
}

struct NoticeCard: View {
    @Environment(AppModel.self) var model
    let notice: Notice
    let dismiss: () -> Void
    @State private var expanded = false

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon).foregroundStyle(tint).font(.system(size: 15))
            VStack(alignment: .leading, spacing: 4) {
                Text(notice.title).font(.callout.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                if let s = notice.suggestion { Text(s).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                if !notice.actions.isEmpty {
                    HStack(spacing: 8) {
                        ForEach(notice.actions) { act in
                            Button(act.title) { dismiss(); act.run() }.controlSize(.small)
                        }
                    }.padding(.top, 2)
                }
                if let d = notice.details {
                    if expanded {
                        ScrollView { Text(d).font(.system(size: 10, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }.frame(maxHeight: 120)
                    }
                    HStack(spacing: 12) {
                        Button(expanded ? "Hide details" : "Details") { expanded.toggle() }
                        Button("Copy", systemImage: "doc.on.doc") { model.copyToPasteboard(d) }
                    }.buttonStyle(.link).font(.caption)
                }
            }
            Spacer(minLength: 0)
            Button(action: dismiss) { Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).frame(width: 20, height: 20).contentShape(Rectangle()) }
                .buttonStyle(.plain).foregroundStyle(.secondary).help("Dismiss")
        }
        .padding(12).frame(width: 350, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(tint.opacity(0.35)))
        .shadow(color: .black.opacity(0.15), radius: 10, y: 4)
        .transition(.move(edge: .trailing).combined(with: .opacity))
    }
    var icon: String { switch notice.kind { case .success: "checkmark.circle.fill"; case .info: "info.circle.fill"; case .error: "exclamationmark.triangle.fill" } }
    var tint: Color { switch notice.kind { case .success: .green; case .info: .blue; case .error: .orange } }
}

/// One banner for any merge / rebase / cherry-pick / revert that stopped half way.
struct OperationBanner: View {
    @Environment(AppModel.self) var model
    let op: OperationInProgress

    var body: some View {
        let conflicts = model.status.conflictedTotal
        HStack(spacing: 10) {
            Image(systemName: conflicts > 0 ? "exclamationmark.triangle.fill" : "pause.circle.fill").foregroundStyle(conflicts > 0 ? .orange : .blue)
            VStack(alignment: .leading, spacing: 1) {
                Text("\(op.title) in progress").font(.callout.weight(.semibold))
                Text(conflicts > 0 ? "\(conflicts) conflicted file\(conflicts == 1 ? "" : "s") — resolve them in Changes, then Continue." : "No conflicts left. Continue to finish.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if conflicts > 0, let first = model.conflictedPaths.first {
                Button("Resolve conflicts", systemImage: "arrow.triangle.merge") { model.openMergeEditor(first) }.buttonStyle(.borderless).labelStyle(.iconOnly).help("Open the merge editor")
            }
            if conflicts > 0 && model.pane != .changes { Button("Show conflicts", systemImage: "exclamationmark.triangle") { model.pane = .changes }.buttonStyle(.borderless).labelStyle(.iconOnly).help("Show conflicts") }
            ActionButton(title: "Abort", symbol: "xmark.circle", key: "op-abort", help: "Put everything back as it was before the \(op.title.lowercased()) started") { model.abortOperation() }
            if op.canSkip { ActionButton(title: "Skip", symbol: "forward", key: "op-skip", help: "Leave out this commit and carry on") { model.skipOperation() } }
            ActionButton(title: "Continue", symbol: "play.fill", key: "op-continue",
                         help: conflicts > 0 ? "Resolve all conflicts first" : "Finish the \(op.title.lowercased())", prominent: true, enabled: conflicts == 0) { model.continueOperation() }
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background((conflicts > 0 ? Color.orange : Color.blue).opacity(0.12))
        .overlay(alignment: .bottom) { Divider() }
    }
}

/// Shown in a pane while its data loads, so "nothing here" never flashes before the data arrives.
struct LoadingState: View {
    let title: String
    var body: some View {
        VStack(spacing: 10) { ProgressView(); Text(title).font(.callout).foregroundStyle(.secondary) }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
