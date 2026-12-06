import Foundation

/// Turning an existing folder (possibly huge) into a repository with a sensible first commit.
public struct ProjectSetupPlan: Sendable, Equatable {
    /// Patterns appended to `.gitignore` (already-present lines are skipped).
    public var ignore: [String] = []
    /// Patterns passed to `git lfs track`.
    public var lfsTrack: [String] = []
    /// Turn on git's large-repository settings (see `GitRepository.optimizeForLargeRepo`).
    public var optimize = false
    public var defaultBranch = "main"
    public init() {}
}

extension GitRepository {
    /// Repositories at or above this many files get the large-repo settings suggested.
    public static let largeRepoFileCount = 20_000

    /// `git init` when needed, write `.gitignore`, set up LFS and large-repo settings. Does not stage or commit.
    public static func prepareProject(at dir: URL, plan: ProjectSetupPlan) async throws -> GitRepository {
        if !isRepository(dir) { _ = try await Shell.check("git", ["init", "-b", plan.defaultBranch], cwd: dir) }
        let repo = GitRepository(url: dir)
        try repo.appendIgnores(plan.ignore)
        if !plan.lfsTrack.isEmpty {
            guard Shell.which("git-lfs") != nil else {
                throw EngineError(message: "Git LFS is not installed, so large files would be committed whole. Install it with `brew install git-lfs`, or untick the LFS patterns.")
            }
            try await repo.git(["lfs", "install", "--local"])
            try await repo.git(["lfs", "track", "--"] + plan.lfsTrack)
        }
        if plan.optimize { try await repo.optimizeForLargeRepo() }
        return repo
    }

    /// Appends patterns to `.gitignore`, skipping any already listed. Returns the patterns added.
    @discardableResult
    public func appendIgnores(_ patterns: [String]) throws -> [String] {
        guard !patterns.isEmpty else { return [] }
        let f = url.appendingPathComponent(".gitignore")
        let cur = (try? String(contentsOf: f, encoding: .utf8)) ?? ""
        let existing = Set(cur.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) })
        let new = patterns.filter { !existing.contains($0) && !existing.contains("/" + $0) }
        guard !new.isEmpty else { return [] }
        let prefix = cur.isEmpty || cur.hasSuffix("\n") ? cur : cur + "\n"
        try (prefix + new.joined(separator: "\n") + "\n").write(to: f, atomically: true, encoding: .utf8)
        return new
    }

    /// git's own settings for many files: the untracked cache, the manyFiles index format and, on
    /// macOS, the built-in file-system monitor, so `status` stays fast after the first commit.
    public func optimizeForLargeRepo() async throws {
        try await git(["config", "feature.manyFiles", "true"])
        try await git(["config", "core.untrackedCache", "true"])
        #if os(macOS)
        try await git(["config", "core.fsmonitor", "true"])
        #endif
    }

    public func isOptimizedForLargeRepo() async -> Bool {
        ((try? await git(["config", "--bool", "feature.manyFiles"])) ?? "").trimmingCharacters(in: .whitespacesAndNewlines) == "true"
    }

    /// Whether HEAD points at a commit yet (false in a fresh `git init`).
    public func hasCommits() async -> Bool { (try? await git(["rev-parse", "--verify", "-q", "HEAD"])) != nil }
}
