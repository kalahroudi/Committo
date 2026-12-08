import Foundation

public enum SignatureStatus: String, Sendable, Hashable {
    case valid = "G", bad = "B", unknownKey = "U", expired = "X", expiredKey = "Y", revoked = "R", cannotCheck = "E", unsigned = "N"
    public var isSigned: Bool { self != .unsigned }
    /// Shown as the green "verified" badge.
    public var isVerified: Bool { self == .valid }
}

public struct SignatureInfo: Sendable, Hashable {
    public let status: SignatureStatus
    /// Principal from the allowed-signers file (SSH) or the user id (GPG).
    public let signer: String?
    public let key: String?
}

public struct SigningSetup: Sendable, Equatable {
    /// `ssh`, `openpgp` or `x509` (git's `gpg.format`; `openpgp` when unset).
    public var format = "openpgp"
    public var key: String?
    public var signCommits = false
    public var signTags = false
    public var allowedSignersFile: String?
    /// The signing program for the format: `gpg.ssh.program` for SSH (1Password's `op-ssh-sign`), `gpg.program` for GPG.
    public var program: String?
    public var isConfigured: Bool { signCommits && key?.isEmpty == false }
    public init() {}

    /// How commits are signed, read from the format, key and program.
    public var method: SigningMethod {
        switch format {
        case "ssh":
            if let program, program.hasSuffix(OnePassword.signerName) { return .onePassword }
            if let key, key.hasPrefix("ssh-") || key.hasPrefix("key::") || key.hasPrefix("ecdsa-") || key.hasPrefix("sk-") { return .sshAgent }
            return .sshKeyFile
        case "x509": return .x509
        default: return .gpg
        }
    }
}

/// The ways Committo can set up signing. `x509` (S/MIME via gpgsm) is read and shown but not set up.
public enum SigningMethod: String, Codable, Sendable, CaseIterable, Identifiable {
    case sshKeyFile, onePassword, sshAgent, gpg, x509
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .sshKeyFile: "SSH key file"
        case .onePassword: "1Password"
        case .sshAgent: "SSH agent key"
        case .gpg: "GPG"
        case .x509: "X.509 (gpgsm)"
        }
    }
}

/// A secret GPG key that can sign, from `gpg --list-secret-keys --with-colons`.
public struct GPGKey: Identifiable, Hashable, Sendable {
    public var id: String { fingerprint }
    public let keyID: String
    public let fingerprint: String
    /// `ed25519`, `rsa4096`, `nistp256` …
    public let algorithm: String
    /// `Name <email>` strings, primary first.
    public let userIDs: [String]
    public let created: Date?
    public let expires: Date?
    public let canSign: Bool
    public let isRevoked: Bool
    public let isExpired: Bool
    public var isUsable: Bool { canSign && !isRevoked && !isExpired }
    /// The addresses inside the user ids, lowercased.
    public var emails: [String] {
        userIDs.compactMap { uid in
            guard let lo = uid.lastIndex(of: "<"), let hi = uid.lastIndex(of: ">"), lo < hi else { return uid.contains("@") ? uid.lowercased() : nil }
            return String(uid[uid.index(after: lo)..<hi]).lowercased()
        }
    }
    public var shortID: String { String(keyID.suffix(16)) }

    /// Parses `--with-colons` output. Keys without a fingerprint line are skipped.
    public static func parse(colons: String, now: Date = Date()) -> [GPGKey] {
        struct Draft { var f: [String]; var fpr: String?; var uids: [String] = [] }
        var drafts: [Draft] = []
        var inPrimary = false
        for line in colons.split(separator: "\n", omittingEmptySubsequences: true) {
            let f = line.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
            switch f.first {
            case "sec": drafts.append(Draft(f: f)); inPrimary = true
            case "ssb", "sub": inPrimary = false
            case "fpr": if inPrimary, drafts.last?.fpr == nil, f.count > 9 { drafts[drafts.count - 1].fpr = f[9] }
            case "uid":
                guard !drafts.isEmpty, f.count > 9, f[1] != "r" else { continue }
                drafts[drafts.count - 1].uids.append(unescape(f[9]))
            default: continue
            }
        }
        return drafts.compactMap { d in
            guard let fpr = d.fpr, d.f.count > 6 else { return nil }
            let f = d.f
            func date(_ s: String) -> Date? { TimeInterval(s).map(Date.init(timeIntervalSince1970:)) }
            let expires = date(f[6])
            let caps = f.count > 11 ? f[11] : ""
            let algo: String
            switch f[3] {
            case "1", "2", "3": algo = "rsa\(f[2])"
            case "17": algo = "dsa\(f[2])"
            default: algo = f.count > 16 && !f[16].isEmpty ? f[16] : "algorithm \(f[3])"
            }
            return GPGKey(keyID: f[4], fingerprint: fpr, algorithm: algo, userIDs: d.uids, created: date(f[5]), expires: expires,
                          canSign: caps.contains("S") || caps.contains("s"), isRevoked: f[1] == "r",
                          isExpired: f[1] == "e" || (expires.map { $0 < now } ?? false))
        }
    }

    /// `--with-colons` escapes `:` and other bytes as `\xNN`.
    static func unescape(_ s: String) -> String {
        guard s.contains("\\x") else { return s }
        let u = Array(s.utf8)
        var bytes: [UInt8] = [], k = 0
        while k < u.count {
            if u[k] == UInt8(ascii: "\\"), k + 3 < u.count, u[k + 1] == UInt8(ascii: "x"),
               let b = UInt8(String(decoding: u[(k + 2)...(k + 3)], as: UTF8.self), radix: 16) {
                bytes.append(b); k += 4
            } else { bytes.append(u[k]); k += 1 }
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}

/// A public key offered by an SSH agent (`ssh-add -L`), such as 1Password's.
public struct AgentKey: Identifiable, Hashable, Sendable {
    public var id: String { blob }
    /// `type base64 comment` as the agent lists it.
    public let publicKey: String
    public var type: String { publicKey.split(separator: " ").first.map(String.init) ?? "" }
    /// `type base64`, what `user.signingkey` and the allowed-signers file hold.
    public var blob: String { publicKey.split(separator: " ").prefix(2).joined(separator: " ") }
    public var comment: String { publicKey.split(separator: " ", maxSplits: 2).dropFirst(2).first.map(String.init) ?? "" }

    /// One key per line; lines that are not keys (such as "The agent has no identities.") are skipped.
    public static func parse(_ text: String) -> [AgentKey] {
        text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { line in
            let t = line.split(separator: " ").first.map(String.init) ?? ""
            return line.split(separator: " ").count >= 2 && (t.hasPrefix("ssh-") || t.hasPrefix("ecdsa-") || t.hasPrefix("sk-"))
        }.map { AgentKey(publicKey: $0) }
    }
}

/// Where 1Password keeps its SSH agent and its signing helper on macOS.
public enum OnePassword {
    public static let signerName = "op-ssh-sign"
    public static let signer = "/Applications/1Password.app/Contents/MacOS/op-ssh-sign"
    public static var agentSocket: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Group Containers/2BUA8C4S2C.com.1password/t/agent.sock")
    }
    public static var isInstalled: Bool { FileManager.default.isExecutableFile(atPath: signer) }
    public static var agentIsRunning: Bool { FileManager.default.fileExists(atPath: agentSocket.path) }
}

public struct SSHKey: Identifiable, Hashable, Sendable {
    public var id: String { publicKeyPath.path }
    public let privateKeyPath: URL
    public let publicKeyPath: URL
    public let type: String           // ssh-ed25519, ecdsa-sha2-nistp256, ssh-rsa ...
    public let publicKey: String      // "ssh-ed25519 AAAA… comment"
    public let comment: String
    public var fingerprintBlob: String { publicKey.split(separator: " ").dropFirst().first.map(String.init) ?? "" }
}

public struct SigningError: LocalizedError, Sendable {
    public let message: String
    public var errorDescription: String? { message }
}

public enum SigningScope: Sendable {
    case global
    case local(GitRepository)
}

/// Commit signing setup (SPEC §9): find or generate an SSH key, write git's signing config, maintain the allowed-signers
/// file that makes SSH signatures verifiable, and read back per-commit verification.
/// `env` lets tests redirect git's global config (`GIT_CONFIG_GLOBAL`, `HOME`).
public enum Signing {
    public static var defaultSSHDirectory: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh") }
    public static var defaultGlobalAllowedSigners: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/git/allowed_signers")
    }

    // MARK: Reading

    /// Effective signing configuration: for a repo this resolves local over global like git itself.
    public static func current(in repo: GitRepository? = nil, env: [String: String] = [:]) async -> SigningSetup {
        func get(_ key: String) async -> String? {
            var args = ["config"]
            if repo == nil { args.append("--global") }
            args += ["--get", key]
            guard let r = try? await Shell.run("git", args, cwd: repo?.url, env: env), r.ok else { return nil }
            let v = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            return v.isEmpty ? nil : v
        }
        func flag(_ key: String) async -> Bool { await get(key)?.lowercased() == "true" }
        var s = SigningSetup()
        s.format = await get("gpg.format") ?? "openpgp"
        s.key = await get("user.signingkey")
        s.signCommits = await flag("commit.gpgsign")
        s.signTags = await flag("tag.gpgsign")
        s.allowedSignersFile = await get("gpg.ssh.allowedSignersFile")
        s.program = await get(s.format == "ssh" ? "gpg.ssh.program" : s.format == "x509" ? "gpg.x509.program" : "gpg.program")
        return s
    }

    /// SSH public keys found in `directory` (default `~/.ssh`).
    public static func sshKeys(in directory: URL = defaultSSHDirectory) -> [SSHKey] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return urls.filter { $0.pathExtension == "pub" }.sorted { $0.lastPathComponent < $1.lastPathComponent }.compactMap { pub in
            guard let line = (try? String(contentsOf: pub, encoding: .utf8))?.split(separator: "\n").first.map(String.init) else { return nil }
            let parts = line.split(separator: " ", maxSplits: 2).map(String.init)
            guard parts.count >= 2, parts[0].hasPrefix("ssh-") || parts[0].hasPrefix("ecdsa-") || parts[0].hasPrefix("sk-") else { return nil }
            let priv = pub.deletingPathExtension()
            guard FileManager.default.fileExists(atPath: priv.path) else { return nil }
            return SSHKey(privateKeyPath: priv, publicKeyPath: pub, type: parts[0], publicKey: line, comment: parts.count > 2 ? parts[2] : "")
        }
    }

    // MARK: Generating and configuring

    /// Creates an ed25519 key pair at `url` (private) and `url.pub`. Refuses to overwrite an existing key.
    /// A passphrase passed here is visible to local processes in the argument list while `ssh-keygen` runs; prefer an empty
    /// passphrase plus the macOS Keychain/agent, or generate in Terminal if that matters.
    public static func generateKey(at url: URL, comment: String, passphrase: String = "") async throws -> SSHKey {
        guard Shell.which("ssh-keygen") != nil else { throw SigningError(message: "ssh-keygen was not found") }
        let pub = URL(fileURLWithPath: url.path + ".pub")
        guard !FileManager.default.fileExists(atPath: url.path), !FileManager.default.fileExists(atPath: pub.path) else {
            throw SigningError(message: "A key already exists at \(url.path)")
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        _ = try await Shell.check("ssh-keygen", ["-t", "ed25519", "-N", passphrase, "-C", comment, "-f", url.path, "-q"])
        guard let key = sshKeys(in: url.deletingLastPathComponent()).first(where: { $0.privateKeyPath.lastPathComponent == url.lastPathComponent }) else {
            throw SigningError(message: "ssh-keygen did not produce a readable key")
        }
        return key
    }

    /// Writes git's signing configuration for SSH signing and registers the key as an allowed signer for `email`.
    /// For `.local` scope the allowed-signers file lives inside the repo's `.git`; for `.global` it is `allowedSigners`.
    public static func configureSSH(key: SSHKey, email: String, scope: SigningScope, signTags: Bool = false,
                                    allowedSigners: URL? = nil, env: [String: String] = [:]) async throws {
        try await configureSSHSigning(signingKey: key.publicKeyPath.path, publicKey: key.publicKey, program: nil, email: email,
                                      scope: scope, signTags: signTags, allowedSigners: allowedSigners, env: env)
    }

    /// SSH signing with a key held by an agent: the key is written literally into `user.signingkey`. With `program`
    /// (1Password's `op-ssh-sign`) that program signs; without it, `ssh-keygen` asks the agent in `SSH_AUTH_SOCK`.
    public static func configureAgentKey(_ key: AgentKey, email: String, program: String?, scope: SigningScope, signTags: Bool = false,
                                         allowedSigners: URL? = nil, env: [String: String] = [:]) async throws {
        try await configureSSHSigning(signingKey: key.blob, publicKey: key.publicKey, program: program, email: email,
                                      scope: scope, signTags: signTags, allowedSigners: allowedSigners, env: env)
    }

    static func configureSSHSigning(signingKey: String, publicKey: String, program: String?, email: String, scope: SigningScope,
                                    signTags: Bool, allowedSigners: URL?, env: [String: String]) async throws {
        let file: URL
        switch scope {
        case .global: file = allowedSigners ?? defaultGlobalAllowedSigners
        case .local(let repo):
            if let allowedSigners { file = allowedSigners } else { file = try await repo.localAllowedSigners() }
        }
        try addAllowedSigner(file: file, principal: email, publicKey: publicKey)
        var set: [(String, String)] = [
            ("gpg.format", "ssh"), ("user.signingkey", signingKey), ("commit.gpgsign", "true"),
            ("tag.gpgsign", signTags ? "true" : "false"), ("gpg.ssh.allowedSignersFile", file.path),
        ]
        if let program { set.append(("gpg.ssh.program", program)) }
        try await writeConfig(scope: scope, set: set, unset: program == nil ? ["gpg.ssh.program"] : [], env: env)
    }

    /// GPG signing with `key` (by fingerprint). `gpg.program` is set to the full path of gpg so commits sign the same
    /// way from Terminal and from apps that start without Homebrew on their PATH.
    public static func configureGPG(fingerprint: String, scope: SigningScope, signTags: Bool = false, program: String? = nil,
                                    env: [String: String] = [:]) async throws {
        guard !fingerprint.isEmpty, fingerprint.allSatisfy(\.isHexDigit) else { throw SigningError(message: "“\(fingerprint)” is not a GPG key fingerprint") }
        let gpg = program ?? Shell.which("gpg")
        guard let gpg else { throw SigningError(message: "gpg was not found. Install GnuPG (for example `brew install gnupg`) first.") }
        try await writeConfig(scope: scope, set: [
            ("gpg.format", "openpgp"), ("user.signingkey", fingerprint), ("commit.gpgsign", "true"),
            ("tag.gpgsign", signTags ? "true" : "false"), ("gpg.program", gpg),
        ], unset: [], env: env)
    }

    static func writeConfig(scope: SigningScope, set: [(String, String)], unset: [String], env: [String: String]) async throws {
        var base = ["config"]; var cwd: URL?
        switch scope { case .global: base.append("--global"); case .local(let r): base.append("--local"); cwd = r.url }
        for (k, v) in set { _ = try await Shell.check("git", base + [k, v], cwd: cwd, env: env) }
        for k in unset { _ = try? await Shell.run("git", base + ["--unset-all", k], cwd: cwd, env: env) }      // exit 5 = not set
    }

    /// Secret GPG keys on this Mac (`GNUPGHOME` in `env` redirects, for tests). Empty when gpg is missing.
    public static func gpgKeys(env: [String: String] = [:]) async -> [GPGKey] {
        guard Shell.which("gpg") != nil,
              let r = try? await Shell.run("gpg", ["--batch", "--list-secret-keys", "--with-colons", "--fixed-list-mode"], env: env), r.ok else { return [] }
        return GPGKey.parse(colons: r.stdout)
    }

    /// The ASCII-armored public half of a GPG key, for uploading to a host.
    public static func gpgPublicKey(fingerprint: String, env: [String: String] = [:]) async throws -> String {
        let out = try await Shell.check("gpg", ["--batch", "--armor", "--export", fingerprint], env: env)
        guard out.contains("BEGIN PGP PUBLIC KEY BLOCK") else { throw SigningError(message: "gpg has no public key for \(fingerprint)") }
        return out
    }

    /// Keys offered by the SSH agent at `socket` (1Password's when nil and it runs, else `SSH_AUTH_SOCK`).
    public static func agentKeys(socket: String? = nil) async -> [AgentKey] {
        guard Shell.which("ssh-add") != nil else { return [] }
        var env: [String: String] = [:]
        if let socket { env["SSH_AUTH_SOCK"] = socket }
        else if OnePassword.agentIsRunning { env["SSH_AUTH_SOCK"] = OnePassword.agentSocket.path }
        guard let r = try? await Shell.run("ssh-add", ["-L"], env: env) else { return [] }
        return AgentKey.parse(r.stdout)
    }

    /// Turns commit signing off without deleting the key or the allowed-signers file.
    public static func disable(scope: SigningScope, env: [String: String] = [:]) async throws {
        var args = ["config"]; var cwd: URL?
        switch scope { case .global: args.append("--global"); case .local(let r): args.append("--local"); cwd = r.url }
        _ = try await Shell.check("git", args + ["commit.gpgsign", "false"], cwd: cwd, env: env)
        _ = try await Shell.check("git", args + ["tag.gpgsign", "false"], cwd: cwd, env: env)
    }

    /// Adds `principal namespaces="git" <key>` unless that principal+key pair is already present. Returns true if the file changed.
    @discardableResult
    public static func addAllowedSigner(file: URL, principal: String, publicKey: String) throws -> Bool {
        let blob = publicKey.split(separator: " ").prefix(2).joined(separator: " ")       // "type base64", comment dropped
        guard !principal.contains(where: \.isWhitespace), !principal.isEmpty else { throw SigningError(message: "Invalid signer email: \(principal)") }
        let existing = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        let already = existing.split(separator: "\n").contains { $0.hasPrefix(principal + " ") && $0.contains(blob) }
        if already { return false }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let sep = existing.isEmpty || existing.hasSuffix("\n") ? "" : "\n"
        try (existing + sep + "\(principal) namespaces=\"git\" \(blob)\n").write(to: file, atomically: true, encoding: .utf8)
        return true
    }

    // MARK: Diagnosing

    /// Human-readable problems that would make signed commits fail or show as unverified. Empty means ready.
    /// Pass `gpgKeys` (from `gpgKeys()`) to also check that a GPG signing key exists and has not expired.
    public static func diagnose(_ setup: SigningSetup, email: String?, gpgKeys: [GPGKey]? = nil) -> [String] {
        var problems: [String] = []
        if !setup.signCommits { problems.append("Commit signing is off (commit.gpgsign is not true).") }
        guard let key = setup.key, !key.isEmpty else { problems.append("No signing key is configured (user.signingkey)."); return problems }
        let program = setup.program.map { ($0 as NSString).expandingTildeInPath }
        if let program, program.contains("/"), !FileManager.default.isExecutableFile(atPath: program) {
            problems.append(program.hasSuffix(OnePassword.signerName)
                ? "1Password's signing helper was not found at \(program). Install 1Password or choose another key."
                : "The signing program \(program) does not exist.")
        }
        switch setup.format {
        case "ssh":
            if !key.hasPrefix("ssh-") && !key.hasPrefix("key::") && !key.hasPrefix("ecdsa-") && !key.hasPrefix("sk-") {
                if !FileManager.default.fileExists(atPath: (key as NSString).expandingTildeInPath) { problems.append("The signing key file \(key) does not exist.") }
            }
            if let f = setup.allowedSignersFile {
                if !FileManager.default.fileExists(atPath: (f as NSString).expandingTildeInPath) { problems.append("The allowed-signers file \(f) does not exist, so signatures cannot be verified.") }
                else if let email, let content = try? String(contentsOfFile: (f as NSString).expandingTildeInPath, encoding: .utf8), !content.contains(email) {
                    problems.append("\(email) is not in the allowed-signers file, so your commits will show as unverified.")
                }
            } else { problems.append("gpg.ssh.allowedSignersFile is not set, so signatures cannot be verified locally.") }
            if program == nil, Shell.which("ssh-keygen") == nil { problems.append("The ssh-keygen tool was not found.") }
        case "x509":
            if program == nil, Shell.which("gpgsm") == nil { problems.append("The gpgsm tool was not found.") }
        default:
            if program == nil, Shell.which("gpg") == nil { problems.append("The gpg tool was not found.") }
            if let gpgKeys {
                let k = key.uppercased().replacingOccurrences(of: "0X", with: "").replacingOccurrences(of: "!", with: "")
                let found = gpgKeys.first { $0.fingerprint.uppercased().hasSuffix(k) || $0.keyID.uppercased().hasSuffix(k) || $0.emails.contains(key.lowercased()) }
                if let found {
                    if found.isRevoked { problems.append("The GPG key \(found.shortID) is revoked.") }
                    else if found.isExpired { problems.append("The GPG key \(found.shortID) has expired. Extend it with gpg --quick-set-expire, or choose another key.") }
                    else if !found.canSign { problems.append("The GPG key \(found.shortID) cannot sign.") }
                    else if let email, !found.emails.contains(email.lowercased()) {
                        problems.append("The GPG key \(found.shortID) has no user id for \(email), so hosts will not show your commits as verified.")
                    }
                } else { problems.append("No secret GPG key \(key) was found on this Mac.") }
            }
        }
        return problems
    }
}

extension GitRepository {
    /// `allowed_signers` in the repository's common git directory (shared by its worktrees).
    func localAllowedSigners() async throws -> URL {
        let dir = try await git(["rev-parse", "--path-format=absolute", "--git-common-dir"]).trimmingCharacters(in: .whitespacesAndNewlines)
        return URL(fileURLWithPath: dir).appendingPathComponent("allowed_signers")
    }

    /// Verification status for specific commits (call for the rows on screen, not the whole history: git verifies each
    /// signed commit by running ssh-keygen or gpg). Unsigned commits are reported as `.unsigned`.
    public func signatures(for hashes: [String]) async throws -> [String: SignatureInfo] {
        var out: [String: SignatureInfo] = [:]
        for chunk in stride(from: 0, to: hashes.count, by: 100).map({ Array(hashes[$0..<min($0 + 100, hashes.count)]) }) {
            let args = ["log", "--no-walk=unsorted", "--format=%H%x1f%G?%x1f%GS%x1f%GK%x1e"] + chunk
            for try await rec in gitRecords(args, separator: 0x1E) {
                let f = String(decoding: rec, as: UTF8.self).trimmingCharacters(in: .newlines).components(separatedBy: GitParse.us)
                guard f.count >= 4, f[0].count >= 40 else { continue }
                out[f[0]] = SignatureInfo(status: SignatureStatus(rawValue: f[1]) ?? .cannotCheck,
                                          signer: f[2].isEmpty ? nil : f[2], key: f[3].isEmpty ? nil : f[3])
            }
        }
        return out
    }
}
