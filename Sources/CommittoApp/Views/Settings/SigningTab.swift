import SwiftUI
import CommittoCore

/// Commit signing wizard (SPEC §9): an SSH key file, a 1Password key or a GPG key; writes git's global config and
/// registers the public key with connected hosts.
struct SigningTab: View {
    @Environment(AppModel.self) var model
    enum Method: String, CaseIterable, Identifiable {
        case sshFile, onePassword, gpg
        var id: String { rawValue }
        var title: String { switch self { case .sshFile: "SSH key file"; case .onePassword: "1Password"; case .gpg: "GPG" } }
    }
    @State private var method: Method = .sshFile
    @State private var setup = SigningSetup()
    @State private var keys: [SSHKey] = []
    @State private var agentKeys: [AgentKey] = []
    @State private var gpgKeys: [GPGKey] = []
    @State private var selectedAgentKey = ""
    @State private var selectedGPGKey = ""
    @State private var selectedKey = ""
    @State private var email = ""
    @State private var status = ""
    @State private var busy = false
    @State private var uploadTarget: Account?

    var problems: [String] { Signing.diagnose(setup, email: email.isEmpty ? nil : email, gpgKeys: setup.method == .gpg ? gpgKeys : nil) }
    var chosen: SSHKey? { keys.first { $0.publicKeyPath.path == selectedKey } }
    var chosenAgent: AgentKey? { agentKeys.first { $0.blob == selectedAgentKey } }
    var chosenGPG: GPGKey? { gpgKeys.first { $0.fingerprint == selectedGPGKey } }
    /// Whether the picked key can be turned on and uploaded.
    var hasChoice: Bool {
        switch method { case .sshFile: chosen != nil; case .onePassword: chosenAgent != nil; case .gpg: chosenGPG != nil }
    }

    var body: some View {
        Form {
            SwiftUI.Section("Status") {
                if problems.isEmpty {
                    Label("Commits are signed and can be verified", systemImage: "checkmark.seal.fill").foregroundStyle(.green)
                } else {
                    ForEach(problems, id: \.self) { Label($0, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.callout) }
                }
            }
            SwiftUI.Section("Key") {
                Picker("Sign with", selection: $method) { ForEach(Method.allCases) { Text($0.title).tag($0) } }
                    .pickerStyle(.segmented)
                switch method {
                case .sshFile:
                    Picker("SSH key", selection: $selectedKey) {
                        Text("Choose…").tag("")
                        ForEach(keys) { k in Text("\(k.privateKeyPath.lastPathComponent) · \(k.type) \(k.comment)").tag(k.publicKeyPath.path) }
                    }
                case .onePassword:
                    if !OnePassword.isInstalled {
                        Label("1Password is not installed in /Applications.", systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.callout)
                    } else if !OnePassword.agentIsRunning {
                        Label("Turn on the SSH agent in 1Password → Settings → Developer, then reload.", systemImage: "info.circle").font(.callout)
                    }
                    Picker("1Password key", selection: $selectedAgentKey) {
                        Text("Choose…").tag("")
                        ForEach(agentKeys) { k in Text("\(k.comment.isEmpty ? k.type : k.comment) · \(k.type) …\(k.blob.suffix(8))").tag(k.blob) }
                    }
                    Text("1Password asks you to approve each signature (Touch ID). The private key never leaves 1Password.").font(.caption).foregroundStyle(.secondary)
                case .gpg:
                    if Shell.which("gpg") == nil {
                        Label("gpg is not installed. Install GnuPG (brew install gnupg) and reload.", systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.callout)
                    }
                    Picker("GPG key", selection: $selectedGPGKey) {
                        Text("Choose…").tag("")
                        ForEach(gpgKeys) { k in
                            Text("\(k.userIDs.first ?? k.shortID) · \(k.algorithm) · \(k.shortID)\(k.isUsable ? "" : k.isExpired ? " · expired" : " · can't sign")").tag(k.fingerprint)
                        }
                    }
                    if let k = chosenGPG, !email.isEmpty, !k.emails.contains(email.lowercased()) {
                        Label("This key has no user id for \(email), so hosts will not show your commits as verified.", systemImage: "exclamationmark.triangle")
                            .font(.caption).foregroundStyle(.orange)
                    }
                    Text("Create keys in Terminal with gpg --quick-gen-key, or in GPG Keychain. gpg.program is set to the full path of gpg.").font(.caption).foregroundStyle(.secondary)
                }
                TextField("Your commit email", text: $email, prompt: Text("you@example.com"))
                HStack {
                    if method == .sshFile { Button("Generate new key", systemImage: "key") { Task { await generate() } }.disabled(busy || email.isEmpty) }
                    Button("Reload", systemImage: "arrow.clockwise") { Task { await reload() } }.labelStyle(.iconOnly).help("Look for keys again")
                    Spacer()
                    Button("Turn off signing", role: .destructive) { Task { await turnOff() } }.disabled(!setup.signCommits)
                        .help("Sets commit.gpgsign and tag.gpgsign to false. Keys and allowed signers are kept.")
                    Button("Turn on signing", systemImage: "signature") { Task { await turnOn() } }.buttonStyle(.borderedProminent)
                        .disabled(busy || !hasChoice || (method != .gpg && email.isEmpty) || (method == .gpg && chosenGPG?.isUsable != true))
                }
                if method == .sshFile {
                    Text("New keys are ed25519 files in ~/.ssh with no passphrase. Add a passphrase with ssh-keygen -p and store it in the Keychain if you want one.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text("This sets signing for all repositories. Give one repository its own identity and key with a profile (Settings → Identities).")
                    .font(.caption).foregroundStyle(.secondary)
            }
            SwiftUI.Section("Verified badge on your hosts") {
                if model.accounts.isEmpty { Text("Connect an account first (Accounts tab).").foregroundStyle(.secondary) }
                ForEach(model.accounts) { a in
                    HStack {
                        Label("\(a.username) · \(a.host)", systemImage: a.provider.symbol)
                        Spacer()
                        Button(method == .gpg ? "Add GPG public key" : "Add public key as signing key", systemImage: "key") { uploadTarget = a }.disabled(!hasChoice)
                    }
                }
                Text("This uploads only the public key. Hosts show a Verified badge once the key is registered as a signing key.").font(.caption).foregroundStyle(.secondary)
            }
            if !status.isEmpty { Text(status).font(.callout).foregroundStyle(.secondary) }
        }
        .formStyle(.grouped)
        .task { await reload() }
        .confirmationDialog("Upload your public key to \(uploadTarget?.host ?? "")?", isPresented: Binding(get: { uploadTarget != nil }, set: { if !$0 { uploadTarget = nil } }), titleVisibility: .visible) {
            Button("Upload public key", systemImage: "icloud.and.arrow.up") { if let a = uploadTarget { Task { await upload(a) } } }
        } message: { Text("\(choiceName) (public half only) will be added to your account as a signing key.") }
    }

    var choiceName: String {
        switch method {
        case .sshFile: chosen?.privateKeyPath.lastPathComponent ?? ""
        case .onePassword: chosenAgent.map { $0.comment.isEmpty ? $0.type : $0.comment } ?? ""
        case .gpg: chosenGPG.map { "GPG key \($0.shortID)" } ?? ""
        }
    }

    func reload() async {
        setup = await Signing.current()
        keys = Signing.sshKeys()
        gpgKeys = await Signing.gpgKeys()
        agentKeys = OnePassword.agentIsRunning ? await Signing.agentKeys(socket: OnePassword.agentSocket.path) : []
        switch setup.method {
        case .onePassword, .sshAgent: method = .onePassword
        case .gpg where setup.key != nil: method = .gpg
        default: break
        }
        if selectedKey.isEmpty { selectedKey = keys.first { $0.publicKeyPath.path == setup.key }?.publicKeyPath.path ?? "" }
        if selectedAgentKey.isEmpty { selectedAgentKey = agentKeys.first { setup.key?.contains($0.blob) == true }?.blob ?? "" }
        if selectedGPGKey.isEmpty, let k = setup.key?.uppercased() {
            selectedGPGKey = gpgKeys.first { $0.fingerprint.uppercased().hasSuffix(k) || $0.keyID.uppercased().hasSuffix(k) }?.fingerprint ?? ""
        }
        if email.isEmpty, let r = try? await Shell.run("git", ["config", "--global", "--get", "user.email"]), r.ok {
            email = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    func generate() async {
        busy = true; defer { busy = false }
        var name = "committo_signing", n = 1
        while FileManager.default.fileExists(atPath: Signing.defaultSSHDirectory.appendingPathComponent(name).path) { n += 1; name = "committo_signing_\(n)" }
        do {
            let k = try await Signing.generateKey(at: Signing.defaultSSHDirectory.appendingPathComponent(name), comment: "Committo signing \(email)")
            await reload(); selectedKey = k.publicKeyPath.path; status = "Created \(k.privateKeyPath.path)"
        } catch { status = error.localizedDescription }
    }
    func turnOn() async {
        busy = true; defer { busy = false }
        do {
            switch method {
            case .sshFile:
                guard let k = chosen else { return }
                try await Signing.configureSSH(key: k, email: email, scope: .global)
            case .onePassword:
                guard let k = chosenAgent else { return }
                try await Signing.configureAgentKey(k, email: email, program: OnePassword.signer, scope: .global)
            case .gpg:
                guard let k = chosenGPG else { return }
                try await Signing.configureGPG(fingerprint: k.fingerprint, scope: .global)
            }
            status = "Signing with \(method.title) is on for all repos (git config --global)."
            await reload()
        } catch { status = error.localizedDescription }
    }
    func turnOff() async {
        do { try await Signing.disable(scope: .global); status = "Signing is off. Your key and allowed-signers file were kept."; await reload() }
        catch { status = error.localizedDescription }
    }
    func upload(_ a: Account) async {
        guard let token = AccountStore.shared.token(for: a), let provider = Providers.make(for: a, token: token) else { status = "No token for \(a.host)"; return }
        let title = "Committo – \(Host.current().localizedName ?? "Mac")"
        do {
            switch method {
            case .sshFile:
                guard let k = chosen else { return }
                try await provider.uploadSigningKey(title: title, publicKey: k.publicKey)
            case .onePassword:
                guard let k = chosenAgent else { return }
                try await provider.uploadSigningKey(title: title, publicKey: k.publicKey)
            case .gpg:
                guard let k = chosenGPG else { return }
                try await provider.uploadGPGKey(title: title, armoredKey: try await Signing.gpgPublicKey(fingerprint: k.fingerprint))
            }
            status = "Added to \(a.host)."
        } catch { status = "\(a.host): \(error.localizedDescription)" }
    }
}
