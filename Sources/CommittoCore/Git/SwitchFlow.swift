import Foundation

/// Where a switch goes.
public enum SwitchTarget: Sendable, Equatable, Hashable {
    /// A local branch.
    case branch(String)
    /// A remote branch (`origin/feature`): switches to the local branch of the same name, creating it to track the remote one.
    case remoteBranch(String)

    /// The local branch you end up on.
    public var localName: String {
        switch self {
        case .branch(let b): b
        case .remoteBranch(let r): r.split(separator: "/", maxSplits: 1).last.map(String.init) ?? r
        }
    }
}

/// One uncommitted change, and what the target branch does to it.
public struct SwitchChange: Sendable, Equatable, Hashable {
    public enum Kind: String, Sendable { case staged, unstaged, stagedAndUnstaged, untracked, conflicted }
    public let path: String
    public let kind: Kind
    /// The other branch changes this file too: carrying it over is refused (git would have to merge).
    public let conflicts: Bool
}

/// What switching to a branch does with the uncommitted work, before anything runs.
public struct SwitchPreview: Sendable, Equatable {
    public let target: SwitchTarget
    /// The branch you're on (nil when HEAD is detached).
    public let from: String?
    public let changes: [SwitchChange]

    public var isClean: Bool { changes.isEmpty }
    /// Tracked changes to files the target also changes: carry is refused for these.
    public var conflicting: [String] { changes.filter { $0.conflicts && $0.kind != .untracked }.map(\.path) }
    /// New files the target branch also has: git won't overwrite them, so carry and discard are refused; stash takes them along.
    public var untrackedInTheWay: [String] { changes.filter { $0.conflicts && $0.kind == .untracked }.map(\.path) }
    public var hasUnresolvedConflicts: Bool { changes.contains { $0.kind == .conflicted } }
    public var canCarry: Bool { conflicting.isEmpty && untrackedInTheWay.isEmpty && !hasUnresolvedConflicts }
    public var canStash: Bool { !hasUnresolvedConflicts }
    public var canDiscard: Bool { untrackedInTheWay.isEmpty }
    /// Tracked changes a discard throws away (kept in the snapshot); untracked files stay where they are.
    public var discarded: Int { changes.filter { $0.kind != .untracked }.count }
    /// The policy to preselect: carry when it works, else stash.
    public var suggested: SwitchPolicy { canCarry ? .carry : canStash ? .stash : .discard }
}

/// HEAD is not on a branch: where it is, where it came from, and what leaving would strand.
public struct DetachedHead: Sendable, Equatable {
    public let sha: String
    public let subject: String
    /// The branch you were on last (from the reflog), to go back to.
    public let lastBranch: String?
    /// Commits made here that no branch, tag or remote has: leaving without saving strands them (the reflog keeps them for a while).
    public let unsaved: [CommitRef]
}

extension GitRepository {
    func switchRef(_ t: SwitchTarget) -> String {
        switch t { case .branch(let b): "refs/heads/\(b)"; case .remoteBranch(let r): "refs/remotes/\(r)" }
    }

    /// Reads the working copy and compares it with the target. Changes nothing.
    public func switchPreview(to target: SwitchTarget) async throws -> SwitchPreview {
        var ref = switchRef(target)
        if case .remoteBranch = target, await revParse("refs/heads/\(target.localName)") != nil { ref = "refs/heads/\(target.localName)" }
        guard await revParse(ref) != nil else {
            if case .remoteBranch(let r) = target { throw RemoteError.noSuchRemoteBranch(r) }
            throw ShellError(command: "git switch \(target.localName)", result: ShellResult(status: 1, stdout: "", stderr: "fatal: invalid reference: \(target.localName)"))
        }
        let from = await currentBranchName()
        var differing = Set<String>()
        if await revParse("HEAD") != nil {
            differing = Set(try await git(["diff", "--name-only", "-z", "--no-renames", "HEAD", ref, "--"]).split(separator: "\0").map(String.init))
        }
        var changes: [SwitchChange] = []
        let entries = try await git(["status", "--porcelain=v1", "-z", "--untracked-files=all", "--no-renames"]).split(separator: "\0").map(String.init)
        for e in entries where e.count > 3 {
            let x = e[e.startIndex], y = e[e.index(after: e.startIndex)], path = String(e.dropFirst(3))
            let kind: SwitchChange.Kind
            if x == "?" { kind = .untracked }
            else if x == "U" || y == "U" || (x == "A" && y == "A") || (x == "D" && y == "D") { kind = .conflicted }
            else if x != " " && y != " " { kind = .stagedAndUnstaged }
            else if x != " " { kind = .staged } else { kind = .unstaged }
            changes.append(SwitchChange(path: path, kind: kind, conflicts: differing.contains(path)))
        }
        return SwitchPreview(target: target, from: from, changes: changes)
    }

    /// Switches with uncommitted changes handled as chosen:
    /// - carry: git refuses when a change would need merging (`needsDecision`), and nothing changes;
    /// - stash: everything, untracked included, goes into a named stash first;
    /// - discard: a snapshot is saved first (returned), then tracked changes are thrown away.
    @discardableResult
    public func switchTo(_ target: SwitchTarget, policy: SwitchPolicy) async throws -> OperationSnapshot? {
        var args: [String]
        switch target {
        case .branch(let b): args = [b]
        case .remoteBranch(let r):
            if await revParse("refs/heads/\(target.localName)") != nil { args = [target.localName] }
            else {
                guard await revParse("refs/remotes/\(r)") != nil else { throw RemoteError.noSuchRemoteBranch(r) }
                args = ["--track", r]
            }
        }
        let name = target.localName
        switch policy {
        case .carry:
            do { try await git(["switch"] + args) } catch let e as ShellError where e.result.stderr.contains("would be overwritten") || e.result.stderr.contains("local changes") {
                throw ResetFlowError.needsDecision
            }
            return nil
        case .stash:
            let from = await currentBranchName() ?? "detached"
            var stashed = false
            if !(try await git(["status", "--porcelain"])).isEmpty {
                try await git(["stash", "push", "-u", "-m", "Committo: before switching from \(from) to \(name)"]); stashed = true
            }
            do { try await git(["switch"] + args) } catch {
                if stashed { _ = try? await git(["stash", "pop", "--index"]) }   // put the work back where it was
                throw error
            }
            return nil
        case .discard:
            let snap = try await takeSnapshot(label: "\(await currentBranchName() ?? "detached")-switch")
            do { try await git(["switch", "--discard-changes"] + args) } catch { await discardSnapshot(snap); throw error }
            return snap
        }
    }

    /// The most recent branch HEAD was on before now (`@{-1}`, `@{-2}`, …), skipping detached stops and deleted branches.
    public func lastBranch(excluding current: String? = nil) async -> String? {
        for n in 1...20 {
            guard let full = (try? await git(["rev-parse", "--symbolic-full-name", "@{-\(n)}"]))?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
            guard full.hasPrefix("refs/heads/") else { continue }
            let b = String(full.dropFirst(11))
            if b != current, await revParse(full) != nil { return b }
        }
        return nil
    }

    /// Nil when HEAD is on a branch (or the repository has no commits).
    public func detachedHead() async -> DetachedHead? {
        guard await currentBranchName() == nil, let sha = await revParse("HEAD") else { return nil }
        let subject = ((try? await git(["log", "-1", "--format=%s", sha])) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let unsaved = ((try? await git(["log", "-n", "50", "--format=%H%x1f%s", sha, "--not", "--branches", "--tags", "--remotes"])) ?? "")
            .split(separator: "\n").compactMap { l -> CommitRef? in
                let f = l.components(separatedBy: "\u{1f}"); return f.count >= 2 ? CommitRef(hash: f[0], subject: f[1]) : nil
            }
        return DetachedHead(sha: sha, subject: subject, lastBranch: await lastBranch(), unsaved: unsaved)
    }
}
