import Foundation

/// The last synced pull requests of each repository, for browsing without a connection (SPEC §7.1).
public struct PullRequestCache: Sendable {
    let directory: URL
    public init(directory: URL? = nil) {
        self.directory = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Committo/pr-cache")
    }

    private func folder(_ host: String, _ slug: String) -> URL {
        let safe = "\(host)/\(slug)".addingPercentEncoding(withAllowedCharacters: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))) ?? "repo"
        return directory.appendingPathComponent(safe)
    }
    private func read<T: Decodable>(_ type: T.Type, _ url: URL) -> T? { (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(T.self, from: $0) } }
    private func write<T: Encodable>(_ value: T, _ url: URL) {
        // A cache that can't be written only costs offline browsing, so failures are ignored.
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? JSONEncoder().encode(value).write(to: url, options: .atomic)
    }

    public func save(_ prs: [PullRequest], host: String, slug: String) { write(prs, folder(host, slug).appendingPathComponent("list.json")) }
    public func pullRequests(host: String, slug: String) -> [PullRequest] { read([PullRequest].self, folder(host, slug).appendingPathComponent("list.json")) ?? [] }
    public func save(_ files: [PRFile], number: Int, host: String, slug: String) { write(files, folder(host, slug).appendingPathComponent("\(number).json")) }
    public func files(number: Int, host: String, slug: String) -> [PRFile]? { read([PRFile].self, folder(host, slug).appendingPathComponent("\(number).json")) }
}
