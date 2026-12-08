import Foundation

/// What kind of conflict a path is in, read from which index stages exist (1 base, 2 ours, 3 theirs).
public enum ConflictKind: String, Sendable, Equatable {
    /// Both sides changed a file that existed in the base.
    case content
    /// Both sides added a file at this path (no base).
    case addAdd
    /// We deleted (or never had) the file; they changed it.
    case deletedByUs
    /// They deleted (or never had) the file; we changed it.
    case deletedByThem
}

/// The three versions of a conflicted file, straight from the index (never parsed out of marker text).
public struct ConflictVersions: Sendable, Equatable {
    public let path: String
    public let kind: ConflictKind
    public let base: String?, ours: String?, theirs: String?
    /// A side holds NUL bytes or isn't valid UTF-8: only whole-side resolution is offered.
    public let isBinary: Bool
    /// A side is bigger than `ConflictVersions.maxTextBytes`.
    public let isTooLarge: Bool

    /// Files above this size are resolved by taking a side, or in the external tool.
    public static let maxTextBytes = 4 << 20

    /// Text conflicts open in the hunk editor; delete/modify, binary and huge files get a whole-file choice.
    public var isTextMergeable: Bool { !isBinary && !isTooLarge && ours != nil && theirs != nil }

    public func document() -> MergeDocument? {
        guard isTextMergeable, let o = ours, let t = theirs else { return nil }
        return MergeDocument(base: base ?? "", ours: o, theirs: t)
    }
}

/// Names for the two sides of the conflict, for labels and the AI prompt.
public struct ConflictSides: Sendable, Equatable {
    public var ours: String, theirs: String
    public var oursSubject: String, theirsSubject: String
    public init(ours: String = "mine", theirs: String = "theirs", oursSubject: String = "", theirsSubject: String = "") {
        self.ours = ours; self.theirs = theirs; self.oursSubject = oursSubject; self.theirsSubject = theirsSubject
    }
}

/// One unmerged index entry (`git ls-files -u`).
struct StageEntry: Codable, Sendable, Equatable {
    let mode: String, sha: String, stage: Int
}

/// What a path looked like before it was resolved, so "Undo resolution" can put the conflict back exactly.
struct ResolutionSnapshot: Codable, Sendable {
    let path: String
    let operation: String
    let head: String
    let entries: [StageEntry]
    let hadWorkFile: Bool
}

extension GitRepository {
    func unmergedEntries(_ path: String) async throws -> [StageEntry] {
        let out = try await git(["ls-files", "-u", "-z", "--", ":(literal)\(path)"])
        return out.split(separator: "\0").compactMap { rec in
            guard let tab = rec.firstIndex(of: "\t") else { return nil }
            let f = rec[..<tab].split(separator: " ")
            guard f.count == 3, let st = Int(f[2]), String(rec[rec.index(after: tab)...]) == path else { return nil }
            return StageEntry(mode: String(f[0]), sha: String(f[1]), stage: st)
        }.sorted { $0.stage < $1.stage }
    }

    /// Base, ours and theirs for a conflicted path, read from index stages 1, 2 and 3.
    public func conflictVersions(_ path: String) async throws -> ConflictVersions {
        let entries = try await unmergedEntries(path)
        guard !entries.isEmpty else { throw EngineError(message: "\(path) is not in conflict.") }
        var text: [Int: String] = [:]
        var binary = false, large = false
        for e in entries {
            let size = Int(try await git(["cat-file", "-s", e.sha]).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
            if size > ConflictVersions.maxTextBytes { large = true; text[e.stage] = ""; continue }
            let s = try await git(["cat-file", "blob", e.sha])
            // Lossy UTF-8 decoding turns invalid bytes into U+FFFD; git itself calls a file binary when it holds NUL.
            if s.contains("\0") || s.contains("\u{FFFD}") || e.mode == "160000" || e.mode == "120000" { binary = true }
            text[e.stage] = s
        }
        let has = Set(entries.map(\.stage))
        let kind: ConflictKind = has.contains(2) && has.contains(3) ? (has.contains(1) ? .content : .addAdd)
            : has.contains(2) ? .deletedByThem : .deletedByUs
        return ConflictVersions(path: path, kind: kind, base: text[1], ours: text[2], theirs: text[3], isBinary: binary, isTooLarge: large)
    }

    /// Writes the merged text, stages it, and keeps a snapshot for `undoResolution`.
    /// Refuses while the text still holds conflict markers.
    public func saveResolution(_ path: String, text: String) async throws {
        if Self.hasConflictMarkers(text) {
            throw EngineError(message: "The result for \(path) still contains conflict markers (<<<<<<< / >>>>>>>). Resolve every conflict first.")
        }
        guard try await snapshotConflict(path) else { throw EngineError(message: "\(path) is not in conflict any more.") }
        let f = url.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Not atomic: writing in place keeps the file's permissions (an executable script stays executable).
        try Data(text.utf8).write(to: f)
        try await git(["add", "--", path])
    }

    // MARK: Undo

    private func snapshotDir() async throws -> URL { try await gitPath("committo/resolutions") }

    private func snapshotName(_ path: String) -> String {
        var h: UInt64 = 0xcbf29ce484222325
        for b in path.utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return String(h, radix: 16)
    }

    private func opMarker() async -> String { (await operationInProgress())?.rawValue ?? "" }
    private func headSha() async -> String { ((try? await git(["rev-parse", "HEAD"])) ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Records the unmerged stages and the working file of `path`. Returns false when the path isn't conflicted.
    @discardableResult
    func snapshotConflict(_ path: String) async throws -> Bool {
        let entries = try await unmergedEntries(path)
        guard !entries.isEmpty else { return false }
        guard !path.contains("\n"), !path.contains("\t") else { return true }   // can't be fed back to update-index
        let dir = try await snapshotDir(), name = snapshotName(path), fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let work = url.appendingPathComponent(path), copy = dir.appendingPathComponent(name + ".work")
        try? fm.removeItem(at: copy)
        let had = fm.fileExists(atPath: work.path)
        if had { try fm.copyItem(at: work, to: copy) }
        let snap = ResolutionSnapshot(path: path, operation: await opMarker(), head: await headSha(), entries: entries, hadWorkFile: had)
        try JSONEncoder().encode(snap).write(to: dir.appendingPathComponent(name + ".json"), options: .atomic)
        return true
    }

    private func loadSnapshot(_ path: String) async -> ResolutionSnapshot? {
        guard let dir = try? await snapshotDir(),
              let d = try? Data(contentsOf: dir.appendingPathComponent(snapshotName(path) + ".json")) else { return nil }
        return try? JSONDecoder().decode(ResolutionSnapshot.self, from: d)
    }

    /// A snapshot is usable while the same operation is still stopped at the same commit and the path isn't conflicted again.
    private func isUsable(_ s: ResolutionSnapshot) async -> Bool {
        guard !s.operation.isEmpty, s.operation == (await opMarker()), s.head == (await headSha()) else { return false }
        return ((try? await unmergedEntries(s.path)) ?? []).isEmpty
    }

    /// Paths resolved during the current operation that can still be put back into conflict.
    public func undoableResolutions() async -> [String] {
        guard let dir = try? await snapshotDir(),
              let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return [] }
        var out: [String] = []
        for n in names where n.hasSuffix(".json") {
            guard let d = try? Data(contentsOf: dir.appendingPathComponent(n)),
                  let s = try? JSONDecoder().decode(ResolutionSnapshot.self, from: d) else { continue }
            if await isUsable(s) { out.append(s.path) }
        }
        return out.sorted()
    }

    /// Puts a resolved path back exactly as it was before it was resolved: the same unmerged index stages
    /// and the same working file (markers and all).
    public func undoResolution(_ path: String) async throws {
        guard let s = await loadSnapshot(path), await isUsable(s) else {
            throw EngineError(message: "\(path) can't be put back into conflict: the operation moved on since it was resolved.")
        }
        let zeros = String(repeating: "0", count: s.entries.first?.sha.count ?? 40)
        var info = "0 \(zeros)\t\(path)\n"
        for e in s.entries { info += "\(e.mode) \(e.sha) \(e.stage)\t\(path)\n" }
        try await git(["update-index", "--index-info"], stdin: info)
        let dir = try await snapshotDir(), name = snapshotName(path), fm = FileManager.default
        let work = url.appendingPathComponent(path), copy = dir.appendingPathComponent(name + ".work")
        try? fm.removeItem(at: work)
        if s.hadWorkFile {
            try fm.createDirectory(at: work.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: copy, to: work)
        }
        try? fm.removeItem(at: copy)
        try? fm.removeItem(at: dir.appendingPathComponent(name + ".json"))
    }

    // MARK: Labels

    /// Who "mine" and "theirs" are for the operation in progress. In a rebase, "mine" is the branch being built
    /// on top of upstream and "theirs" is your commit being replayed.
    public func conflictSides() async -> ConflictSides {
        func describe(_ rev: String) async -> (String, String) {
            guard let line = try? await git(["log", "-1", "--format=%h%x00%s", rev, "--"]) else { return ("", "") }
            let p = line.trimmingCharacters(in: .newlines).components(separatedBy: "\0")
            return (p.first ?? "", p.count > 1 ? p[1] : "")
        }
        let branch = ((try? await git(["branch", "--show-current"])) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let (oh, os) = await describe("HEAD")
        var s = ConflictSides(ours: branch.isEmpty ? oh : "\(branch) · \(oh)", oursSubject: os)
        let op = await operationInProgress()
        let theirRef: String? = switch op {
        case .merge: "MERGE_HEAD"; case .rebase: "REBASE_HEAD"; case .cherryPick: "CHERRY_PICK_HEAD"; case .revert: "REVERT_HEAD"; case .applyPatches, nil: nil
        }
        if let ref = theirRef {
            let (th, ts) = await describe(ref)
            if !th.isEmpty {
                var name = th
                if op == .merge, let n = try? await git(["name-rev", "--name-only", "--refs=refs/heads/*", "--refs=refs/remotes/*", ref]) {
                    let n = n.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !n.isEmpty && n != "undefined" { name = "\(n) · \(th)" }
                }
                s.theirs = op == .revert ? "revert of \(th)" : name
                s.theirsSubject = ts
            }
        }
        if op == .rebase { s.ours = "upstream · \(oh)" }
        if op == .applyPatches {
            s.theirs = "patch"
            if let p = try? await gitPath("rebase-apply/final-commit"), let msg = try? String(contentsOf: p, encoding: .utf8) {
                s.theirsSubject = msg.split(separator: "\n").first.map(String.init) ?? ""
            }
        }
        return s
    }
}
