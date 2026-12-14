import Foundation

// Diff upgrades (Tower parity item 7): side-by-side rows, image blobs for image diffs, and comparing two branches.

// MARK: File diff facts read from the header

extension FileDiff {
    /// The path before a rename or copy, else `path`.
    public var oldPath: String {
        for l in header.split(separator: "\n") {
            if l.hasPrefix("rename from ") { return String(l.dropFirst(12)) }
            if l.hasPrefix("copy from ") { return String(l.dropFirst(10)) }
        }
        return path
    }
    public var isDeletedFile: Bool { header.contains("\ndeleted file mode") }
    public var isImage: Bool { ImageDiff.isImage(path) || ImageDiff.isImage(oldPath) }
}

// MARK: Side by side

/// One row of a side-by-side diff: the old line on the left, the new line on the right.
/// A removed line and an added line on the same row are a change; either side may be empty.
public struct SideBySideRow: Identifiable, Hashable, Sendable {
    public let id: Int
    public let left: DiffLine?
    public let right: DiffLine?
    /// For a changed pair, the part of each line that differs (UTF-16 offsets, for `NSRange`/`AttributedString`).
    public let leftChange: Range<Int>?
    public let rightChange: Range<Int>?
    /// Changed words of the line (UTF-16 offsets) from a word diff of the whole changed block; empty when not computed.
    public var leftWords: [Range<Int>] = []
    public var rightWords: [Range<Int>] = []
    public var isChange: Bool { left?.kind == .removed || right?.kind == .added }
}

public enum SideBySide {
    /// Pairs a hunk's lines: context lines sit on both sides; each run of removed lines is matched
    /// line by line with the added lines right after it, the longer side continuing alone.
    public static func rows(_ hunk: DiffHunk) -> [SideBySideRow] {
        var out: [SideBySideRow] = []
        var removed: [DiffLine] = [], added: [DiffLine] = []
        func flush() {
            // Words are compared across the whole block, so text that only moved to another line is not highlighted.
            let words = (!removed.isEmpty && !added.isEmpty) ? WordDiff.spans(old: removed.map(\.text), new: added.map(\.text)) : nil
            for i in 0..<max(removed.count, added.count) {
                let l = i < removed.count ? removed[i] : nil, r = i < added.count ? added[i] : nil
                let span = (l != nil && r != nil) ? changedSpan(l!.text, r!.text) : nil
                var row = SideBySideRow(id: l?.id ?? r!.id, left: l, right: r, leftChange: span?.0, rightChange: span?.1)
                if let words {
                    if l != nil { row.leftWords = words.old[i] }
                    if r != nil { row.rightWords = words.new[i] }
                }
                out.append(row)
            }
            removed = []; added = []
        }
        for line in hunk.lines {
            switch line.kind {
            case .removed:
                if !added.isEmpty { flush() }      // a removal after additions starts a new block
                removed.append(line)
            case .added: added.append(line)
            case .context, .header:
                flush()
                out.append(SideBySideRow(id: line.id, left: line, right: line, leftChange: nil, rightChange: nil))
            }
        }
        flush()
        return out
    }

    /// The differing middle of two lines after their common prefix and suffix, in UTF-16 offsets.
    /// Nil when the lines share nothing (the whole line is the change, so highlighting adds nothing).
    public static func changedSpan(_ a: String, _ b: String) -> (Range<Int>, Range<Int>)? {
        let x = Array(a.utf16), y = Array(b.utf16)
        var p = 0
        while p < x.count, p < y.count, x[p] == y[p] { p += 1 }
        var s = 0
        while s < x.count - p, s < y.count - p, x[x.count - 1 - s] == y[y.count - 1 - s] { s += 1 }
        // Keep surrogate pairs whole: never start the change on a trail surrogate or end it before one.
        func trail(_ z: [UInt16], _ i: Int) -> Bool { i < z.count && UTF16.isTrailSurrogate(z[i]) }
        while p > 0, trail(x, p) || trail(y, p) { p -= 1 }
        while s > 0, trail(x, x.count - s) || trail(y, y.count - s) { s -= 1 }
        if p == 0 && s == 0 { return nil }
        return (p..<(x.count - s), p..<(y.count - s))
    }
}

// MARK: Images

/// Where one side of a diff is read from.
public enum DiffSource: Hashable, Sendable {
    case workTree
    case index
    /// A commit or other revision; `path` is read at that revision.
    case revision(String)
    /// The side does not exist (an added file's old side, a deleted file's new side).
    case none
}

public enum ImageDiff {
    public static let extensions: Set<String> = ["png", "jpg", "jpeg", "gif", "bmp", "tif", "tiff", "webp", "heic", "ico", "icns", "svg", "pdf"]
    /// Larger blobs are not loaded for a preview.
    public static let maxBytes = 32 << 20

    public static func isImage(_ path: String) -> Bool {
        extensions.contains((path as NSString).pathExtension.lowercased())
    }

    /// The two sides of an image change.
    public struct Pair: Sendable, Equatable {
        public var old: Data?
        public var new: Data?
        /// A side larger than `maxBytes` (not loaded).
        public var tooLarge = false
    }

    /// Sources of the old and new side for each place a diff is shown.
    public static func sources(for diff: FileDiff, in place: Place) -> (old: DiffSource, new: DiffSource) {
        let old: DiffSource, new: DiffSource
        switch place {
        case .unstaged: (old, new) = (.index, .workTree)
        case .staged: (old, new) = (.revision("HEAD"), .index)
        case .commit(let h, let parent): (old, new) = (parent.map { .revision($0) } ?? .none, .revision(h))
        case .between(let base, let head): (old, new) = (.revision(base), .revision(head))
        }
        return (diff.isNewFile ? .none : old, diff.isDeletedFile ? .none : new)
    }

    /// Where a diff is shown, which decides what its two sides are.
    public enum Place: Hashable, Sendable {
        case unstaged, staged
        /// A commit against its first parent (nil for a root commit).
        case commit(String, parent: String?)
        /// Two revisions, e.g. a merge base and a branch tip.
        case between(String, String)
    }
}

extension GitRepository {
    /// The bytes of `path` at `source`, or nil when it does not exist there. Throws `ShellFailure.outputLimit` past `maxBytes`.
    public func blob(_ path: String, at source: DiffSource, maxBytes: Int = ImageDiff.maxBytes) async throws -> Data? {
        switch source {
        case .none: return nil
        case .workTree:
            let f = url.appendingPathComponent(path)
            guard let size = (try? FileManager.default.attributesOfItem(atPath: f.path))?[.size] as? Int else { return nil }
            if size > maxBytes { throw ShellFailure.outputLimit(command: "read \(path)", bytes: maxBytes) }
            return try Data(contentsOf: f)
        case .index, .revision:
            let spec: String
            if case .revision(let r) = source { spec = "\(r):\(path)" } else { spec = ":\(path)" }
            guard (try? await git(["cat-file", "-e", "--end-of-options", spec])) != nil else { return nil }
            return try await Shell.data("git", ["cat-file", "blob", "--end-of-options", spec], cwd: url, maxOutput: maxBytes)
        }
    }

    /// Both sides of an image file's change for `place`.
    public func imagePair(_ diff: FileDiff, in place: ImageDiff.Place) async throws -> ImageDiff.Pair {
        let (o, n) = ImageDiff.sources(for: diff, in: place)
        var pair = ImageDiff.Pair()
        do { pair.old = try await blob(diff.oldPath, at: o) } catch ShellFailure.outputLimit { pair.tooLarge = true }
        do { pair.new = try await blob(diff.path, at: n) } catch ShellFailure.outputLimit { pair.tooLarge = true }
        return pair
    }
}

// MARK: Comparing two branches

/// Two revisions side by side: what each has that the other lacks, and the file changes between them.
public struct BranchComparison: Sendable, Equatable {
    public enum Mode: String, Sendable, CaseIterable {
        /// `base...head`: only what `head` changed since it forked from `base` (what a pull request shows).
        case sinceForkPoint
        /// `base..head` trees: every difference between the two tips, including what `base` gained since.
        case tips
    }
    public let base: String
    public let head: String
    public let mode: Mode
    /// The common ancestor; nil when the histories are unrelated.
    public let mergeBase: String?
    /// Commits on `head` not on `base`, newest first (capped at `limit`).
    public let ahead: [Commit]
    /// Commits on `base` not on `head`, newest first (capped at `limit`).
    public let behind: [Commit]
    public let aheadCount: Int
    public let behindCount: Int
    public let files: [FileDiff]
    /// Revisions whose trees the file diff compares (for image sides and opening a file).
    public var oldSide: String { mode == .sinceForkPoint ? (mergeBase ?? base) : base }
    public var newSide: String { head }
    public var isIdentical: Bool { aheadCount == 0 && behindCount == 0 && files.isEmpty }
}

extension GitRepository {
    /// Compares `head` against `base`. Ref names are checked first, so a typo is a clear error, not an empty result.
    public func compare(base: String, head: String, mode: BranchComparison.Mode = .sinceForkPoint, limit: Int = 500) async throws -> BranchComparison {
        func verify(_ r: String) async throws -> String {
            do { return try await git(["rev-parse", "--verify", "--quiet", "--end-of-options", r + "^{commit}"]).trimmingCharacters(in: .whitespacesAndNewlines) }
            catch { throw CompareError.unknownRevision(r) }
        }
        let b = try await verify(base), h = try await verify(head)
        let mb = (try? await git(["merge-base", b, h]))?.trimmingCharacters(in: .whitespacesAndNewlines)
        let mergeBase = (mb?.isEmpty ?? true) ? nil : mb
        if mode == .sinceForkPoint && mergeBase == nil { throw CompareError.unrelated(base, head) }
        let counts = try await git(["rev-list", "--left-right", "--count", "\(b)...\(h)"]).split(whereSeparator: \.isWhitespace)
        let behindCount = counts.count == 2 ? Int(counts[0]) ?? 0 : 0
        let aheadCount = counts.count == 2 ? Int(counts[1]) ?? 0 : 0
        let ahead = try await log(limit: limit, all: false, ref: "\(b)..\(h)")
        let behind = try await log(limit: limit, all: false, ref: "\(h)..\(b)")
        let old = mode == .sinceForkPoint ? mergeBase! : b
        let files = try await parseDiff(["diff", "--no-color", "--no-ext-diff", "-M", old, h])
        return BranchComparison(base: base, head: head, mode: mode, mergeBase: mergeBase, ahead: ahead, behind: behind,
                                aheadCount: aheadCount, behindCount: behindCount, files: files)
    }

    public enum CompareError: Error, LocalizedError, Equatable {
        case unknownRevision(String)
        case unrelated(String, String)
        public var errorDescription: String? {
            switch self {
            case .unknownRevision(let r): "“\(r)” is not a branch, tag or commit in this repository."
            case .unrelated(let a, let b): "“\(a)” and “\(b)” share no history, so there is no fork point. Compare the tips instead."
            }
        }
    }
}
