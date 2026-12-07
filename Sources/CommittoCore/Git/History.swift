import Foundation

/// What the History pane shows. Every field is applied by `git log` itself, so filters cover the
/// whole history rather than only the commits already loaded.
public struct HistoryFilter: Hashable, Sendable {
    public enum Scope: Hashable, Sendable {
        /// Every branch, remote branch and tag (`--all`).
        case all
        /// What `HEAD` can reach.
        case current
        /// One branch or other revision, e.g. `main` or `origin/feature`.
        case ref(String)
    }
    public var scope: Scope = .all
    /// Message text (case-insensitive) or a commit hash prefix.
    public var search = ""
    /// Author name or email (case-insensitive).
    public var author = ""
    /// A file or folder, relative to the repository root.
    public var path = ""

    public init(scope: Scope = .all, search: String = "", author: String = "", path: String = "") {
        self.scope = scope; self.search = search; self.author = author; self.path = path
    }

    static func clean(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
    /// True when no field hides commits, so every parent of a listed commit is listed too and the graph is whole.
    public var showsGraph: Bool { Self.clean(search) == nil && Self.clean(author) == nil && Self.clean(path) == nil }
    public var isDefault: Bool { self == HistoryFilter() }

    /// A search that could be an abbreviated or full commit hash.
    var hashCandidate: String? {
        guard let s = Self.clean(search)?.lowercased(), (4...64).contains(s.count), s.allSatisfy(\.isHexDigit) else { return nil }
        return s
    }
}

/// One page of history: the commits to show, where the next page starts, and whether there is one.
public struct HistoryPage: Sendable {
    public let commits: [Commit]
    /// `skip` to pass for the following page.
    public let nextSkip: Int
    public let isEnd: Bool
}

/// Paging state for one filter: where the next page starts and the graph layout so far, so each
/// page continues the lanes of the one before. Rows themselves stay with the caller; only the small
/// `layout` needs to cross to a background task.
public struct HistoryPager: Sendable {
    public let filter: HistoryFilter
    public private(set) var nextSkip = 0
    public private(set) var isEnd = false
    public var layout = CommitGraph.Layout()
    private var seen: Set<String> = []

    public init(filter: HistoryFilter) { self.filter = filter }

    /// Takes a page and returns its commits that are not already shown (history can move between pages).
    public mutating func admit(_ page: HistoryPage) -> [Commit] {
        nextSkip = page.nextSkip
        isEnd = page.isEnd
        return page.commits.filter { seen.insert($0.hash).inserted }
    }

    /// Rows for admitted commits, continuing `layout`. Pure, so it can run on a copy off the main actor.
    public static func rows(_ commits: [Commit], filter: HistoryFilter, layout: inout CommitGraph.Layout) -> [GraphRow] {
        filter.showsGraph ? layout.append(commits) : CommitGraph.flat(commits)
    }

    /// `admit` and `rows` in one step.
    public mutating func append(_ page: HistoryPage) -> [GraphRow] {
        let fresh = admit(page)
        return Self.rows(fresh, filter: filter, layout: &layout)
    }
}

extension GitRepository {
    /// One page of `git log` for `filter`, newest first in topological order.
    /// A search that names a commit hash puts that commit first on the first page, ahead of message matches.
    public func history(_ filter: HistoryFilter, skip: Int = 0, limit: Int = 400) async throws -> HistoryPage {
        var ref: String?
        switch filter.scope {
        case .all: ref = nil
        case .current: ref = "HEAD"
        case .ref(let r): ref = r
        }
        let path = HistoryFilter.clean(filter.path)
        // --follow only makes sense for one file; for a folder it would lose everything but renames.
        var follow = false
        if let path {
            var isDir: ObjCBool = false
            follow = FileManager.default.fileExists(atPath: url.appendingPathComponent(path).path, isDirectory: &isDir) && !isDir.boolValue
        }
        let search = HistoryFilter.clean(filter.search)
        let commits = try await log(limit: limit, skip: skip, all: ref == nil, path: path, follow: follow, ref: ref,
                                    search: search, author: HistoryFilter.clean(filter.author))
        var out = commits
        if skip == 0, let h = filter.hashCandidate, let hit = try? await commit(matching: h), !out.contains(where: { $0.hash == hit.hash }) {
            out.insert(hit, at: 0)
        }
        return HistoryPage(commits: out, nextSkip: skip + commits.count, isEnd: commits.count < limit)
    }

    /// The commit whose hash starts with `prefix`, if it names exactly one.
    func commit(matching prefix: String) async throws -> Commit? {
        let full = try await git(["rev-parse", "--verify", "--quiet", "--end-of-options", prefix + "^{commit}"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard full.lowercased().hasPrefix(prefix.lowercased()) else { return nil }
        return try await log(limit: 1, all: false, ref: full).first
    }
}
