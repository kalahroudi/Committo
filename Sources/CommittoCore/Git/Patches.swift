import Foundation

/// A patch file read before applying: what it changes and whether it applies here.
public struct PatchPreview: Sendable, Equatable {
    public struct File: Hashable, Sendable {
        public let path: String
        public let added: Int?
        public let removed: Int?
        public var isBinary: Bool { added == nil }
    }
    /// Mails from `git format-patch` (one commit each, author and message kept) rather than a plain diff.
    public let isMailbox: Bool
    /// Commit subjects in a mailbox, in order.
    public let subjects: [String]
    public let files: [File]
    /// Applies as it is.
    public let appliesCleanly: Bool
    /// Applies with a 3-way merge from the blobs it records (may leave conflicts to resolve).
    public let appliesWithThreeWay: Bool
    /// git's message when it does not apply cleanly.
    public let problem: String?
    public var added: Int { files.reduce(0) { $0 + ($1.added ?? 0) } }
    public var removed: Int { files.reduce(0) { $0 + ($1.removed ?? 0) } }
}

/// How to apply a patch.
public enum PatchApplyMode: String, Sendable, CaseIterable, Identifiable {
    /// Change the files only (`git apply`).
    case workTree
    /// Change the files and stage them (`git apply --index`).
    case stage
    /// Commit each mail with its author and message (`git am --3way`); stops on conflicts like a rebase.
    case commits
    public var id: String { rawValue }
    public var title: String {
        switch self { case .workTree: "Change files"; case .stage: "Change and stage"; case .commits: "Commit each patch" }
    }
}

public enum PatchFileError: LocalizedError, Equatable, Sendable {
    case empty
    case notAMailbox
    case doesNotApply(String)

    public var errorDescription: String? {
        switch self {
        case .empty: "That file has no changes in it."
        case .notAMailbox: "This is a plain diff, not patches made with git format-patch, so it can't be committed with author and message. Apply it to the files instead."
        case .doesNotApply(let m): "The patch doesn't apply here: \(m)"
        }
    }
}

extension GitRepository {
    static func isMailbox(_ text: String) -> Bool {
        let head = text.prefix(4096)
        return head.hasPrefix("From ") && head.contains("\nSubject: ") || head.hasPrefix("From: ") && head.contains("\nSubject: ")
    }

    static func mailSubjects(_ text: String) -> [String] {
        var out: [String] = []
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        var i = 0
        while i < lines.count {
            let l = lines[i]
            if l.hasPrefix("Subject: ") {
                var s = String(l.dropFirst(9))
                // Folded header lines continue with whitespace.
                while i + 1 < lines.count, lines[i + 1].hasPrefix(" ") || lines[i + 1].hasPrefix("\t") {
                    i += 1; s += " " + lines[i].trimmingCharacters(in: .whitespaces)
                }
                if s.hasPrefix("["), let close = s.firstIndex(of: "]") { s = String(s[s.index(after: close)...]).trimmingCharacters(in: .whitespaces) }
                out.append(s)
            }
            i += 1
        }
        return out
    }

    /// Reads `text` without changing anything: files with line counts, and whether it applies cleanly or with a 3-way merge.
    public func previewPatch(_ text: String) async throws -> PatchPreview {
        guard text.contains("diff --git") || text.contains("\n+++ ") || text.hasPrefix("--- ") else { throw PatchFileError.empty }
        let stat = try await Shell.run("git", ["apply", "--numstat", "-"], cwd: url, stdin: text)
        let files: [PatchPreview.File] = stat.stdout.split(separator: "\n").compactMap { line in
            let f = line.split(separator: "\t", maxSplits: 2).map(String.init)
            guard f.count == 3 else { return nil }
            return .init(path: f[2], added: Int(f[0]), removed: Int(f[1]))
        }
        if files.isEmpty && !stat.ok { throw PatchFileError.doesNotApply(stat.stderr.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let check = try await Shell.run("git", ["apply", "--check", "-"], cwd: url, stdin: text)
        var threeWay = check.ok
        if !check.ok {
            threeWay = (try await Shell.run("git", ["apply", "--check", "--3way", "-"], cwd: url, stdin: text)).ok
        }
        let mailbox = Self.isMailbox(text)
        return PatchPreview(isMailbox: mailbox, subjects: mailbox ? Self.mailSubjects(text) : [], files: files,
                            appliesCleanly: check.ok, appliesWithThreeWay: threeWay,
                            problem: check.ok ? nil : check.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Applies a patch file. `threeWay` falls back to a 3-way merge for the files and stages (git requires that).
    /// `.commits` runs `git am --3way`; when it stops on a conflict the repository shows "Apply patches" in progress.
    public func applyPatchFile(_ text: String, mode: PatchApplyMode, threeWay: Bool = false) async throws {
        switch mode {
        case .workTree, .stage:
            var a = ["apply"]
            if threeWay { a.append("--3way") } else if mode == .stage { a.append("--index") }
            let r = try await Shell.run("git", ["-c", "core.quotepath=off"] + a + ["-"], cwd: url, stdin: text)
            guard r.ok else { throw PatchFileError.doesNotApply(r.stderr.trimmingCharacters(in: .whitespacesAndNewlines)) }
        case .commits:
            guard Self.isMailbox(text) else { throw PatchFileError.notAMailbox }
            let r = try await Shell.run("git", ["am", "--3way", "--keep-cr"], cwd: url, env: ["GIT_EDITOR": "true"], stdin: text)
            guard r.ok else { throw ShellError(command: "git am --3way", result: r) }
        }
    }

    /// Writes one `.patch` file per commit in `base..head` (oldest first) into `folder`. Returns the files.
    @discardableResult
    public func exportPatches(_ hashes: [String], to folder: URL) async throws -> [URL] {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var out: [URL] = []
        // Oldest first, numbered like format-patch does for a series.
        let ordered = try await git(["rev-list", "--no-walk=sorted", "--reverse"] + hashes).split(separator: "\n").map(String.init)
        for (i, h) in ordered.enumerated() {
            let text = try await git(["format-patch", "-1", "--stdout", "--start-number", "\(i + 1)", h])
            let subject = Self.mailSubjects(text).first ?? h
            let slug = subject.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "-" }.reduce(into: "") { s, c in if !(c == "-" && s.hasSuffix("-")) { s.append(c) } }
            let file = folder.appendingPathComponent(String(format: "%04d-%@.patch", i + 1, String(slug.trimmingCharacters(in: CharacterSet(charactersIn: "-")).prefix(52))))
            try text.write(to: file, atomically: true, encoding: .utf8)
            out.append(file)
        }
        return out
    }
}
