import Foundation

// MARK: Models

/// One commit in a file's history, with the file's path *in that commit* (it changes across renames).
public struct FileRevision: Identifiable, Hashable, Sendable {
    public var id: String { commit.hash }
    public let commit: Commit
    /// Path of the file after this commit.
    public let path: String
    /// Path before this commit, when this commit renamed or copied the file.
    public let oldPath: String?
    public let change: ChangeKind
    public init(commit: Commit, path: String, oldPath: String?, change: ChangeKind) {
        self.commit = commit; self.path = path; self.oldPath = oldPath; self.change = change
    }
}

/// A commit as `git blame --porcelain` describes it (once per commit, not once per line).
public struct BlameCommit: Identifiable, Hashable, Sendable {
    public var id: String { hash }
    public let hash: String
    public internal(set) var author = ""
    public internal(set) var email = ""
    public internal(set) var date = Date(timeIntervalSince1970: 0)
    public internal(set) var summary = ""
    /// The file's path in this commit.
    public internal(set) var path = ""
    /// The parent commit and path to blame next ("blame before this change"); nil for the commit that added the file.
    public internal(set) var previous: (hash: String, path: String)?
    /// Lines that reached the history boundary (root commit or a shallow clone's edge).
    public internal(set) var isBoundary = false
    public var isUncommitted: Bool { hash.allSatisfy { $0 == "0" } }
    public var shortHash: String { String(hash.prefix(7)) }
    public init(hash: String) { self.hash = hash }

    public static func == (a: BlameCommit, b: BlameCommit) -> Bool { a.hash == b.hash }
    public func hash(into h: inout Hasher) { h.combine(hash) }
}

public struct BlameLine: Identifiable, Hashable, Sendable {
    public var id: Int { line }
    /// 1-based line number in the blamed revision.
    public let line: Int
    /// Index into `BlameResult.commits`.
    public let commit: Int
    public let text: String
    /// First line of a run of consecutive lines from the same commit (where the gutter shows the commit).
    public let startsRun: Bool
}

public struct BlameResult: Sendable {
    public var commits: [BlameCommit] = []
    public var lines: [BlameLine] = []
    /// True when the file had more lines than were read (see `maxLines`).
    public var isTruncated = false
    public init() {}
    public func commit(of line: BlameLine) -> BlameCommit { commits[line.commit] }
    /// Index of a commit by hash.
    public func index(of hash: String) -> Int? { commits.firstIndex { $0.hash == hash } }
}

// MARK: Parsers

/// Streaming parser for `git blame --porcelain`. Commit details are printed only the first time a commit
/// appears, so they're stored once per commit and lines hold an index.
public struct BlamePorcelainParser: Sendable {
    public private(set) var result = BlameResult()
    public var maxLineLength = 2_000
    /// Lines kept; one more content line sets `isTruncated` and is dropped.
    public var maxLines = Int.max
    private var index: [String: Int] = [:]
    private var current = -1
    private var expectHeader = true
    private var lastCommit = -1

    public init() {}

    /// Feeds one line (without the trailing newline).
    public mutating func feed(_ l: String) {
        if l.hasPrefix("\t") {
            expectHeader = true
            guard current >= 0, !result.isTruncated else { return }
            if result.lines.count >= maxLines { result.isTruncated = true; return }
            var text = String(l.dropFirst())
            if text.count > maxLineLength { text = String(text.prefix(maxLineLength)) + "…" }
            result.lines.append(BlameLine(line: result.lines.count + 1, commit: current, text: text, startsRun: current != lastCommit))
            lastCommit = current
            return
        }
        if expectHeader {
            guard let sp = l.firstIndex(of: " ") else { return }
            let hash = String(l[..<sp])
            guard hash.count >= 40, hash.allSatisfy(\.isHexDigit) else { return }
            if let i = index[hash] { current = i } else {
                current = result.commits.count
                index[hash] = current
                result.commits.append(BlameCommit(hash: hash))
            }
            expectHeader = false
            return
        }
        guard current >= 0 else { return }
        let key: Substring, value: Substring
        if let sp = l.firstIndex(of: " ") { key = l[..<sp]; value = l[l.index(after: sp)...] } else { key = Substring(l); value = "" }
        switch key {
        case "author": result.commits[current].author = String(value)
        case "author-mail": result.commits[current].email = String(value.trimmingCharacters(in: CharacterSet(charactersIn: "<>")))
        case "author-time": result.commits[current].date = Date(timeIntervalSince1970: TimeInterval(value) ?? 0)
        case "summary": result.commits[current].summary = String(value)
        case "filename": result.commits[current].path = String(value)
        case "boundary": result.commits[current].isBoundary = true
        case "previous":
            if let sp = value.firstIndex(of: " ") { result.commits[current].previous = (String(value[..<sp]), String(value[value.index(after: sp)...])) }
        default: break
        }
    }
}

enum FileLogParse {
    /// Format for `fileHistory`: each record starts with RS; fields as `GitParse.logFormat` but without its trailing RS.
    static let format = "%x1e" + String(GitParse.logFormat.dropLast(4))

    /// One record of `git log --name-status -z --format=<format>` (the text after an RS).
    /// `fallbackPath` is used when the record has no name-status (e.g. a merge).
    static func revision(_ rec: String, fallbackPath: String) -> FileRevision? {
        let parts = rec.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
        guard let head = parts.first, let commit = GitParse.commit(record: head) else { return nil }
        let rest = parts.dropFirst().map { $0.trimmingCharacters(in: .newlines) }.filter { !$0.isEmpty }
        guard let status = rest.first, let code = status.first else { return FileRevision(commit: commit, path: fallbackPath, oldPath: nil, change: .modified) }
        let kind = ChangeKind(rawValue: String(code)) ?? .modified
        if (kind == .renamed || kind == .copied), rest.count >= 3 {
            return FileRevision(commit: commit, path: rest[2], oldPath: rest[1], change: kind)
        }
        return FileRevision(commit: commit, path: rest.count >= 2 ? rest[1] : fallbackPath, oldPath: nil, change: kind)
    }
}

// MARK: Repository

extension GitRepository {
    /// Commits that touched `path`, newest first, following renames (`--follow`). Each entry carries the
    /// file's path in that commit, so its diff can be shown even before a rename.
    public func fileHistory(_ path: String, ref: String = "HEAD", limit: Int = 2_000) async throws -> [FileRevision] {
        let a = ["log", "--follow", "-M", "-n", "\(limit)", "--format=" + FileLogParse.format, "--decorate=short",
                 "--name-status", "-z", ref, "--", path]
        var out: [FileRevision] = []
        var current = path
        do {
            for try await rec in gitRecords(a, separator: 0x1E) {
                guard let rev = FileLogParse.revision(String(decoding: rec, as: UTF8.self), fallbackPath: current) else { continue }
                out.append(rev)
                current = rev.oldPath ?? rev.path      // older commits see the file under its previous name
                if out.count >= limit { break }
            }
        } catch let e as ShellError where e.result.stderr.contains("does not have any commits") { return [] }
        return out
    }

    /// The diff of just this file in this commit (against the first parent; renames shown as renames).
    public func fileDiff(_ rev: FileRevision) async throws -> FileDiff? {
        var a = ["show", "--no-color", "--no-ext-diff", "--format=", "-M", "--diff-merges=first-parent", rev.commit.hash, "--", rev.path]
        if let old = rev.oldPath { a.append(old) }
        let files = try await parseDiff(a)
        return files.first { $0.path == rev.path } ?? files.first
    }

    /// `git blame --porcelain`, streamed and capped at `maxLines` so huge files stay responsive.
    /// `rev` nil blames the working copy (uncommitted lines get an all-zero hash).
    public func blame(_ path: String, at rev: String? = nil, options: BlameOptions = BlameOptions(), maxLines: Int = 100_000) async throws -> BlameResult {
        var a = ["blame", "--porcelain"] + options.arguments(ignoreRevsFile: hasIgnoreRevsFile)
        if let rev { a.append(rev) }
        a += ["--", path]
        var p = BlamePorcelainParser()
        p.maxLines = maxLines
        for try await line in gitRecords(a, separator: 0x0A) {
            p.feed(String(decoding: line, as: UTF8.self))
            if p.result.isTruncated { break }          // stops git; the rest is never read
        }
        return p.result
    }
}

public struct BlameOptions: Hashable, Sendable {
    public var ignoreWhitespace = false
    public var detectMoves = false
    public var detectCopies = false
    public var useIgnoreRevsFile = false

    public init(ignoreWhitespace: Bool = false, detectMoves: Bool = false, detectCopies: Bool = false, useIgnoreRevsFile: Bool = false) {
        self.ignoreWhitespace = ignoreWhitespace; self.detectMoves = detectMoves; self.detectCopies = detectCopies; self.useIgnoreRevsFile = useIgnoreRevsFile
    }

    public var isDefault: Bool { self == BlameOptions() }

    func arguments(ignoreRevsFile: Bool) -> [String] {
        var a: [String] = []
        if ignoreWhitespace { a.append("-w") }
        if detectMoves { a.append("-M") }
        if detectCopies { a += ["-C", "-C"] }
        if useIgnoreRevsFile && ignoreRevsFile { a += ["--ignore-revs-file", ".git-blame-ignore-revs"] }
        return a
    }
}

extension GitRepository {
    public var hasIgnoreRevsFile: Bool { FileManager.default.fileExists(atPath: url.appendingPathComponent(".git-blame-ignore-revs").path) }
}
