import Foundation

/// Where a `git bisect` session stands.
public struct BisectState: Sendable, Equatable {
    /// The commit marked bad (the newest known-broken one).
    public var bad: String?
    public var good: [String] = []
    public var skipped: [String] = []
    /// The commit checked out to test now.
    public var current: String?
    /// Commits still possibly the first bad one, and about how many more steps it takes.
    public var remaining = 0
    public var stepsLeft = 0
    /// Set once git has narrowed it down to one commit.
    public var firstBad: String?
    /// What the user started from: branch name or commit, to return to on reset.
    public var startedFrom: String?
    /// `git bisect log`, for the step list.
    public var log: [String] = []
    public var needsGood: Bool { good.isEmpty }
    public var needsBad: Bool { bad == nil }
    public init() {}
}

public enum BisectMark: String, Sendable, CaseIterable {
    case good, bad, skip
}

public enum BisectError: LocalizedError, Equatable, Sendable {
    case notRunning
    case alreadyRunning
    case badIsAncestorOfGood
    case emptyCommand

    public var errorDescription: String? {
        switch self {
        case .notRunning: "No bisect is running."
        case .alreadyRunning: "A bisect is already running. Finish or reset it first."
        case .badIsAncestorOfGood: "The bad commit is older than the good one. Swap them: good is where it still worked, bad where it is broken."
        case .emptyCommand: "Type the command that tests a commit, such as swift test or make check."
        }
    }
}

/// The result of an automatic `git bisect run`.
public struct BisectRunResult: Sendable, Equatable {
    public let firstBad: String?
    public let output: String
}

extension GitRepository {
    public func isBisecting() async -> Bool {
        guard let p = try? await gitPath("BISECT_START") else { return false }
        return FileManager.default.fileExists(atPath: p.path)
    }

    /// The current session read from `refs/bisect/*` and `git rev-list --bisect-vars`. Nil when none is running.
    public func bisectState() async -> BisectState? {
        guard await isBisecting() else { return nil }
        var s = BisectState()
        if let p = try? await gitPath("BISECT_START"), let start = try? String(contentsOf: p, encoding: .utf8) {
            s.startedFrom = start.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // git ≥ 2.x may use custom terms; the default ones are what Committo starts.
        let refs = (try? await git(["for-each-ref", "--format=%(refname)%09%(objectname)", "refs/bisect/"])) ?? ""
        for line in refs.split(separator: "\n") {
            let f = line.split(separator: "\t").map(String.init)
            guard f.count == 2 else { continue }
            if f[0] == "refs/bisect/bad" { s.bad = f[1] }
            else if f[0].hasPrefix("refs/bisect/good-") { s.good.append(f[1]) }
            else if f[0].hasPrefix("refs/bisect/skip-") { s.skipped.append(f[1]) }
        }
        s.current = (try? await git(["rev-parse", "HEAD"]))?.trimmingCharacters(in: .whitespacesAndNewlines)
        s.log = ((try? await git(["bisect", "log"])) ?? "").split(separator: "\n").map(String.init).filter { !$0.hasPrefix("#") || $0.hasPrefix("# first bad commit") }
        if let line = s.log.first(where: { $0.hasPrefix("# first bad commit: [") }) {
            s.firstBad = String(line.dropFirst("# first bad commit: [".count).prefix { $0 != "]" })
        }
        if let bad = s.bad, !s.good.isEmpty {
            let vars = (try? await git(["rev-list", "--bisect-vars", bad, "--not"] + s.good)) ?? ""
            var v: [String: String] = [:]
            for l in vars.split(separator: "\n") {
                let kv = l.split(separator: "=", maxSplits: 1).map(String.init)
                if kv.count == 2 { v[kv[0]] = kv[1].trimmingCharacters(in: CharacterSet(charactersIn: "'")) }
            }
            s.remaining = Int(v["bisect_all"] ?? "") ?? 0
            s.stepsLeft = Int(v["bisect_steps"] ?? "") ?? 0
            if s.firstBad == nil, s.remaining == 1 { s.firstBad = bad }
        }
        return s
    }

    /// Starts a bisect between a commit where it still worked (`good`) and one where it is broken (`bad`, HEAD by default),
    /// and checks out the commit halfway between.
    public func startBisect(bad: String = "HEAD", good: [String]) async throws {
        if await isBisecting() { throw BisectError.alreadyRunning }
        let badHash = try await git(["rev-parse", "--verify", bad + "^{commit}"]).trimmingCharacters(in: .whitespacesAndNewlines)
        for g in good {
            let gh = try await git(["rev-parse", "--verify", g + "^{commit}"]).trimmingCharacters(in: .whitespacesAndNewlines)
            if (try? await git(["merge-base", "--is-ancestor", badHash, gh])) != nil, badHash != gh { throw BisectError.badIsAncestorOfGood }
        }
        try await git(["bisect", "start", badHash] + good)
    }

    /// Marks the checked-out commit (or `commit`) and moves to the next one. Returns the first bad commit once found.
    @discardableResult
    public func markBisect(_ mark: BisectMark, commit: String? = nil) async throws -> String? {
        guard await isBisecting() else { throw BisectError.notRunning }
        let out = try await git(["bisect", mark.rawValue] + (commit.map { [$0] } ?? []))
        if let h = Self.firstBadCommit(in: out) { return h }
        // git versions word and route that line differently; the refs say it for certain.
        return await bisectState()?.firstBad
    }

    /// Ends the bisect and returns to where it started (`git bisect reset`).
    public func resetBisect() async throws { try await git(["bisect", "reset"]) }

    /// Runs `command` (a shell line) on each step: exit 0 good, 125 skip, 1–127 otherwise bad. Output is capped.
    public func runBisect(command: String) async throws -> BisectRunResult {
        let c = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !c.isEmpty else { throw BisectError.emptyCommand }
        guard await isBisecting() else { throw BisectError.notRunning }
        let r = try await Shell.run("git", ["bisect", "run", "sh", "-c", c], cwd: url)
        let text = r.stdout + r.stderr
        guard r.ok else { throw ShellError(command: "git bisect run", result: r) }
        var found = Self.firstBadCommit(in: text)
        if found == nil { found = await bisectState()?.firstBad }
        return BisectRunResult(firstBad: found, output: String(text.suffix(20_000)))
    }

    /// "<hash> is the first bad commit" in git's output.
    static func firstBadCommit(in out: String) -> String? {
        for line in out.split(separator: "\n") where line.hasSuffix(" is the first bad commit") {
            let h = line.split(separator: " ").first.map(String.init) ?? ""
            if h.count >= 7, h.allSatisfy(\.isHexDigit) { return h }
        }
        return nil
    }
}
