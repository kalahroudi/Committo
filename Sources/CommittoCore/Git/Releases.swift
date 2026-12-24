import Foundation

// Tags and releases (SPEC §7.8): version bump, grouped notes, the tag timeline, publishing.

public struct SemVer: Comparable, Hashable, Sendable, CustomStringConvertible {
    public var prefix: String, major: Int, minor: Int, patch: Int
    public var prerelease: String?

    public init(major: Int, minor: Int, patch: Int, prefix: String = "v", prerelease: String? = nil) {
        self.major = major; self.minor = minor; self.patch = patch; self.prefix = prefix; self.prerelease = prerelease
    }

    /// Accepts `1.2.3`, `v1.2.3` and `v1.2.3-rc.1`.
    public init?(_ tag: String) {
        let p = tag.hasPrefix("v") ? "v" : ""
        let parts = tag.dropFirst(p.count).split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let n = parts[0].split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard n.count == 3, let a = n[0], let b = n[1], let c = n[2], a >= 0, b >= 0, c >= 0 else { return nil }
        self.init(major: a, minor: b, patch: c, prefix: p, prerelease: parts.count > 1 ? String(parts[1]) : nil)
    }

    public var description: String { "\(prefix)\(major).\(minor).\(patch)" + (prerelease.map { "-\($0)" } ?? "") }

    public static func < (a: SemVer, b: SemVer) -> Bool {
        if (a.major, a.minor, a.patch) != (b.major, b.minor, b.patch) { return (a.major, a.minor, a.patch) < (b.major, b.minor, b.patch) }
        // A pre-release comes before its release.
        switch (a.prerelease, b.prerelease) {
        case (nil, _): return false
        case (_, nil): return true
        case (let x?, let y?): return x.compare(y, options: .numeric) == .orderedAscending
        }
    }

    public func bumped(_ b: VersionBump) -> SemVer {
        switch b {
        case .major: SemVer(major: major + 1, minor: 0, patch: 0, prefix: prefix)
        case .minor: SemVer(major: major, minor: minor + 1, patch: 0, prefix: prefix)
        // Releasing a pre-release keeps its numbers.
        case .patch: SemVer(major: major, minor: minor, patch: prerelease == nil ? patch + 1 : patch, prefix: prefix)
        }
    }
}

public enum VersionBump: String, Sendable, CaseIterable, Comparable {
    case patch, minor, major
    private var rank: Int { switch self { case .patch: 0; case .minor: 1; case .major: 2 } }
    public static func < (a: VersionBump, b: VersionBump) -> Bool { a.rank < b.rank }
}

/// One change that goes into the notes: a commit, or a merged pull request.
public struct ReleaseChange: Equatable, Sendable {
    public enum Group: String, Sendable, CaseIterable {
        case breaking = "Breaking changes", features = "Features", fixes = "Fixes", docs = "Documentation", other = "Other changes"
    }
    public var hash: String
    public var subject: String
    /// Full message text, plus the messages of the commits a merged pull request brought in.
    public var body: String
    public var author: String
    public var pr: Int?
    public var prURL: String?
    public var labels: [String] = []

    public init(hash: String, subject: String, body: String = "", author: String = "", pr: Int? = nil, prURL: String? = nil, labels: [String] = []) {
        self.hash = hash; self.subject = subject; self.body = body; self.author = author; self.pr = pr; self.prURL = prURL; self.labels = labels
    }

    static func conventional(_ line: String) -> (type: String, scope: String?, breaking: Bool, text: String)? {
        guard let colon = line.range(of: ": ") else { return nil }
        var head = String(line[..<colon.lowerBound])
        let breaking = head.hasSuffix("!"); if breaking { head.removeLast() }
        var scope: String?
        if head.hasSuffix(")"), let open = head.firstIndex(of: "(") {
            scope = String(head[head.index(after: open)..<head.index(before: head.endIndex)]); head = String(head[..<open])
        }
        guard !head.isEmpty, head.allSatisfy({ $0.isLetter }) else { return nil }
        return (head.lowercased(), scope, breaking, String(line[colon.upperBound...]))
    }

    public var group: Group {
        let l = Set(labels.map { $0.lowercased() })
        let lines = [subject] + body.components(separatedBy: "\n")
        let parsed = lines.compactMap(Self.conventional)
        if parsed.contains(where: \.breaking) || body.contains("BREAKING CHANGE:") || body.contains("BREAKING-CHANGE:")
            || !l.isDisjoint(with: ["breaking", "breaking-change", "semver-major", "major"]) { return .breaking }
        let types = Set(parsed.map(\.type))
        if types.contains("feat") || !l.isDisjoint(with: ["feature", "enhancement", "semver-minor", "minor"]) { return .features }
        if types.contains("fix") || types.contains("perf") || !l.isDisjoint(with: ["bug", "fix", "semver-patch"]) { return .fixes }
        if types.contains("docs") || !l.isDisjoint(with: ["documentation", "docs"]) { return .docs }
        return .other
    }
}

public enum ReleaseNotes {
    /// The bump the changes call for. Before 1.0.0 a breaking change bumps the minor number.
    public static func suggestedBump(_ changes: [ReleaseChange], from previous: SemVer?) -> VersionBump {
        let groups = Set(changes.map(\.group))
        if groups.contains(.breaking) { return previous?.major == 0 ? .minor : .major }
        return groups.contains(.features) ? .minor : .patch
    }

    public static func suggestedVersion(after previous: SemVer?, bump: VersionBump) -> SemVer {
        previous?.bumped(bump) ?? SemVer(major: 0, minor: 1, patch: 0)
    }

    public static func markdown(_ changes: [ReleaseChange], contributors: [String]) -> String {
        var out: [String] = []
        for g in ReleaseChange.Group.allCases {
            let items = changes.filter { $0.group == g }
            if items.isEmpty { continue }
            out.append("## \(g.rawValue)")
            for c in items {
                var text = c.subject
                if let p = ReleaseChange.conventional(text) { text = (p.scope.map { "**\($0):** " } ?? "") + p.text }
                if let n = c.pr {
                    text = text.replacingOccurrences(of: " (#\(n))", with: "")
                    text += " (" + (c.prURL.map { "[#\(n)](\($0))" } ?? "#\(n)") + ")"
                }
                out.append("- \(text)")
            }
            out.append("")
        }
        if !contributors.isEmpty { out += ["## Contributors", contributors.joined(separator: ", ")] }
        return out.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Commit authors and co-authors, each once; agents are marked.
    static func contributors(_ people: [(name: String, email: String)]) -> [String] {
        var seen = Set<String>(), out: [String] = []
        for p in people {
            let kind = AgentKind.detect(author: p.name, email: p.email)
            let label = kind == .human ? p.name : "\(kind.displayName) (agent)"
            if !label.isEmpty, seen.insert(label).inserted { out.append(label) }
        }
        return out.sorted()
    }

    /// The pull or merge request a commit message names, as GitHub and GitLab write it.
    static func prNumber(subject: String, body: String) -> Int? {
        func first(_ pattern: String, _ s: String) -> Int? {
            guard let r = s.range(of: pattern, options: .regularExpression) else { return nil }
            return Int(s[r].filter(\.isNumber))
        }
        return first("^Merge pull request #[0-9]+", subject) ?? first("\\(#[0-9]+\\)$", subject) ?? first("See merge request [^ \n]*![0-9]+", body).flatMap { _ in
            body.range(of: "![0-9]+", options: .regularExpression).flatMap { Int(body[$0].dropFirst()) }
        }
    }
}

// MARK: Provider

public struct ReleaseInfo: Identifiable, Equatable, Sendable {
    public var id: String { tag }
    public let tag: String, name: String, url: String
    public let isDraft: Bool
    public let assets: Int
    /// nil where the provider doesn't count downloads (GitLab).
    public let downloads: Int?
}

public struct NewRelease: Equatable, Sendable {
    public var tag: String, name: String, notes: String
    public var draft: Bool, prerelease: Bool
    public init(tag: String, name: String, notes: String, draft: Bool = false, prerelease: Bool = false) {
        self.tag = tag; self.name = name; self.notes = notes; self.draft = draft; self.prerelease = prerelease
    }
}

/// What a merged pull request adds to the notes.
public struct ChangeMeta: Equatable, Sendable { public let title: String, labels: [String], url: String }

/// Releases (GitHub and GitLab first, SPEC §7.8).
public protocol ReleaseProvider: HostingProvider {
    var supportsDraftReleases: Bool { get }
    func releases(repo: String) async throws -> [ReleaseInfo]
    func createRelease(repo: String, _ release: NewRelease) async throws -> ReleaseInfo
    func changeMeta(repo: String, number: Int) async throws -> ChangeMeta
    /// Titles of open pull requests labelled `label`, as "#12 title".
    func openPullRequests(repo: String, label: String) async throws -> [String]
}

extension GitHubProvider: ReleaseProvider {
    public var supportsDraftReleases: Bool { true }
    func release(_ j: JSONValue) -> ReleaseInfo {
        let assets = j["assets"]?.array ?? []
        return ReleaseInfo(tag: j["tag_name"]?.string ?? "", name: j["name"]?.string ?? "", url: j["html_url"]?.string ?? "",
                           isDraft: j["draft"]?.bool ?? false, assets: assets.count, downloads: assets.reduce(0) { $0 + ($1["download_count"]?.int ?? 0) })
    }
    public func releases(repo: String) async throws -> [ReleaseInfo] {
        (try await HTTP.json(request("/repos/\(repo)/releases?per_page=100")).array ?? []).map(release)
    }
    public func createRelease(repo: String, _ r: NewRelease) async throws -> ReleaseInfo {
        release(try await HTTP.json(request("/repos/\(repo)/releases", method: "POST",
            body: ["tag_name": .string(r.tag), "name": .string(r.name), "body": .string(r.notes), "draft": .bool(r.draft), "prerelease": .bool(r.prerelease)])))
    }
    public func changeMeta(repo: String, number: Int) async throws -> ChangeMeta {
        let j = try await HTTP.json(request("/repos/\(repo)/pulls/\(number)"))
        return ChangeMeta(title: j["title"]?.string ?? "", labels: (j["labels"]?.array ?? []).compactMap { $0["name"]?.string }, url: j["html_url"]?.string ?? "")
    }
    public func openPullRequests(repo: String, label: String) async throws -> [String] {
        let q = label.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? label
        let j = try await HTTP.json(request("/repos/\(repo)/issues?state=open&labels=\(q)&per_page=50"))
        return (j.array ?? []).filter { $0["pull_request"] != nil }.map { "#\($0["number"]?.int ?? 0) \($0["title"]?.string ?? "")" }
    }
}

extension GitLabProvider: ReleaseProvider {
    public var supportsDraftReleases: Bool { false }
    func release(_ j: JSONValue) -> ReleaseInfo {
        ReleaseInfo(tag: j["tag_name"]?.string ?? "", name: j["name"]?.string ?? "", url: j["_links"]?["self"]?.string ?? "",
                    isDraft: false, assets: j["assets"]?["links"]?.array?.count ?? 0, downloads: nil)
    }
    public func releases(repo: String) async throws -> [ReleaseInfo] {
        (try await HTTP.json(request("/projects/\(enc(repo))/releases?per_page=100")).array ?? []).map(release)
    }
    public func createRelease(repo: String, _ r: NewRelease) async throws -> ReleaseInfo {
        if r.draft { throw ProviderError(message: "GitLab has no draft releases.") }
        return release(try await HTTP.json(request("/projects/\(enc(repo))/releases", method: "POST",
            body: ["tag_name": .string(r.tag), "name": .string(r.name), "description": .string(r.notes)])))
    }
    public func changeMeta(repo: String, number: Int) async throws -> ChangeMeta {
        let j = try await HTTP.json(request("/projects/\(enc(repo))/merge_requests/\(number)"))
        return ChangeMeta(title: j["title"]?.string ?? "", labels: (j["labels"]?.array ?? []).compactMap(\.string), url: j["web_url"]?.string ?? "")
    }
    public func openPullRequests(repo: String, label: String) async throws -> [String] {
        let q = label.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? label
        let j = try await HTTP.json(request("/projects/\(enc(repo))/merge_requests?state=opened&labels=\(q)&per_page=50"))
        return (j.array ?? []).map { "#\($0["iid"]?.int ?? 0) \($0["title"]?.string ?? "")" }
    }
}

// MARK: Draft, timeline, publish

public struct ReleaseDraft: Equatable, Sendable {
    public var target: String
    public var previousTag: String?
    public var previous: SemVer?
    public var bump: VersionBump
    public var changes: [ReleaseChange]
    public var contributors: [String]
    public var notes: String
    public var version: SemVer { ReleaseNotes.suggestedVersion(after: previous, bump: bump) }
}

/// Advice before publishing; nothing here blocks.
public struct ReleaseCheck: Identifiable, Equatable, Sendable {
    public enum State: Sendable, Equatable { case passed, failed, unknown }
    public var id: String { title }
    public let title: String, detail: String, state: State
}

public struct TagTimelineEntry: Identifiable, Equatable, Sendable {
    public var id: String { name }
    public let name: String, commit: String, date: Date
    public let isAnnotated: Bool
    /// The tag object carries a signature (not verified here).
    public let isSigned: Bool
    public let previous: String?
    public let commitsSincePrevious: Int
    public var release: ReleaseInfo?
}

public struct PublishedRelease: Equatable, Sendable {
    public let release: ReleaseInfo
    public let signed: Bool
}

extension GitRepository {
    public func tagTimeline(limit: Int = 30) async throws -> [TagTimelineEntry] {
        let fmt = "%(refname:strip=2)%1f%(objecttype)%1f%(objectname)%1f%(*objectname)%1f%(creatordate:unix)%1f%(if)%(contents:signature)%(then)signed%(end)%1e"
        let out = try await git(["for-each-ref", "--sort=-creatordate", "--count=\(limit)", "--format=" + fmt, "refs/tags"])
        var entries: [TagTimelineEntry] = []
        for record in out.components(separatedBy: "\u{1e}") {
            let f = record.trimmingCharacters(in: .newlines).components(separatedBy: GitParse.us)
            guard f.count == 6, !f[0].isEmpty else { continue }
            let annotated = f[1] == "tag", commit = annotated ? f[3] : f[2]
            let prev = (try? await git(["describe", "--tags", "--abbrev=0", "\(commit)^"]))?.trimmingCharacters(in: .whitespacesAndNewlines)
            let range = prev.map { "refs/tags/\($0)..\(commit)" } ?? commit
            let count = Int((try? await git(["rev-list", "--count", range, "--"]))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? 0
            entries.append(TagTimelineEntry(name: f[0], commit: commit, date: Date(timeIntervalSince1970: TimeInterval(f[4]) ?? 0), isAnnotated: annotated,
                                            isSigned: f[5] == "signed", previous: prev, commitsSincePrevious: count))
        }
        return entries
    }

    /// The highest version tag already in `target`'s history.
    public func latestVersionTag(mergedInto target: String) async throws -> (tag: String, version: SemVer)? {
        try await git(["tag", "--merged", target]).split(separator: "\n")
            .compactMap { l in SemVer(String(l)).map { (String(l), $0) } }.max { $0.1 < $1.1 }
    }

    private func rangeCommits(_ args: [String]) async throws -> [(hash: String, parents: [String], name: String, email: String, subject: String, body: String)] {
        let out = try await git(["log", "--format=%H%x1f%P%x1f%an%x1f%ae%x1f%s%x1f%b%x1e"] + args + ["--"])
        return out.components(separatedBy: "\u{1e}").compactMap { r in
            let f = r.trimmingCharacters(in: .newlines).components(separatedBy: GitParse.us)
            return f.count == 6 ? (f[0], f[1].split(separator: " ").map(String.init), f[2], f[3], f[4], f[5]) : nil
        }
    }

    /// Changes, suggested version and grouped notes since the last version tag. `provider` adds pull request titles and labels.
    public func releaseDraft(target: String = "HEAD", bump: VersionBump? = nil, provider: (ReleaseProvider, String)? = nil) async throws -> ReleaseDraft {
        let sha = try await git(["rev-parse", "--verify", "--end-of-options", "\(target)^{commit}"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let last = try await latestVersionTag(mergedInto: sha)
        let range = last.map { "refs/tags/\($0.tag)..\(sha)" } ?? sha
        var changes: [ReleaseChange] = []
        var people: [(String, String)] = []
        for c in try await rangeCommits(["--max-count=500", range]) where c.parents.count < 2 {
            people.append((c.name, c.email))
            for line in c.body.components(separatedBy: "\n") where line.lowercased().hasPrefix("co-authored-by:") {
                let v = line.dropFirst("co-authored-by:".count).split(separator: "<")
                if v.count == 2 { people.append((v[0].trimmingCharacters(in: .whitespaces), v[1].trimmingCharacters(in: CharacterSet(charactersIn: "> ")))) }
            }
        }
        // The first-parent line is what was merged; a merged pull request is one change, any other merge lists its commits.
        var lookups = 0
        for c in try await rangeCommits(["--first-parent", "--max-count=500", range]) {
            var pr = ReleaseNotes.prNumber(subject: c.subject, body: c.body)
            var found: [ReleaseChange] = []
            if c.parents.count > 1 {
                let inner = try await rangeCommits(["--no-merges", "--max-count=200", "\(c.parents[0])..\(c.parents[1])"])
                if pr != nil {
                    let title = c.body.components(separatedBy: "\n").first { !$0.isEmpty && !$0.hasPrefix("See merge request") } ?? inner.last?.subject ?? c.subject
                    found = [ReleaseChange(hash: c.hash, subject: title, body: inner.map { $0.subject + "\n" + $0.body }.joined(separator: "\n"), author: c.name, pr: pr)]
                } else {
                    found = inner.map { ReleaseChange(hash: $0.hash, subject: $0.subject, body: $0.body, author: $0.name, pr: ReleaseNotes.prNumber(subject: $0.subject, body: $0.body)) }
                }
            } else {
                found = [ReleaseChange(hash: c.hash, subject: c.subject, body: c.body, author: c.name, pr: pr)]
            }
            for var change in found {
                pr = change.pr
                if let n = pr, let (p, slug) = provider, lookups < 100 {
                    lookups += 1
                    if let m = try? await p.changeMeta(repo: slug, number: n) {
                        change.labels = m.labels; change.prURL = m.url
                        if c.parents.count > 1, !m.title.isEmpty { change.subject = m.title }
                    }
                }
                changes.append(change)
            }
        }
        let who = ReleaseNotes.contributors(people)
        return ReleaseDraft(target: sha, previousTag: last?.tag, previous: last?.version,
                            bump: bump ?? ReleaseNotes.suggestedBump(changes, from: last?.version), changes: changes, contributors: who,
                            notes: ReleaseNotes.markdown(changes, contributors: who))
    }

    /// SPEC §7.8 checks: CI on the commit, unsigned commits, security scan of the change, release blockers.
    public func releaseChecks(_ draft: ReleaseDraft, provider: (ReleaseProvider, String)?) async -> [ReleaseCheck] {
        var out: [ReleaseCheck] = []
        if let (p, slug) = provider, let runs = try? await p.checks(repo: slug, sha: draft.target), !runs.isEmpty {
            let bad = runs.filter { !["success", "neutral", "skipped"].contains($0.conclusion ?? "") }.map(\.name)
            out.append(.init(title: "CI", detail: bad.isEmpty ? "\(runs.count) passed." : "Not green: \(bad.joined(separator: ", "))", state: bad.isEmpty ? .passed : .failed))
        } else { out.append(.init(title: "CI", detail: "No checks reported for this commit.", state: .unknown)) }

        let range = draft.previousTag.map { "refs/tags/\($0)..\(draft.target)" } ?? draft.target
        if let s = try? await git(["log", "--max-count=500", "--format=%G?", range, "--"]) {
            let unsigned = s.split(separator: "\n").filter { $0 == "N" }.count
            out.append(.init(title: "Signed commits", detail: unsigned == 0 ? "All signed." : "\(unsigned) unsigned commit(s).", state: unsigned == 0 ? .passed : .failed))
        }
        let base = draft.previousTag.map { "refs/tags/\($0)" } ?? "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
        if let patch = try? await git(["diff", "--no-color", "--no-ext-diff", base, draft.target, "--"]) {
            let high = SecurityScanner().scan(diff: GitParse.diff(patch)).filter { $0.severity >= .high }.count
            out.append(.init(title: "Security scan", detail: high == 0 ? "No high findings in added lines." : "\(high) high or critical finding(s).", state: high == 0 ? .passed : .failed))
        }
        if let (p, slug) = provider, let open = try? await p.openPullRequests(repo: slug, label: "release-blocker") {
            out.append(.init(title: "Release blockers", detail: open.isEmpty ? "None open." : open.joined(separator: ", "), state: open.isEmpty ? .passed : .failed))
        }
        return out
    }

    /// One action: tag `target` (signed when a key is set up), push the tag, publish the provider release.
    /// Safe to repeat after a failure: a tag already on the same commit is reused.
    public func publishRelease(_ release: NewRelease, target: String, remote: String = "origin",
                               provider: ReleaseProvider, slug: String) async throws -> PublishedRelease {
        guard await isValidTagName(release.tag) else { throw TagError.invalidName(release.tag) }
        if release.draft && !provider.supportsDraftReleases { throw ProviderError(message: "\(provider.kind.displayName) has no draft releases.") }
        if try await provider.releases(repo: slug).contains(where: { $0.tag == release.tag }) {
            throw ProviderError(message: "A release for \(release.tag) already exists.")
        }
        let sha = try await git(["rev-parse", "--verify", "--end-of-options", "\(target)^{commit}"]).trimmingCharacters(in: .whitespacesAndNewlines)
        if let existing = try? await tagDetail(release.tag) {
            guard existing.commit == sha else { throw TagError.exists(release.tag) }
        } else {
            let sign = await canSignTags()
            try await createTag(release.tag, at: sha, message: "Release \(release.tag)", sign: sign)
        }
        let signed = ((try? await git(["for-each-ref", "--format=%(contents:signature)", "refs/tags/\(release.tag)"]))?.contains("-----BEGIN")) == true
        try await pushTag(release.tag, remote: remote)
        return PublishedRelease(release: try await provider.createRelease(repo: slug, release), signed: signed)
    }
}

extension RemoteContext {
    /// The release-capable provider for `origin`, if an account is connected.
    public static func releases(_ repo: GitRepository) async -> (ReleaseProvider, String)? {
        guard let c = await resolve(repo), let p = c.provider as? ReleaseProvider else { return nil }
        return (p, c.slug)
    }
}
