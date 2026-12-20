import Foundation

/// What `committo-engine scan` found in a folder (see engine/src/scan.rs).
public struct ScanReport: Decodable, Sendable, Equatable {
    public struct LargeFile: Decodable, Sendable, Equatable { public let path: String; public let bytes: Int64 }
    public struct TopDir: Decodable, Sendable, Equatable { public let path: String; public let files: Int; public let bytes: Int64 }
    public struct Suggestion: Decodable, Sendable, Equatable, Identifiable {
        public var id: String { pattern }
        public let pattern: String, reason: String, matches: Int
    }
    public struct LFSCandidate: Decodable, Sendable, Equatable, Identifiable {
        public var id: String { pattern }
        public let pattern: String, files: Int, bytes: Int64
    }
    public var files: Int
    public var dirs: Int
    public var bytes: Int64
    public var elapsedMs: Int
    public var isRepo: Bool
    public var hasGitignore: Bool
    public var largeFileThreshold: Int64
    public var largeFiles: [LargeFile]
    public var largeFileCount: Int
    public var topDirs: [TopDir]
    public var suggestedIgnores: [Suggestion]
    public var lfsCandidates: [LFSCandidate]
}

public enum ScanEvent: Sendable, Equatable {
    case progress(files: Int, bytes: Int64)
    case done(ScanReport)
}

public enum StageEvent: Sendable, Equatable {
    /// Working out which paths need staging.
    case listing
    case started(total: Int)
    case progress(done: Int, total: Int)
    case done(staged: Int)
}

public struct EngineError: LocalizedError, Sendable {
    public let message: String
    public init(message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// Runs `committo-engine` (Rust; see engine/) for jobs that touch every file in a project, and falls
/// back to plain git / Foundation when the binary is not available (e.g. Linux CI, dev builds).
public enum Engine {
    public static let binaryName = "committo-engine"

    /// The engine binary, if one can be found: `$COMMITTO_ENGINE`, the app bundle, next to this
    /// executable, a local `engine/target` build (development), then `PATH`.
    public static func locate() -> String? {
        let fm = FileManager.default
        var candidates: [String] = []
        if let env = ProcessInfo.processInfo.environment["COMMITTO_ENGINE"], !env.isEmpty { candidates.append(env) }
        if let res = Bundle.main.resourceURL { candidates.append(res.appendingPathComponent("bin/\(binaryName)").path) }
        if let exe = Bundle.main.executableURL?.deletingLastPathComponent() { candidates.append(exe.appendingPathComponent(binaryName).path) }
        let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        for profile in ["release", "debug"] { candidates.append(repoRoot.appendingPathComponent("engine/target/\(profile)/\(binaryName)").path) }
        if let found = candidates.first(where: { fm.isExecutableFile(atPath: $0) }) { return found }
        return Shell.which(binaryName)
    }

    public static var isAvailable: Bool { locate() != nil }

    static let decoder: JSONDecoder = { let d = JSONDecoder(); d.keyDecodingStrategy = .convertFromSnakeCase; return d }()

    struct Line: Decodable {
        let event: String
        var files: Int?, bytes: Int64?, done: Int?, total: Int?, staged: Int?, message: String?
    }

    /// Streams NDJSON events from the engine; an `error` event becomes a thrown `EngineError`.
    static func events(_ exe: String, _ args: [String], stdin: String? = nil) -> AsyncThrowingStream<(Line, Data), Error> {
        AsyncThrowingStream { cont in
            let task = Task {
                do {
                    let source: AsyncThrowingStream<Data, Error>
                    if let stdin {
                        let s = Shell.stream(exe, args, stdin: stdin)
                        source = AsyncThrowingStream { inner in
                            let t = Task { do { for try await l in s { inner.yield(Data(l.utf8)) }; inner.finish() } catch { inner.finish(throwing: error) } }
                            inner.onTermination = { _ in t.cancel() }
                        }
                    } else {
                        source = Shell.records(exe, args, separator: 0x0A)
                    }
                    for try await data in source {
                        guard let line = try? decoder.decode(Line.self, from: data) else { continue }
                        if line.event == "error" { throw EngineError(message: line.message ?? "The engine failed") }
                        cont.yield((line, data))
                    }
                    cont.finish()
                } catch { cont.finish(throwing: error) }
            }
            cont.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: scan

    /// Scans `dir` the way a first commit would see it. Cancel by ending iteration.
    public static func scan(_ dir: URL, largeFileMB: Int = 50) -> AsyncThrowingStream<ScanEvent, Error> {
        guard let exe = locate() else { return fallbackScan(dir, largeFileMB: largeFileMB) }
        let src = events(exe, ["scan", dir.path, "--large-mb", String(largeFileMB)])
        return AsyncThrowingStream { cont in
            let task = Task {
                do {
                    for try await (line, raw) in src {
                        switch line.event {
                        case "progress": cont.yield(.progress(files: line.files ?? 0, bytes: line.bytes ?? 0))
                        case "done": cont.yield(.done(try decoder.decode(ScanReport.self, from: raw)))
                        default: break
                        }
                    }
                    cont.finish()
                } catch { cont.finish(throwing: error) }
            }
            cont.onTermination = { _ in task.cancel() }
        }
    }

    /// Foundation walk used when the engine is missing: no .gitignore support, same heavy-folder rules by name.
    static func fallbackScan(_ dir: URL, largeFileMB: Int) -> AsyncThrowingStream<ScanEvent, Error> {
        AsyncThrowingStream { cont in
            let task = Task.detached(priority: .utility) {
                let start = Date()
                let heavy: [String: String] = ["node_modules": "npm/yarn/pnpm packages, restored by install", ".venv": "Python virtual environment",
                                               "__pycache__": "Python bytecode cache", "DerivedData": "Xcode build output", ".build": "Swift Package Manager build output",
                                               ".gradle": "Gradle cache", ".next": "Next.js build output", ".terraform": "Terraform cache"]
                let threshold = Int64(largeFileMB) << 20
                var files = 0, dirs = 0, bytes: Int64 = 0, large: [ScanReport.LargeFile] = [], sugg: [String: Int] = [:], junk = 0
                var top: [String: (Int, Int64)] = [:]
                let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .isSymbolicLinkKey]
                let e = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: keys)
                var lastTick = Date()
                while let u = e?.nextObject() as? URL {
                    if Task.isCancelled { cont.finish(throwing: CancellationError()); return }
                    let name = u.lastPathComponent
                    let v = try? u.resourceValues(forKeys: Set(keys))
                    if v?.isDirectory == true {
                        if name == ".git" { e?.skipDescendants(); continue }
                        if heavy[name] != nil { sugg[name + "/", default: 0] += 1; e?.skipDescendants(); continue }
                        dirs += 1; continue
                    }
                    if name == ".DS_Store" { junk += 1; continue }
                    let size = Int64(v?.fileSize ?? 0)
                    files += 1; bytes += size
                    let rel = String(u.path.dropFirst(dir.path.count + 1))
                    let first = rel.split(separator: "/").count > 1 ? String(rel.split(separator: "/")[0]) + "/" : "(root files)"
                    top[first, default: (0, 0)].0 += 1; top[first, default: (0, 0)].1 += size
                    if size >= threshold { large.append(.init(path: rel, bytes: size)) }
                    if Date().timeIntervalSince(lastTick) > 0.15 { cont.yield(.progress(files: files, bytes: bytes)); lastTick = Date() }
                }
                var suggestions = sugg.map { ScanReport.Suggestion(pattern: $0.key, reason: heavy[String($0.key.dropLast())] ?? "", matches: $0.value) }
                if junk > 0 { suggestions.append(.init(pattern: ".DS_Store", reason: "macOS Finder metadata", matches: junk)) }
                large.sort { $0.bytes > $1.bytes }
                var lfs: [String: (Int, Int64)] = [:]
                for f in large { let ext = (f.path as NSString).pathExtension.lowercased(); let k = ext.isEmpty ? f.path : "*.\(ext)"; lfs[k, default: (0, 0)].0 += 1; lfs[k, default: (0, 0)].1 += f.bytes }
                let report = ScanReport(files: files, dirs: dirs, bytes: bytes, elapsedMs: Int(Date().timeIntervalSince(start) * 1000),
                                        isRepo: FileManager.default.fileExists(atPath: dir.appendingPathComponent(".git").path),
                                        hasGitignore: FileManager.default.fileExists(atPath: dir.appendingPathComponent(".gitignore").path),
                                        largeFileThreshold: threshold, largeFiles: Array(large.prefix(25)), largeFileCount: large.count,
                                        topDirs: top.map { .init(path: $0.key, files: $0.value.0, bytes: $0.value.1) }.sorted { $0.bytes > $1.bytes }.prefix(25).map { $0 },
                                        suggestedIgnores: suggestions.sorted { $0.pattern < $1.pattern },
                                        lfsCandidates: lfs.map { .init(pattern: $0.key, files: $0.value.0, bytes: $0.value.1) }.sorted { $0.bytes > $1.bytes })
                cont.yield(.done(report)); cont.finish()
            }
            cont.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: one-shot jobs

    /// Runs an engine command that reads `stdin` and answers with a single `done` event.
    static func result<T: Decodable>(_ type: T.Type, _ exe: String, _ args: [String], stdin: String) async throws -> T {
        let r = try await Shell.run(exe, args, stdin: stdin)
        let line = r.stdout.split(separator: "\n").last.map { Data($0.utf8) } ?? Data()
        guard let head = try? decoder.decode(Line.self, from: line) else { throw EngineError(message: "The engine failed (exit \(r.status))") }
        if head.event == "error" { throw EngineError(message: head.message ?? "The engine failed") }
        return try decoder.decode(T.self, from: line)
    }

    struct DiskUsage: Decodable { let sizes: [[Int64]] }

    /// Size in bytes and file count of each of `paths` (relative to `root`), in order.
    public static func diskUsage(_ root: URL, paths: [String], exe: String) async throws -> [(bytes: Int64, files: Int)] {
        // The user is waiting on this one, so it keeps normal priority.
        let out = try await result(DiskUsage.self, exe, ["du", root.path, "--priority", "normal"], stdin: paths.joined(separator: "\0"))
        guard out.sizes.count == paths.count, out.sizes.allSatisfy({ $0.count == 2 }) else { throw EngineError(message: "The engine returned an incomplete size list") }
        return out.sizes.map { ($0[0], Int($0[1])) }
    }

    // MARK: stage

    /// Stages every pending change (or just `paths`) with progress. Cancel by ending iteration.
    public static func stage(_ repo: GitRepository, paths: [String]? = nil) -> AsyncThrowingStream<StageEvent, Error> {
        guard let exe = locate() else { return fallbackStage(repo, paths: paths) }
        var args = ["stage", repo.url.path]
        var stdin: String?
        if let paths { args.append("--paths-from-stdin"); stdin = paths.joined(separator: "\0") }
        let src = events(exe, args, stdin: stdin)
        return AsyncThrowingStream { cont in
            let task = Task {
                do {
                    for try await (line, _) in src {
                        switch line.event {
                        case "listing": cont.yield(.listing)
                        case "start": cont.yield(.started(total: line.total ?? 0))
                        case "progress": cont.yield(.progress(done: line.done ?? 0, total: line.total ?? 0))
                        case "done": cont.yield(.done(staged: line.staged ?? 0))
                        default: break
                        }
                    }
                    cont.finish()
                } catch { cont.finish(throwing: error) }
            }
            cont.onTermination = { _ in task.cancel() }
        }
    }

    static func fallbackStage(_ repo: GitRepository, paths: [String]?) -> AsyncThrowingStream<StageEvent, Error> {
        AsyncThrowingStream { cont in
            let task = Task {
                do {
                    cont.yield(.listing)
                    if let paths { cont.yield(.started(total: paths.count)); try await repo.stage(paths); cont.yield(.done(staged: paths.count)) }
                    else { try await repo.stageAll(); cont.yield(.done(staged: 0)) }
                    cont.finish()
                } catch { cont.finish(throwing: error) }
            }
            cont.onTermination = { _ in task.cancel() }
        }
    }
}
