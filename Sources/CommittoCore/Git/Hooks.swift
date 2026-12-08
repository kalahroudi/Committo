import Foundation

/// One client-side git hook and whether git will run it.
public struct GitHook: Identifiable, Hashable, Sendable {
    public enum State: String, Sendable, Hashable {
        /// Executable: git runs it.
        case active
        /// Present but not executable: git skips it with a hint.
        case notExecutable
        /// Renamed to `<name>.disabled` by Committo.
        case disabled
        /// Only git's `<name>.sample` example exists.
        case sample
    }
    public var id: String { name }
    public let name: String
    public let state: State
    public let file: URL
    /// From the `#!` line: `sh`, `bash`, `node`, `python3` …
    public let interpreter: String?
    /// The first lines of the script.
    public let preview: String
    /// A tool that wrote the hook (Husky, pre-commit, Lefthook …), from the script text.
    public let manager: String?
    public var summary: String { GitHook.descriptions[name] ?? "Runs during git operations" }
    /// Hooks that `--no-verify` skips for a commit or push.
    public var isSkippable: Bool { GitHook.skippable.contains(name) }

    public static let skippable: Set<String> = ["pre-commit", "commit-msg", "pre-merge-commit", "pre-push"]

    /// Client-side hooks git knows, in the order they run around a commit, then the rest.
    public static let known: [String] = [
        "pre-commit", "prepare-commit-msg", "commit-msg", "post-commit", "pre-merge-commit", "pre-rebase", "post-rewrite",
        "post-checkout", "post-merge", "pre-push", "reference-transaction", "pre-auto-gc", "push-to-checkout",
        "applypatch-msg", "pre-applypatch", "post-applypatch", "sendemail-validate", "fsmonitor-watchman", "post-index-change",
    ]
    public static let descriptions: [String: String] = [
        "pre-commit": "Before each commit; can stop it", "prepare-commit-msg": "Prepares the commit message",
        "commit-msg": "Checks the commit message; can stop the commit", "post-commit": "After each commit",
        "pre-merge-commit": "Before a merge commit; can stop it", "pre-rebase": "Before a rebase; can stop it",
        "post-rewrite": "After amend or rebase rewrites commits", "post-checkout": "After switching branches or checking out files",
        "post-merge": "After a merge or pull", "pre-push": "Before each push; can stop it",
        "reference-transaction": "Whenever a branch or tag changes", "pre-auto-gc": "Before automatic cleanup",
        "push-to-checkout": "When a push updates this checked-out branch", "applypatch-msg": "Checks the message of an applied patch",
        "pre-applypatch": "Before committing an applied patch", "post-applypatch": "After committing an applied patch",
        "sendemail-validate": "Before git send-email sends", "fsmonitor-watchman": "Asks a file watcher what changed",
        "post-index-change": "After the staging area changes",
    ]
}

/// The hooks folder of a repository and its hooks.
public struct HooksInfo: Sendable, Equatable {
    public let directory: URL
    /// Set by `core.hooksPath` rather than the default `.git/hooks`.
    public let customPath: String?
    /// The folder is inside the work tree, so its hooks are usually committed and shared with the team.
    public let isShared: Bool
    /// A hook manager the repository is set up for (Husky, pre-commit, Lefthook, simple-git-hooks), from its config files.
    public let manager: String?
    /// Installed hooks (active, not executable or disabled), in `GitHook.known` order.
    public let hooks: [GitHook]
    /// Hooks with only git's example file.
    public let samples: [GitHook]
    public var active: [GitHook] { hooks.filter { $0.state == .active } }
    /// Active hooks that `--no-verify` skips for a commit.
    public var commitHooks: [GitHook] { active.filter { $0.isSkippable && $0.name != "pre-push" } }
    public var pushHooks: [GitHook] { active.filter { $0.name == "pre-push" } }
}

public enum HookError: LocalizedError, Equatable, Sendable {
    case unknownHook(String)
    case notFound(String)
    case shared(String)
    case disabledCopyExists(String)

    public var errorDescription: String? {
        switch self {
        case .unknownHook(let n): "“\(n)” is not a git hook."
        case .notFound(let n): "There is no \(n) hook to change."
        case .shared(let dir): "The hooks in \(dir) are part of the project, so turning one off would change a tracked file. Skip hooks for one commit or push instead."
        case .disabledCopyExists(let n): "\(n).disabled already exists. Remove or rename it first."
        }
    }
}

extension GitRepository {
    /// The hooks git would run here: `core.hooksPath` if set, else `.git/hooks` (shared by worktrees).
    public func hooks() async throws -> HooksInfo {
        let raw = try await git(["rev-parse", "--git-path", "hooks"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let dir = (raw.hasPrefix("/") ? URL(fileURLWithPath: raw) : url.appendingPathComponent(raw)).standardizedFileURL
        let custom = (try? await git(["config", "--get", "core.hooksPath"]))?.trimmingCharacters(in: .whitespacesAndNewlines)
        let top = (try? await git(["rev-parse", "--show-toplevel"]))?.trimmingCharacters(in: .whitespacesAndNewlines)
        let gitDir = (try? await git(["rev-parse", "--path-format=absolute", "--git-common-dir"]))?.trimmingCharacters(in: .whitespacesAndNewlines)
        let real = dir.resolvingSymlinksInPath().path
        func inside(_ base: String?) -> Bool {
            guard let base, !base.isEmpty else { return false }
            let b = URL(fileURLWithPath: base).resolvingSymlinksInPath().path
            return real == b || real.hasPrefix(b + "/")
        }
        let shared = inside(top) && !inside(gitDir)

        let fm = FileManager.default
        var hooks: [GitHook] = [], samples: [GitHook] = []
        for name in GitHook.known {
            let file = dir.appendingPathComponent(name)
            let off = dir.appendingPathComponent(name + ".disabled")
            let sample = dir.appendingPathComponent(name + ".sample")
            if fm.fileExists(atPath: file.path) {
                hooks.append(Self.hook(name, fm.isExecutableFile(atPath: file.path) ? .active : .notExecutable, file))
            } else if fm.fileExists(atPath: off.path) {
                hooks.append(Self.hook(name, .disabled, off))
            } else if fm.fileExists(atPath: sample.path) {
                samples.append(Self.hook(name, .sample, sample))
            }
        }
        return HooksInfo(directory: dir, customPath: custom?.isEmpty == false ? custom : nil, isShared: shared,
                         manager: Self.hookManager(top.map { URL(fileURLWithPath: $0) } ?? url, hooks: hooks), hooks: hooks, samples: samples)
    }

    /// Turns a hook off (renamed to `<name>.disabled`, so git no longer finds it) or back on (renamed back and made
    /// executable). Refused for hooks committed in the work tree.
    public func setHook(_ name: String, enabled: Bool) async throws {
        guard GitHook.known.contains(name) else { throw HookError.unknownHook(name) }
        let info = try await hooks()
        if info.isShared { throw HookError.shared(info.customPath ?? info.directory.lastPathComponent) }
        let fm = FileManager.default
        let file = info.directory.appendingPathComponent(name)
        let off = info.directory.appendingPathComponent(name + ".disabled")
        if enabled {
            if fm.fileExists(atPath: off.path), !fm.fileExists(atPath: file.path) { try fm.moveItem(at: off, to: file) }
            guard fm.fileExists(atPath: file.path) else { throw HookError.notFound(name) }
            let perms = (try fm.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int) ?? 0o644
            try fm.setAttributes([.posixPermissions: perms | 0o111], ofItemAtPath: file.path)
        } else {
            guard fm.fileExists(atPath: file.path) else { throw HookError.notFound(name) }
            if fm.fileExists(atPath: off.path) { throw HookError.disabledCopyExists(name) }
            try fm.moveItem(at: file, to: off)
        }
    }

    static func hook(_ name: String, _ state: GitHook.State, _ file: URL) -> GitHook {
        var text = ""
        if let h = try? FileHandle(forReadingFrom: file) {
            text = String(decoding: (try? h.read(upToCount: 4096)) ?? Data(), as: UTF8.self)
            try? h.close()
        }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        var interpreter: String?
        if let first = lines.first, first.hasPrefix("#!") {
            let parts = first.dropFirst(2).split(separator: " ").map(String.init)
            let prog = parts.first.map { ($0 as NSString).lastPathComponent }
            interpreter = prog == "env" ? parts.dropFirst().first { !$0.hasPrefix("-") } : prog
        }
        return GitHook(name: name, state: state, file: file, interpreter: interpreter,
                       preview: lines.prefix(40).joined(separator: "\n"), manager: hookManager(text: text))
    }

    static func hookManager(text: String) -> String? {
        let t = text.lowercased()
        if t.contains("husky") { return "Husky" }
        if t.contains("lefthook") { return "Lefthook" }
        if t.contains("pre-commit.com") || t.contains("pre_commit") || t.contains("generated by pre-commit") { return "pre-commit" }
        if t.contains("simple-git-hooks") { return "simple-git-hooks" }
        if t.contains("overcommit") { return "Overcommit" }
        return nil
    }

    static func hookManager(_ root: URL, hooks: [GitHook]) -> String? {
        let fm = FileManager.default
        func has(_ p: String) -> Bool { fm.fileExists(atPath: root.appendingPathComponent(p).path) }
        if has(".husky") { return "Husky" }
        if has(".pre-commit-config.yaml") { return "pre-commit" }
        if ["lefthook.yml", "lefthook.yaml", ".lefthook.yml", ".lefthook.yaml"].contains(where: has) { return "Lefthook" }
        if has(".simple-git-hooks.json") || has(".simple-git-hooks.js") { return "simple-git-hooks" }
        if has(".overcommit.yml") { return "Overcommit" }
        return hooks.lazy.compactMap(\.manager).first
    }
}
