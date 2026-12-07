import SwiftUI
import CommittoCore

/// New tag (lightweight, annotated with a message, or signed) or move an existing tag.
/// Moving a tag that a remote has rewrites it there; that asks a second time and is leased on what was checked here.
struct TagSheet: View {
    @Environment(AppModel.self) var model
    @Environment(\.dismiss) var dismiss
    let request: TagSheetRequest
    @State private var name = ""
    @State private var target = "HEAD"
    @State private var message = ""
    @State private var sign = false
    @State private var canSign = false
    @State private var pushAfter = false
    @State private var pushRemote = "origin"
    @State private var targetInfo: String?
    @State private var targetValid = true
    @State private var detail: TagDetail?
    /// Remotes that have the tag (moving only); nil while asking them.
    @State private var onRemotes: [TagOnRemote]?
    @State private var updateRemotes = true
    @State private var confirmRewrite = false

    var moving: Tag? { if case .move(let t) = request.mode { t } else { nil } }
    var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    var nameProblem: String? {
        guard moving == nil, !trimmed.isEmpty else { return nil }
        if trimmed.contains(where: { $0.isWhitespace }) { return "No spaces" }
        if trimmed.hasPrefix("-") || trimmed.contains("..") || trimmed.hasSuffix(".lock") || trimmed.hasSuffix("/") || trimmed.contains(where: { "~^:?*[\\".contains($0) }) { return "Not a valid tag name" }
        if model.tags.contains(where: { $0.name == trimmed }) { return "\(trimmed) exists. Move it from its menu instead." }
        return nil
    }
    var rewrites: [TagOnRemote] { updateRemotes ? (onRemotes ?? []) : [] }
    var canSubmit: Bool {
        targetValid && !target.trimmingCharacters(in: .whitespaces).isEmpty && (moving != nil || (!trimmed.isEmpty && nameProblem == nil))
            && (!sign || canSign) && (moving == nil || onRemotes != nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: moving == nil ? "tag" : "arrow.right.to.line").foregroundStyle(.orange)
                Text(moving.map { "Move \($0.name)" } ?? "New tag").font(.headline)
            }
            if moving == nil {
                labeled("Name") { TextField("v1.2.0", text: $name).textFieldStyle(.roundedBorder) }
                if let p = nameProblem { Text(p).font(.caption).foregroundStyle(.orange) }
            } else if let d = detail {
                Text("Now on \(String(d.commit.prefix(7)))\(d.isAnnotated ? ", annotated" : ", lightweight").").font(.callout).foregroundStyle(.secondary)
            }
            labeled(moving == nil ? "At commit" : "Move to commit") {
                TextField("HEAD, a branch, or a commit hash", text: $target).textFieldStyle(.roundedBorder)
            }
            if let t = targetInfo { Text(t).font(.caption).foregroundStyle(targetValid ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange)).lineLimit(1) }
            labeled(moving == nil || detail?.isAnnotated == true ? "Message (makes it an annotated tag)" : "Message (optional; makes it annotated)") {
                TextEditor(text: $message).font(.body).frame(height: 70)
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.primary.opacity(0.15)))
            }
            Toggle(isOn: $sign) { Label("Sign the tag", systemImage: "signature") }
                .disabled(!canSign)
                .help(canSign ? "Signed with your signing key (implies an annotated tag)" : "Set up a signing key in Settings → Signing to sign tags")
            if moving == nil, !model.remotes.isEmpty {
                HStack {
                    Toggle("Push to", isOn: $pushAfter)
                    Picker("", selection: $pushRemote) { ForEach(model.remotes) { Text($0.name).tag($0.name) } }.labelsHidden().fixedSize().disabled(!pushAfter)
                }
            }
            if moving != nil { remoteStatus }
            HStack { Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(submitTitle, role: rewrites.isEmpty ? nil : .destructive, action: submit)
                    .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                    .tint(rewrites.isEmpty ? Theme.accent : .red).disabled(!canSubmit)
            }
        }
        .padding(20).frame(width: 460)
        .task { await load() }
        .task(id: target) { await resolveTarget() }
        .confirmationDialog("Rewrite \(moving?.name ?? "") on \(rewrites.map(\.remote).joined(separator: ", "))?", isPresented: $confirmRewrite, titleVisibility: .visible) {
            Button("Rewrite \(moving?.name ?? "") on the Remote", role: .destructive) { run() }
        } message: {
            Text("This force-updates a published tag. Anyone who already fetched \(moving?.name ?? "it") keeps the old one until they fetch tags with --force, and builds or releases pinned to it now see a different commit. If someone else moved it meanwhile, nothing is overwritten.")
        }
    }

    @ViewBuilder var remoteStatus: some View {
        if let on = onRemotes {
            if on.isEmpty {
                Label("Not on any remote, so only this repository changes.", systemImage: "checkmark.circle").font(.caption).foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Label("Already pushed to \(on.map(\.remote).joined(separator: ", ")). Moving it rewrites the tag there.", systemImage: "exclamationmark.triangle.fill")
                        .font(.callout).foregroundStyle(.orange)
                    Toggle("Also move it on \(on.count == 1 ? on[0].remote : "those remotes") (force, with lease)", isOn: $updateRemotes)
                    if !updateRemotes { Text("The remote keeps the old tag; pushing this one later is refused without force.").font(.caption).foregroundStyle(.secondary) }
                }
            }
        } else {
            HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Checking whether the remotes have this tag…").font(.caption).foregroundStyle(.secondary) }
        }
    }

    var submitTitle: String {
        if let m = moving { return rewrites.isEmpty ? "Move Tag" : "Move \(m.name) and Rewrite Remote…" }
        return pushAfter ? "Create and Push" : "Create Tag"
    }

    func labeled<C: View>(_ label: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 4) { Text(label).font(.caption).foregroundStyle(.secondary); content() }
    }

    func load() async {
        target = request.at
        guard let r = model.current else { return }
        canSign = await r.canSignTags()
        if canSign, let s = try? await Shell.check("git", ["config", "--get", "tag.gpgSign"], cwd: r.url) { sign = s.trimmingCharacters(in: .whitespacesAndNewlines) == "true" }
        pushRemote = model.remotes.first { $0.name == "origin" }?.name ?? model.remotes.first?.name ?? "origin"
        if let t = moving {
            name = t.name
            detail = try? await r.tagDetail(t.name)
            if let m = detail?.message { message = m }
            onRemotes = await r.remotesWithTag(t.name)
        }
    }

    func resolveTarget() async {
        let t = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let r = model.current, !t.isEmpty else { targetInfo = nil; return }
        try? await Task.sleep(for: .milliseconds(200))
        guard !Task.isCancelled else { return }
        if let s = try? await Shell.check("git", ["log", "-1", "--format=%h · %s", "--end-of-options", t], cwd: r.url) {
            targetValid = true; targetInfo = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if let d = detail, s.hasPrefix(String(d.commit.prefix(7))) { targetInfo! += " (where it is now)" }
        } else {
            targetValid = false; targetInfo = "No commit named \(t)"
        }
    }

    func submit() {
        guard canSubmit else { return }
        if moving != nil && !rewrites.isEmpty { confirmRewrite = true } else { run() }
    }

    func run() {
        let msg = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let at = target.trimmingCharacters(in: .whitespacesAndNewlines)
        dismiss()
        if let t = moving {
            model.moveTag(t, to: at, message: msg.isEmpty ? nil : msg, sign: sign, rewrite: rewrites)
        } else {
            model.createTag(trimmed, at: at, message: msg.isEmpty ? nil : msg, sign: sign, pushTo: pushAfter ? pushRemote : nil)
        }
    }
}
