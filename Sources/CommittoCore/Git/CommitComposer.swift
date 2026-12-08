import Foundation

// MARK: - Options

/// Everything the commit composer can ask of `git commit` beyond the message.
public struct CommitOptions: Hashable, Sendable {
    /// A commit made to be folded into an earlier one by `rebase --autosquash`.
    public enum Target: Hashable, Sendable {
        /// `--fixup=<hash>`: the changes join the target; its message is kept.
        case fixup(String)
        /// `--squash=<hash>`: the changes join the target; this message is added to its message.
        case squash(String)
        public var hash: String { switch self { case .fixup(let h), .squash(let h): h } }
    }

    public var amend = false
    /// With `amend`: keep the last commit's message (`--no-edit`); the message passed in is ignored.
    public var keepMessage = false
    public var signoff = false
    public var allowEmpty = false
    public var target: Target?
    /// Drop `#` comment lines (`--cleanup=strip`), for messages started from a template.
    public var stripComments = false
    /// `--no-verify`: skip the pre-commit and commit-msg hooks for this commit only.
    public var skipHooks = false

    public init(amend: Bool = false, keepMessage: Bool = false, signoff: Bool = false, allowEmpty: Bool = false,
                target: Target? = nil, stripComments: Bool = false, skipHooks: Bool = false) {
        self.amend = amend; self.keepMessage = keepMessage; self.signoff = signoff
        self.allowEmpty = allowEmpty; self.target = target; self.stripComments = stripComments; self.skipHooks = skipHooks
    }

    /// Whether a message must be typed: fixup commits and keep-message amends make their own.
    public var needsMessage: Bool {
        if amend && keepMessage { return false }
        if case .fixup = target { return false }
        if case .squash = target { return false }
        return true
    }
}

public enum CommitComposerError: Error, LocalizedError, Equatable {
    case emptyMessage
    case amendWithTarget
    case badTemplateName(String)

    public var errorDescription: String? {
        switch self {
        case .emptyMessage: "The commit message is empty."
        case .amendWithTarget: "A fixup or squash commit can't also amend the last commit."
        case .badTemplateName(let n): "“\(n)” can't be used as a template name. Use letters, digits, spaces, dots, dashes or underscores."
        }
    }
}

extension GitRepository {
    /// `git commit` with the composer's options. The message goes in on stdin (`-F -`), so length and leading dashes are safe.
    public func commit(_ message: String, options: CommitOptions) async throws {
        if options.target != nil && options.amend { throw CommitComposerError.amendWithTarget }
        let hasMessage = !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if options.needsMessage && !hasMessage { throw CommitComposerError.emptyMessage }
        var a = ["commit"]
        if options.amend { a.append("--amend") }
        if options.signoff { a.append("--signoff") }
        if options.allowEmpty { a.append("--allow-empty") }
        switch options.target {
        case .fixup(let h): a.append("--fixup=\(h)")
        case .squash(let h): a.append("--squash=\(h)")
        case nil: break
        }
        if options.stripComments { a.append("--cleanup=strip") }
        if options.skipHooks { a.append("--no-verify") }
        let useMessage = hasMessage && !(options.amend && options.keepMessage)
        if useMessage {
            try await git(a + ["-F", "-"], stdin: message)
        } else {
            try await git(a + ["--no-edit"])
        }
    }
}

// MARK: - Message: trailers and checks

/// A `Key: value` line in the trailer block at the end of a commit message.
public struct CommitTrailer: Hashable, Sendable {
    public let key: String
    public let value: String
    public init(_ key: String, _ value: String) { self.key = key; self.value = value }
    public static let coAuthorKey = "Co-authored-by"
    public static func coAuthor(_ p: CommitPerson) -> CommitTrailer { CommitTrailer(coAuthorKey, p.trailerValue) }
    public var line: String { "\(key): \(value)" }

    /// Same trailer: keys compare case-insensitively; for people, the email decides.
    func matches(_ o: CommitTrailer) -> Bool {
        guard key.caseInsensitiveCompare(o.key) == .orderedSame else { return false }
        if let a = CommitPerson(trailerValue: value), let b = CommitPerson(trailerValue: o.value) { return a.email.lowercased() == b.email.lowercased() }
        return value == o.value
    }
}

/// Someone who can be credited as a co-author.
public struct CommitPerson: Hashable, Sendable, Identifiable {
    public var id: String { email.lowercased() }
    public let name: String
    public let email: String
    public var commits: Int
    public init(name: String, email: String, commits: Int = 0) { self.name = name; self.email = email; self.commits = commits }
    public var trailerValue: String { "\(name) <\(email)>" }

    /// Parses `Name <email>`.
    public init?(trailerValue v: String) {
        guard let lt = v.lastIndex(of: "<"), let gt = v.lastIndex(of: ">"), lt < gt else { return nil }
        let email = v[v.index(after: lt)..<gt].trimmingCharacters(in: .whitespaces)
        guard !email.isEmpty else { return nil }
        self.init(name: v[..<lt].trimmingCharacters(in: .whitespaces), email: email)
    }
}

/// Pure helpers over commit message text: trailers (as `git interpret-trailers` sees the simple cases) and style hints.
public enum CommitMessage {
    struct Split { var lines: [String]; var commentTail: [String] }

    /// Separates trailing `#` comment lines (from a template) so trailers are found and placed above them.
    static func split(_ text: String) -> Split {
        var lines = text.components(separatedBy: "\n")
        func blank(_ l: String) -> Bool { l.trimmingCharacters(in: .whitespaces).isEmpty }
        var i = lines.count
        while i > 0, lines[i - 1].hasPrefix("#") || blank(lines[i - 1]) { i -= 1 }
        var tail = lines[i...].contains { $0.hasPrefix("#") } ? Array(lines[i...]) : []
        lines = Array(lines[..<i])
        while let first = tail.first, blank(first) { tail.removeFirst() }
        while let last = tail.last, blank(last) { tail.removeLast() }
        return Split(lines: lines, commentTail: tail)
    }

    static let trailerPattern = try! NSRegularExpression(pattern: #"^([A-Za-z0-9][A-Za-z0-9-]*)[ \t]*:[ \t]*(.*)$"#)

    static func trailer(_ line: String) -> CommitTrailer? {
        let ns = line as NSString
        guard let m = trailerPattern.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return CommitTrailer(ns.substring(with: m.range(at: 1)), ns.substring(with: m.range(at: 2)).trimmingCharacters(in: .whitespaces))
    }

    /// Index of the first line of the trailer block, if the last paragraph (never the subject) is all trailers.
    static func trailerStart(_ lines: [String]) -> Int? {
        guard let blank = lines.lastIndex(where: { $0.trimmingCharacters(in: .whitespaces).isEmpty }), blank > 0, blank < lines.count - 1 else { return nil }
        let block = lines[(blank + 1)...]
        guard let first = block.first, trailer(first) != nil else { return nil }
        for l in block where trailer(l) == nil && !(l.hasPrefix(" ") || l.hasPrefix("\t")) { return nil }
        return blank + 1
    }

    /// The trailers at the end of `text` (continuation lines are folded into the value).
    public static func trailers(in text: String) -> [CommitTrailer] {
        let s = split(text)
        guard let start = trailerStart(s.lines) else { return [] }
        var out: [CommitTrailer] = []
        for l in s.lines[start...] {
            if let t = trailer(l) { out.append(t) }
            else if let last = out.popLast() { out.append(CommitTrailer(last.key, last.value + " " + l.trimmingCharacters(in: .whitespaces))) }
        }
        return out
    }

    /// Appends trailers not already present, into the existing trailer block or a new paragraph after the body.
    public static func adding(_ new: [CommitTrailer], to text: String) -> String {
        var s = split(text)
        var existing = trailers(in: text)
        var toAdd: [CommitTrailer] = []
        for t in new where !existing.contains(where: { $0.matches(t) }) { toAdd.append(t); existing.append(t) }
        guard !toAdd.isEmpty else { return text }
        if trailerStart(s.lines) == nil {
            if s.lines.isEmpty { s.lines = [""] }
            s.lines.append("")
        }
        s.lines += toAdd.map(\.line)
        return join(s)
    }

    /// Removes matching trailers; an emptied trailer block takes its blank line with it.
    public static func removing(_ old: [CommitTrailer], from text: String) -> String {
        var s = split(text)
        guard let start = trailerStart(s.lines) else { return text }
        let kept = s.lines[start...].filter { l in trailer(l).map { t in !old.contains { $0.matches(t) } } ?? true }
        guard kept.count != s.lines.count - start else { return text }
        s.lines = Array(s.lines[..<start]) + kept
        while let last = s.lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty { s.lines.removeLast() }
        return join(s)
    }

    static func join(_ s: Split) -> String {
        (s.lines + (s.commentTail.isEmpty ? [] : [""] + s.commentTail)).joined(separator: "\n")
    }

    /// Co-authors credited in `text`.
    public static func coAuthors(in text: String) -> [CommitPerson] {
        trailers(in: text).filter { $0.key.caseInsensitiveCompare(CommitTrailer.coAuthorKey) == .orderedSame }.compactMap { CommitPerson(trailerValue: $0.value) }
    }

    /// The message as `--cleanup=strip` commits it: `#` lines gone, blank runs collapsed, ends trimmed.
    public static func strippingComments(_ text: String) -> String {
        var out: [String] = []
        for l in contentLines(text).map({ $0.replacingOccurrences(of: #"\s+$"#, with: "", options: .regularExpression) }) {
            if l.isEmpty && (out.last?.isEmpty ?? true) { continue }
            out.append(l)
        }
        while out.last?.isEmpty == true { out.removeLast() }
        return out.joined(separator: "\n")
    }

    /// Lines without `#` comments, the way `--cleanup=strip` would see them.
    static func contentLines(_ text: String) -> [String] {
        text.components(separatedBy: "\n").filter { !$0.hasPrefix("#") }
    }

    public static func subject(of text: String) -> String {
        contentLines(text).first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }?.trimmingCharacters(in: .whitespaces) ?? ""
    }

    /// Style hints for the composer: subject length against 50/72, a blank second line, a body after a long subject.
    public static func check(_ text: String) -> CommitMessageCheck {
        let lines = contentLines(text)
        guard let si = lines.firstIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else { return CommitMessageCheck(subjectLength: 0, hints: []) }
        let subject = lines[si].trimmingCharacters(in: .whitespaces)
        let n = subject.count
        var hints: [CommitMessageCheck.Hint] = []
        if n > CommitMessageCheck.hardLimit {
            hints.append(.init(.warning, "Subject is \(n) characters. Keep it under \(CommitMessageCheck.hardLimit); \(CommitMessageCheck.softLimit) is ideal."))
        } else if n > CommitMessageCheck.softLimit {
            hints.append(.init(.info, "Subject is \(n) characters; \(CommitMessageCheck.softLimit) or fewer reads best."))
        }
        let rest = Array(lines[(si + 1)...])
        if let second = rest.first, !second.trimmingCharacters(in: .whitespaces).isEmpty {
            hints.append(.init(.warning, "Leave a blank line after the subject."))
        }
        let main = split(lines.joined(separator: "\n")).lines
        let end = trailerStart(main) ?? main.count
        let body = main.indices.filter { $0 > si && $0 < end }.map { main[$0] }.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        if n > CommitMessageCheck.softLimit && body.isEmpty {
            hints.append(.init(.warning, "Long subject and no body: move the detail into a body below a blank line."))
        }
        return CommitMessageCheck(subjectLength: n, hints: hints)
    }
}

public struct CommitMessageCheck: Hashable, Sendable {
    public static let softLimit = 50
    public static let hardLimit = 72
    public struct Hint: Hashable, Sendable {
        public enum Level: Int, Comparable, Sendable { case info, warning; public static func < (a: Level, b: Level) -> Bool { a.rawValue < b.rawValue } }
        public let level: Level
        public let text: String
        init(_ level: Level, _ text: String) { self.level = level; self.text = text }
    }
    public let subjectLength: Int
    public let hints: [Hint]
    public var worst: Hint.Level? { hints.map(\.level).max() }
}

// MARK: - Templates, co-authors, signoff (per repository)

/// A message to start from: git's own `commit.template`, or one saved for this repository in `.committo/commit-templates/`.
public struct CommitTemplate: Identifiable, Hashable, Sendable {
    public enum Source: String, Hashable, Sendable { case gitConfig, repository }
    public var id: String { "\(source.rawValue):\(name)" }
    public let name: String
    public let text: String
    public let source: Source
    public init(name: String, text: String, source: Source) { self.name = name; self.text = text; self.source = source }
    /// Whether committing should strip `#` lines (the template carries instructions as comments).
    public var hasComments: Bool { text.components(separatedBy: "\n").contains { $0.hasPrefix("#") } }
}

extension GitRepository {
    /// Folder (in the working tree, so it can be committed and shared) holding per-repository templates, one `<name>.txt` each.
    public static let templatesFolder = ".committo/commit-templates"
    var templatesDirectory: URL { url.appendingPathComponent(Self.templatesFolder, isDirectory: true) }

    /// `commit.template` (if set and readable) first, then this repository's saved templates by name.
    public func commitTemplates() async -> [CommitTemplate] {
        var out: [CommitTemplate] = []
        if let raw = try? await git(["config", "--path", "--get", "commit.template"]) {
            let p = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let file = p.hasPrefix("/") ? URL(fileURLWithPath: p) : url.appendingPathComponent(p)
            if !p.isEmpty, let t = try? String(contentsOf: file, encoding: .utf8) {
                out.append(CommitTemplate(name: file.deletingPathExtension().lastPathComponent, text: t, source: .gitConfig))
            }
        }
        let files = (try? FileManager.default.contentsOfDirectory(at: templatesDirectory, includingPropertiesForKeys: nil)) ?? []
        for f in files.filter({ $0.pathExtension == "txt" }).sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }) {
            if let t = try? String(contentsOf: f, encoding: .utf8) { out.append(CommitTemplate(name: f.deletingPathExtension().lastPathComponent, text: t, source: .repository)) }
        }
        return out
    }

    static func validTemplateName(_ name: String) -> String? {
        let n = name.trimmingCharacters(in: .whitespaces)
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " ._-"))
        guard !n.isEmpty, n.count <= 80, !n.hasPrefix("."), n.unicodeScalars.allSatisfy(allowed.contains) else { return nil }
        return n
    }

    /// Saves (or replaces) a per-repository template.
    public func saveCommitTemplate(name: String, text: String) throws {
        guard let n = Self.validTemplateName(name) else { throw CommitComposerError.badTemplateName(name) }
        try FileManager.default.createDirectory(at: templatesDirectory, withIntermediateDirectories: true)
        try text.write(to: templatesDirectory.appendingPathComponent(n + ".txt"), atomically: true, encoding: .utf8)
    }

    public func deleteCommitTemplate(name: String) throws {
        guard let n = Self.validTemplateName(name) else { throw CommitComposerError.badTemplateName(name) }
        try FileManager.default.removeItem(at: templatesDirectory.appendingPathComponent(n + ".txt"))
    }

    /// People from this branch's history, authors and existing co-authors (mailmap applied), most commits first.
    /// The current `user.email` is left out: you don't credit yourself.
    public func coAuthorCandidates(limit: Int = 300) async -> [CommitPerson] {
        guard let out = try? await git(["shortlog", "-sne", "--group=author", "--group=trailer:co-authored-by", "HEAD"]) else { return [] }
        let me = (try? await git(["config", "--get", "user.email"]))?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var byEmail: [String: CommitPerson] = [:]
        for line in out.split(separator: "\n") {
            let parts = line.split(separator: "\t", maxSplits: 1)
            guard parts.count == 2, let n = Int(parts[0].trimmingCharacters(in: .whitespaces)),
                  let p = CommitPerson(trailerValue: String(parts[1])) else { continue }
            let k = p.email.lowercased()
            if k == me { continue }
            if var e = byEmail[k] { e.commits += n; byEmail[k] = e } else { byEmail[k] = CommitPerson(name: p.name, email: p.email, commits: n) }
        }
        return Array(byEmail.values.sorted { ($0.commits, $1.name) > ($1.commits, $0.name) }.prefix(limit))
    }

    /// Whether the composer's Signoff toggle starts on in this repository (`committo.signoff` in the local config).
    public func signoffDefault() async -> Bool {
        (try? await git(["config", "--local", "--type=bool", "--get", "committo.signoff"]))?.trimmingCharacters(in: .whitespacesAndNewlines) == "true"
    }
    public func setSignoffDefault(_ on: Bool) async throws {
        if on { try await git(["config", "--local", "committo.signoff", "true"]) }
        else { _ = try? await git(["config", "--local", "--unset", "committo.signoff"]) }
    }
}

// MARK: - Message history

/// The last messages typed per repository, kept outside the repository (Application Support/Committo/commit-messages).
/// A failed commit's message is kept too, so it can be recalled. Messages that look like they hold a secret are never stored.
public final class CommitMessageHistory: Sendable {
    public struct Entry: Codable, Hashable, Sendable, Identifiable {
        public var id: String { message }
        public let message: String
        public var date: Date
        /// The commit with this message did not go through (hook, signing, nothing staged…).
        public var failed: Bool
        public var subject: String { CommitMessage.subject(of: message) }
    }
    struct File: Codable { var repository: String; var entries: [Entry] }

    public static let shared = CommitMessageHistory()
    let directory: URL
    public let limit: Int
    private let lock = Locked(())

    public init(directory: URL = RepoStore.supportDirectory.appendingPathComponent("commit-messages", isDirectory: true), limit: Int = 30) {
        self.directory = directory; self.limit = limit
    }

    func file(for repo: URL) -> URL {
        var h: UInt64 = 0xcbf29ce484222325
        for b in repo.standardizedFileURL.path.utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return directory.appendingPathComponent(String(format: "%016llx.json", h))
    }

    /// Newest first.
    public func entries(for repo: URL) -> [Entry] { lock.withLock { _ in load(repo) } }
    /// What ↑ in an empty field brings back: the newest message, failed attempts included.
    public func last(for repo: URL) -> Entry? { entries(for: repo).first }

    /// Stores `message` at the top (an equal message moves up). Returns false if it was refused: empty, or it looks like it holds a secret.
    @discardableResult
    public func record(_ message: String, for repo: URL, failed: Bool, at date: Date = Date()) -> Bool {
        let m = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !m.isEmpty, !Self.containsSecret(m) else { return false }
        lock.withLock { _ in
            var list = load(repo)
            list.removeAll { $0.message == m }
            list.insert(Entry(message: m, date: date, failed: failed), at: 0)
            save(Array(list.prefix(limit)), repo)
        }
        return true
    }

    public func remove(_ message: String, for repo: URL) {
        lock.withLock { _ in save(load(repo).filter { $0.message != message }, repo) }
    }
    public func clear(for repo: URL) { lock.withLock { _ in try? FileManager.default.removeItem(at: file(for: repo)) } }

    public static func containsSecret(_ text: String) -> Bool {
        SecurityScanner().scan(files: [(path: "COMMIT_EDITMSG", content: text)]).contains { $0.rule.hasPrefix("secret.") }
    }

    private func load(_ repo: URL) -> [Entry] {
        guard let d = try? Data(contentsOf: file(for: repo)), let f = try? JSONDecoder().decode(File.self, from: d) else { return [] }
        return f.entries
    }
    private func save(_ list: [Entry], _ repo: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let f = File(repository: repo.standardizedFileURL.path, entries: list)
        try? JSONEncoder().encode(f).write(to: file(for: repo), options: .atomic)
    }
}
