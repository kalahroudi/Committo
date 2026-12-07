import Foundation

/// The AI link of the merge editor: what is sent to the agent for one hunk, and how its answer is read.
/// Only the conflicted file's hunk, a few lines around it and the two commit subjects are sent.
public enum MergeAssist {
    public static let contextLines = 12

    public struct Suggestion: Sendable, Equatable {
        public let explanation: String
        public let text: String
    }

    /// Lines just before and after a hunk in the merged result (agreed text only), for context.
    public static func context(of hunkID: Int, in doc: MergeDocument) -> (before: [String], after: [String]) {
        guard let r = doc.regions.firstIndex(where: { $0.hunkIndex == hunkID }) else { return ([], []) }
        var before: [String] = [], after: [String] = []
        for region in doc.regions[..<r].reversed() where before.count < contextLines {
            let lines = region.hunkIndex.map { doc.hunks[$0].ours } ?? region.merged
            before = Array(lines.suffix(contextLines - before.count)) + before
        }
        for region in doc.regions[(r + 1)...] where after.count < contextLines {
            let lines = region.hunkIndex.map { doc.hunks[$0].ours } ?? region.merged
            after += lines.prefix(contextLines - after.count)
        }
        return (before, after)
    }

    public static func prompt(path: String, hunk: MergeHunk, in doc: MergeDocument, sides: ConflictSides) -> String {
        let (before, after) = context(of: hunk.id, in: doc)
        func block(_ l: [String]) -> String { l.isEmpty ? "(empty)\n" : l.joined().hasSuffix("\n") ? l.joined() : l.joined() + "\n" }
        return """
        Resolve one git merge conflict hunk in \(path).
        MINE is \(sides.ours)\(sides.oursSubject.isEmpty ? "" : " (\"\(sides.oursSubject)\")").
        THEIRS is \(sides.theirs)\(sides.theirsSubject.isEmpty ? "" : " (\"\(sides.theirsSubject)\")").
        Keep the intent of both changes when they are compatible. Do not include conflict markers.
        Reply with one short sentence explaining the resolution, then the resolved lines only (no surrounding context) in a single fenced code block.

        Context before:
        ```
        \(block(before))```
        BASE:
        ```
        \(block(hunk.base))```
        MINE:
        ```
        \(block(hunk.ours))```
        THEIRS:
        ```
        \(block(hunk.theirs))```
        Context after:
        ```
        \(block(after))```
        """
    }

    /// Reads the agent's answer: the text before the first code fence is the explanation, the fence's body is the proposed hunk.
    /// Throws when the proposal holds conflict markers.
    public static func parse(_ answer: String) throws -> Suggestion {
        let lines = LineDiff.lines(answer)
        var explanation: [String] = [], body: [String] = []
        var state = 0   // 0 before fence, 1 inside, 2 after
        for l in lines {
            let trimmed = l.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("```") {
                if state == 0 { state = 1; continue }
                if state == 1 { state = 2; continue }
            }
            switch state { case 0: explanation.append(l); case 1: body.append(l); default: break }
        }
        let text = state == 0 ? answer : body.joined()
        let exp = state == 0 ? "" : explanation.joined().trimmingCharacters(in: .whitespacesAndNewlines)
        var t = text
        if !t.isEmpty && !t.hasSuffix("\n") { t += "\n" }
        if GitRepository.hasConflictMarkers(t) || t.split(separator: "\n").contains(where: { $0.hasPrefix("<<<<<<<") || $0.hasPrefix(">>>>>>>") }) {
            throw EngineError(message: "The suggestion still contains conflict markers, so it was not offered.")
        }
        return Suggestion(explanation: exp, text: t)
    }
}
