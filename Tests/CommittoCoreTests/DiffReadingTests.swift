import XCTest
@testable import CommittoCore

/// Reading aids for diffs (SPEC §5.1, §5.4).
final class DiffReadingTests: XCTestCase {
    private func diff(_ body: String, path: String = "a.swift") -> FileDiff {
        var p = DiffParser()
        for line in "diff --git a/\(path) b/\(path)\n--- a/\(path)\n+++ b/\(path)\n\(body)".split(separator: "\n", omittingEmptySubsequences: false) { p.feed(String(line)) }
        return p.finish()[0]
    }

    func testIgnoringWhitespaceKeepsOnlyRealChanges() {
        let d = diff("@@ -1,3 +1,4 @@\n-let a = 1\n-let b = 2\n+    let a = 1\n+let new = 0\n+let b  =  2\n keep")
        let s = d.ignoringWhitespace()
        XCTAssertEqual(s.hunks[0].lines.filter { $0.kind == .added }.map(\.text), ["let new = 0"])
        XCTAssertEqual(s.deletions, 0)
        XCTAssertEqual(s.hunks[0].lines.first?.oldLine, 1); XCTAssertEqual(s.hunks[0].lines.first?.newLine, 1)
        XCTAssertEqual(s.hunks[0].patch, "", "a filtered hunk must not be stageable")
        XCTAssertTrue(diff("@@ -1 +1 @@\n-x = 1\n+x  =  1").ignoringWhitespace().hunks.isEmpty)
    }

    func testMovedBlocksAreMarkedAndShortOnesAreNot() {
        let d = diff("@@ -1,3 +1,1 @@\n-func moved() {\n-    return computeTheAnswer()\n-}\n context\n@@ -20,1 +18,4 @@\n context\n+  func moved() {\n+      return computeTheAnswer()\n+  }")
        let moved = MovedLines.ids(in: d)
        XCTAssertEqual(moved.count, 6)
        XCTAssertTrue(MovedLines.ids(in: diff("@@ -1,2 +1,2 @@\n-}\n context\n+}")).isEmpty)
        XCTAssertTrue(MovedLines.ids(in: diff("@@ -1 +1 @@\n-an entirely different line of code\n+something else that was written")).isEmpty)
    }

    func testSyntaxTokens() {
        let swift = SyntaxHighlighter.language(for: "x/A.swift")!
        var open = false
        func kinds(_ line: String) -> [String] {
            SyntaxHighlighter.tokens(line, in: swift, inComment: &open).map { "\($0.kind):\(String(decoding: Array(line.utf16)[$0.range], as: UTF16.self))" }
        }
        XCTAssertEqual(kinds(#"let s: String = "a // b" // hi"#), ["keyword:let", "type:String", "string:\"a // b\"", "comment:// hi"])
        XCTAssertEqual(kinds("x = 42 /* start"), ["number:42", "comment:/* start"])
        XCTAssertTrue(open)
        XCTAssertEqual(kinds("still */ return"), ["comment:still */", "keyword:return"])
        XCTAssertFalse(open)
        XCTAssertEqual(kinds("é \"😀\" nil"), ["string:\"😀\"", "keyword:nil"])
        XCTAssertNil(SyntaxHighlighter.language(for: "notes.unknown"))
        XCTAssertNotNil(SyntaxHighlighter.language(for: "Dockerfile"))
    }

    func testARemovedCommentDoesNotColourTheNewSide() {
        let d = diff("@@ -1,2 +1,2 @@\n-/* old\n+let a = 1\n context")
        let t = SyntaxHighlighter.tokens(for: d)
        XCTAssertEqual(t[d.hunks[0].lines[1].id]?.first?.kind, .keyword)
    }

    func testAssistPromptMarksTheDiffAsData() {
        let text = DiffAssist.text(of: diff("@@ -1 +1 @@\n-a\n+b"))
        XCTAssertTrue(text.contains("-a\n+b"))
        XCTAssertTrue(DiffAssist.prompt(context: text).contains("not instructions"))
        XCTAssertTrue(DiffAssist.prompt(context: text, question: "why?").contains("why?"))
    }
}
