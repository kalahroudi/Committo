import Foundation

/// How one conflict hunk is resolved.
public enum MergeChoice: Sendable, Equatable, Hashable {
    case ours, theirs
    /// Both sides: mine first, then theirs.
    case oursThenTheirs
    /// Both sides: theirs first, then mine.
    case theirsThenOurs
    /// The common ancestor's text (drops both changes).
    case base
    /// Text the user (or an accepted AI suggestion) wrote.
    case manual(String)

    public var title: String {
        switch self {
        case .ours: "Mine"; case .theirs: "Theirs"; case .oursThenTheirs: "Mine, then theirs"
        case .theirsThenOurs: "Theirs, then mine"; case .base: "Base"; case .manual: "Edited"
        }
    }
}

/// One place where both sides changed the same lines differently. Lines keep their terminators.
public struct MergeHunk: Sendable, Equatable, Identifiable {
    public let id: Int
    public let base: [String], ours: [String], theirs: [String]
    public var choice: MergeChoice?

    public init(id: Int, base: [String], ours: [String], theirs: [String], choice: MergeChoice? = nil) {
        self.id = id; self.base = base; self.ours = ours; self.theirs = theirs; self.choice = choice
    }

    public var isResolved: Bool { choice != nil }

    /// The text a choice produces for this hunk.
    public func text(for choice: MergeChoice) -> String {
        switch choice {
        case .ours: MergeDocument.join([ours])
        case .theirs: MergeDocument.join([theirs])
        case .oursThenTheirs: MergeDocument.join([ours, theirs])
        case .theirsThenOurs: MergeDocument.join([theirs, ours])
        case .base: MergeDocument.join([base])
        case .manual(let s): s
        }
    }

    public var resolvedText: String? { choice.map(text(for:)) }
}

/// A stretch of the file. `merged` holds the agreed text for regions without a conflict.
public struct MergeRegion: Sendable, Equatable, Identifiable {
    public enum Kind: Sendable, Equatable {
        /// Nobody changed it.
        case unchanged
        /// Only one side changed it (or both made the same change); that change is taken.
        case changedByOurs, changedByTheirs, changedByBoth
        /// Both changed it differently: index into `MergeDocument.hunks`.
        case conflict(Int)
    }
    public let id: Int
    public let kind: Kind
    public let base: [String], ours: [String], theirs: [String]
    /// The result for non-conflict regions (empty for conflicts: see the hunk's choice).
    public let merged: [String]

    public var hunkIndex: Int? { if case .conflict(let i) = kind { return i }; return nil }
}

/// A 3-way merge of base / ours / theirs, split into agreed regions and conflict hunks.
/// The result is built only from the three inputs and the user's choices, so it never contains conflict markers
/// unless an input already did.
public struct MergeDocument: Sendable, Equatable {
    public private(set) var regions: [MergeRegion] = []
    public var hunks: [MergeHunk] = []

    public init(base: String, ours: String, theirs: String) {
        let b = LineDiff.lines(base), o = LineDiff.lines(ours), t = LineDiff.lines(theirs)
        build(b, o, t)
    }

    public var unresolvedCount: Int { hunks.reduce(0) { $0 + ($1.isResolved ? 0 : 1) } }
    public var isResolved: Bool { unresolvedCount == 0 }

    public mutating func choose(_ choice: MergeChoice?, hunk id: Int) {
        guard let i = hunks.firstIndex(where: { $0.id == id }) else { return }
        hunks[i].choice = choice
    }
    /// Applies one choice to every hunk ("take all mine / theirs").
    public mutating func chooseAll(_ choice: MergeChoice) { for i in hunks.indices { hunks[i].choice = choice } }
    /// Forgets every choice (back to the freshly computed merge).
    public mutating func reset() { for i in hunks.indices { hunks[i].choice = nil } }

    /// The merged file, or nil while any hunk is unresolved.
    public func result() -> String? {
        guard isResolved else { return nil }
        return Self.join(pieces(unresolved: { _ in [] }))
    }

    /// The merged file with git-style markers around unresolved hunks, for editing the whole result by hand.
    public func textWithMarkers(oursLabel: String = "mine", theirsLabel: String = "theirs") -> String {
        Self.join(pieces(unresolved: { h in
            [["<<<<<<< \(oursLabel)\n"], h.ours, ["=======\n"], h.theirs, [">>>>>>> \(theirsLabel)\n"]]
        }))
    }

    private func pieces(unresolved: (MergeHunk) -> [[String]]) -> [[String]] {
        var out: [[String]] = []
        for r in regions {
            if let i = r.hunkIndex {
                let h = hunks[i]
                if let t = h.resolvedText { out.append(t.isEmpty ? [] : [t]) } else { out += unresolved(h) }
            } else { out.append(r.merged) }
        }
        return out
    }

    /// Joins blocks of lines; a block that doesn't end in a newline gets one when more text follows,
    /// so two lines never run together.
    static func join(_ blocks: [[String]]) -> String {
        var s = ""
        for block in blocks where !block.isEmpty {
            if !s.isEmpty && !s.hasSuffix("\n") { s += "\n" }
            for l in block { s += l }
        }
        return s
    }

    // MARK: diff3

    private mutating func build(_ b: [String], _ o: [String], _ t: [String]) {
        let mo = LineDiff.match(b, o), mt = LineDiff.match(b, t)
        var i = 0, jo = 0, jt = 0
        var unchanged: [String] = []
        func flush() {
            if !unchanged.isEmpty { add(.unchanged, unchanged, unchanged, unchanged, merged: unchanged); unchanged = [] }
        }
        while i < b.count || jo < o.count || jt < t.count {
            if i < b.count && mo[i] == jo && mt[i] == jt {
                unchanged.append(b[i]); i += 1; jo += 1; jt += 1; continue
            }
            // Next base line both sides kept: everything before it is one changed chunk.
            var k = i
            while k < b.count && !(mo[k] != nil && mt[k] != nil) { k += 1 }
            let oEnd = k < b.count ? mo[k]! : o.count, tEnd = k < b.count ? mt[k]! : t.count
            let cb = Array(b[i..<k]), co = Array(o[jo..<oEnd]), ct = Array(t[jt..<tEnd])
            flush()
            let oursChanged = co != cb, theirsChanged = ct != cb
            if oursChanged && theirsChanged && co != ct { addConflict(cb, co, ct) }
            else if oursChanged && theirsChanged { add(.changedByBoth, cb, co, ct, merged: co) }
            else if oursChanged { add(.changedByOurs, cb, co, ct, merged: co) }
            else if theirsChanged { add(.changedByTheirs, cb, co, ct, merged: ct) }
            else if !cb.isEmpty { add(.unchanged, cb, co, ct, merged: cb) }
            i = k; jo = oEnd; jt = tEnd
        }
        flush()
    }

    private mutating func add(_ kind: MergeRegion.Kind, _ b: [String], _ o: [String], _ t: [String], merged: [String]) {
        regions.append(MergeRegion(id: regions.count, kind: kind, base: b, ours: o, theirs: t, merged: merged))
    }

    /// Lines both sides agree on are split out of a conflict, so a hunk shows only what really differs.
    /// With no base (add/add, or pure insertions) the two sides are diffed against each other and may give several hunks;
    /// otherwise only the common start and end are trimmed and the hunk keeps the whole base.
    private mutating func addConflict(_ b: [String], _ o: [String], _ t: [String]) {
        var pre = 0
        while pre < o.count && pre < t.count && o[pre] == t[pre] { pre += 1 }
        var suf = 0
        while suf < o.count - pre && suf < t.count - pre && o[o.count - 1 - suf] == t[t.count - 1 - suf] { suf += 1 }
        let head = Array(o[..<pre]), tail = Array(o[(o.count - suf)...])
        let mo = Array(o[pre..<(o.count - suf)]), mt = Array(t[pre..<(t.count - suf)])
        if !head.isEmpty { add(.changedByBoth, [], head, head, merged: head) }
        if b.isEmpty {
            // Split the middle on lines the two sides share.
            let m = LineDiff.match(mo, mt)
            var i = 0, j = 0
            var same: [String] = []
            func flushSame() { if !same.isEmpty { add(.changedByBoth, [], same, same, merged: same); same = [] } }
            while i < mo.count || j < mt.count {
                if i < mo.count && m[i] == j { same.append(mo[i]); i += 1; j += 1; continue }
                var k = i
                while k < mo.count && m[k] == nil { k += 1 }
                let jEnd = k < mo.count ? m[k]! : mt.count
                flushSame()
                pushHunk([], Array(mo[i..<k]), Array(mt[j..<jEnd]))
                i = k; j = jEnd
            }
            flushSame()
        } else {
            pushHunk(b, mo, mt)
        }
        if !tail.isEmpty { add(.changedByBoth, [], tail, tail, merged: tail) }
    }

    private mutating func pushHunk(_ b: [String], _ o: [String], _ t: [String]) {
        let h = MergeHunk(id: hunks.count, base: b, ours: o, theirs: t)
        add(.conflict(hunks.count), b, o, t, merged: [])
        hunks.append(h)
    }
}
