import Foundation

extension ActionArgs {
    /// A ref, hash or branch name taken from an agent. Refuses anything git would read as an option.
    public func ref(_ k: String) throws -> String {
        let s = try require(k)
        if s.hasPrefix("-") || s.contains(" ") || s.contains("\n") { throw ProviderError(message: "'\(k)' is not a valid ref") }
        return s
    }
    public func optionalRef(_ k: String) throws -> String? { string(k) == nil ? nil : try ref(k) }
}

/// The hosting provider and `owner/repo` for a repository's `origin`, when an account for it exists.
public enum RemoteContext {
    public static func parse(_ remote: String) -> (kind: ProviderKind, host: String, path: String)? {
        var host = "", path = ""
        if remote.hasPrefix("git@") {
            let r = remote.dropFirst(4).split(separator: ":", maxSplits: 1)
            guard r.count == 2 else { return nil }
            host = String(r[0]); path = String(r[1])
        } else if let u = URL(string: remote), let h = u.host { host = u.scheme?.hasPrefix("http") == true ? u.port.map { "\(h):\($0)" } ?? h : h; path = String(u.path.dropFirst()) } else { return nil }
        if path.hasSuffix(".git") { path.removeLast(4) }
        let kind: ProviderKind = host.contains("github") ? .github : host.contains("gitlab") ? .gitlab : host.contains("bitbucket") ? .bitbucket
            : host.contains("azure") || host.contains("visualstudio") ? .azureDevOps : .gitea
        return (kind, host, path)
    }

    public static func resolve(_ repo: GitRepository) async -> (provider: HostingProvider, slug: String)? {
        guard let remote = await repo.remoteURL(), let (kind, host, path) = parse(remote),
              let acct = AccountStore.shared.all().first(where: { $0.provider == kind && $0.host == host }),
              let token = await AccountStore.shared.resolveToken(for: acct), let p = Providers.make(for: acct, token: token) else { return nil }
        return (p, path)
    }

    public static func require(_ repo: GitRepository) async throws -> (provider: HostingProvider, slug: String) {
        guard let c = await resolve(repo) else { throw ProviderError(message: "No connected account for this repository's remote. Add one in Committo → Settings → Accounts.") }
        return c
    }
}

enum Fmt {
    static func commits(_ c: [Commit]) -> String { c.map { "\($0.hash.prefix(7)) \($0.subject)" }.joined(separator: "\n") }
    static func refs(_ c: [CommitRef]) -> String { c.map { "\($0.hash.prefix(7)) \($0.subject)" }.joined(separator: "\n") }
    static func lines(_ l: [String], empty: String) -> String { l.isEmpty ? empty : l.joined(separator: "\n") }
}
