import Foundation

/// How a profile signs commits; written to the repository's local config when the profile is applied.
public struct ProfileSigning: Codable, Hashable, Sendable {
    /// `ssh`, `openpgp`, or `none` to turn signing off in repositories that use the profile.
    public var format: String
    /// SSH: a key file path or a literal `ssh-ed25519 AAAA…` key. GPG: the key fingerprint.
    public var key: String
    /// `gpg.ssh.program` (1Password's `op-ssh-sign`) or `gpg.program`; nil uses git's default.
    public var program: String?
    public var signTags: Bool

    public init(format: String, key: String, program: String? = nil, signTags: Bool = false) {
        self.format = format; self.key = key; self.program = program; self.signTags = signTags
    }
    /// Signing turned off for the profile's repositories, whatever the global setting says.
    public static let off = ProfileSigning(format: "none", key: "")
    public var isOff: Bool { format == "none" }

    /// The setup this would produce, for `SigningSetup.method` and diagnosis.
    public var setup: SigningSetup {
        var s = SigningSetup(); s.format = format; s.key = key; s.program = program; s.signCommits = true; s.signTags = signTags
        return s
    }
}

/// A named commit identity (name, email, optional signing) that can be applied to a repository, such as "Work" and "Personal".
public struct IdentityProfile: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var label: String
    public var name: String
    public var email: String
    public var signing: ProfileSigning?
    /// Suggests this profile for repositories whose remote URL or folder contains this text, such as `github.com/acme` or `~/Work`.
    public var match: String

    public init(id: UUID = UUID(), label: String, name: String, email: String, signing: ProfileSigning? = nil, match: String = "") {
        self.id = id; self.label = label; self.name = name; self.email = email; self.signing = signing; self.match = match
    }

    /// Reasons the profile can't be saved; empty when it is fine.
    public var problems: [String] {
        var p: [String] = []
        if label.trimmingCharacters(in: .whitespaces).isEmpty { p.append("Give the profile a name.") }
        if name.trimmingCharacters(in: .whitespaces).isEmpty { p.append("The author name is empty.") }
        let e = email.trimmingCharacters(in: .whitespaces)
        if e.isEmpty || !e.contains("@") || e.contains(where: \.isWhitespace) || e.contains("<") || e.contains(">") { p.append("“\(email)” is not an email address.") }
        if name.contains("<") || name.contains(">") || name.contains("\n") { p.append("The author name can't contain < > or line breaks.") }
        if let s = signing, !s.isOff, s.key.trimmingCharacters(in: .whitespaces).isEmpty { p.append("Choose a signing key, or turn signing off for this profile.") }
        return p
    }

    // Older saved profiles may lack fields added later.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        label = try c.decodeIfPresent(String.self, forKey: .label) ?? ""
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        email = try c.decodeIfPresent(String.self, forKey: .email) ?? ""
        signing = try c.decodeIfPresent(ProfileSigning.self, forKey: .signing)
        match = try c.decodeIfPresent(String.self, forKey: .match) ?? ""
    }
}

/// The saved list of profiles. The app stores `encoded()` in its preferences.
public struct IdentityProfiles: Codable, Sendable, Equatable {
    public var profiles: [IdentityProfile] = []
    public init(_ profiles: [IdentityProfile] = []) { self.profiles = profiles }
    public init(data: Data?) { self = data.flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? Self() }
    /// The app's saved profiles, also from `committo mcp`, whose own preferences domain is a different one.
    public static func stored() -> IdentityProfiles {
        let app = "app.committo.mac"
        let defaults = Bundle.main.bundleIdentifier == app ? UserDefaults.standard : UserDefaults(suiteName: app)
        return IdentityProfiles(data: defaults?.data(forKey: "identityProfiles"))
    }
    public func encoded() -> Data { (try? JSONEncoder().encode(self)) ?? Data() }

    public mutating func upsert(_ p: IdentityProfile) {
        if let i = profiles.firstIndex(where: { $0.id == p.id }) { profiles[i] = p } else { profiles.append(p) }
    }
    public mutating func remove(_ id: UUID) { profiles.removeAll { $0.id == id } }

    /// The profile whose `match` text appears in a remote URL or the folder path; the longest match wins.
    /// `~` in a match means the home folder. Matching ignores case.
    public func suggestion(remoteURLs: [String], path: String, home: String = NSHomeDirectory()) -> IdentityProfile? {
        let haystacks = (remoteURLs + [path]).map { $0.lowercased() }
        return profiles.filter { p in
            let m = p.match.trimmingCharacters(in: .whitespaces)
            guard !m.isEmpty else { return false }
            let needle = (m.hasPrefix("~") ? home + m.dropFirst() : m).lowercased()
            return haystacks.contains { $0.contains(needle) }
        }.max { $0.match.count < $1.match.count }
    }

    /// The profile that the repository already uses: same email and name, and the same signing key when the profile signs.
    public func current(for identity: RepoIdentity) -> IdentityProfile? {
        profiles.first { p in
            p.email.caseInsensitiveCompare(identity.email ?? "") == .orderedSame && p.name == identity.name
                && (p.signing.map { $0.isOff ? !identity.signing.signCommits : ($0.key == identity.signing.key && identity.signing.signCommits) } ?? true)
        }
    }
}

/// Who commits in a repository and where each value comes from.
public struct RepoIdentity: Sendable, Equatable {
    public var name: String?
    public var email: String?
    /// Set in this repository's own config, not inherited from the global one.
    public var nameIsLocal = false
    public var emailIsLocal = false
    public var signing = SigningSetup()
    /// Any signing key set in this repository's own config.
    public var signingIsLocal = false
    public var isComplete: Bool { !(name ?? "").isEmpty && !(email ?? "").isEmpty }
    public var hasLocalOverrides: Bool { nameIsLocal || emailIsLocal || signingIsLocal }
    public init() {}
}

extension GitRepository {
    /// Local signing keys `apply` writes and `clearLocalIdentity` removes.
    static let localSigningKeys = ["gpg.format", "user.signingkey", "commit.gpgsign", "tag.gpgsign", "gpg.program", "gpg.ssh.program"]

    /// Effective identity with its origin (`git config --show-scope`).
    public func identity() async -> RepoIdentity {
        func scoped(_ key: String) async -> (String, Bool)? {
            guard let out = try? await git(["config", "--show-scope", "--get", key]) else { return nil }
            let line = out.trimmingCharacters(in: .newlines)
            let parts = line.split(separator: "\t", maxSplits: 1).map(String.init)
            guard parts.count == 2, !parts[1].isEmpty else { return nil }
            return (parts[1], parts[0] == "local" || parts[0] == "worktree")
        }
        var r = RepoIdentity()
        if let (v, local) = await scoped("user.name") { r.name = v; r.nameIsLocal = local }
        if let (v, local) = await scoped("user.email") { r.email = v; r.emailIsLocal = local }
        r.signing = await Signing.current(in: self)
        for k in Self.localSigningKeys where !r.signingIsLocal {
            if let v = try? await git(["config", "--local", "--get", k]), !v.isEmpty { r.signingIsLocal = true }
        }
        return r
    }

    /// Writes the profile into this repository's local config. Without `signing` the repository goes back to the global
    /// signing setup; `.off` turns signing off here. SSH keys are added to the effective allowed-signers file, or to
    /// `.git/allowed_signers` when none is configured.
    public func apply(_ profile: IdentityProfile) async throws {
        if let p = profile.problems.first { throw SigningError(message: p) }
        try await git(["config", "--local", "user.name", profile.name])
        try await git(["config", "--local", "user.email", profile.email])
        guard let s = profile.signing, !s.isOff else {
            for k in Self.localSigningKeys { _ = try? await git(["config", "--local", "--unset-all", k]) }
            if profile.signing?.isOff == true {
                try await git(["config", "--local", "commit.gpgsign", "false"])
                try await git(["config", "--local", "tag.gpgsign", "false"])
            }
            return
        }
        if s.format == "ssh" {
            let publicKey = try sshPublicKey(for: s.key)
            let effective = await Signing.current(in: self).allowedSignersFile.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            let file: URL
            if let effective { file = effective } else { file = try await localAllowedSigners() }
            try await Signing.configureSSHSigning(signingKey: s.key, publicKey: publicKey, program: s.program, email: profile.email,
                                                  scope: .local(self), signTags: s.signTags, allowedSigners: file, env: [:])
        } else {
            try await Signing.configureGPG(fingerprint: s.key, scope: .local(self), signTags: s.signTags, program: s.program)
        }
    }

    /// Removes the name, email and signing settings from this repository's config so the global ones apply again.
    public func clearLocalIdentity() async throws {
        for k in ["user.name", "user.email"] + Self.localSigningKeys + ["gpg.ssh.allowedSignersFile"] {
            _ = try? await git(["config", "--local", "--unset-all", k])
        }
    }

    /// The public key text for an SSH `user.signingkey`: the literal key, or the `.pub` next to a key file.
    func sshPublicKey(for key: String) throws -> String {
        if key.hasPrefix("key::") { return String(key.dropFirst(5)) }
        if key.hasPrefix("ssh-") || key.hasPrefix("ecdsa-") || key.hasPrefix("sk-") { return key }
        let path = (key as NSString).expandingTildeInPath
        let pub = path.hasSuffix(".pub") ? path : path + ".pub"
        guard let text = try? String(contentsOfFile: pub, encoding: .utf8), let line = text.split(separator: "\n").first else {
            throw SigningError(message: "The public key \(pub) could not be read.")
        }
        return String(line)
    }
}
