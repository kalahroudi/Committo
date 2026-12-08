import Foundation

public struct RecentRepo: Codable, Identifiable, Hashable, Sendable {
    public var id: String { path }
    public let path: String
    public var lastOpened: Date
    public var pinned: Bool = false
    /// A user-made group the repository is filed under in the switcher (nil: not grouped).
    public var group: String?
    public var url: URL { URL(fileURLWithPath: path) }
    public var name: String { url.lastPathComponent }
}

public struct RepoSummary: Identifiable, Sendable {
    public var id: String { repo.id }
    public let repo: GitRepository
    public var branch: String
    public var dirty: Int
    public var ahead: Int
    public var behind: Int
    public var lastActivity: Date?
    public var pinned = false
    public var group: String?
}

/// One titled block of the repository switcher: pinned first, then groups by name, then the rest by recency.
public struct RepoSection: Identifiable, Sendable, Equatable {
    public enum Kind: Hashable, Sendable { case pinned, group(String), recent }
    public var id: Kind { kind }
    public let kind: Kind
    public var repos: [RecentRepo]
    public var title: String {
        switch kind { case .pinned: "Pinned"; case .group(let g): g; case .recent: "Recent" }
    }

    /// Pinned and grouped repositories are always listed; ungrouped ones are cut to `recentLimit`.
    /// A pinned repository that is also grouped shows under Pinned only.
    public static func sections(_ repos: [RecentRepo], recentLimit: Int = 12) -> [RepoSection] {
        let byRecency = repos.sorted { $0.lastOpened > $1.lastOpened }
        var out: [RepoSection] = []
        let pinned = byRecency.filter(\.pinned)
        if !pinned.isEmpty { out.append(RepoSection(kind: .pinned, repos: pinned)) }
        let grouped = Dictionary(grouping: byRecency.filter { !$0.pinned && $0.group != nil }) { $0.group! }
        for name in grouped.keys.sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending }) {
            out.append(RepoSection(kind: .group(name), repos: grouped[name]!))
        }
        let rest = byRecency.filter { !$0.pinned && $0.group == nil }.prefix(recentLimit)
        if !rest.isEmpty { out.append(RepoSection(kind: .recent, repos: Array(rest))) }
        return out
    }
}

/// Persists recents and discovers repos on disk. Shared by the app and the MCP server.
public final class RepoStore: Sendable {
    public static let shared = RepoStore()
    private let file: URL
    /// Changes and the save that follows them happen under one lock, so the file always matches some recent state.
    private let recents: Locked<[RecentRepo]>

    public static var supportDirectory: URL {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Committo")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    public init(file: URL = RepoStore.supportDirectory.appendingPathComponent("recents.json")) {
        self.file = file
        recents = Locked((try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([RecentRepo].self, from: $0) } ?? [])
    }

    public func all() -> [RecentRepo] {
        recents.value.sorted { ($0.pinned ? 1 : 0, $0.lastOpened) > ($1.pinned ? 1 : 0, $1.lastOpened) }
    }
    public func touch(_ url: URL) {
        recents.withLock { list in
            if let i = list.firstIndex(where: { $0.path == url.path }) { list[i].lastOpened = Date() }
            else { list.append(RecentRepo(path: url.path, lastOpened: Date())) }
            save(list)
        }
    }
    public func togglePin(_ r: RecentRepo) {
        recents.withLock { list in
            if let i = list.firstIndex(where: { $0.path == r.path }) { list[i].pinned.toggle(); save(list) }
        }
    }
    public func setPinned(_ path: String, _ pinned: Bool) {
        recents.withLock { list in
            if let i = list.firstIndex(where: { $0.path == path }) { list[i].pinned = pinned; save(list) }
        }
    }
    /// Files a repository under `group` (trimmed; empty or nil takes it out of its group).
    public func setGroup(_ path: String, _ group: String?) {
        let g = group?.trimmingCharacters(in: .whitespacesAndNewlines)
        recents.withLock { list in
            if let i = list.firstIndex(where: { $0.path == path }) { list[i].group = (g?.isEmpty ?? true) ? nil : g; save(list) }
        }
    }
    /// Renames a group on every repository in it; renaming onto an existing group merges the two.
    public func renameGroup(_ old: String, to new: String) {
        let n = new.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty else { return }
        recents.withLock { list in
            for i in list.indices where list[i].group == old { list[i].group = n }
            save(list)
        }
    }
    /// Ungroups every repository in `group`; the repositories stay in the list.
    public func dissolveGroup(_ group: String) {
        recents.withLock { list in
            for i in list.indices where list[i].group == group { list[i].group = nil }
            save(list)
        }
    }
    public func groups() -> [String] {
        Set(recents.value.compactMap(\.group)).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
    public func sections(recentLimit: Int = 12) -> [RepoSection] { RepoSection.sections(recents.value, recentLimit: recentLimit) }
    /// Puts back a removed entry as it was (pin, group, last opened).
    public func restore(_ r: RecentRepo) {
        recents.withLock { list in
            list.removeAll { $0.path == r.path }; list.append(r); save(list)
        }
    }
    public func remove(_ r: RecentRepo) { recents.withLock { list in list.removeAll { $0.path == r.path }; save(list) } }
    private func save(_ list: [RecentRepo]) { try? JSONEncoder().encode(list).write(to: file, options: .atomic) }

    /// Finds repos under common dev folders (depth-limited) and merges them in, ordered by recent .git activity.
    public func discover(roots: [URL]? = nil, maxDepth: Int = 3) -> [RecentRepo] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let roots = roots ?? ["Developer", "Code", "code", "Projects", "projects", "src", "dev", "Documents/GitHub", "GitHub", "repos"].map { home.appendingPathComponent($0) }
        var found: [RecentRepo] = []
        let fm = FileManager.default
        func walk(_ dir: URL, depth: Int) {
            if GitRepository.isRepository(dir) {
                let head = dir.appendingPathComponent(".git/HEAD")
                let m = (try? fm.attributesOfItem(atPath: head.path)[.modificationDate] as? Date) ?? .distantPast
                found.append(RecentRepo(path: dir.path, lastOpened: m)); return
            }
            guard depth < maxDepth, let kids = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else { return }
            for k in kids where (try? k.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                if ["node_modules", "Pods", ".build", "build", "Library"].contains(k.lastPathComponent) { continue }
                walk(k, depth: depth + 1)
            }
        }
        for r in roots where fm.fileExists(atPath: r.path) { walk(r, depth: 0) }
        recents.withLock { list in
            for f in found where !list.contains(where: { $0.path == f.path }) { list.append(f) }
            save(list)
        }
        return all()
    }

    public func summary(_ r: RecentRepo) async -> RepoSummary? {
        let repo = GitRepository(url: r.url)
        guard let st = try? await repo.status() else { return nil }
        return RepoSummary(repo: repo, branch: st.branch, dirty: st.changes.count, ahead: st.ahead, behind: st.behind,
                           lastActivity: await repo.headDate(), pinned: r.pinned, group: r.group)
    }
}
