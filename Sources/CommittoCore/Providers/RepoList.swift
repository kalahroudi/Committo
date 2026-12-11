import Foundation

enum RepoPaging {
    static let perPage = 100

    static func collect(limit: Int, fetch: (_ page: Int, _ perPage: Int) async throws -> [RemoteRepo]) async throws -> [RemoteRepo] {
        var all: [RemoteRepo] = []
        var page = 1
        while all.count < limit {
            let batch = try await fetch(page, perPage)
            all += batch
            if batch.count < perPage { break }
            page += 1
        }
        return Array(all.prefix(limit))
    }
}

extension RemoteRepo {
    public var name: String { fullName.split(separator: "/").last.map(String.init) ?? fullName }
    public var owner: String { fullName.split(separator: "/").dropLast().joined(separator: "/") }

    public var sshURL: String? {
        guard let host = URL(string: htmlURL)?.host else { return nil }
        return "git@\(host):\(fullName).git"
    }
}

public enum RepoList {
    public static func filter(_ repos: [RemoteRepo], query: String) -> [RemoteRepo] {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return repos.sorted { $0.updatedAt > $1.updatedAt } }
        func score(_ r: RemoteRepo) -> Int? {
            let name = r.name.lowercased(), full = r.fullName.lowercased(), rest = ((r.description ?? "") + " " + (r.language ?? "")).lowercased()
            var total = 0
            for w in words {
                if name == w { total += 0 } else if name.hasPrefix(w) { total += 1 } else if name.contains(w) { total += 2 }
                else if full.contains(w) { total += 3 } else if rest.contains(w) { total += 4 } else { return nil }
            }
            return total
        }
        return repos.compactMap { r in score(r).map { (r, $0) } }
            .sorted { $0.1 != $1.1 ? $0.1 < $1.1 : $0.0.updatedAt > $1.0.updatedAt }.map(\.0)
    }
}
