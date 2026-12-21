import Foundation

// MARK: - Models

/// What `git clean` should consider. `directories` = `-d`; `ignored` = `-x` (untracked and ignored); `onlyIgnored` = `-X`.
public struct CleanOptions: Sendable, Equatable, Hashable {
    public var directories: Bool
    public var ignored: Bool
    public var onlyIgnored: Bool
    public init(directories: Bool = true, ignored: Bool = false, onlyIgnored: Bool = false) {
        self.directories = directories; self.ignored = ignored; self.onlyIgnored = onlyIgnored
    }
    var flags: [String] {
        var f: [String] = []
        if directories { f.append("-d") }
        if onlyIgnored { f.append("-X") } else if ignored { f.append("-x") }
        return f
    }
}

/// One entry of the `git clean -n` dry run.
public struct CleanCandidate: Sendable, Hashable, Identifiable {
    public var id: String { path }
    /// Repository-relative; directories end in `/`.
    public let path: String
    public let isDirectory: Bool
    /// Bytes on disk (a directory's files summed).
    public let size: Int64
    /// Matched by `.gitignore` (as opposed to simply not tracked).
    public let isIgnored: Bool
    /// Files inside a directory entry (1 for a file).
    public let fileCount: Int
}

/// Files saved before a working-copy change, as a commit under `refs/committo/backup/` (kept 30 days, see `pruneBackups`).
/// The commit holds only the saved files, so restoring it never touches anything else.
public struct FileSnapshot: Sendable, Equatable, Hashable {
    public let ref: String
    public let paths: [String]
}

/// A working-copy snapshot as listed for Time Machine / Undo.
public struct FileSnapshotInfo: Sendable, Equatable, Identifiable {
    public var id: String { ref }
    public let ref: String, label: String, date: Date, fileCount: Int
}

public struct CleanResult: Sendable, Equatable {
    /// Nil when nothing with content was removed (e.g. only empty directories).
    public let snapshot: FileSnapshot?
    public let removed: [String]
}

public struct PickOptions: Sendable, Equatable, Hashable {
    /// `-x`: append "(cherry picked from commit …)". Cherry-pick only.
    public var recordOrigin: Bool
    /// `-n`: apply the changes to the index and working tree without committing.
    public var noCommit: Bool
    /// `-m <n>`: for merge commits, the parent (1-based) whose side is the mainline.
    public var mainline: Int?
    public init(recordOrigin: Bool = false, noCommit: Bool = false, mainline: Int? = nil) {
        self.recordOrigin = recordOrigin; self.noCommit = noCommit; self.mainline = mainline
    }
}

public enum PickKind: String, Sendable { case cherryPick = "cherry-pick", revert }

public enum PickOutcome: Sendable, Equatable {
    /// Every commit applied. The snapshot restores the branch, index and tracked changes as they were before.
    case finished(OperationSnapshot)
    /// Stopped on a conflict; the operation is in progress (banner: Continue / Skip / Abort). The snapshot is kept for Undo.
    case stopped(OperationSnapshot, conflicts: [String])
}

public enum WorkingCopyError: LocalizedError, Equatable, Sendable {
    case invalidPath(String)
    case destinationExists(String)
    case notInCommit(path: String, commit: String)
    case operationInProgress(String)
    case nothingSelected
    case mergeNeedsParent(String)

    public var errorDescription: String? {
        switch self {
        case .invalidPath(let p): "“\(p)” isn't a path inside this repository."
        case .destinationExists(let p): "\(p) already exists. Choose another name."
        case .notInCommit(let p, let c): "\(p) doesn't exist in \(c.prefix(7))."
        case .operationInProgress(let op): "A \(op) is in progress. Continue or abort it first."
        case .nothingSelected: "Nothing was selected."
        case .mergeNeedsParent(let c): "\(c.prefix(7)) is a merge commit. Choose which parent is the mainline."
        }
    }
}

// MARK: - Engine

extension GitRepository {
    /// `git` with extra environment and literal pathspecs (a file named `*.txt` means that file).
    @discardableResult
    func gitLiteral(_ args: [String], env: [String: String] = [:], stdin: String? = nil) async throws -> String {
        try await Shell.check("git", ["-c", "core.quotepath=off", "--literal-pathspecs"] + args, cwd: url, env: env, stdin: stdin)
    }

    /// Rejects absolute paths and anything that climbs out of the repository.
    func checkedRelative(_ path: String) throws -> String {
        let p = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = p.split(separator: "/", omittingEmptySubsequences: true)
        guard !p.isEmpty, !p.hasPrefix("/"), !parts.contains(".."), !parts.contains("."), parts.first != ".git" else {
            throw WorkingCopyError.invalidPath(path)
        }
        return parts.joined(separator: "/")
    }

    // MARK: Snapshots of files

    /// Saves the working-tree content of `paths` (files or directories, tracked, untracked or ignored) as a commit that holds
    /// only those files, under `refs/committo/backup/<stamp>-<label>-<sha7>`. Returns nil when there is nothing to save.
    public func snapshotFiles(_ paths: [String], label: String) async throws -> FileSnapshot? {
        let existing = paths.filter { FileManager.default.fileExists(atPath: url.appendingPathComponent($0).path) }
        guard !existing.isEmpty else { return nil }
        let index = try await gitPath("committo/snapshot-index-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: index.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: index) }
        let env = ["GIT_INDEX_FILE": index.path]
        let list = existing.joined(separator: "\0") + "\0"
        try await gitLiteral(["add", "-f", "--pathspec-from-file=-", "--pathspec-file-nul"], env: env, stdin: list)
        let saved = try await gitLiteral(["ls-files", "-z"], env: env).split(separator: "\0").map(String.init)
        guard !saved.isEmpty else { return nil }
        let tree = try await gitLiteral(["write-tree"], env: env).trimmingCharacters(in: .whitespacesAndNewlines)
        let head = (try? await git(["rev-parse", "--verify", "-q", "HEAD"]))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let message = "Committo snapshot: \(label)\n\n" + saved.joined(separator: "\n")
        let sha = try await git(["commit-tree", tree] + (head.isEmpty ? [] : ["-p", head]), stdin: message).trimmingCharacters(in: .whitespacesAndNewlines)
        let ref = try await createBackup(label: "files-\(label)", sha: sha)
        return FileSnapshot(ref: ref, paths: saved)
    }

    /// Writes the files of a snapshot back into the working tree (the index is left alone). Files that exist now and
    /// differ are saved first, so this is itself undoable; the returned snapshot (if any) holds them.
    @discardableResult
    public func restoreFiles(_ snapshot: FileSnapshot) async throws -> FileSnapshot? {
        let sha = try await git(["rev-parse", "--verify", "\(snapshot.ref)^{commit}"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let files = try await gitLiteral(["ls-tree", "-r", "-z", "--name-only", sha]).split(separator: "\0").map(String.init)
        guard !files.isEmpty else { return nil }
        let present = files.filter { FileManager.default.fileExists(atPath: url.appendingPathComponent($0).path) }
        let before = try await snapshotFiles(present, label: "before-restore")
        try await gitLiteral(["restore", "--source=\(sha)", "--worktree", "--pathspec-from-file=-", "--pathspec-file-nul"],
                             stdin: files.joined(separator: "\0") + "\0")
        return before
    }

    /// Working-copy snapshots (from clean, restore, delete), newest first; at most `limit` (one `ls-tree` each).
    public func fileSnapshots(limit: Int = 30) async throws -> [FileSnapshotInfo] {
        var out: [FileSnapshotInfo] = []
        for b in try await listBackups().filter({ $0.label.hasPrefix("files-") }).prefix(limit) {
            let n = (try? await git(["ls-tree", "-r", "--name-only", b.sha]))?.split(separator: "\n").count ?? 0
            out.append(FileSnapshotInfo(ref: b.ref, label: String(b.label.dropFirst(6)), date: b.date, fileCount: n))
        }
        return out
    }

    /// The snapshot behind a backup ref, for restoring from Time Machine.
    public func fileSnapshot(ref: String) async throws -> FileSnapshot {
        let files = try await gitLiteral(["ls-tree", "-r", "-z", "--name-only", ref]).split(separator: "\0").map(String.init)
        return FileSnapshot(ref: ref, paths: files)
    }

    // MARK: Clean

    /// `git clean -n` with `options`: what a clean would remove, with sizes. Nested repositories are never listed.
    public func cleanPreview(_ options: CleanOptions = CleanOptions(), engine: String? = Engine.locate()) async throws -> [CleanCandidate] {
        let out = try await git(["clean", "-n"] + options.flags)
        var ignored = Set<String>()
        if !options.onlyIgnored && options.ignored {
            let x = try await git(["clean", "-n", "-X"] + (options.directories ? ["-d"] : []))
            ignored = Set(x.split(separator: "\n").compactMap { Self.cleanLinePath(String($0)) })
        }
        let paths = out.split(separator: "\n").compactMap { Self.cleanLinePath(String($0)) }
        let sizes = try await diskUsage(paths, engine: engine)
        return zip(paths, sizes).map { p, s in
            CleanCandidate(path: p, isDirectory: p.hasSuffix("/"), size: s.bytes, isIgnored: options.onlyIgnored || ignored.contains(p), fileCount: s.files)
        }
    }

    /// Sizes from `committo-engine du` when there are folders to walk and it is available, else walked here.
    func diskUsage(_ paths: [String], engine: String?) async throws -> [(bytes: Int64, files: Int)] {
        if let engine, paths.contains(where: { $0.hasSuffix("/") }) {
            do { return try await Engine.diskUsage(url, paths: paths, exe: engine) }
            catch is CancellationError { throw CancellationError() }
            catch {} // an older or broken engine: walk here instead
        }
        let fm = FileManager.default
        return try paths.map { p in
            try Task.checkCancellation()
            let full = url.appendingPathComponent(p)
            guard p.hasSuffix("/") else { return ((try? fm.attributesOfItem(atPath: full.path)[.size] as? NSNumber)?.int64Value ?? 0, 1) }
            var size: Int64 = 0, count = 0
            if let e = fm.enumerator(at: full, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) {
                for case let f as URL in e {
                    let v = try? f.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                    if v?.isRegularFile == true { size += Int64(v?.fileSize ?? 0); count += 1 }
                }
            }
            return (size, count)
        }
    }

    /// "Would remove <path>" → path (C-quoted paths unquoted). Other lines ("Would skip repository …") → nil.
    static func cleanLinePath(_ line: String) -> String? {
        let prefix = "Would remove "
        guard line.hasPrefix(prefix) else { return nil }
        return unquote(String(line.dropFirst(prefix.count)))
    }

    /// Undoes git's C-style path quoting (`"a\\tb\\303\\251"`); unquoted input is returned as is.
    static func unquote(_ s: String) -> String {
        guard s.count >= 2, s.hasPrefix("\""), s.hasSuffix("\"") else { return s }
        let b = Array(s.utf8.dropFirst().dropLast())
        var out: [UInt8] = [], i = 0
        while i < b.count {
            guard b[i] == UInt8(ascii: "\\"), i + 1 < b.count else { out.append(b[i]); i += 1; continue }
            let c = b[i + 1]
            let map: [UInt8: UInt8] = [UInt8(ascii: "a"): 7, UInt8(ascii: "b"): 8, UInt8(ascii: "t"): 9, UInt8(ascii: "n"): 10,
                                       UInt8(ascii: "v"): 11, UInt8(ascii: "f"): 12, UInt8(ascii: "r"): 13]
            if let m = map[c] { out.append(m); i += 2 }
            else if (UInt8(ascii: "0")...UInt8(ascii: "7")).contains(c), i + 3 < b.count,
                    let v = UInt8(String(decoding: b[(i + 1)...(i + 3)], as: UTF8.self), radix: 8) {
                out.append(v); i += 4
            } else { out.append(c); i += 2 }
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// Snapshot the chosen entries, then remove exactly those (`git clean -f` with the same options as the preview).
    /// Undo with `restoreFiles(result.snapshot)`.
    public func clean(_ paths: [String], options: CleanOptions = CleanOptions()) async throws -> CleanResult {
        guard !paths.isEmpty else { throw WorkingCopyError.nothingSelected }
        let checked = try paths.map { p -> String in let c = try checkedRelative(p); return p.hasSuffix("/") ? c + "/" : c }
        let snap = try await snapshotFiles(checked, label: "clean")
        do {
            // `git clean` has no --pathspec-from-file; batches keep the argument list short.
            var i = 0
            while i < checked.count {
                let batch = Array(checked[i..<min(i + 500, checked.count)]); i += batch.count
                try await gitLiteral(["clean", "-f"] + options.flags + ["--"] + batch)
            }
        } catch {
            if let snap { _ = try? await git(["update-ref", "-d", snap.ref]) }
            throw error
        }
        return CleanResult(snapshot: snap, removed: checked)
    }

    // MARK: Rename, move, delete

    /// `git mv`, creating missing folders. Refuses when the destination exists. Undo: move it back.
    public func moveFile(_ from: String, to: String) async throws {
        let src = try checkedRelative(from), dst = try checkedRelative(to)
        let target = url.appendingPathComponent(dst)
        if FileManager.default.fileExists(atPath: target.path) && src.lowercased() != dst.lowercased() { throw WorkingCopyError.destinationExists(dst) }
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try await gitLiteral(["mv", "--", src, dst])
    }

    /// `git rm` of a tracked file. Its working-tree content (including uncommitted edits) is snapshotted first.
    /// Undo with `undoDelete(_:snapshot:)`.
    @discardableResult
    public func deleteFile(_ path: String) async throws -> FileSnapshot? {
        let p = try checkedRelative(path)
        let snap = try await snapshotFiles([p], label: "delete")
        do { try await gitLiteral(["rm", "-q", "-f", "--", p]) } catch {
            if let snap { _ = try? await git(["update-ref", "-d", snap.ref]) }
            throw error
        }
        return snap
    }

    /// Brings a deleted file back: unstages the deletion, then puts its saved content (with any uncommitted edits) back.
    public func undoDelete(_ path: String, snapshot: FileSnapshot?) async throws {
        let p = try checkedRelative(path)
        if (try? await git(["rev-parse", "--verify", "-q", "HEAD"])) != nil {
            try await gitLiteral(["reset", "-q", "HEAD", "--", p])
        }
        if let snapshot { try await restoreFiles(snapshot) } else { try await gitLiteral(["restore", "--worktree", "--", p]) }
    }

    // MARK: Restore a file from a commit

    /// Puts `path` as it was in `commit` into the working tree (`git restore --source`; the index is left alone).
    /// Local changes to the file are snapshotted first (returned; nil when the file had none).
    /// With `asNewFile`, the old version is written there instead and nothing else changes.
    @discardableResult
    public func restoreFile(_ path: String, from commit: String, asNewFile: String? = nil) async throws -> FileSnapshot? {
        let p = try checkedRelative(path)
        let c = try await git(["rev-parse", "--verify", "\(commit)^{commit}"]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard (try? await gitLiteral(["cat-file", "-e", "\(c):\(p)"])) != nil else { throw WorkingCopyError.notInCommit(path: p, commit: c) }
        if let asNewFile {
            let dst = try checkedRelative(asNewFile)
            let target = url.appendingPathComponent(dst)
            guard !FileManager.default.fileExists(atPath: target.path) else { throw WorkingCopyError.destinationExists(dst) }
            // Check out into a scratch work tree inside .git, so filters (LFS, eol) apply and binary files survive.
            let tmp = try await gitPath("committo/restore-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmp) }
            let index = tmp.appendingPathComponent(".index")
            try await gitLiteral(["--work-tree=\(tmp.path)", "restore", "--source=\(c)", "--worktree", "--", p], env: ["GIT_INDEX_FILE": index.path])
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: tmp.appendingPathComponent(p), to: target)
            return nil
        }
        let dirty = !(try await gitLiteral(["status", "--porcelain", "--untracked-files=all", "--", p])).isEmpty
        let snap = dirty ? try await snapshotFiles([p], label: "restore-\((p as NSString).lastPathComponent)") : nil
        do { try await gitLiteral(["restore", "--source=\(c)", "--worktree", "--", p]) } catch {
            if let snap { _ = try? await git(["update-ref", "-d", snap.ref]) }
            throw error
        }
        return snap
    }

    /// Undoes `restoreFile`: puts the saved local version back, or (when the file had no local changes) the index version.
    public func undoRestoreFile(_ path: String, snapshot: FileSnapshot?) async throws {
        let p = try checkedRelative(path)
        if let snapshot { try await restoreFiles(snapshot); return }
        if (try? await gitLiteral(["ls-files", "--error-unmatch", "--", p])) != nil {
            try await gitLiteral(["restore", "--worktree", "--", p])
        } else {
            try? FileManager.default.removeItem(at: url.appendingPathComponent(p))
        }
    }

    // MARK: Multi-commit cherry-pick and revert

    /// Cherry-picks or reverts `commits` in the order given, as one git sequence (so Continue / Skip / Abort work across all).
    /// A snapshot is taken first; a conflict stops the sequence and returns `.stopped` with the conflicted paths.
    public func pick(_ commits: [String], kind: PickKind, options: PickOptions = PickOptions()) async throws -> PickOutcome {
        guard !commits.isEmpty else { throw WorkingCopyError.nothingSelected }
        if let op = await operationInProgress() { throw WorkingCopyError.operationInProgress(op.title.lowercased()) }
        if let bad = commits.first(where: { $0.hasPrefix("-") }) { throw WorkingCopyError.invalidPath(bad) }
        if options.mainline == nil {
            for c in commits {
                let parents = try await git(["rev-list", "--parents", "-n", "1", c]).split(separator: " ").count - 1
                if parents > 1 { throw WorkingCopyError.mergeNeedsParent(c) }
            }
        }
        var args = [kind.rawValue]
        if kind == .revert && !options.noCommit { args.append("--no-edit") }
        if kind == .cherryPick && options.recordOrigin { args.append("-x") }
        if options.noCommit { args.append("--no-commit") }
        if let m = options.mainline { args += ["-m", "\(m)"] }
        let snap = try await takeSnapshot(label: "\(await currentBranchName() ?? "detached")-\(kind.rawValue)")
        let r = try await Shell.run("git", args + commits, cwd: url, env: ["GIT_EDITOR": "true"])
        if r.ok { return .finished(snap) }
        let conflicts = (try? await conflictedFiles()) ?? []
        let stopped = await operationInProgress() != nil
        if !conflicts.isEmpty || stopped { return .stopped(snap, conflicts: conflicts) }
        await discardSnapshot(snap)
        throw ShellError(command: "git " + args.joined(separator: " "), result: r)
    }
}
