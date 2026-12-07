import Foundation

/// One configured remote, as `git remote -v` and `remote.<name>.*` describe it.
public struct Remote: Identifiable, Hashable, Sendable {
    public var id: String { name }
    public let name: String
    public let fetchURL: String
    /// Where pushes go: `remote.<name>.pushurl` when set, else the fetch URL.
    public let pushURL: String
    /// True when the push URL is set apart from the fetch URL.
    public var hasSeparatePushURL: Bool { pushURL != fetchURL }
    /// `remote.<name>.prune`: nil when unset (git then follows `fetch.prune`).
    public let pruneOnFetch: Bool?
    public init(name: String, fetchURL: String, pushURL: String, pruneOnFetch: Bool?) {
        self.name = name; self.fetchURL = fetchURL; self.pushURL = pushURL; self.pruneOnFetch = pruneOnFetch
    }
}

public enum RemoteError: LocalizedError, Equatable, Sendable {
    case invalidName(String, reason: String)
    case nameTaken(String)
    case invalidURL(String, reason: String)
    case notFound(String)
    case noSuchRemoteBranch(String)

    public var errorDescription: String? {
        switch self {
        case .invalidName(let n, let why): "“\(n)” can't be a remote name: \(why)."
        case .nameTaken(let n): "A remote named \(n) already exists."
        case .invalidURL(let u, let why): "“\(u)” isn't a usable remote URL: \(why)."
        case .notFound(let n): "There is no remote named \(n)."
        case .noSuchRemoteBranch(let b): "\(b) hasn't been fetched. Fetch first, or push to create it."
        }
    }
}

/// What removing or renaming a remote touches.
public struct RemoteImpact: Sendable, Equatable {
    /// Local branches whose upstream is on this remote (`branch.<b>.remote`).
    public let trackingBranches: [String]
    /// How many remote-tracking refs (`refs/remotes/<name>/*`) go away or are renamed.
    public let remoteTrackingRefs: Int
}

extension GitRepository {
    // MARK: Validation (pure; the sheet shows these before git is asked)

    /// Why `name` can't be a remote name, or nil when it can. Mirrors `git check-ref-format` for `refs/remotes/<name>`.
    public static func remoteNameProblem(_ name: String) -> String? {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if n.isEmpty { return "it is empty" }
        if n.contains(where: { $0.isWhitespace }) { return "it contains spaces" }
        if n.hasPrefix("-") { return "it starts with -" }
        if n.contains("/") { return "it contains /" }
        if n.contains("..") || n.hasSuffix(".lock") || n.hasSuffix(".") || n.hasPrefix(".") { return "git doesn't allow that form" }
        if n.contains(where: { "~^:?*[\\@{".contains($0) }) { return "it contains a character git doesn't allow" }
        if n.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f }) { return "it contains control characters" }
        return nil
    }

    /// Why `url` can't be a remote URL, or nil when it looks usable: http(s), ssh, git, file URLs, scp-like `user@host:path`, or a local path.
    public static func remoteURLProblem(_ url: String) -> String? {
        let u = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if u.isEmpty { return "it is empty" }
        if u.contains(where: { $0.isWhitespace }) { return "it contains spaces" }
        if u.hasPrefix("-") { return "it starts with -" }
        if let r = u.range(of: "://") {
            let scheme = u[..<r.lowerBound].lowercased()
            let known = ["http", "https", "ssh", "git", "file", "ftp", "ftps"]
            guard known.contains(scheme) || scheme.hasPrefix("git+") || scheme.hasSuffix("+ssh") else { return "unknown scheme \(scheme)" }
            if scheme != "file" && u[r.upperBound...].isEmpty { return "the host is missing" }
            return nil
        }
        if u.hasPrefix("/") || u.hasPrefix("./") || u.hasPrefix("../") || u.hasPrefix("~") { return nil }   // local path
        if let colon = u.firstIndex(of: ":"), colon != u.startIndex, !u[..<colon].contains("/") {
            return u[u.index(after: colon)...].isEmpty ? "the path after : is missing" : nil                   // scp-like
        }
        return "use https://…, ssh://…, user@host:path or a folder path"
    }

    // MARK: Reading

    /// Every remote with its fetch and push URLs and prune setting, in `git remote` order.
    public func remoteList() async throws -> [Remote] {
        let names = try await remotes()
        var cfg: [String: [String]] = [:]
        if let out = try? await git(["config", "--get-regexp", "^remote\\."]) {
            for line in out.split(separator: "\n") {
                let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
                if parts.count == 2 { cfg[parts[0].lowercased(), default: []].append(parts[1]) }
            }
        }
        return names.map { n in
            let key = "remote.\(n.lowercased())."
            let fetch = cfg[key + "url"]?.first ?? ""
            let push = cfg[key + "pushurl"]?.first ?? fetch
            let prune = cfg[key + "prune"]?.last.map { ["true", "yes", "on", "1"].contains($0.lowercased()) }
            return Remote(name: n, fetchURL: fetch, pushURL: push, pruneOnFetch: prune)
        }
    }

    /// What removing (or renaming) `remote` affects: local branches tracking it and its remote-tracking refs.
    public func remoteImpact(_ remote: String) async throws -> RemoteImpact {
        guard try await remotes().contains(remote) else { throw RemoteError.notFound(remote) }
        let fmt = "%(refname:short)%1f%(upstream:remotename)"
        let tracking = try await git(["for-each-ref", "--format=" + fmt, "refs/heads"]).split(separator: "\n").compactMap { line -> String? in
            let f = line.components(separatedBy: GitParse.us)
            return f.count == 2 && f[1] == remote ? f[0] : nil
        }
        let refs = try await remoteBranchNames(remote).count
        return RemoteImpact(trackingBranches: tracking.sorted(), remoteTrackingRefs: refs)
    }

    // MARK: Writing

    public func addRemote(_ name: String, url: String, fetch: Bool = false) async throws {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines), u = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if let p = Self.remoteNameProblem(n) { throw RemoteError.invalidName(n, reason: p) }
        if let p = Self.remoteURLProblem(u) { throw RemoteError.invalidURL(u, reason: p) }
        if try await remotes().contains(n) { throw RemoteError.nameTaken(n) }
        try await git(["remote", "add", "--", n, u])
        if fetch { try await git(["fetch", "--", n]) }
    }

    /// Renames the remote, its remote-tracking refs and every branch's upstream setting (git does all three).
    public func renameRemote(_ name: String, to new: String) async throws {
        let n = new.trimmingCharacters(in: .whitespacesAndNewlines)
        if let p = Self.remoteNameProblem(n) { throw RemoteError.invalidName(n, reason: p) }
        let all = try await remotes()
        guard all.contains(name) else { throw RemoteError.notFound(name) }
        if all.contains(n) { throw RemoteError.nameTaken(n) }
        try await git(["remote", "rename", "--", name, n])
    }

    /// Removes the remote: its remote-tracking refs go, and branches tracking it lose their upstream. Local branches stay.
    public func removeRemote(_ name: String) async throws {
        guard try await remotes().contains(name) else { throw RemoteError.notFound(name) }
        try await git(["remote", "remove", "--", name])
    }

    /// Sets the fetch URL, or with `push` the separate push URL. A nil/empty push URL removes it (pushes use the fetch URL again).
    public func setRemoteURL(_ name: String, url: String?, push: Bool = false) async throws {
        guard try await remotes().contains(name) else { throw RemoteError.notFound(name) }
        let u = url?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if push && u.isEmpty {
            _ = try? await git(["config", "--unset-all", "remote.\(name).pushurl"])
            return
        }
        if let p = Self.remoteURLProblem(u) { throw RemoteError.invalidURL(u, reason: p) }
        if push {
            try await git(["config", "--replace-all", "remote.\(name).pushurl", u])
        } else {
            try await git(["remote", "set-url", "--", name, u])
        }
    }

    /// Whether fetching `name` prunes remote-tracking refs whose branch was deleted on the remote (`remote.<name>.prune`).
    public func setPruneOnFetch(_ name: String, _ prune: Bool) async throws {
        guard try await remotes().contains(name) else { throw RemoteError.notFound(name) }
        try await git(["config", "remote.\(name).prune", prune ? "true" : "false"])
    }

    /// Fetches one remote. `prune` nil follows the remote's own setting.
    public func fetch(remote: String, prune: Bool? = nil) async throws {
        var a = ["fetch"]
        if let prune { a.append(prune ? "--prune" : "--no-prune") }
        try await git(a + ["--", remote])
    }

    // MARK: Upstream

    /// Makes `branch` (default: current) track `upstream` (`origin/main`). The remote branch must have been fetched.
    public func setUpstream(_ upstream: String, for branch: String? = nil) async throws {
        let b = try await resolveLocalBranch(branch)
        guard await revParse("refs/remotes/\(upstream)") != nil else { throw RemoteError.noSuchRemoteBranch(upstream) }
        try await git(["branch", "--set-upstream-to=\(upstream)", "--", b])
    }

    /// Stops `branch` (default: current) tracking anything. A no-op when it has no upstream.
    public func unsetUpstream(for branch: String? = nil) async throws {
        let b = try await resolveLocalBranch(branch)
        guard await upstream(of: b) != nil else { return }
        try await git(["branch", "--unset-upstream", "--", b])
    }
}
