import Foundation

// Word-level diff over a whole changed block, so a paragraph that was only re-wrapped across lines
// highlights just the words that changed, not every line.

public struct WordSpans: Sendable, Equatable {
    /// Per line of the block: UTF-16 ranges of the changed words.
    public var old: [[Range<Int>]]
    public var new: [[Range<Int>]]
}

public enum WordDiff {
    struct Token { let text: String; let line: Int; let range: Range<Int> }
    /// Longest side compared word by word; beyond it the caller keeps the prefix/suffix highlight.
    public static let maxTokens = 1_500

    static func tokens(_ lines: [String]) -> [Token] {
        var out: [Token] = []
        for (li, line) in lines.enumerated() {
            let u = Array(line.utf16)
            func cls(_ c: UInt16) -> Int {
                guard let s = Unicode.Scalar(c) else { return 3 }
                if CharacterSet.whitespaces.contains(s) { return 0 }
                if CharacterSet.alphanumerics.contains(s) || s == "_" { return 1 }
                return 2
            }
            var i = 0
            while i < u.count {
                let c = cls(u[i])
                if c == 0 { i += 1; continue }
                var j = i + 1
                // Words and symbol runs stay together; each other punctuation mark is its own token.
                if c == 1 { while j < u.count, cls(u[j]) == 1 { j += 1 } }
                out.append(Token(text: String(decoding: u[i..<j], as: UTF16.self), line: li, range: i..<j))
                i = j
            }
        }
        return out
    }

    /// Words that differ between two blocks of lines. Whitespace and line breaks never count as a change.
    /// Nil when a side is too long to compare word by word.
    public static func spans(old: [String], new: [String]) -> WordSpans? {
        let a = tokens(old), b = tokens(new)
        guard a.count <= maxTokens, b.count <= maxTokens else { return nil }
        // Trim the common head and tail, then LCS the middle.
        var p = 0
        while p < a.count, p < b.count, a[p].text == b[p].text { p += 1 }
        var s = 0
        while s < a.count - p, s < b.count - p, a[a.count - 1 - s].text == b[b.count - 1 - s].text { s += 1 }
        let am = Array(a[p..<(a.count - s)]), bm = Array(b[p..<(b.count - s)])
        var keepA = Set<Int>(), keepB = Set<Int>()
        if !am.isEmpty, !bm.isEmpty {
            var t = Array(repeating: Array(repeating: 0, count: bm.count + 1), count: am.count + 1)
            for i in stride(from: am.count - 1, through: 0, by: -1) { for j in stride(from: bm.count - 1, through: 0, by: -1) {
                t[i][j] = am[i].text == bm[j].text ? t[i + 1][j + 1] + 1 : max(t[i + 1][j], t[i][j + 1])
            } }
            var i = 0, j = 0
            while i < am.count, j < bm.count {
                if am[i].text == bm[j].text { keepA.insert(i); keepB.insert(j); i += 1; j += 1 }
                else if t[i + 1][j] >= t[i][j + 1] { i += 1 } else { j += 1 }
            }
        }
        func collect(_ mid: [Token], _ keep: Set<Int>, lines: Int) -> [[Range<Int>]] {
            var per = Array(repeating: [Range<Int>](), count: lines)
            for (i, t) in mid.enumerated() where !keep.contains(i) {
                // Join with the previous changed word when only a space separates them.
                if let last = per[t.line].last, last.upperBound <= t.range.lowerBound, i > 0, !keep.contains(i - 1), mid[i - 1].line == t.line {
                    per[t.line][per[t.line].count - 1] = last.lowerBound..<t.range.upperBound
                } else { per[t.line].append(t.range) }
            }
            return per
        }
        return WordSpans(old: collect(am, keepA, lines: old.count), new: collect(bm, keepB, lines: new.count))
    }
}
