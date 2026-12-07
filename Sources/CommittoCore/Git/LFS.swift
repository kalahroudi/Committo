import Foundation

/// A pattern routed through Git LFS by a `.gitattributes` file.
public struct LFSPattern: Identifiable, Hashable, Sendable {
    public var id: String { "\(file):\(pattern)" }
    public let pattern: String
    /// The `.gitattributes` file that declares it, relative to the repository root.
    public let file: String
    /// Marked `lockable`: checked out read-only until locked.
    public let lockable: Bool
    public init(pattern: String, file: String, lockable: Bool) { self.pattern = pattern; self.file = file; self.lockable = lockable }
}

/// One LFS file at HEAD, from `git lfs ls-files`.
public struct LFSFile: Hashable, Sendable {
    public let path: String
    public let oid: String
    /// False when the working tree still has the small pointer file (object not downloaded).
    public let downloaded: Bool
    public let bytes: Int64?
}

/// A file lock on the LFS server.
public struct LFSLock: Identifiable, Hashable, Sendable {
    public let id: String
    public let path: String
    public let owner: String
    public let lockedAt: Date?
    /// True when the server says it's yours (`--verify`); nil when the server couldn't tell.
    public let ours: Bool?
    public init(id: String, path: String, owner: String, lockedAt: Date?, ours: Bool?) {
        self.id = id; self.path = path; self.owner = owner; self.lockedAt = lockedAt; self.ours = ours
    }
}

/// What the LFS screen needs about the open repository.
public struct LFSOverview: Sendable, Equatable {
    /// `git-lfs` is on PATH.
    public var installed: Bool
    public var version: String?
    /// The LFS clean/smudge filter is configured (by `git lfs install`); without it new files aren't converted.
    public var filterConfigured: Bool
    public var patterns: [LFSPattern]
    public var files: [LFSFile]
    public var missing: [LFSFile] { files.filter { !$0.downloaded } }
    public var missingBytes: Int64 { missing.reduce(0) { $0 + ($1.bytes ?? 0) } }
    public var totalBytes: Int64 { files.reduce(0) { $0 + ($1.bytes ?? 0) } }
    /// Nothing about LFS here: no patterns and no LFS files.
    public var unused: Bool { patterns.isEmpty && files.isEmpty }
    public init(installed: Bool, version: String?, filterConfigured: Bool, patterns: [LFSPattern], files: [LFSFile]) {
        self.installed = installed; self.version = version; self.filterConfigured = filterConfigured; self.patterns = patterns; self.files = files
    }
}

/// How to get git-lfs on this machine.
public struct LFSInstallHint: Sendable, Equatable {
    /// A command the app can run for the user (Homebrew), or nil when there is none to run.
    public let command: [String]?
    /// The same thing as text to copy into a terminal.
    public let commandText: String
    public static let downloadPage = "https://git-lfs.com"

    public static func current() -> LFSInstallHint {
        if let brew = Shell.which("brew") { return LFSInstallHint(command: [brew, "install", "git-lfs"], commandText: "brew install git-lfs && git lfs install") }
        #if os(Linux)
        return LFSInstallHint(command: nil, commandText: "sudo apt install git-lfs && git lfs install")
        #else
        return LFSInstallHint(command: nil, commandText: "brew install git-lfs && git lfs install")
        #endif
    }
}

/// Progress of an LFS download, read from `GIT_LFS_PROGRESS`.
public struct LFSProgress: Sendable, Equatable {
    public let file: Int, files: Int
    public let name: String
    /// 0…1 over all files.
    public let fraction: Double
}

public enum LFSError: LocalizedError, Equatable, Sendable {
    case notInstalled
    case invalidPattern(String, reason: String)

    public var errorDescription: String? {
        switch self {
        case .notInstalled: "git-lfs isn't installed. Install it (brew install git-lfs), then try again."
        case .invalidPattern(let p, let why): "“\(p)” can't be tracked: \(why)."
        }
    }
}

public enum GitLFS {
    public static var isInstalled: Bool { Shell.which("git-lfs") != nil }

    /// Why `pattern` can't be passed to `git lfs track`, or nil.
    public static func patternProblem(_ pattern: String) -> String? {
        let p = pattern.trimmingCharacters(in: .whitespaces)
        if p.isEmpty { return "it is empty" }
        if p.hasPrefix("-") { return "it starts with -" }
        if p.hasPrefix("!") { return "negative patterns aren't supported" }
        if p.contains("\n") || p.contains("\r") { return "it contains a line break" }
        return nil
    }

    /// Runs the install hint's command (Homebrew), streaming its output.
    public static func install(_ hint: LFSInstallHint = .current()) -> AsyncThrowingStream<String, Error> {
        guard let c = hint.command, let exe = c.first else {
            return AsyncThrowingStream { $0.finish(throwing: LFSError.notInstalled) }
        }
        return Shell.stream(exe, Array(c.dropFirst()), env: ["HOMEBREW_NO_AUTO_UPDATE": "1"])
    }

    /// Extensions that are usually big binaries and a good fit for LFS (used for suggestions).
    public static func likelyBinary(_ ext: String) -> Bool {
        let e = ext.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "*."))
        return binaryExtensions.contains(e)
    }
    static let binaryExtensions: Set<String> = [
        "psd", "psb", "ai", "sketch", "fig", "xd", "tif", "tiff", "exr", "hdr", "raw", "cr2", "nef", "dng", "blend", "fbx", "obj", "max", "ma", "mb",
        "c4d", "uasset", "umap", "unitypackage", "wav", "aif", "aiff", "flac", "mp3", "ogg", "mp4", "mov", "avi", "mkv", "webm", "m4v",
        "zip", "gz", "tgz", "7z", "rar", "xz", "bz2", "dmg", "iso", "pkg", "jar", "apk", "ipa", "bin", "dll", "so", "dylib", "a", "lib", "exe",
        "pdf", "ttf", "otf", "woff", "woff2", "sqlite", "db", "parquet", "h5", "onnx", "pt", "pth", "ckpt", "safetensors", "gguf", "npz", "npy",
    ]

    // MARK: Parsing (pure)

    /// Lines of a `.gitattributes` file that set `filter=lfs`. `dir` is the file's folder relative to the root ("" for the root).
    static func parsePatterns(_ text: String, file: String) -> [LFSPattern] {
        text.split(whereSeparator: \.isNewline).compactMap { raw in
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { return nil }
            let (pattern, rest) = splitPattern(line)
            let attrs = rest.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard attrs.contains("filter=lfs") else { return nil }
            return LFSPattern(pattern: pattern, file: file, lockable: attrs.contains("lockable"))
        }
    }

    /// The pattern (unquoting a C-style quoted one) and the attribute text after it.
    static func splitPattern(_ line: String) -> (String, Substring) {
        if line.hasPrefix("\""), let end = line.dropFirst().firstIndex(of: "\"") {
            let inner = line[line.index(after: line.startIndex)..<end].replacingOccurrences(of: "\\\"", with: "\"").replacingOccurrences(of: "\\\\", with: "\\")
            return (inner, line[line.index(after: end)...])
        }
        let end = line.firstIndex(where: { $0 == " " || $0 == "\t" }) ?? line.endIndex
        return (String(line[..<end]), line[end...])
    }

    /// `git lfs ls-files --long --size`: "<oid> <*|-> <path> (<n> <unit>)".
    static func parseFiles(_ text: String) -> [LFSFile] {
        text.split(separator: "\n").compactMap { line in
            let f = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
            guard f.count == 3, f[1] == "*" || f[1] == "-" else { return nil }
            var path = String(f[2]), bytes: Int64?
            if path.hasSuffix(")"), let open = path.range(of: " (", options: .backwards) {
                let size = Clone.parseLFSSizes(String(path[open.lowerBound...]))
                if size > 0 || path[open.upperBound...].hasPrefix("0 ") { bytes = size; path = String(path[..<open.lowerBound]) }
            }
            return LFSFile(path: path, oid: String(f[0]), downloaded: f[1] == "*", bytes: bytes)
        }
    }

    struct LockJSON: Decodable {
        struct Owner: Decodable { let name: String? }
        let id: String
        let path: String
        let owner: Owner?
        let locked_at: String?
    }
    struct VerifyJSON: Decodable { let ours: [LockJSON]?; let theirs: [LockJSON]? }

    static func date(_ s: String?) -> Date? {
        guard let s else { return nil }
        let f = ISO8601DateFormatter()
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.date(from: s)
    }
    static func lock(_ j: LockJSON, ours: Bool?) -> LFSLock {
        LFSLock(id: j.id, path: j.path, owner: j.owner?.name ?? "someone", lockedAt: date(j.locked_at), ours: ours)
    }

    /// `git lfs locks --json` (an array) or `git lfs locks --verify --json` (`{ours, theirs}`).
    static func parseLocks(_ text: String) -> [LFSLock]? {
        let data = Data(text.utf8)
        if let v = try? JSONDecoder().decode(VerifyJSON.self, from: data), v.ours != nil || v.theirs != nil {
            return ((v.ours ?? []).map { lock($0, ours: true) } + (v.theirs ?? []).map { lock($0, ours: false) }).sorted { $0.path < $1.path }
        }
        if let a = try? JSONDecoder().decode([LockJSON].self, from: data) { return a.map { lock($0, ours: nil) }.sorted { $0.path < $1.path } }
        return nil
    }

    /// One `GIT_LFS_PROGRESS` line: "<direction> <n>/<files> <bytes>/<total> <name>".
    static func parseProgress(_ line: String) -> LFSProgress? {
        let f = line.split(separator: " ", maxSplits: 3)
        guard f.count == 4 else { return nil }
        let files = f[1].split(separator: "/"), bytes = f[2].split(separator: "/")
        guard files.count == 2, bytes.count == 2, let n = Int(files[0]), let total = Int(files[1]), total > 0,
              let b = Double(bytes[0]), let bt = Double(bytes[1]) else { return nil }
        let within = bt > 0 ? min(max(b / bt, 0), 1) : 1
        return LFSProgress(file: n, files: total, name: String(f[3]), fraction: min(max((Double(n - 1) + within) / Double(total), 0), 1))
    }
}

extension GitRepository {
    /// Patterns, files at HEAD and setup state. Works without git-lfs (patterns only).
    public func lfsOverview() async -> LFSOverview {
        let installed = GitLFS.isInstalled
        async let patterns = lfsPatterns()
        async let filter = Shell.run("git", ["config", "--get", "filter.lfs.clean"], cwd: url)
        let found = await patterns
        var version: String?, files: [LFSFile] = []
        if installed {
            version = (try? await git(["lfs", "version"]))?.trimmingCharacters(in: .whitespacesAndNewlines)
            // Listing LFS files reads every pointer at HEAD; skip it where nothing routes through LFS.
            if !found.isEmpty, (try? await git(["rev-parse", "--verify", "-q", "HEAD"])) != nil {
                files = GitLFS.parseFiles((try? await git(["lfs", "ls-files", "--long", "--size"])) ?? "")
            }
        }
        let configured = (try? await filter)?.ok ?? false
        return LFSOverview(installed: installed, version: version, filterConfigured: configured, patterns: found, files: files)
    }

    /// Every `filter=lfs` line in the root `.gitattributes` (even uncommitted) and in tracked nested ones.
    public func lfsPatterns() async -> [LFSPattern] {
        var files = [".gitattributes"]
        if let out = try? await git(["ls-files", "-z", "--", ":(glob)**/.gitattributes"]) {
            files += out.split(separator: "\0").map(String.init).filter { $0 != ".gitattributes" }.sorted()
        }
        return files.flatMap { f -> [LFSPattern] in
            guard let text = try? String(contentsOf: url.appendingPathComponent(f), encoding: .utf8) else { return [] }
            return GitLFS.parsePatterns(text, file: f)
        }
    }

    /// `git lfs track` writes the pattern to the root `.gitattributes`. Existing committed files aren't converted.
    public func lfsTrack(_ pattern: String, lockable: Bool = false) async throws {
        guard GitLFS.isInstalled else { throw LFSError.notInstalled }
        if let why = GitLFS.patternProblem(pattern) { throw LFSError.invalidPattern(pattern, reason: why) }
        try await git(["lfs", "track"] + (lockable ? ["--lockable"] : []) + [pattern.trimmingCharacters(in: .whitespaces)])
    }

    /// Stops routing `pattern` through LFS by editing the `.gitattributes` that declares it. Files already in LFS stay there.
    public func lfsUntrack(_ p: LFSPattern) async throws {
        guard GitLFS.isInstalled else { throw LFSError.notInstalled }
        let dir = (p.file as NSString).deletingLastPathComponent
        let cwd = dir.isEmpty ? url : url.appendingPathComponent(dir, isDirectory: true)
        _ = try await Shell.check("git", ["lfs", "untrack", p.pattern], cwd: cwd)
        // git-lfs edits the root file; for a nested .gitattributes take the line out directly.
        let still = await lfsPatterns().contains(p)
        if still { try removePatternLine(p) }
    }

    func removePatternLine(_ p: LFSPattern) throws {
        let f = url.appendingPathComponent(p.file)
        guard let text = try? String(contentsOf: f, encoding: .utf8) else { return }
        var lines = text.components(separatedBy: "\n")
        lines.removeAll { line in
            let t = line.trimmingCharacters(in: .whitespaces)
            guard !t.isEmpty, !t.hasPrefix("#") else { return false }
            let (pat, rest) = GitLFS.splitPattern(t)
            return pat == p.pattern && rest.split(whereSeparator: { $0 == " " || $0 == "\t" }).contains("filter=lfs")
        }
        try lines.joined(separator: "\n").write(to: f, atomically: true, encoding: .utf8)
    }

    /// `git lfs install --local`: sets the LFS filter and hooks for this repository only.
    public func lfsSetUp() async throws {
        guard GitLFS.isInstalled else { throw LFSError.notInstalled }
        try await git(["lfs", "install", "--local"])
    }

    /// Downloads missing LFS objects (`git lfs pull`, or `fetch` only), reporting progress per file.
    /// `include` limits it to paths or patterns. Cancelling the consumer stops git-lfs.
    public func lfsDownload(include: [String] = [], fetchOnly: Bool = false) -> AsyncThrowingStream<LFSProgress, Error> {
        let repo = self
        return AsyncThrowingStream { cont in
            let task = Task {
                guard GitLFS.isInstalled else { cont.finish(throwing: LFSError.notInstalled); return }
                let file = FileManager.default.temporaryDirectory.appendingPathComponent("committo-lfs-\(UUID().uuidString).progress")
                FileManager.default.createFile(atPath: file.path, contents: nil)
                defer { try? FileManager.default.removeItem(at: file) }
                let poll = Task {
                    var last: LFSProgress?
                    while !Task.isCancelled {
                        if let p = Self.lastProgress(file), p != last { last = p; cont.yield(p) }
                        try? await Task.sleep(nanoseconds: 250_000_000)
                    }
                }
                defer { poll.cancel() }
                do {
                    var a = ["lfs", fetchOnly ? "fetch" : "pull"]
                    if !include.isEmpty { a.append("--include=" + include.joined(separator: ",")) }
                    _ = try await Shell.check("git", a, cwd: repo.url, env: ["GIT_LFS_PROGRESS": file.path])
                    poll.cancel()
                    if let p = Self.lastProgress(file) { cont.yield(p) }
                    cont.finish()
                } catch { cont.finish(throwing: error) }
            }
            cont.onTermination = { _ in task.cancel() }
        }
    }

    static func lastProgress(_ file: URL) -> LFSProgress? {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        return text.split(separator: "\n").last.flatMap { GitLFS.parseProgress(String($0)) }
    }

    /// Locks on the server. Asks it which are yours when it can; falls back to the plain list.
    public func lfsLocks() async throws -> [LFSLock] {
        guard GitLFS.isInstalled else { throw LFSError.notInstalled }
        if let r = try? await Shell.run("git", ["lfs", "locks", "--verify", "--json"], cwd: url, timeout: 30), r.ok,
           let locks = GitLFS.parseLocks(r.stdout) { return locks }
        let out = try await Shell.check("git", ["lfs", "locks", "--json"], cwd: url, timeout: 30)
        return GitLFS.parseLocks(out) ?? []
    }

    public func lfsLock(_ path: String) async throws {
        guard GitLFS.isInstalled else { throw LFSError.notInstalled }
        try await git(["lfs", "lock", "--", path])
    }

    /// Unlocks by lock id. `force` breaks someone else's lock (their unpushed work on it may conflict later).
    public func lfsUnlock(_ lock: LFSLock, force: Bool = false) async throws {
        guard GitLFS.isInstalled else { throw LFSError.notInstalled }
        try await git(["lfs", "unlock", "--id=\(lock.id)"] + (force ? ["--force"] : []))
    }
}
