//! Benchmarks for the budgets in design/SPEC.md §16. Opt-in: `Scripts/bench.sh`. Not run by `swift test`.
//!
//! Builds a throwaway repository with `git fast-import` (100k commits with merges, 10k tracked
//! files), then times the Core calls the app makes. Times are medians of warm runs.

import Foundation
import CommittoCore
#if canImport(Darwin)
import Darwin
#endif

let env = ProcessInfo.processInfo.environment
func setting(_ name: String, _ fallback: Int) -> Int { env[name].flatMap(Int.init) ?? fallback }
let commitCount = setting("BENCH_COMMITS", 100_000)
let trackedCount = setting("BENCH_FILES", 10_000)
let cleanCount = setting("BENCH_CLEAN_FILES", 50_000)
let scanCount = setting("BENCH_SCAN_FILES", 150_000)
let runs = setting("BENCH_RUNS", 5)

let fm = FileManager.default
let base = fm.temporaryDirectory.appendingPathComponent("committo-bench-\(UUID().uuidString)")
let repoDir = base.appendingPathComponent("repo"), scanDir = base.appendingPathComponent("scan")

func file(_ i: Int) -> String { "src/m\(i % 100)/f\(i).txt" }

/// `main` with a five-commit side branch merged back every 50 commits.
func importStream(to url: URL) throws {
    fm.createFile(atPath: url.path, contents: nil)
    let out = try FileHandle(forWritingTo: url)
    var buffer = ""
    var mark = 0, main = 0, side = 0
    func data(_ s: String) -> String { "data \(s.utf8.count)\n\(s)\n" }
    func commit(_ ref: String, from: Int, merge: Int? = nil, files: [(String, String)]) {
        mark += 1
        buffer += "commit \(ref)\nmark :\(mark)\ncommitter Bench <bench@example.invalid> \(1_600_000_000 + mark * 60) +0000\n"
        buffer += data("Commit \(mark): change module \(mark % 100)")
        if from > 0 { buffer += "from :\(from)\n" }
        if let merge { buffer += "merge :\(merge)\n" }
        for (path, text) in files { buffer += "M 100644 inline \(path)\n" + data(text) }
    }
    commit("refs/heads/main", from: 0, files: (0..<trackedCount).map { (file($0), "file \($0)\n") })
    main = mark
    while mark < commitCount {
        if main % 50 == 0 || mark % 50 == 0 {
            side = main
            for _ in 0..<5 where mark < commitCount - 1 {
                commit("refs/heads/side", from: side, files: [(file(mark % trackedCount), "side \(mark)\n")])
                side = mark
            }
            commit("refs/heads/main", from: main, merge: side, files: [])
        } else {
            commit("refs/heads/main", from: main, files: [(file(mark % trackedCount), "main \(mark)\n")])
        }
        main = mark
        if buffer.utf8.count > 1 << 20 { try out.write(contentsOf: Data(buffer.utf8)); buffer = "" }
    }
    try out.write(contentsOf: Data(buffer.utf8))
    try out.close()
}

func tree(_ dir: URL, count: Int) throws {
    let text = Data("x = 1\n".utf8)
    for d in 0..<(count + 199) / 200 {
        let sub = dir.appendingPathComponent("d\(d % 50)/e\(d)")
        try fm.createDirectory(at: sub, withIntermediateDirectories: true)
        for f in 0..<min(200, count - d * 200) { fm.createFile(atPath: sub.appendingPathComponent("\(f).txt").path, contents: text) }
    }
}

func git(_ args: [String]) async throws { _ = try await Shell.check("git", args, cwd: repoDir) }

var rows: [(String, String, String)] = []
func report(_ name: String, _ value: String, _ budget: String = "–") {
    rows.append((name, value, budget))
    print("\(name): \(value)" + (budget == "–" ? "" : "  (budget \(budget))"))
}

/// Median of `runs` timings after one warm-up, in milliseconds.
func time(_ work: () async throws -> Void) async throws -> Double {
    try await work()
    var all: [Double] = []
    for _ in 0..<runs {
        let start = ContinuousClock.now
        try await work()
        let d = ContinuousClock.now - start
        all.append(Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15)
    }
    return all.sorted()[all.count / 2]
}
func ms(_ v: Double) -> String { v < 10 ? String(format: "%.2f ms", v) : String(format: "%.0f ms", v) }

/// Peak resident size of this process in MB (git children are not included).
func peakMB() -> Int {
    #if canImport(Darwin)
    var u = rusage()
    getrusage(RUSAGE_SELF, &u)
    return Int(u.ru_maxrss) >> 20
    #else
    let status = (try? String(contentsOfFile: "/proc/self/status", encoding: .utf8)) ?? ""
    let line = status.split(separator: "\n").first { $0.hasPrefix("VmHWM:") }
    return (line?.split(separator: " ").dropFirst().first.flatMap { Int($0) } ?? 0) >> 10
    #endif
}

defer { try? fm.removeItem(at: base) }
guard let engine = Engine.locate() else {
    print("committo-engine is not built: cargo build --release --manifest-path engine/Cargo.toml")
    exit(2)
}
print("Generating \(commitCount) commits, \(trackedCount) tracked files in \(base.path) …")
try fm.createDirectory(at: repoDir, withIntermediateDirectories: true)
let stream = base.appendingPathComponent("stream")
try importStream(to: stream)
try await git(["init", "-q", "-b", "main"])
_ = try await Shell.check("sh", ["-c", "git fast-import --quiet < ../stream"], cwd: repoDir)
try fm.removeItem(at: stream)
try await git(["branch", "-q", "-D", "side"])
try await git(["reset", "-q", "--hard", "main"])
try await git(["commit-graph", "write", "--reachable"])
for i in 0..<100 { try Data("edited\n".utf8).write(to: repoDir.appendingPathComponent(file(i))) }
for i in 0..<100 { try Data("new\n".utf8).write(to: repoDir.appendingPathComponent("untracked-\(i).txt")) }
let repo = GitRepository(url: repoDir)

report("Status refresh (\(trackedCount) tracked, 200 changes)", ms(try await time { _ = try await repo.status() }), "<100 ms")

let filter = HistoryFilter()
var page: [Commit] = []
report("Log, first page (400)", ms(try await time { page = try await repo.history(filter, limit: 400).commits }), "<150 ms repo switch")
report("Log, page at commit \(commitCount - 1000)", ms(try await time { _ = try await repo.history(filter, skip: commitCount - 1000, limit: 400) }))
report("Graph layout, one page", ms(try await time { var l = CommitGraph.Layout(); _ = l.append(page) }), "<16 ms")

let everything = try await repo.history(filter, limit: commitCount).commits
var rowsOut: [GraphRow] = []
report("Graph layout, all \(everything.count) commits", ms(try await time { var l = CommitGraph.Layout(); rowsOut = l.append(everything) }))
report("Peak memory with all \(rowsOut.count) rows held", "\(peakMB()) MB", "<300 MB")

try tree(repoDir.appendingPathComponent("build-output"), count: cleanCount)
let options = CleanOptions(directories: true)
let before = try await time { _ = try await repo.cleanPreview(options, engine: nil) }
let after = try await time { _ = try await repo.cleanPreview(options, engine: engine) }
report("Clean preview, \(cleanCount) untracked files, Swift walk", ms(before))
report("Clean preview, \(cleanCount) untracked files, engine du", ms(after))

try tree(scanDir, count: scanCount)
var scanned = 0
report("Engine scan, \(scanCount) files", ms(try await time {
    for try await event in Engine.scan(scanDir) { if case .done(let r) = event { scanned = r.files } }
}), "<1 s")
guard scanned == scanCount else { print("scan saw \(scanned) files, expected \(scanCount)"); exit(1) }
#if os(macOS)
let timed = try await Shell.run("/usr/bin/time", ["-l", engine, "scan", scanDir.path])
if let line = timed.stderr.split(separator: "\n").first(where: { $0.contains("maximum resident set size") }),
   let bytes = line.split(separator: " ").first.flatMap({ Int($0) }) {
    report("Engine scan peak memory", "\(bytes >> 20) MB", "<50 MB")
}
#endif

// Without the build output: the secret scan reads every file git does not ignore.
try fm.removeItem(at: repoDir.appendingPathComponent("build-output"))
var secretFiles = 0
let secretTime = try await time { secretFiles = try await SecurityScanner().scanTree(repo, engine: engine).files }
report("Engine secret scan, \(secretFiles) files", ms(secretTime))

print("\n| Measure | Result | Budget |\n|---|---|---|")
for r in rows { print("| \(r.0) | \(r.1) | \(r.2) |") }
