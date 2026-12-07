import Foundation

/// A tag with what the tag sheet and the move confirmation need.
public struct TagDetail: Sendable, Equatable {
    public let name: String
    /// The commit the tag points at.
    public let commit: String
    /// The tag object for annotated tags; equals `commit` for lightweight ones. This is what a remote stores.
    public let object: String
    public let isAnnotated: Bool
    /// The annotation message (annotated tags only).
    public let message: String?
}

/// Where a tag exists on the remotes, as `git ls-remote` reports it (asks the network).
public struct TagOnRemote: Sendable, Equatable {
    public let remote: String
    /// The object the remote's tag points at (a tag object for annotated tags).
    public let object: String
}

public enum TagError: LocalizedError, Equatable, Sendable {
    case invalidName(String)
    case exists(String)
    case notFound(String)
    case signingNotConfigured
    case remoteMoved(remote: String, tag: String)

    public var errorDescription: String? {
        switch self {
        case .invalidName(let n): "“\(n)” isn't a valid tag name."
        case .exists(let n): "A tag named \(n) already exists. Move it instead."
        case .notFound(let n): "There is no tag named \(n)."
        case .signingNotConfigured: "Signed tags need a signing key. Set one up in Settings → Signing."
        case .remoteMoved(let r, let t): "\(t) on \(r) changed since you looked, so nothing was overwritten. Check it and try again."
        }
    }
}

extension GitRepository {
    /// Valid as `refs/tags/<name>` (`git check-ref-format`).
    public func isValidTagName(_ name: String) async -> Bool {
        guard !name.isEmpty, !name.hasPrefix("-") else { return false }
        return (try? await git(["check-ref-format", "refs/tags/\(name)"])) != nil
    }

    public func tagDetail(_ name: String) async throws -> TagDetail {
        let fmt = "%(objectname)%1f%(objecttype)%1f%(*objectname)%1f%(contents)"
        let out = try await git(["for-each-ref", "--format=" + fmt, "refs/tags/\(name)"])
        let f = out.components(separatedBy: GitParse.us)
        guard f.count >= 4, !f[0].isEmpty else { throw TagError.notFound(name) }
        let annotated = f[1] == "tag"
        var msg = f[3...].joined(separator: GitParse.us)
        if let sig = msg.range(of: "-----BEGIN ") { msg = String(msg[..<sig.lowerBound]) }   // signed tags: drop the signature block
        msg = msg.trimmingCharacters(in: .whitespacesAndNewlines)
        return TagDetail(name: name, commit: annotated ? f[2] : f[0], object: f[0], isAnnotated: annotated, message: annotated ? msg : nil)
    }

    /// Whether `git tag -s` can sign here: a signing key is configured (SSH or GPG).
    public func canSignTags() async -> Bool {
        let s = await Signing.current(in: self)
        return s.key?.isEmpty == false
    }

    /// Creates a tag at `ref`. With a message it is annotated; `sign` makes it a signed annotated tag.
    /// With `force` an existing tag is replaced (see `moveTag`, which also keeps a backup).
    public func createTag(_ name: String, at ref: String = "HEAD", message: String? = nil, sign: Bool = false, force: Bool = false) async throws {
        guard await isValidTagName(name) else { throw TagError.invalidName(name) }
        if !force, (try? await git(["rev-parse", "--verify", "-q", "refs/tags/\(name)"])) != nil { throw TagError.exists(name) }
        if sign, !(await canSignTags()) { throw TagError.signingNotConfigured }
        let text = message?.trimmingCharacters(in: .whitespacesAndNewlines)
        let annotate = sign || text?.isEmpty == false
        // Without a message, tag.gpgSign would turn a lightweight tag into a signed one that needs a message.
        var a = annotate ? ["tag"] : ["-c", "tag.gpgSign=false", "tag"]
        if force { a.append("-f") }
        if sign { a.append("-s") } else if text?.isEmpty == false { a.append("-a") }
        if annotate { a += ["-F", "-"] }   // message on stdin: any text, no argument parsing surprises
        a += ["--", name, ref]
        try await git(a, stdin: (text?.isEmpty == false ? text! : name) + "\n")
    }

    /// Remotes that have `name`, and what they point it at. Asks each remote (network); a remote that can't be reached is skipped.
    public func remotesWithTag(_ name: String) async -> [TagOnRemote] {
        var out: [TagOnRemote] = []
        for r in (try? await remotes()) ?? [] {
            guard let s = try? await git(["ls-remote", "--tags", "--", r, "refs/tags/\(name)"]) else { continue }
            for line in s.split(separator: "\n") {
                let p = line.split(separator: "\t")
                if p.count == 2, p[1] == "refs/tags/\(name)" { out.append(TagOnRemote(remote: r, object: String(p[0]))) }
            }
        }
        return out
    }

    /// Points an existing tag at `ref`. Annotated tags stay annotated (with `message`, or the old message when nil);
    /// signed when `sign`. The old tag object is kept as a backup ref first. Returns the backup ref.
    @discardableResult
    public func moveTag(_ name: String, to ref: String, message: String? = nil, sign: Bool = false) async throws -> String {
        let old = try await tagDetail(name)
        let backup = try await createBackup(label: "tag-\(name)", sha: old.object)
        let msg = old.isAnnotated || sign ? (message ?? old.message ?? name) : message
        do { try await createTag(name, at: ref, message: msg, sign: sign, force: true) }
        catch { _ = try? await git(["update-ref", "-d", backup]); throw error }
        return backup
    }

    /// Replaces the tag on `remote` with the local one. Leased: refused if the remote's tag isn't `expected` (what you reviewed).
    /// `expected` nil means the remote must not have the tag yet.
    public func forcePushTag(_ name: String, remote: String, expected: String?) async throws {
        let ref = "refs/tags/\(name)"
        do { try await git(["push", "--force-with-lease=\(ref):\(expected ?? "")", "--", remote, "\(ref):\(ref)"]) }
        catch let e as ShellError where e.result.stderr.contains("stale info") || e.result.stderr.contains("rejected") {
            throw TagError.remoteMoved(remote: remote, tag: name)
        }
    }
}
