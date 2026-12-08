import SwiftUI
import AppKit
import CommittoCore

// MARK: Composer chip

/// "Committing as …" under the message field; opens Identity & Hooks. Orange when a profile fits better or the identity is incomplete.
struct IdentityChip: View {
    @Environment(AppModel.self) var model

    var body: some View {
        if let id = model.identity {
            let warn = !id.isComplete || model.suggestedProfile != nil
            Button { model.showRepoSetup() } label: {
                HStack(spacing: 4) {
                    Image(systemName: warn ? "person.crop.circle.badge.exclamationmark" : "person.crop.circle")
                    Text(model.currentProfile?.label ?? id.name ?? "No name").lineLimit(1)
                    if id.signing.signCommits { Image(systemName: "signature").font(.system(size: 9)) }
                }
                .font(.caption).foregroundStyle(warn ? Color.orange : .secondary)
            }
            .buttonStyle(.plain)
            .help(help(id))
        }
    }

    func help(_ id: RepoIdentity) -> String {
        var lines = ["Committing as \(id.name ?? "(no name)") <\(id.email ?? "no email")>"]
        lines.append(id.emailIsLocal || id.nameIsLocal ? "Set for this repository" : "From your global git config")
        if let p = model.currentProfile { lines.append("Profile: \(p.label)") }
        lines.append(id.signing.signCommits ? "Signed with \(id.signing.method.title)" : "Not signed")
        if let s = model.suggestedProfile { lines.append("“\(s.label)” matches this repository. Click to switch.") }
        if !id.isComplete { lines.append("Name or email is missing, so git will refuse to commit. Click to set them.") }
        return lines.joined(separator: "\n")
    }
}

// MARK: Repository sheet

/// Per-repository identity (profile, global fallback) and the hooks git runs here.
struct RepoSetupSheet: View {
    @Environment(AppModel.self) var model
    @Environment(\.dismiss) var dismiss
    @State private var expanded: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Identity & Hooks", systemImage: "person.badge.key").font(.title3.weight(.semibold))
                Text(model.current?.name ?? "").foregroundStyle(.secondary)
                Spacer()
                Button("Reload", systemImage: "arrow.clockwise") { Task { await model.refresh() } }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).help("Read the config and hooks folder again")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    identitySection
                    Divider()
                    hooksSection
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }
        }
        .padding(20).frame(width: 620, height: 600)
    }

    // MARK: Identity

    @ViewBuilder var identitySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Who commits here").font(.headline)
            if let s = model.suggestedProfile {
                HStack {
                    Image(systemName: "lightbulb").foregroundStyle(.yellow)
                    Text("“\(s.label)” matches this repository (\(s.match)).").font(.callout)
                    Spacer()
                    ActionButton(title: "Use \(s.label)", symbol: "person.crop.circle.badge.checkmark", key: "identity",
                                 help: "Set \(s.name) <\(s.email)> for this repository") { model.applyProfile(s) }
                }
                .padding(8).background(Color.yellow.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
            }
            if let id = model.identity {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                    row("Name", id.name, local: id.nameIsLocal)
                    row("Email", id.email, local: id.emailIsLocal)
                    GridRow {
                        Text("Signing").foregroundStyle(.secondary)
                        HStack(spacing: 6) {
                            Text(id.signing.signCommits ? "\(id.signing.method.title) · \(SigningSummary.key(id.signing))" : "Off")
                                .lineLimit(1).truncationMode(.middle)
                            source(id.signingIsLocal)
                        }
                    }
                }
                let problems = id.signing.signCommits ? Signing.diagnose(id.signing, email: id.email) : []
                ForEach(problems, id: \.self) { Label($0, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange) }
                if !id.isComplete {
                    Label("Git needs a name and an email to commit. Pick a profile, or set them in Settings → Identities.", systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                }
                HStack {
                    Menu {
                        if model.profiles.profiles.isEmpty { Text("No profiles yet") }
                        ForEach(model.profiles.profiles) { p in
                            Button("\(p.label): \(p.name) <\(p.email)>", systemImage: p.id == model.currentProfile?.id ? "checkmark" : "person") { model.applyProfile(p) }
                        }
                    } label: { Label("Use profile", systemImage: "person.2.crop.square.stack") }
                    .fixedSize().help("Write a profile's name, email and signing into this repository's config")
                    ActionButton(title: "Use global identity", symbol: "globe", key: "identity",
                                 help: "Remove this repository's own name, email and signing settings, so your global git config applies",
                                 enabled: id.hasLocalOverrides) { model.useGlobalIdentity() }
                    Spacer()
                    SettingsLink { Label("Edit profiles…", systemImage: "gearshape") }.help("Settings → Identities")
                }
                if let p = model.currentProfile { Text("Using profile “\(p.label)”.").font(.caption).foregroundStyle(.secondary) }
            } else { LoadingState(title: "Reading config…") }
        }
    }

    @ViewBuilder func row(_ title: String, _ value: String?, local: Bool) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            HStack(spacing: 6) {
                Text(value ?? "not set").foregroundStyle(value == nil ? .orange : .primary).textSelection(.enabled)
                if value != nil { source(local) }
            }
        }
    }

    func source(_ local: Bool) -> some View {
        Text(local ? "this repository" : "global").font(.system(size: 10, weight: .medium))
            .foregroundStyle(local ? Theme.accent : .secondary)
            .padding(.horizontal, 5).padding(.vertical, 1).background((local ? Theme.accent : Color.secondary).opacity(0.12), in: Capsule())
            .help(local ? "Set in .git/config" : "From your global git config (~/.gitconfig)")
    }

    // MARK: Hooks

    @ViewBuilder var hooksSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Hooks").font(.headline)
                if let m = model.hooksInfo?.manager { Text("managed by \(m)").font(.caption).foregroundStyle(.secondary) }
                Spacer()
                if let dir = model.hooksInfo?.directory {
                    Button("Show in Finder", systemImage: "folder") { NSWorkspace.shared.activateFileViewerSelecting([dir]) }
                        .labelStyle(.iconOnly).buttonStyle(.borderless).help("Open \(dir.path)")
                }
            }
            if let info = model.hooksInfo {
                Text(info.customPath.map { "Folder: \($0) (core.hooksPath)" } ?? "Folder: .git/hooks").font(.caption).foregroundStyle(.secondary)
                if info.isShared {
                    Label("These hooks are part of the project, so they can't be turned off here. Skip them for one commit (Commit options) or one push (Push sheet) instead.",
                          systemImage: "person.3").font(.caption).foregroundStyle(.secondary)
                }
                if info.hooks.isEmpty {
                    Text("No hooks are installed. Git runs nothing extra on commit or push.").font(.callout).foregroundStyle(.secondary)
                }
                ForEach(info.hooks) { hookRow($0, shared: info.isShared) }
                if !info.samples.isEmpty {
                    Text("\(info.samples.count) example hook\(info.samples.count == 1 ? "" : "s") from git (.sample files) are not active.")
                        .font(.caption).foregroundStyle(.tertiary)
                        .help(info.samples.map(\.name).joined(separator: ", "))
                }
            } else { LoadingState(title: "Reading hooks…") }
        }
    }

    func hookRow(_ h: GitHook, shared: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: icon(h.state)).foregroundStyle(color(h.state)).frame(width: 16).help(stateText(h.state))
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(h.name).fontWeight(.medium).monospaced()
                        if let i = h.interpreter { Text(i).font(.caption).foregroundStyle(.secondary) }
                        if let m = h.manager { Text(m).font(.caption).foregroundStyle(.secondary) }
                    }
                    Text("\(h.summary) · \(stateText(h.state))").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                RowAction(symbol: expanded.contains(h.name) ? "chevron.up" : "doc.plaintext", help: expanded.contains(h.name) ? "Hide script" : "Show script",
                          key: "hook-preview:\(h.name)") {
                    if expanded.contains(h.name) { expanded.remove(h.name) } else { expanded.insert(h.name) }
                }
                if !shared {
                    if h.state == .active {
                        RowAction(symbol: "pause.circle", help: "Turn \(h.name) off (renames it to \(h.name).disabled; turn it on again here)", key: "hook:\(h.name)") {
                            model.setHook(h.name, enabled: false)
                        }
                    } else {
                        RowAction(symbol: "play.circle", help: h.state == .notExecutable ? "Make \(h.name) executable so git runs it" : "Turn \(h.name) on again",
                                  key: "hook:\(h.name)") { model.setHook(h.name, enabled: true) }
                    }
                }
            }
            if expanded.contains(h.name) {
                ScrollView([.vertical, .horizontal]) {
                    Text(h.preview).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).padding(6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 180)
                .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
            }
        }
    }

    func icon(_ s: GitHook.State) -> String {
        switch s { case .active: "bolt.circle.fill"; case .notExecutable: "exclamationmark.circle"; case .disabled: "pause.circle"; case .sample: "doc" }
    }
    func color(_ s: GitHook.State) -> Color {
        switch s { case .active: .green; case .notExecutable: .orange; case .disabled, .sample: .secondary }
    }
    func stateText(_ s: GitHook.State) -> String {
        switch s {
        case .active: "runs"
        case .notExecutable: "not executable, so git skips it"
        case .disabled: "off"
        case .sample: "example only"
        }
    }
}

/// Short text for a signing key.
enum SigningSummary {
    static func key(_ s: SigningSetup) -> String {
        guard let k = s.key else { return "no key" }
        switch s.method {
        case .sshKeyFile: return (k as NSString).lastPathComponent
        case .onePassword, .sshAgent:
            let parts = k.replacingOccurrences(of: "key::", with: "").split(separator: " ")
            return parts.count > 1 ? "\(parts[0]) …\(parts[1].suffix(8))" : String(k.prefix(20))
        case .gpg, .x509: return String(k.suffix(16))
        }
    }
}

// MARK: Settings → Identities

struct IdentitiesTab: View {
    @Environment(AppModel.self) var model
    @State private var editing: IdentityProfile?
    @State private var deleting: IdentityProfile?

    var body: some View {
        Form {
            SwiftUI.Section {
                if model.profiles.profiles.isEmpty {
                    Text("No profiles yet. Add one for each email you commit with, such as Work and Personal.").foregroundStyle(.secondary)
                }
                ForEach(model.profiles.profiles) { p in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(p.label).fontWeight(.medium)
                            Text("\(p.name) <\(p.email)>").font(.caption).foregroundStyle(.secondary)
                            Text(details(p)).font(.caption).foregroundStyle(.tertiary)
                        }
                        Spacer()
                        Button("Edit", systemImage: "pencil") { editing = p }.labelStyle(.iconOnly).buttonStyle(.borderless).help("Edit \(p.label)")
                        Button("Delete", systemImage: "trash") { deleting = p }.labelStyle(.iconOnly).buttonStyle(.borderless).help("Delete \(p.label)")
                    }
                }
                HStack {
                    Spacer()
                    Button("Add profile", systemImage: "plus") { editing = IdentityProfile(label: "", name: "", email: "") }
                }
            } header: { Text("Profiles") } footer: {
                Text("Apply a profile to a repository from Identity & Hooks (⌘K, or the name under the commit message). It writes name, email and signing into that repository's own config; your global config stays as it is.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .sheet(item: $editing) { p in ProfileEditor(profile: p) { model.saveProfile($0) } }
        .confirmationDialog("Delete profile “\(deleting?.label ?? "")”?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
            Button("Delete profile", role: .destructive) { if let p = deleting { model.deleteProfile(p) } }
        } message: { Text("Only the saved profile is removed. Repositories that used it keep their name, email and signing settings.") }
    }

    func details(_ p: IdentityProfile) -> String {
        var parts: [String] = []
        if let s = p.signing { parts.append(s.isOff ? "signing off" : "signs with \(s.setup.method.title)") } else { parts.append("global signing") }
        if !p.match.isEmpty { parts.append("suggested for “\(p.match)”") }
        return parts.joined(separator: " · ")
    }
}

/// Add or edit a profile, including how it signs.
struct ProfileEditor: View {
    @Environment(\.dismiss) var dismiss
    @State var profile: IdentityProfile
    let save: (IdentityProfile) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(profile.label.isEmpty ? "New profile" : "Edit \(profile.label)").font(.title3.weight(.semibold))
            Form {
                TextField("Profile name", text: $profile.label, prompt: Text("Work"))
                TextField("Author name", text: $profile.name, prompt: Text("Your Name"))
                TextField("Email", text: $profile.email, prompt: Text("you@company.com"))
                TextField("Suggest for", text: $profile.match, prompt: Text("github.com/your-org or ~/Work"))
                    .help("When a repository's remote URL or folder contains this text, Committo suggests this profile")
                SigningChoice(signing: $profile.signing)
            }
            .formStyle(.grouped)
            ForEach(profile.problems, id: \.self) { Label($0, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { save(profile); dismiss() }.keyboardShortcut(.defaultAction).disabled(!profile.problems.isEmpty)
            }
        }
        .padding(20).frame(width: 520)
    }
}

/// Picks how a profile signs: inherit the global setting, off, an SSH key file, a 1Password key, or a GPG key.
struct SigningChoice: View {
    @Binding var signing: ProfileSigning?
    @State private var sshKeys: [SSHKey] = []
    @State private var agentKeys: [AgentKey] = []
    @State private var gpgKeys: [GPGKey] = []

    enum Kind: String, CaseIterable, Identifiable {
        case global, off, sshFile, onePassword, gpg
        var id: String { rawValue }
        var title: String {
            switch self { case .global: "Use global setting"; case .off: "Don't sign"; case .sshFile: "SSH key file"; case .onePassword: "1Password"; case .gpg: "GPG" }
        }
    }

    var kind: Kind {
        guard let s = signing else { return .global }
        if s.isOff { return .off }
        if s.format == "ssh" { return s.setup.method == .onePassword ? .onePassword : .sshFile }
        return .gpg
    }

    var body: some View {
        Picker("Signing", selection: Binding(get: { kind }, set: { set($0) })) {
            ForEach(Kind.allCases) { Text($0.title).tag($0) }
        }
        switch kind {
        case .sshFile:
            Picker("Key", selection: keyBinding) {
                Text("Choose…").tag("")
                ForEach(sshKeys) { k in Text("\(k.privateKeyPath.lastPathComponent) · \(k.comment)").tag(k.publicKeyPath.path) }
            }
        case .onePassword:
            if !OnePassword.isInstalled { Label("1Password is not installed in /Applications.", systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange) }
            else if agentKeys.isEmpty { Text("No keys from 1Password's SSH agent. Turn the agent on in 1Password → Settings → Developer.").font(.caption).foregroundStyle(.secondary) }
            Picker("Key", selection: keyBinding) {
                Text("Choose…").tag("")
                ForEach(agentKeys) { k in Text("\(k.comment.isEmpty ? k.type : k.comment) · …\(k.blob.suffix(8))").tag(k.blob) }
            }
        case .gpg:
            if gpgKeys.isEmpty { Text(Shell.which("gpg") == nil ? "gpg is not installed (brew install gnupg)." : "No secret GPG keys found.").font(.caption).foregroundStyle(.secondary) }
            Picker("Key", selection: keyBinding) {
                Text("Choose…").tag("")
                ForEach(gpgKeys.filter(\.isUsable)) { k in Text("\(k.userIDs.first ?? k.shortID) · \(k.algorithm) · \(k.shortID)").tag(k.fingerprint) }
            }
        case .global, .off: EmptyView()
        }
        if kind != .global && kind != .off {
            Toggle("Sign tags too", isOn: Binding(get: { signing?.signTags ?? false }, set: { signing?.signTags = $0 }))
        }
        Color.clear.frame(height: 0).task { await load() }
    }

    var keyBinding: Binding<String> { Binding(get: { signing?.key ?? "" }, set: { signing?.key = $0 }) }

    func set(_ k: Kind) {
        let tags = signing?.signTags ?? false
        switch k {
        case .global: signing = nil
        case .off: signing = .off
        case .sshFile: signing = ProfileSigning(format: "ssh", key: sshKeys.first?.publicKeyPath.path ?? "", signTags: tags)
        case .onePassword: signing = ProfileSigning(format: "ssh", key: agentKeys.first?.blob ?? "", program: OnePassword.signer, signTags: tags)
        case .gpg: signing = ProfileSigning(format: "openpgp", key: gpgKeys.first(where: \.isUsable)?.fingerprint ?? "", program: Shell.which("gpg"), signTags: tags)
        }
    }

    func load() async {
        sshKeys = Signing.sshKeys()
        gpgKeys = await Signing.gpgKeys()
        agentKeys = OnePassword.agentIsRunning ? await Signing.agentKeys(socket: OnePassword.agentSocket.path) : []
    }
}
