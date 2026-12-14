import Foundation

// Range-diff: compare two versions of a series of commits (before and after a rebase, or two pushes of a pull request).

public enum RangeDiffKind: String, Sendable, Equatable {
    /// Same patch on both sides (`=`).
    case same
    /// Same commit, different patch or message (`!`).
    case changed
    /// Only in the old series (`<`): dropped, or squashed away.
    case removed
    /// Only in the new series (`>`).
    case added
}

public struct RangeDiffEntry: Identifiable, Sendable, Equatable {
    public var id: Int
    public let kind: RangeDiffKind
    public let oldIndex: Int?, newIndex: Int?
    public let oldHash: String?, newHash: String?
    public let subject: String
    /// What differs between the two patches (git's own range-diff text), empty for `same`, `removed` and `added`.
    public let patchDiff: String
}

public struct RangeDiffResult: Sendable, Equatable {
    public let entries: [RangeDiffEntry]
    public var same: Int { entries.filter { $0.kind == .same }.count }
    public var changed: Int { entries.filter { $0.kind == .changed }.count }
    public var removed: Int { entries.filter { $0.kind == .removed }.count }
    public var added: Int { entries.filter { $0.kind == .added }.count }
    /// True when the two series are the same patches: only hashes moved.
    public var identical: Bool { changed == 0 && removed == 0 && added == 0 }
    public var summary: String {
        if entries.isEmpty { return "Both versions are empty." }
        if identical { return "Same \(same) patch\(same == 1 ? "" : "es"); only the commit ids differ." }
        return [changed > 0 ? "\(changed) changed" : nil, removed > 0 ? "\(removed) only in the old version" : nil,
                added > 0 ? "\(added) only in the new version" : nil, same > 0 ? "\(same) unchanged" : nil].compactMap { $0 }.joined(separator: " · ")
    }
}

public enum RangeDiffParser {
    static let headline = try! NSRegularExpression(pattern: #"^\s*(\d+|-):\s+([0-9a-f]+|-+)\s+([=!<>])\s+(\d+|-):\s+([0-9a-f]+|-+)\s?(.*)$"#)

    public static func parse(_ text: String) -> [RangeDiffEntry] {
        var out: [RangeDiffEntry] = []
        var diff: [String] = []
        var current: (kind: RangeDiffKind, oi: Int?, ni: Int?, oh: String?, nh: String?, subject: String)?
        func flush() {
            if let c = current {
                out.append(RangeDiffEntry(id: out.count, kind: c.kind, oldIndex: c.oi, newIndex: c.ni, oldHash: c.oh, newHash: c.nh, subject: c.subject,
                                          patchDiff: diff.map { $0.hasPrefix("    ") ? String($0.dropFirst(4)) : $0 }.joined(separator: "\n").trimmingCharacters(in: .newlines)))
            }
            current = nil; diff = []
        }
        for line in text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            let ns = line as NSString
            if let m = headline.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) {
                flush()
                func s(_ i: Int) -> String { ns.substring(with: m.range(at: i)) }
                let kind: RangeDiffKind = switch s(3) { case "=": .same; case "!": .changed; case "<": .removed; default: .added }
                func hash(_ x: String) -> String? { x.first == "-" ? nil : x }
                current = (kind, Int(s(1)), Int(s(4)), hash(s(2)), hash(s(5)), s(6))
            } else if current != nil { diff.append(line) }
        }
        flush()
        return out
    }
}

extension GitRepository {
    /// Compares two series of commits, each given as a range (`base..tip`) or as `base tip` pairs resolved by the caller.
    public func rangeDiff(old oldRange: String, new newRange: String) async throws -> RangeDiffResult {
        // Older git rejects --end-of-options here, so refuse option-looking input instead.
        guard !oldRange.hasPrefix("-"), !newRange.hasPrefix("-") else { throw ScrubError.badPath(oldRange.hasPrefix("-") ? oldRange : newRange) }
        let text = try await git(["range-diff", "--no-color", "--no-dual-color", oldRange, newRange])
        return RangeDiffResult(entries: RangeDiffParser.parse(text))
    }

    /// Before and after a rebase: `oldBase..oldTip` against `newBase..newTip`.
    public func rangeDiff(oldBase: String, oldTip: String, newBase: String, newTip: String = "HEAD") async throws -> RangeDiffResult {
        try await rangeDiff(old: "\(oldBase)..\(oldTip)", new: "\(newBase)..\(newTip)")
    }

    /// Earlier tips of a ref (from its reflog), newest first and without repeats: the old versions of a force-pushed branch.
    public func earlierTips(of ref: String, limit: Int = 20) async -> [String] {
        guard let out = try? await git(["reflog", "show", "--format=%H", "-n", "\(limit * 3)", ref]) else { return [] }
        var seen = Set<String>(), tips: [String] = []
        for h in out.split(separator: "\n").map(String.init) where seen.insert(h).inserted { tips.append(h) }
        return Array(tips.dropFirst().prefix(limit))
    }

    /// The commit a rewritten branch started from: the merge base of its two versions.
    public func mergeBase(_ a: String, _ b: String) async -> String? {
        (try? await git(["merge-base", a, b]))?.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
