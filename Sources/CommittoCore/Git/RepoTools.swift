import Foundation

// MARK: - Errors

public enum RepoToolError: LocalizedError, Equatable, Sendable {
    case invalidName(String, reason: String)
    case invalidAlias(String)
    case stagedChanges([String])
    case nothingSelected
    case submoduleExists(String)
    case notASubmodule(String)
    case submoduleHasChanges(String)
    case badURL(String)
    case unbornHead

    public var errorDescription: String? {
        switch self {
        case .invalidName(let n, let why): "“\(n)” can't be used: \(why)."
        case .invalidAlias(let why): why
        case .stagedChanges(let p): "\(p.joined(separator: ", ")) \(p.count == 1 ? "has" : "have") staged changes. Unstage \(p.count == 1 ? "it" : "them") first, or stash the whole file."
        case .nothingSelected: "Pick at least one hunk or line to stash."
        case .submoduleExists(let p): "There is already something at \(p). Pick another folder."
        case .notASubmodule(let p): "\(p) isn't a submodule of this repository."
        case .submoduleHasChanges(let p): "\(p) has changes that aren't committed or pushed. Removing it would lose them from the working folder."
        case .badURL(let why): why
        case .unbornHead: "This repository has no commits yet."
        }
    }
}

// MARK: - Stash individual hunks

/// One piece of a working-copy diff to stash: a whole hunk, or only some of its lines.
public struct StashHunkSelection: Sendable {
    public let file: FileDiff
    public let hunk: DiffHunk
    /// Line ids to take (`DiffLine.id`); nil takes the whole hunk.
    public let lines: Set<Int>?
    public init(file: FileDiff, hunk: DiffHunk, lines: Set<Int>? = nil) { self.file = file; self.hunk = hunk; self.lines = lines }
}

extension GitRepository {
    /// Stashes only the chosen hunks (or lines) of unstaged changes and leaves everything else in the working copy.
    /// The stash is a normal one (apply, pop, show, drop all work). Nothing changes if any piece doesn't apply.
    /// Files with staged changes are refused: the stash would otherwise mix staged and unstaged content.
    @discardableResult
    public func stashHunks(_ picks: [StashHunkSelection], message: String? = nil) async throws -> Stash {
        guard !picks.isEmpty else { throw RepoToolError.nothingSelected }
        guard (try? await git(["rev-parse", "--verify", "-q", "HEAD"])) != nil else { throw RepoToolError.unbornHead }
        let paths = Array(Set(picks.map(\.file.path))).sorted()
        let staged = try await git(["diff", "--cached", "--name-only", "-z", "--"] + paths).split(separator: "\0").map(String.init)
        if !staged.isEmpty { throw RepoToolError.stagedChanges(staged) }

        // Pieces of one file in diff order; git apply verifies the context of each.
        // `patch` turns HEAD into the stash; `undo` is the same change as it sits in the working copy (differs only for partial hunks).
        var patch = "", undo = ""
        for path in paths {
            for p in picks.filter({ $0.file.path == path }).sorted(by: { $0.hunk.id < $1.hunk.id }) {
                if let lines = p.lines {
                    patch += try PatchBuilder.patch(file: p.file, hunk: p.hunk, selected: lines, reverse: false)
                    undo += try PatchBuilder.patch(file: p.file, hunk: p.hunk, selected: lines, reverse: true)
                } else {
                    let whole = p.file.header + "\n" + p.hunk.patch
                    patch += whole; undo += whole
                }
            }
        }

        // Build the stash commit in a throwaway index: HEAD + the chosen pieces.
        let idx = FileManager.default.temporaryDirectory.appendingPathComponent("committo-stash-\(UUID().uuidString).index")
        defer { try? FileManager.default.removeItem(at: idx) }
        let env = ["GIT_INDEX_FILE": idx.path]
        func tmp(_ a: [String], stdin: String? = nil) async throws -> String {
            try await Shell.check("git", ["-c", "core.quotepath=off"] + a, cwd: url, env: env, stdin: stdin)
        }
        _ = try await tmp(["read-tree", "HEAD"])
        _ = try await tmp(["apply", "--cached", "--recount"], stdin: patch)
        let workTree = try await tmp(["write-tree"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let headTree = try await git(["rev-parse", "HEAD^{tree}"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let head = try await git(["rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let subject = try await git(["log", "-1", "--format=%h %s"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let branch = await currentBranchName() ?? "(no branch)"
        let note = message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let title = note.isEmpty ? "WIP on \(branch): \(subject)" : "On \(branch): \(note)"
        let indexCommit = try await git(["commit-tree", headTree, "-p", head, "-m", "index on \(branch): \(subject)"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let stashCommit = try await git(["commit-tree", workTree, "-p", head, "-p", indexCommit, "-m", title]).trimmingCharacters(in: .whitespacesAndNewlines)

        // Take the pieces out of the working copy (verifies the context), then record the stash.
        try await applyPatch(undo, reverse: true, toWorkTree: true)
        do { try await git(["stash", "store", "-m", title, stashCommit]) }
        catch { try? await applyPatch(undo, reverse: false, toWorkTree: true); throw error }
        return try await stashes(countFilesFor: 0).first { $0.hash == stashCommit }
            ?? Stash(ref: "stash@{0}", hash: stashCommit, message: title, branch: branch, date: Date(), hasUntracked: false)
    }
}

// MARK: - Orphan branch

extension GitRepository {
    /// Why `name` can't be a new branch, or nil.
    public func newBranchProblem(_ name: String) async -> String? {
        let n = name.trimmingCharacters(in: .whitespaces)
        if n.isEmpty { return "give it a name" }
        if (try? await git(["check-ref-format", "--branch", n])) == nil { return "that isn't a valid branch name" }
        if (try? await git(["rev-parse", "--verify", "-q", "refs/heads/\(n)"])) != nil { return "a branch called \(n) already exists" }
        return nil
    }

    /// Starts a branch with no history (`git checkout --orphan`). The files stay in the folder as new, untracked files
    /// (nothing is deleted) unless `removeFiles` is set, which first saves a snapshot of the current state.
    /// Nothing is committed: the first commit on the new branch is its root.
    @discardableResult
    public func createOrphanBranch(_ name: String, removeFiles: Bool = false) async throws -> OperationSnapshot? {
        let n = name.trimmingCharacters(in: .whitespaces)
        if let why = await newBranchProblem(n) { throw RepoToolError.invalidName(n, reason: why) }
        var snap: OperationSnapshot?
        if removeFiles { snap = try await takeSnapshot(label: "\(await currentBranchName() ?? "detached")-orphan") }
        do {
            try await git(["checkout", "--orphan", n])
            if removeFiles { try await git(["rm", "-r", "-f", "-q", "--ignore-unmatch", "--", "."]) }
            else { try await git(["rm", "-r", "--cached", "-q", "--ignore-unmatch", "--", "."]) }
        } catch {
            if let snap { await discardSnapshot(snap) }
            throw error
        }
        return snap
    }

    /// Leaves an orphan branch that has no commits yet and returns to `branch`, putting `snapshot` back.
    public func leaveOrphan(backTo branch: String, snapshot: OperationSnapshot?) async throws {
        try await git(["checkout", "-f", branch])
        if let snapshot { _ = try await restore(snapshot) }
    }
}

// MARK: - Aliases

public enum ConfigScope: String, Sendable { case global, local }

public struct GitAlias: Identifiable, Hashable, Sendable {
    public var id: String { name }
    public let name: String
    public let command: String
    /// Starts with `!`: runs in a shell instead of as a git command.
    public var isShell: Bool { command.hasPrefix("!") }
    public init(name: String, command: String) { self.name = name; self.command = command }
}

/// `alias.*` entries of git's config.
public enum GitAliases {
    static func args(_ scope: ConfigScope) -> [String] { scope == .global ? ["--global"] : ["--local"] }

    /// Why this can't be an alias, or nil. `builtins` are git's own command names (git ignores aliases that shadow them).
    public static func problem(name: String, command: String, builtins: Set<String> = []) -> String? {
        let n = name.trimmingCharacters(in: .whitespaces)
        if n.isEmpty { return "Give the alias a name." }
        if n.hasPrefix("-") { return "The name can't start with a dash." }
        if !n.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) { return "Use letters, numbers, dashes or underscores in the name." }
        if builtins.contains(n) { return "git ignores an alias named like its own command “\(n)”. Pick another name." }
        let c = command.trimmingCharacters(in: .whitespacesAndNewlines)
        if c.isEmpty { return "Say what the alias runs." }
        if c.contains("\n") { return "Keep the command on one line." }
        return nil
    }

    /// git's built-in command names (what an alias can't replace).
    public static func builtinCommands() async -> Set<String> {
        guard let out = try? await Shell.run("git", ["--list-cmds=main,others,nohelpers"], timeout: 10), out.ok else { return [] }
        return Set(out.stdout.split(separator: "\n").map(String.init))
    }

    public static func list(scope: ConfigScope, in repo: URL? = nil) async -> [GitAlias] {
        guard let r = try? await Shell.run("git", ["config"] + args(scope) + ["-z", "--get-regexp", #"^alias\."#], cwd: repo), r.ok else { return [] }
        return r.stdout.split(separator: "\0").compactMap { rec in
            let parts = rec.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, parts[0].hasPrefix("alias.") else { return nil }
            return GitAlias(name: String(parts[0].dropFirst(6)), command: String(parts[1]))
        }.sorted { $0.name < $1.name }
    }

    public static func set(_ name: String, to command: String, scope: ConfigScope, in repo: URL? = nil) async throws {
        let builtins = await builtinCommands()
        if let why = problem(name: name, command: command, builtins: builtins) { throw RepoToolError.invalidAlias(why) }
        _ = try await Shell.check("git", ["config"] + args(scope) + ["alias.\(name.trimmingCharacters(in: .whitespaces))", command.trimmingCharacters(in: .whitespacesAndNewlines)], cwd: repo)
    }

    public static func remove(_ name: String, scope: ConfigScope, in repo: URL? = nil) async throws {
        _ = try await Shell.check("git", ["config"] + args(scope) + ["--unset", "alias.\(name)"], cwd: repo)
    }

    /// Handy starting points the settings screen offers.
    public static let suggestions: [GitAlias] = [
        GitAlias(name: "st", command: "status -sb"),
        GitAlias(name: "lg", command: "log --graph --oneline --decorate --all"),
        GitAlias(name: "last", command: "log -1 HEAD --stat"),
        GitAlias(name: "unstage", command: "restore --staged --"),
        GitAlias(name: "amend", command: "commit --amend --no-edit"),
    ]
}

// MARK: - Submodules: add, remove, follow

extension GitRepository {
    /// Why `path` can't hold a new submodule, or nil. Paths are relative to the repository and stay inside it.
    public func newSubmodulePathProblem(_ path: String) async -> String? {
        let p = path.trimmingCharacters(in: .whitespaces)
        if p.isEmpty { return "choose a folder for it" }
        if p.hasPrefix("/") || p.hasPrefix("-") || p.split(separator: "/").contains("..") || p.hasPrefix(".git") { return "use a folder inside the repository" }
        if FileManager.default.fileExists(atPath: url.appendingPathComponent(p).path) {
            // An empty folder is fine for git.
            let inside = (try? FileManager.default.contentsOfDirectory(atPath: url.appendingPathComponent(p).path)) ?? ["x"]
            if !inside.isEmpty { return "that folder already has files" }
        }
        if let tracked = try? await git(["ls-files", "--", p]), !tracked.isEmpty { return "that path is already tracked" }
        return nil
    }

    /// `git submodule add`: clones `url` into `path` and stages the new submodule and `.gitmodules`. Commit them to share it.
    public func addSubmodule(url remote: String, path: String, branch: String? = nil) async throws {
        let u = remote.trimmingCharacters(in: .whitespacesAndNewlines), p = path.trimmingCharacters(in: .whitespaces)
        if u.isEmpty || u.hasPrefix("-") { throw RepoToolError.badURL("Enter the repository URL.") }
        if let why = await newSubmodulePathProblem(p) { throw RepoToolError.invalidName(p, reason: why) }
        // A folder on this machine needs git's file transport, which git switches off for submodules by default.
        let local = u.hasPrefix("/") || u.hasPrefix("./") || u.hasPrefix("../") || u.hasPrefix("file://")
        var a = local ? ["-c", "protocol.file.allow=always"] : []
        a += ["submodule", "add"]
        if let b = branch?.trimmingCharacters(in: .whitespaces), !b.isEmpty { a += ["-b", b] }
        a += ["--", u, p]
        try await git(a)
    }

    /// Whether removing the submodule would lose work: uncommitted changes, untracked files, or commits not on any remote.
    public func submoduleRemovalRisk(_ path: String) async throws -> [String] {
        guard let s = try await submoduleList().first(where: { $0.path == path }) else { throw RepoToolError.notASubmodule(path) }
        var risks: [String] = []
        if s.modified { risks.append("uncommitted changes to tracked files") }
        if s.untracked { risks.append("untracked files") }
        if s.initialised {
            let sub = submoduleURL(s)
            if let out = try? await Shell.run("git", ["log", "--branches", "--not", "--remotes", "--oneline"], cwd: sub), out.ok {
                let n = out.stdout.split(separator: "\n").count
                if n > 0 { risks.append("\(n) commit\(n == 1 ? "" : "s") not pushed anywhere") }
            }
        }
        return risks
    }

    /// Removes a submodule: de-initialises it, removes its folder and its `.gitmodules` entry (staged, not committed).
    /// The submodule's own history stays in `.git/modules`, so adding it back is quick and nothing pushed or committed there is lost.
    /// Refuses when the folder has changes or unpushed commits unless `force`.
    public func removeSubmodule(_ path: String, force: Bool = false) async throws {
        let risks = try await submoduleRemovalRisk(path)
        if !risks.isEmpty && !force { throw RepoToolError.submoduleHasChanges(path) }
        try await git(["submodule", "deinit", "-f", "--", path])
        try await git(["rm", "-f", "--", path])
    }

    /// Whether pull, switch, reset and other commands also move initialised submodules to the recorded commit (`submodule.recurse`).
    public func submodulesFollow() async -> Bool {
        let r = try? await Shell.run("git", ["config", "--type=bool", "--get", "submodule.recurse"], cwd: url)
        return r?.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "true"
    }

    public func setSubmodulesFollow(_ on: Bool) async throws {
        if on { try await git(["config", "--local", "submodule.recurse", "true"]) }
        else { _ = try? await git(["config", "--local", "--unset", "submodule.recurse"]) }
    }
}

// MARK: - Git LFS prune

/// What `git lfs prune` found: old local copies of LFS files that can be deleted (they can be downloaded again).
public struct LFSPruneReport: Sendable, Equatable {
    public var localObjects = 0
    public var retained = 0
    public var prunable = 0
    public var bytes: Int64?
    public var raw = ""
    /// The report as one sentence.
    public var summary: String {
        if prunable == 0 { return "Nothing to clean up: all \(localObjects) local LFS file\(localObjects == 1 ? "" : "s") are still needed." }
        let size = bytes.map { " (\(ByteCountFormatter.string(fromByteCount: $0, countStyle: .file)))" } ?? ""
        return "\(prunable) old LFS file\(prunable == 1 ? "" : "s")\(size) can be removed from this computer; \(retained) stay."
    }
}

extension GitLFS {
    /// Reads the output of `git lfs prune` (dry run or real).
    static func parsePrune(_ text: String) -> LFSPruneReport {
        var r = LFSPruneReport(); r.raw = text
        func int(_ s: Substring?) -> Int { s.flatMap { Int($0) } ?? 0 }
        for line in text.split(whereSeparator: \.isNewline) {
            let l = line.trimmingCharacters(in: .whitespaces)
            if let m = l.range(of: #"(\d+) local object\(s\), (\d+) retained"#, options: .regularExpression) {
                let nums = l[m].split(whereSeparator: { !$0.isNumber })
                if nums.count >= 2 { r.localObjects = int(nums[0]); r.retained = int(nums[1]) }
            }
            if let m = l.range(of: #"(\d+) file\(s\) would be pruned"#, options: .regularExpression) {
                r.prunable = int(l[m].split(whereSeparator: { !$0.isNumber }).first)
                if let open = l.lastIndex(of: "("), l[open...].hasSuffix(")") {
                    let size = Clone.parseLFSSizes("x " + l[open...])
                    if size > 0 { r.bytes = size }
                }
            }
            if let m = l.range(of: #"Deleting objects: \d+% \((\d+)/(\d+)\)"#, options: .regularExpression) {
                let nums = l[m].split(whereSeparator: { !$0.isNumber })
                if nums.count >= 3 { r.prunable = int(nums[2]) }
            }
        }
        if r.prunable == 0, r.localObjects > r.retained { r.prunable = r.localObjects - r.retained }
        return r
    }
}

extension GitRepository {
    /// What `git lfs prune` would delete, without deleting anything. `verifyRemote` only counts files the server still has.
    public func lfsPrunePreview(verifyRemote: Bool = true) async throws -> LFSPruneReport {
        guard GitLFS.isInstalled else { throw LFSError.notInstalled }
        var a = ["lfs", "prune", "--dry-run", "--verbose"]
        if verifyRemote { a.append("--verify-remote") }
        let r = try await Shell.check("git", a, cwd: url, timeout: 300)
        return GitLFS.parsePrune(r)
    }

    /// Deletes old local copies of LFS files. With `verifyRemote` (the default) a file is only deleted when the server has it,
    /// so it can always be downloaded again.
    @discardableResult
    public func lfsPrune(verifyRemote: Bool = true) async throws -> LFSPruneReport {
        guard GitLFS.isInstalled else { throw LFSError.notInstalled }
        var a = ["lfs", "prune"]
        if verifyRemote { a.append("--verify-remote") }
        let r = try await Shell.run("git", a, cwd: url, timeout: 900)
        guard r.ok else { throw ShellError(command: "git " + a.joined(separator: " "), result: r) }
        return GitLFS.parsePrune(r.stdout + "\n" + r.stderr)
    }
}

// MARK: - Maintenance

public enum MaintenanceTask: String, CaseIterable, Identifiable, Sendable {
    case gc, repack, prune, fsck
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .gc: "Clean up (gc)"
        case .repack: "Pack objects (repack)"
        case .prune: "Remove unreachable objects (prune)"
        case .fsck: "Check for damage (fsck)"
        }
    }
    public var explanation: String {
        switch self {
        case .gc: "Packs loose files and drops leftovers older than two weeks, so the repository is smaller and faster."
        case .repack: "Packs every object into one file and removes the old packs. Shrinks and speeds up big repositories."
        case .prune: "Deletes objects nothing refers to anymore and that are older than two weeks. Lost commits older than that can't be recovered."
        case .fsck: "Reads every object and checks the links between them. Changes nothing."
        }
    }
    /// Deletes data that can't be recovered afterwards.
    public var deletesData: Bool { self == .gc || self == .prune }
}

public struct MaintenanceReport: Sendable, Equatable {
    public let task: MaintenanceTask
    /// False when the check found damage or the task failed.
    public let healthy: Bool
    public let headline: String
    /// Plain-language findings, one per line (fsck problems, what was removed).
    public let findings: [String]
    public let sizeBefore: Int64?
    public let sizeAfter: Int64?
    public let raw: String
}

enum MaintenanceParse {
    /// `git count-objects -v`: size and size-pack in KiB.
    static func size(_ text: String) -> Int64 {
        var total: Int64 = 0
        for l in text.split(separator: "\n") {
            let f = l.split(separator: ":").map { $0.trimmingCharacters(in: .whitespaces) }
            if f.count == 2, f[0] == "size" || f[0] == "size-pack" || f[0] == "size-garbage", let n = Int64(f[1]) { total += n * 1024 }
        }
        return total
    }

    struct Fsck: Equatable { var dangling = 0; var problems: [String] = []; var notices: [String] = [] }

    /// `git fsck` output in plain language. Dangling objects are harmless leftovers; the rest is damage.
    static func fsck(_ text: String) -> Fsck {
        var f = Fsck()
        for raw in text.split(whereSeparator: \.isNewline) {
            let l = raw.trimmingCharacters(in: .whitespaces)
            if l.isEmpty || l.hasPrefix("Checking") || l.hasPrefix("Verifying") { continue }
            if l.hasPrefix("dangling ") { f.dangling += 1; continue }
            if l.hasPrefix("notice:") { f.notices.append(String(l.dropFirst(7)).trimmingCharacters(in: .whitespaces)); continue }
            func short(_ s: Substring?) -> String { s.map { String($0.prefix(7)) } ?? "?" }
            let words = l.split(separator: " ")
            if l.hasPrefix("missing "), words.count >= 3 { f.problems.append("A \(words[1]) (\(short(words[2]))) is missing. Fetching from the remote usually brings it back."); continue }
            if l.hasPrefix("broken link") { f.problems.append("An object points at another that isn't there: \(l.replacingOccurrences(of: "broken link from", with: "").trimmingCharacters(in: .whitespaces))"); continue }
            if l.hasPrefix("unreachable ") { continue }
            if l.hasPrefix("error") || l.hasPrefix("fatal") || l.contains("corrupt") || l.hasPrefix("warning") || l.hasPrefix("bad ") {
                f.problems.append(l.replacingOccurrences(of: "error in ", with: "Problem in ").replacingOccurrences(of: "error: ", with: "")); continue
            }
            if l.hasPrefix("unborn") || l.hasPrefix("Checking") { continue }
        }
        return f
    }
}

extension GitRepository {
    /// Bytes the repository's object store takes on disk.
    public func objectStoreSize() async -> Int64 {
        MaintenanceParse.size((try? await git(["count-objects", "-v"])) ?? "")
    }

    /// How many objects `prune` would delete, without deleting any.
    public func prunePreview() async throws -> Int {
        try await git(["prune", "--dry-run", "--expire=2.weeks.ago"]).split(separator: "\n").count
    }

    /// Runs one maintenance task and explains the result. A failed task throws; a repository that is damaged is a normal result (`healthy == false`).
    public func runMaintenance(_ task: MaintenanceTask) async throws -> MaintenanceReport {
        let before = await objectStoreSize()
        func size(_ b: Int64) -> String { ByteCountFormatter.string(fromByteCount: b, countStyle: .file) }
        switch task {
        case .fsck:
            let r = try await Shell.run("git", ["fsck", "--full", "--no-progress"], cwd: url, timeout: 3600)
            let out = r.stdout + "\n" + r.stderr
            let f = MaintenanceParse.fsck(out)
            var findings = f.problems
            if f.dangling > 0 { findings.append("\(f.dangling) unused object\(f.dangling == 1 ? "" : "s") (left behind by amends, resets and rebases) are harmless; Clean up removes them after two weeks.") }
            findings += f.notices
            let healthy = f.problems.isEmpty && (r.ok || f.problems.isEmpty)
            return MaintenanceReport(task: task, healthy: healthy,
                                     headline: healthy ? "No damage found" : "\(f.problems.count) problem\(f.problems.count == 1 ? "" : "s") found",
                                     findings: findings, sizeBefore: before, sizeAfter: before, raw: out)
        case .gc, .repack, .prune:
            let args: [String] = switch task {
            case .gc: ["gc", "--quiet"]
            case .repack: ["repack", "-a", "-d", "-q"]
            default: ["prune", "--expire=2.weeks.ago", "-v"]
            }
            let removed = task == .prune ? try await prunePreview() : 0
            let out = try await Shell.check("git", args, cwd: url, timeout: 3600)
            let after = await objectStoreSize()
            let saved = before - after
            var findings: [String] = []
            if task == .prune { findings.append(removed == 0 ? "No unreachable objects were old enough to remove." : "Removed \(removed) unreachable object\(removed == 1 ? "" : "s").") }
            let head: String = saved > 1024 ? "Saved \(size(saved)): \(size(before)) → \(size(after))"
                : saved < -1024 ? "Now \(size(after)) (was \(size(before))): packing can grow a repository until old files are removed"
                : "Already tidy: the repository stays at \(size(after))"
            return MaintenanceReport(task: task, healthy: true, headline: head, findings: findings, sizeBefore: before, sizeAfter: after, raw: out)
        }
    }
}

// MARK: - Sparse checkout

public struct SparseState: Sendable, Equatable {
    public var enabled: Bool
    public var directories: [String]
    public init(enabled: Bool, directories: [String]) { self.enabled = enabled; self.directories = directories }
}

extension GitRepository {
    public func sparseState() async -> SparseState {
        let on = (try? await Shell.run("git", ["config", "--type=bool", "--get", "core.sparseCheckout"], cwd: url))?.stdout
            .trimmingCharacters(in: .whitespacesAndNewlines) == "true"
        guard on else { return SparseState(enabled: false, directories: []) }
        let list = (try? await git(["sparse-checkout", "list"])) ?? ""
        return SparseState(enabled: true, directories: list.split(separator: "\n").map(String.init))
    }

    /// Limits the working folder to these directories (cone mode: each includes everything below it, plus top-level files).
    /// Files outside them leave the folder but stay in history; changing the set again brings them back.
    public func setSparse(directories: [String]) async throws {
        let dirs = directories.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "/ \t")) }.filter { !$0.isEmpty }
        guard !dirs.isEmpty else { throw RepoToolError.nothingSelected }
        if let bad = dirs.first(where: { $0.hasPrefix("-") || $0.split(separator: "/").contains("..") }) {
            throw RepoToolError.invalidName(bad, reason: "use folders inside the repository")
        }
        try await git(["sparse-checkout", "set", "--cone", "--"] + dirs)
    }

    /// Brings every file back.
    public func disableSparse() async throws { try await git(["sparse-checkout", "disable"]) }
}
