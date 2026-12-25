import Foundation

/// What the History pane shows. Every field is applied by `git log` itself, so filters cover the
/// whole history rather than only the commits already loaded.
public struct HistoryFilter: Hashable, Sendable, Codable {
    public enum Scope: Hashable, Sendable, Codable {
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
    /// Text searched in the changes themselves (pickaxe), not the messages.
    public var content = ""
    public var contentMode: ContentMode = .occurrences

    /// How `content` is matched against what each commit changed.
    public enum ContentMode: String, Hashable, Sendable, Codable, CaseIterable {
        /// `git log -S`: commits that add or remove an occurrence of the exact text (where it appeared or disappeared).
        case occurrences
        /// `git log -G`: commits whose added or removed lines match the regular expression.
        case regex
    }

    public init(scope: Scope = .all, search: String = "", author: String = "", path: String = "",
                content: String = "", contentMode: ContentMode = .occurrences) {
        self.scope = scope; self.search = search; self.author = author; self.path = path
        self.content = content; self.contentMode = contentMode
    }

    enum CodingKeys: String, CodingKey { case scope, search, author, path, content, contentMode }
    /// Every field is optional when decoding, so filters saved by an older version still load.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        scope = (try? c.decodeIfPresent(Scope.self, forKey: .scope)) ?? .all
        search = (try? c.decodeIfPresent(String.self, forKey: .search)) ?? ""
        author = (try? c.decodeIfPresent(String.self, forKey: .author)) ?? ""
        path = (try? c.decodeIfPresent(String.self, forKey: .path)) ?? ""
        content = (try? c.decodeIfPresent(String.self, forKey: .content)) ?? ""
        contentMode = (try? c.decodeIfPresent(ContentMode.self, forKey: .contentMode)) ?? .occurrences
    }

    /// The filter with a branch scope that no longer exists put back to all branches (after a delete or rename).
    public func resolved(knownRefs: Set<String>) -> HistoryFilter {
        var f = self
        if case .ref(let r) = scope, !knownRefs.contains(r) { f.scope = .all }
        return f
    }

    /// A problem with the content search, e.g. a regular expression git would reject; nil when it can run.
    public var contentProblem: String? {
        guard contentMode == .regex, let c = Self.clean(content) else { return nil }
        return (try? NSRegularExpression(pattern: c)) == nil ? "Not a valid regular expression" : nil
    }

    static func clean(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
    /// True when no field hides commits, so every parent of a listed commit is listed too and the graph is whole.
    public var showsGraph: Bool {
        Self.clean(search) == nil && Self.clean(author) == nil && Self.clean(path) == nil && Self.clean(content) == nil
    }
    public var isDefault: Bool { self == HistoryFilter() }

    /// A search that could be an abbreviated or full commit hash.
    var hashCandidate: String? {
        guard let s = Self.clean(search)?.lowercased(), (4...64).contains(s.count), s.allSatisfy(\.isHexDigit) else { return nil }
        return s
    }
}

/// The History filter last used in each repository, so reopening a repository shows the same view.
/// A plain value: the app keeps its `encoded()` form in user defaults. The oldest entries go past `limit`.
public struct HistoryFilterMemory: Sendable, Codable, Equatable {
    struct Entry: Sendable, Codable, Equatable { var filter: HistoryFilter; var used: Date }
    private var entries: [String: Entry] = [:]
    public var limit = 200

    public init() {}
    /// Decodes a saved memory; anything unreadable starts empty rather than failing.
    public init(data: Data?) {
        if let data, let m = try? JSONDecoder().decode(HistoryFilterMemory.self, from: data) { self = m }
    }
    public func encoded() -> Data { (try? JSONEncoder().encode(self)) ?? Data() }

    public var count: Int { entries.count }
    /// The saved filter for the repository at `repoPath`, or the default.
    public func filter(for repoPath: String) -> HistoryFilter { entries[repoPath]?.filter ?? HistoryFilter() }

    /// Saves `filter` for the repository; the default filter is not stored.
    public mutating func remember(_ filter: HistoryFilter, for repoPath: String, now: Date = Date()) {
        if filter.isDefault { entries[repoPath] = nil; return }
        entries[repoPath] = Entry(filter: filter, used: now)
        if entries.count > limit {
            for (k, _) in entries.sorted(by: { $0.value.used < $1.value.used }).prefix(entries.count - limit) { entries[k] = nil }
        }
    }
    public mutating func forget(_ repoPath: String) { entries[repoPath] = nil }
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

    /// Gives back the loaded pages nobody is looking at (memory pressure). Keeps the first `page` rows, and further
    /// down as far as the `anchor` row (the last one shown, plus half a page) and every `pinned` (selected) commit,
    /// with a pager that continues from there, so the list never goes blank and `loadMore` brings the rest back.
    /// Nil when nothing can be dropped, including a search naming a hash (its extra first row shifts the paging).
    public static func trim(_ rows: [GraphRow], filter: HistoryFilter, page: Int = 400, anchor: String? = nil,
                            pinned: Set<String> = []) -> (rows: [GraphRow], pager: HistoryPager)? {
        guard filter.hashCandidate == nil, rows.count > page else { return nil }
        var keep = page
        for (i, row) in rows.enumerated() {
            if row.id == anchor { keep = max(keep, i + 1 + page / 2) }
            if pinned.contains(row.id) { keep = max(keep, i + 1) }
        }
        guard keep < rows.count else { return nil }
        var pager = HistoryPager(filter: filter)
        // A new array and new layout state, so the dropped pages are really freed.
        let kept = pager.append(HistoryPage(commits: rows.prefix(keep).map(\.commit), nextSkip: keep, isEnd: false))
        return (kept, pager)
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
        let content = HistoryFilter.clean(filter.content).map { (text: $0, regex: filter.contentMode == .regex) }
        let commits = try await log(limit: limit, skip: skip, all: ref == nil, path: path, follow: follow, ref: ref,
                                    search: search, author: HistoryFilter.clean(filter.author), content: content)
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
