import Foundation

/// Line-level longest-common-subsequence matching (Myers' O(ND) algorithm) used by the 3-way merge.
public enum LineDiff {
    /// Above this many edits the middle of the two inputs is treated as one replaced block,
    /// so a huge rewrite costs bounded time and memory instead of quadratic.
    public static let maxEdits = 2_000

    /// Splits text into lines that keep their terminator ("a\nb" → ["a\n", "b"]), so joining gives back the exact text.
    public static func lines(_ text: String) -> [String] {
        var out: [String] = []
        var start = text.startIndex
        var i = text.startIndex
        while i < text.endIndex {
            let next = text.index(after: i)
            if text[i] == "\n" || text[i] == "\r\n" { out.append(String(text[start..<next])); start = next }
            i = next
        }
        if start < text.endIndex { out.append(String(text[start...])) }
        return out
    }

    /// For each index of `a`, the index of `b` it is matched to in a longest common subsequence, or nil.
    /// Matches are strictly increasing in both inputs.
    public static func match(_ a: [String], _ b: [String]) -> [Int?] {
        var ids: [String: Int32] = [:]
        func intern(_ s: [String]) -> [Int32] { s.map { l in if let v = ids[l] { return v }; let v = Int32(ids.count); ids[l] = v; return v } }
        let x = intern(a), y = intern(b)
        var result = [Int?](repeating: nil, count: x.count)
        // Common prefix and suffix are matched directly; Myers runs only on the middle.
        var pre = 0
        while pre < x.count && pre < y.count && x[pre] == y[pre] { result[pre] = pre; pre += 1 }
        var suf = 0
        while suf < x.count - pre && suf < y.count - pre && x[x.count - 1 - suf] == y[y.count - 1 - suf] {
            result[x.count - 1 - suf] = y.count - 1 - suf; suf += 1
        }
        let xs = Array(x[pre..<(x.count - suf)]), ys = Array(y[pre..<(y.count - suf)])
        for (i, j) in myers(xs, ys) { result[pre + i] = pre + j }
        return result
    }

    /// Matched index pairs of a shortest edit script, or none when it needs more than `maxEdits` edits.
    static func myers(_ a: [Int32], _ b: [Int32]) -> [(Int, Int)] {
        let n = a.count, m = b.count
        if n == 0 || m == 0 { return [] }
        let maxD = min(n + m, maxEdits)
        let off = maxD + 1
        var v = [Int](repeating: 0, count: 2 * maxD + 3)
        var trace: [[Int]] = []
        var found = false
        outer: for d in 0...maxD {
            trace.append(Array(v[(off - d - 1)...(off + d + 1)]))
            for k in stride(from: -d, through: d, by: 2) {
                var xx = (k == -d || (k != d && v[off + k - 1] < v[off + k + 1])) ? v[off + k + 1] : v[off + k - 1] + 1
                var yy = xx - k
                while xx < n && yy < m && a[xx] == b[yy] { xx += 1; yy += 1 }
                v[off + k] = xx
                if xx >= n && yy >= m { found = true; break outer }
            }
        }
        guard found else { return [] }
        // Walk back through the saved frontiers. trace[d] holds v before step d, for k in -d-1...d+1.
        var pairs: [(Int, Int)] = []
        var xx = n, yy = m
        for d in stride(from: trace.count - 1, through: 0, by: -1) {
            let vd = trace[d]
            func at(_ k: Int) -> Int { vd[k + d + 1] }
            let k = xx - yy
            let prevK: Int
            if d == 0 { prevK = 0 }
            else { prevK = (k == -d || (k != d && at(k - 1) < at(k + 1))) ? k + 1 : k - 1 }
            let prevX = d == 0 ? 0 : at(prevK), prevY = prevX - prevK
            while xx > prevX && yy > prevY { xx -= 1; yy -= 1; pairs.append((xx, yy)) }
            if d > 0 { xx = prevX; yy = prevY }
        }
        return pairs.reversed()
    }
}
