import XCTest
@testable import CommittoCore

/// The pure 3-way merge model: region splitting, every choice, and the no-markers invariant.
final class MergeDocumentTests: XCTestCase {
    let base = "a\nb\nc\nd\ne\n"

    func testLinesRoundTrip() {
        for s in ["", "a", "a\n", "a\nb", "a\r\nb\r\n", "\n\n", "x\ny\n\nz"] {
            XCTAssertEqual(LineDiff.lines(s).joined(), s)
        }
        XCTAssertEqual(LineDiff.lines("a\nb"), ["a\n", "b"])
    }

    func testMatchIsALongestCommonSubsequence() {
        var rng = MergeRNG(7)
        for _ in 0..<200 {
            let a = (0..<Int(rng.next() % 12)).map { _ in "\(rng.next() % 4)\n" }
            let b = (0..<Int(rng.next() % 12)).map { _ in "\(rng.next() % 4)\n" }
            let m = LineDiff.match(a, b)
            var last = -1, count = 0
            for (i, j) in m.enumerated() { if let j { XCTAssertGreaterThan(j, last); XCTAssertEqual(a[i], b[j]); last = j; count += 1 } }
            XCTAssertEqual(count, lcsLength(a, b), "\(a) vs \(b)")
        }
    }

    func testOneSidedChangesMergeWithoutConflicts() {
        let doc = MergeDocument(base: base, ours: "A\nb\nc\nd\ne\n", theirs: "a\nb\nc\nd\nE\n")
        XCTAssertEqual(doc.hunks.count, 0)
        XCTAssertEqual(doc.result(), "A\nb\nc\nd\nE\n")
        XCTAssertTrue(doc.regions.contains { $0.kind == .changedByOurs })
        XCTAssertTrue(doc.regions.contains { $0.kind == .changedByTheirs })
    }

    func testSameChangeOnBothSidesIsNotAConflict() {
        let doc = MergeDocument(base: base, ours: "a\nX\nc\nd\ne\n", theirs: "a\nX\nc\nd\ne\n")
        XCTAssertTrue(doc.hunks.isEmpty)
        XCTAssertEqual(doc.result(), "a\nX\nc\nd\ne\n")
    }

    func testEveryChoice() {
        var doc = MergeDocument(base: base, ours: "a\nMINE\nc\nd\ne\n", theirs: "a\nTHEIRS\nc\nd\ne\n")
        XCTAssertEqual(doc.hunks.count, 1)
        XCTAssertEqual(doc.hunks[0].base, ["b\n"])
        XCTAssertNil(doc.result())
        XCTAssertEqual(doc.unresolvedCount, 1)
        let expected: [(MergeChoice, String)] = [
            (.ours, "a\nMINE\nc\nd\ne\n"), (.theirs, "a\nTHEIRS\nc\nd\ne\n"),
            (.oursThenTheirs, "a\nMINE\nTHEIRS\nc\nd\ne\n"), (.theirsThenOurs, "a\nTHEIRS\nMINE\nc\nd\ne\n"),
            (.base, base), (.manual("both\n"), "a\nboth\nc\nd\ne\n"), (.manual(""), "a\nc\nd\ne\n"),
        ]
        for (choice, text) in expected {
            doc.choose(choice, hunk: 0)
            XCTAssertEqual(doc.result(), text, "\(choice)")
        }
        doc.reset()
        XCTAssertNil(doc.result())
    }

    func testChoiceCombinationsAcrossSeveralHunks() {
        let ours = "MINE1\nb\nc\nMINE2\ne\n", theirs = "THEIRS1\nb\nc\nTHEIRS2\ne\n"
        var doc = MergeDocument(base: base, ours: ours, theirs: theirs)
        XCTAssertEqual(doc.hunks.count, 2)
        let choices: [MergeChoice] = [.ours, .theirs, .oursThenTheirs, .theirsThenOurs, .base, .manual("M\n")]
        func text(_ c: MergeChoice, _ n: Int) -> String {
            switch c {
            case .ours: "MINE\(n)\n"; case .theirs: "THEIRS\(n)\n"; case .oursThenTheirs: "MINE\(n)\nTHEIRS\(n)\n"
            case .theirsThenOurs: "THEIRS\(n)\nMINE\(n)\n"; case .base: n == 1 ? "a\n" : "d\n"; case .manual(let s): s
            }
        }
        for c1 in choices { for c2 in choices {
            doc.choose(c1, hunk: 0); doc.choose(c2, hunk: 1)
            XCTAssertEqual(doc.result(), text(c1, 1) + "b\nc\n" + text(c2, 2) + "e\n", "\(c1) / \(c2)")
        } }
        doc.chooseAll(.theirs)
        XCTAssertEqual(doc.result(), theirs)
        doc.choose(nil, hunk: 1)
        XCTAssertEqual(doc.unresolvedCount, 1)
    }

    func testMissingFinalNewlineNeverJoinsLines() {
        var doc = MergeDocument(base: "x\ny", ours: "x\nmine", theirs: "x\ntheirs")
        doc.choose(.oursThenTheirs, hunk: 0)
        XCTAssertEqual(doc.result(), "x\nmine\ntheirs")
        doc.choose(.manual("edited"), hunk: 0)
        XCTAssertEqual(doc.result(), "x\nedited")
        var mid = MergeDocument(base: "1\n2\n3\n", ours: "1\nA\n3\n", theirs: "1\nB\n3\n")
        mid.choose(.manual("no newline"), hunk: 0)
        XCTAssertEqual(mid.result(), "1\nno newline\n3\n")
    }

    func testAddAddSplitsOnSharedLines() {
        let doc = MergeDocument(base: "", ours: "head\nmine 1\nshared\nmine 2\ntail\n", theirs: "head\ntheirs 1\nshared\ntheirs 2\ntail\n")
        XCTAssertEqual(doc.hunks.count, 2)
        XCTAssertEqual(doc.hunks.map(\.ours), [["mine 1\n"], ["mine 2\n"]])
        XCTAssertEqual(doc.hunks.map(\.theirs), [["theirs 1\n"], ["theirs 2\n"]])
        var d = doc
        d.chooseAll(.ours)
        XCTAssertEqual(d.result(), "head\nmine 1\nshared\nmine 2\ntail\n")
    }

    func testConflictTrimsLinesBothSidesAgreeOn() {
        let doc = MergeDocument(base: "a\nb\nc\n", ours: "a\nsame\nX\nend\nc\n", theirs: "a\nsame\nY\nend\nc\n")
        XCTAssertEqual(doc.hunks.count, 1)
        XCTAssertEqual(doc.hunks[0].ours, ["X\n"])
        XCTAssertEqual(doc.hunks[0].theirs, ["Y\n"])
        XCTAssertEqual(doc.hunks[0].base, ["b\n"])
    }

    func testMarkersOnlyInTheEditableMarkerView() {
        let doc = MergeDocument(base: base, ours: "a\nMINE\nc\nd\ne\n", theirs: "a\nTHEIRS\nc\nd\ne\n")
        let marked = doc.textWithMarkers(oursLabel: "main", theirsLabel: "feature")
        XCTAssertTrue(GitRepository.hasConflictMarkers(marked))
        XCTAssertEqual(marked, "a\n<<<<<<< main\nMINE\n=======\nTHEIRS\n>>>>>>> feature\nc\nd\ne\n")
    }

    /// Property: for random inputs without markers and random choices, the result has no markers and agrees with the
    /// sides wherever they agree.
    func testResultNeverContainsMarkers() {
        var rng = MergeRNG(42)
        let words = ["a\n", "b\n", "c\n", "d\n", "<<<<<<<\n".replacingOccurrences(of: "<", with: "l"), "x", "y\n"]
        func randomText(_ from: [String]) -> String {
            var lines = from
            for _ in 0..<Int(rng.next() % 4) {
                let op = rng.next() % 3, at = lines.isEmpty ? 0 : Int(rng.next() % UInt64(lines.count))
                switch op {
                case 0: lines.insert(words[Int(rng.next() % UInt64(words.count))], at: min(at, lines.count))
                case 1: if !lines.isEmpty { lines.remove(at: at) }
                default: if !lines.isEmpty { lines[at] = words[Int(rng.next() % UInt64(words.count))] }
                }
            }
            return lines.joined()
        }
        for _ in 0..<500 {
            let b = (0..<Int(rng.next() % 8)).map { _ in words[Int(rng.next() % UInt64(words.count))] }.joined()
            let o = randomText(LineDiff.lines(b)), t = randomText(LineDiff.lines(b))
            var doc = MergeDocument(base: b, ours: o, theirs: t)
            let all: [MergeChoice] = [.ours, .theirs, .oursThenTheirs, .theirsThenOurs, .base, .manual("m\n")]
            for h in doc.hunks { doc.choose(all[Int(rng.next() % UInt64(all.count))], hunk: h.id) }
            let r = doc.result()!
            XCTAssertFalse(GitRepository.hasConflictMarkers(r))
            XCTAssertFalse(r.contains("<<<<<<<") || r.contains(">>>>>>>") || r.contains("\n=======\n"))
            if o == t { XCTAssertEqual(MergeDocument(base: b, ours: o, theirs: t).result(), o) }
            if b == o { XCTAssertEqual(MergeDocument(base: b, ours: o, theirs: t).result(), t) }
            if b == t { XCTAssertEqual(MergeDocument(base: b, ours: o, theirs: t).result(), o) }
            var mine = MergeDocument(base: b, ours: o, theirs: t); mine.chooseAll(.ours)
            var theirs = MergeDocument(base: b, ours: o, theirs: t); theirs.chooseAll(.theirs)
            // Regions keep every line: each side is rebuilt exactly from its own column.
            XCTAssertEqual(MergeDocument.join(mine.regions.map(\.ours)), o)
            XCTAssertEqual(MergeDocument.join(theirs.regions.map(\.theirs)), t)
        }
    }

    func testLargeRewriteStaysBounded() {
        let n = 30_000
        let b = (0..<n).map { "line \($0)\n" }.joined()
        let o = (0..<n).map { $0 % 2 == 0 ? "mine \($0)\n" : "line \($0)\n" }.joined()
        let t = (0..<n).map { $0 % 3 == 0 ? "theirs \($0)\n" : "line \($0)\n" }.joined()
        let start = Date()
        var doc = MergeDocument(base: b, ours: o, theirs: t)
        XCTAssertLessThan(Date().timeIntervalSince(start), 20)
        doc.chooseAll(.ours)
        XCTAssertFalse(GitRepository.hasConflictMarkers(doc.result()!))
    }

    func testAssistParsesFencedAnswerAndRefusesMarkers() throws {
        let s = try MergeAssist.parse("Keep both calls.\n```swift\nlet a = 1\nlet b = 2\n```\n")
        XCTAssertEqual(s.explanation, "Keep both calls.")
        XCTAssertEqual(s.text, "let a = 1\nlet b = 2\n")
        XCTAssertThrowsError(try MergeAssist.parse("```\n<<<<<<< HEAD\nx\n=======\ny\n>>>>>>> b\n```"))
        let doc = MergeDocument(base: base, ours: "a\nMINE\nc\nd\ne\n", theirs: "a\nTHEIRS\nc\nd\ne\n")
        let p = MergeAssist.prompt(path: "f.txt", hunk: doc.hunks[0], in: doc, sides: ConflictSides(ours: "main", theirs: "feature", oursSubject: "s1", theirsSubject: "s2"))
        XCTAssertTrue(p.contains("MINE:\n```\nMINE\n```"))
        XCTAssertTrue(p.contains("THEIRS:\n```\nTHEIRS\n```"))
        XCTAssertTrue(p.contains("Context before:\n```\na\n```"))
        XCTAssertTrue(p.contains("feature (\"s2\")"))
    }

    func lcsLength(_ a: [String], _ b: [String]) -> Int {
        var dp = [[Int]](repeating: [Int](repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in stride(from: a.count - 1, through: 0, by: -1) { for j in stride(from: b.count - 1, through: 0, by: -1) {
            dp[i][j] = a[i] == b[j] ? dp[i + 1][j + 1] + 1 : max(dp[i + 1][j], dp[i][j + 1])
        } }
        return dp[0][0]
    }
}

struct MergeRNG {
    var s: UInt64
    init(_ seed: UInt64) { s = seed }
    mutating func next() -> UInt64 { s &+= 0x9E3779B97F4A7C15; var z = s; z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9; z = (z ^ (z >> 27)) &* 0x94D049BB133111EB; return z ^ (z >> 31) }
}
