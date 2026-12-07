import Foundation

/// One top-level submodule of the open repository: what `.gitmodules` declares, what the superproject records,
/// and what is checked out. Nested submodules show when the submodule itself is opened as a repository.
public struct Submodule: Identifiable, Hashable, Sendable {
    public var id: String { path }
    /// `submodule.<name>` in `.gitmodules` (often the path, but not always).
    public let name: String
    public let path: String
    /// URL in `.gitmodules` (what everyone who clones gets).
    public let url: String?
    /// URL in `.git/config` once initialised (what fetches use). Differs from `url` until "Sync URLs".
    public let activeURL: String?
    /// `submodule.<name>.branch`, when set.
    public let branch: String?
    /// The commit the superproject records (index gitlink), nil when missing (e.g. listed in `.gitmodules` only).
    public let recorded: String?
    /// The commit checked out in the submodule, nil when it isn't initialised.
    public let checkedOut: String?
    public let state: SubmoduleState
    /// Uncommitted changes inside the submodule: tracked files modified.
    public let modified: Bool
    /// Untracked files inside the submodule.
    public let untracked: Bool

    public var initialised: Bool { state != .uninitialised }
    /// The working tree has changes of its own (not counting a different checked-out commit).
    public var dirty: Bool { modified || untracked }
    /// `.git/config` points somewhere other than `.gitmodules` says: `git submodule sync` fixes it.
    public var needsSync: Bool { initialised && url != nil && activeURL != nil && url != activeURL }

    public init(name: String, path: String, url: String?, activeURL: String?, branch: String?, recorded: String?, checkedOut: String?,
                state: SubmoduleState, modified: Bool, untracked: Bool) {
        self.name = name; self.path = path; self.url = url; self.activeURL = activeURL; self.branch = branch
        self.recorded = recorded; self.checkedOut = checkedOut; self.state = state; self.modified = modified; self.untracked = untracked
    }
}

/// Progress of `updateSubmodules(paths:)`: one event per top-level submodule.
public enum SubmoduleUpdateEvent: Sendable, Equatable {
    case started(path: String, index: Int, total: Int)
    case output(String)
    case finished(SubmoduleResult)
}

/// One `submodule.<name>.<key>` entry of `.gitmodules`.
struct GitmodulesEntry: Equatable {
    var name: String
    var path: String?
    var url: String?
    var branch: String?
}

extension GitRepository {
    /// Top-level submodules with their declared and active URLs, recorded and checked-out commits, and dirty state.
    /// Four git calls in total, whatever the number of submodules.
    public func submoduleList() async throws -> [Submodule] {
        let declared = try await gitmodulesEntries()
        // A gitlink without a `.gitmodules` entry makes `git submodule status` fail after printing the others; keep what it printed.
        let status = Clone.parseSubmoduleStatus(try await Shell.run("git", ["submodule", "status"], cwd: url).stdout)
        guard !declared.isEmpty || !status.isEmpty else { return [] }
        let paths = Set(declared.compactMap(\.path)).union(status.map(\.path)).sorted()

        async let idx = git(["ls-files", "-s", "-z", "--"] + paths)
        async let cfg = Shell.run("git", ["config", "-z", "--get-regexp", #"^submodule\..*\.url$"#], cwd: url)
        async let st = git(["status", "--porcelain=v2", "-z", "--ignore-submodules=none", "--"] + paths)
        let recorded = Self.parseGitlinks(try await idx)
        let active = Self.parseConfigURLs((try? await cfg)?.stdout ?? "")
        let dirt = Self.parseSubmoduleDirt(try await st)

        let byPath = Dictionary(declared.compactMap { e in e.path.map { ($0, e) } }, uniquingKeysWith: { a, _ in a })
        let statusByPath = Dictionary(status.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        return paths.map { p in
            let e = byPath[p], s = statusByPath[p]
            let name = e?.name ?? p
            let state = s?.state ?? .uninitialised
            let d = dirt[p]
            return Submodule(name: name, path: p, url: e?.url, activeURL: active[name], branch: e?.branch,
                             recorded: recorded[p] ?? (state == .uninitialised ? s?.commit : nil),
                             checkedOut: state == .uninitialised ? nil : s?.commit,
                             state: state, modified: d?.modified ?? false, untracked: d?.untracked ?? false)
        }
    }

    /// `git submodule update --init --recursive` for each given submodule (all when `paths` is nil), one at a time
    /// so a failing one never stops the others. Cancelling the consumer stops git.
    public func updateSubmodules(paths: [String]? = nil, gitConfig: [String: String] = [:]) -> AsyncThrowingStream<SubmoduleUpdateEvent, Error> {
        let repo = self
        return AsyncThrowingStream { cont in
            let task = Task {
                do {
                    var list = paths ?? []
                    if paths == nil { list = try await repo.submoduleList().map(\.path) }
                    let cfg = gitConfig.sorted { $0.key < $1.key }.flatMap { ["-c", "\($0.key)=\($0.value)"] }
                    for (i, p) in list.enumerated() {
                        try Task.checkCancellation()
                        cont.yield(.started(path: p, index: i, total: list.count))
                        var tail: [String] = []
                        do {
                            for try await line in Shell.stream("git", cfg + ["submodule", "update", "--init", "--recursive", "--progress", "--", p], cwd: repo.url) {
                                cont.yield(.output(line)); tail.append(line); if tail.count > 20 { tail.removeFirst() }
                            }
                            try Task.checkCancellation()
                            cont.yield(.finished(SubmoduleResult(path: p, error: nil)))
                        } catch is CancellationError { throw CancellationError() }
                        catch {
                            let why = tail.filter { $0.hasPrefix("fatal") || $0.hasPrefix("error") }.joined(separator: "\n")
                            cont.yield(.finished(SubmoduleResult(path: p, error: why.isEmpty ? (tail.last ?? error.localizedDescription) : why)))
                        }
                    }
                    cont.finish()
                } catch { cont.finish(throwing: error) }
            }
            cont.onTermination = { _ in task.cancel() }
        }
    }

    /// Copies URLs from `.gitmodules` into `.git/config` (and into nested submodules), after a submodule moved host.
    public func syncSubmodules(paths: [String] = []) async throws {
        try await git(["submodule", "sync", "--recursive", "--"] + paths)
    }

    /// The submodule's own working tree, to open as a repository.
    public func submoduleURL(_ s: Submodule) -> URL { url.appendingPathComponent(s.path, isDirectory: true) }

    func gitmodulesEntries() async throws -> [GitmodulesEntry] {
        guard FileManager.default.fileExists(atPath: url.appendingPathComponent(".gitmodules").path) else { return [] }
        let r = try await Shell.run("git", ["config", "-f", ".gitmodules", "-z", "--get-regexp", #"^submodule\."#], cwd: url)
        return Self.parseGitmodules(r.stdout)
    }

    // MARK: Parsing (pure)

    /// `git config -z --get-regexp '^submodule\.'` output: records "key\nvalue\0". Names may contain dots.
    static func parseGitmodules(_ text: String) -> [GitmodulesEntry] {
        var order: [String] = [], entries: [String: GitmodulesEntry] = [:]
        for rec in text.split(separator: "\0") {
            let parts = rec.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            let key = String(parts[0]), value = parts.count > 1 ? String(parts[1]) : ""
            guard key.hasPrefix("submodule."), let dot = key.lastIndex(of: "."), dot > key.index(key.startIndex, offsetBy: 9) else { continue }
            let name = String(key[key.index(key.startIndex, offsetBy: 10)..<dot]), field = key[key.index(after: dot)...]
            if entries[name] == nil { order.append(name); entries[name] = GitmodulesEntry(name: name) }
            switch field {
            case "path": entries[name]?.path = value
            case "url": entries[name]?.url = value
            case "branch": entries[name]?.branch = value
            default: break
            }
        }
        return order.compactMap { entries[$0] }
    }

    /// `submodule.<name>.url` values from `.git/config`, keyed by name.
    static func parseConfigURLs(_ text: String) -> [String: String] {
        var out: [String: String] = [:]
        for e in parseGitmodules(text) { if let u = e.url { out[e.name] = u } }
        return out
    }

    /// `git ls-files -s -z` records "160000 <sha> <stage>\t<path>"; keeps gitlinks (stage 0) by path.
    static func parseGitlinks(_ text: String) -> [String: String] {
        var out: [String: String] = [:]
        for rec in text.split(separator: "\0") {
            guard let tab = rec.firstIndex(of: "\t") else { continue }
            let meta = rec[..<tab].split(separator: " ")
            guard meta.count == 3, meta[0] == "160000", meta[2] == "0" else { continue }
            out[String(rec[rec.index(after: tab)...])] = String(meta[1])
        }
        return out
    }

    /// Submodule entries of `git status --porcelain=v2 -z`: the `S<c><m><u>` field says whether the commit changed,
    /// tracked files are modified, and untracked files exist.
    static func parseSubmoduleDirt(_ text: String) -> [String: (modified: Bool, untracked: Bool)] {
        var out: [String: (Bool, Bool)] = [:]
        for rec in text.split(separator: "\0") {
            let f = rec.split(separator: " ", maxSplits: 8, omittingEmptySubsequences: false)
            guard f.count == 9, f[0] == "1", f[2].count == 4, f[2].hasPrefix("S") else { continue }
            let sub = Array(f[2])
            out[String(f[8])] = (sub[2] == "M", sub[3] == "U")
        }
        return out
    }
}
