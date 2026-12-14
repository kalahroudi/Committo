import Foundation

// Rebase --onto for branch stacks (GIT-OPERATIONS: "Rebase --onto (restack a branch stack)", SPEC §7.12 "Stacks").
// A stack is branches built on each other (A ← B ← C). When A merges (squash or rebase), B and C still carry A's old
// commits; `git rebase --onto <new base> <old base> B` moves only B's own commits. The old base is a SHA, so it still
// works after A's branch is deleted.

public struct RestackStep: Codable, Sendable, Equatable, Identifiable {
    public var id: String { branch }
    public let branch: String
    /// The commit the branch was built on (the old parent's tip). Commits after it are the ones that move.
    public let oldBase: String
    /// Where they go: the default branch for the bottom of the stack, the restacked parent branch for the rest.
    public let newBase: String
    /// Commits that move.
    public let commits: Int
    /// Remote branch this branch is pushed to, and the SHA a lease push protects (the remote-tracking tip at plan time).
    public let remote: String?
    public let remoteBranch: String?
    public let expectedRemote: String?
    public let oldTip: String
}

public struct RestackPlan: Codable, Sendable, Equatable {
    public let steps: [RestackStep]
    public init(steps: [RestackStep]) { self.steps = steps }
    public var isEmpty: Bool { steps.isEmpty }
    public var totalCommits: Int { steps.reduce(0) { $0 + $1.commits } }
}

public struct RestackBranchResult: Codable, Sendable, Equatable, Identifiable {
    public var id: String { branch }
    public let branch: String, oldTip: String, newTip: String
    public let backupRef: String
    /// Filled in by the push: nil when not pushed (no upstream, or not asked).
    public var pushed: Bool
    public var pushError: String?
}

public enum RestackOutcome: Sendable, Equatable {
    case completed([RestackBranchResult])
    /// A conflict stopped the rebase of `branch`. Resolve it (merge tool), Continue, then `resumeRestack`.
    case stopped(branch: String, state: RebaseState, done: [RestackBranchResult], remaining: [String])
}

public enum RestackError: LocalizedError, Equatable, Sendable {
    case alreadyInProgress
    case nothingToDo
    case dirtyElsewhere(String)
    case notStacked(branch: String, base: String)
    case aborted

    public var errorDescription: String? {
        switch self {
        case .alreadyInProgress: "A rebase is already in progress. Continue or abort it first."
        case .nothingToDo: "Nothing to restack."
        case .dirtyElsewhere(let b): "\(b) is checked out in another worktree. Switch that worktree away first."
        case .notStacked(let b, let base): "\(b) isn't built on \(base.prefix(7)), so there is nothing to move."
        case .aborted: "The restack was aborted. The branches done so far were moved; the others are untouched."
        }
    }
}

struct RestackState: Codable {
    var steps: [RestackStep]
    var next: Int
    var current: RestackStep?
    var currentBackup: String?
    var results: [RestackBranchResult]
    var original: String?
    var push: Bool
}

extension GitRepository {
    // MARK: Finding the stack

    /// Local branches built directly on `tip`: their tip descends from it and no other candidate sits in between.
    public func stackChildren(ofTip tip: String, excluding: Set<String> = []) async -> [String] {
        guard let rows = try? await git(["for-each-ref", "--format=%(refname:short)%1f%(objectname)", "refs/heads"]) else { return [] }
        var desc: [(name: String, tip: String)] = []
        for r in rows.split(separator: "\n") {
            let f = r.components(separatedBy: "\u{1f}")
            guard f.count == 2, !excluding.contains(f[0]), f[1] != tip, await isAncestor(tip, of: f[1]) else { continue }
            desc.append((f[0], f[1]))
        }
        var direct: [String] = []
        for d in desc {
            var between = false
            for e in desc where e.name != d.name && e.tip != d.tip { if await isAncestor(e.tip, of: d.tip) { between = true; break } }
            if !between { direct.append(d.name) }
        }
        return direct.sorted()
    }

    /// The branch `branch` is stacked on: the closest other local branch whose tip is a proper ancestor of its tip.
    /// Nil when it is built straight on the default branch (or on nothing else).
    public func stackParent(of branch: String) async -> (name: String, tip: String)? {
        guard let tip = await revParse("refs/heads/\(branch)"),
              let rows = try? await git(["for-each-ref", "--format=%(refname:short)%1f%(objectname)", "refs/heads"]) else { return nil }
        let def = await defaultBranchName()
        var anc: [(name: String, tip: String)] = []
        for r in rows.split(separator: "\n") {
            let f = r.components(separatedBy: "\u{1f}")
            guard f.count == 2, f[0] != branch, f[0] != def, f[1] != tip, await isAncestor(f[1], of: tip) else { continue }
            anc.append((f[0], f[1]))
        }
        // The closest one is the one every other ancestor branch is an ancestor of.
        for a in anc {
            var closest = true
            for b in anc where b.name != a.name && b.tip != a.tip { if await isAncestor(a.tip, of: b.tip) { closest = false; break } }
            if closest { return a }
        }
        return nil
    }

    // MARK: Plan

    /// Moves `branch` (and everything stacked on it) from `oldBase` onto `newBase`.
    /// - oldBase: the commit it was built on; default is its stack parent's tip, else the merge base with `newBase`.
    public func restackPlan(branch: String, onto newBase: String, oldBase: String? = nil, includeDescendants: Bool = true) async throws -> RestackPlan {
        guard let tip = await revParse("refs/heads/\(branch)") else { throw EngineError(message: "No branch named \(branch).") }
        guard await revParse(newBase) != nil else { throw EngineError(message: "No branch or commit named \(newBase).") }
        var base = oldBase
        if base == nil { base = await stackParent(of: branch)?.tip }
        if base == nil { base = (try? await git(["merge-base", newBase, "refs/heads/\(branch)"]))?.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let old = base, !old.isEmpty else { throw EngineError(message: "\(branch) shares no history with \(newBase).") }
        guard await isAncestor(old, of: tip) else { throw RestackError.notStacked(branch: branch, base: old) }
        var steps: [RestackStep] = []
        var seen: Set<String> = []
        try await appendSteps(branch: branch, oldBase: old, newBase: newBase, descendants: includeDescendants, into: &steps, seen: &seen)
        if steps.isEmpty || steps.allSatisfy({ $0.commits == 0 }) { throw RestackError.nothingToDo }
        return RestackPlan(steps: steps)
    }

    /// After `merged` landed in `target`: the plan that moves every branch stacked on it (and theirs) onto `target`.
    /// `mergedTip` is the merged branch's last tip, which stays valid after the branch is deleted.
    public func restackPlan(afterMerging merged: String, mergedTip: String? = nil, onto target: String) async throws -> RestackPlan {
        let tip: String
        if let mergedTip { tip = mergedTip } else if let t = await revParse("refs/heads/\(merged)") { tip = t } else { throw EngineError(message: "No branch named \(merged).") }
        var steps: [RestackStep] = [], seen: Set<String> = [merged]
        for child in await stackChildren(ofTip: tip, excluding: [merged]) {
            try await appendSteps(branch: child, oldBase: tip, newBase: target, descendants: true, into: &steps, seen: &seen)
        }
        if steps.isEmpty { throw RestackError.nothingToDo }
        return RestackPlan(steps: steps)
    }

    private func appendSteps(branch: String, oldBase: String, newBase: String, descendants: Bool, parentMoves: Bool = false,
                             into steps: inout [RestackStep], seen: inout Set<String>) async throws {
        guard seen.insert(branch).inserted, let tip = await revParse("refs/heads/\(branch)") else { return }
        let count = Int((try? await git(["rev-list", "--count", "\(oldBase)..\(tip)"]))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? 0
        var remote: String?, remoteBranch: String?, expected: String?
        if let up = await upstream(of: branch), let sha = await revParse("refs/remotes/\(up.remote)/\(up.branch)") { remote = up.remote; remoteBranch = up.branch; expected = sha }
        // Already sitting on its new base: nothing to move (its descendants then have nothing to move either).
        let newBaseTip = await revParse(newBase)
        let moves = parentMoves || newBaseTip != oldBase
        if moves {
            steps.append(RestackStep(branch: branch, oldBase: oldBase, newBase: newBase, commits: count, remote: remote,
                                     remoteBranch: remoteBranch, expectedRemote: expected, oldTip: tip))
        }
        guard descendants else { return }
        for child in await stackChildren(ofTip: tip, excluding: seen) {
            try await appendSteps(branch: child, oldBase: tip, newBase: branch, descendants: true, parentMoves: moves, into: &steps, seen: &seen)
        }
    }

    // MARK: Run

    func restackStateURL() async throws -> URL { try await gitPath("committo-restack.json") }
    func readRestackState() async -> RestackState? {
        guard let u = try? await restackStateURL(), let d = try? Data(contentsOf: u) else { return nil }
        return try? JSONDecoder().decode(RestackState.self, from: d)
    }
    func writeRestackState(_ s: RestackState?) async throws {
        let u = try await restackStateURL()
        if let s { try JSONEncoder().encode(s).write(to: u, options: .atomic) } else { try? FileManager.default.removeItem(at: u) }
    }

    /// A restack that stopped on a conflict and has branches left (nil when none is pending).
    public func pendingRestack() async -> RestackPlan? {
        guard let s = await readRestackState() else { return nil }
        let rest = Array(s.steps.dropFirst(s.next))
        return rest.isEmpty && s.current == nil ? nil : RestackPlan(steps: ([s.current].compactMap { $0 }) + rest)
    }

    /// Runs the plan one branch at a time, bottom first. Each branch gets a backup ref first. On a conflict it stops with the
    /// rebase in progress (resolve, Continue, then `resumeRestack`). With `push`, each branch that tracks a remote branch is
    /// pushed with a lease on the remote tip seen when the plan was made, so nothing anyone else pushed is overwritten.
    public func restack(_ plan: RestackPlan, push: Bool = true) async throws -> RestackOutcome {
        guard await !rebaseState().inProgress else { throw RestackError.alreadyInProgress }
        try await writeRestackState(nil)    // a leftover from a restack that was aborted outside the app
        guard !plan.isEmpty else { throw RestackError.nothingToDo }
        let wts = (try? await worktrees()) ?? []
        for s in plan.steps { if let w = wts.first(where: { $0.branch == s.branch }), !w.isMain { throw RestackError.dirtyElsewhere(s.branch) } }
        let original = await currentBranchName()
        return try await run(RestackState(steps: plan.steps, next: 0, current: nil, currentBackup: nil, results: [], original: original, push: push))
    }

    /// Carries on after the user finished a conflict (Continue in the banner). Throws `aborted` if the rebase was aborted instead.
    public func resumeRestack() async throws -> RestackOutcome {
        guard var s = await readRestackState() else { throw RestackError.nothingToDo }
        guard await !rebaseState().inProgress else { throw RestackError.alreadyInProgress }
        if let cur = s.current {
            guard let tip = await revParse("refs/heads/\(cur.branch)"), tip != cur.oldTip else {
                try await writeRestackState(nil); throw RestackError.aborted
            }
            s.results.append(RestackBranchResult(branch: cur.branch, oldTip: cur.oldTip, newTip: tip, backupRef: s.currentBackup ?? "", pushed: false))
            s.current = nil; s.currentBackup = nil
        }
        return try await run(s)
    }

    /// Gives up on a stopped restack: aborts the rebase in progress and forgets the rest.
    public func abortRestack() async throws {
        if await rebaseState().inProgress { try await git(["rebase", "--abort"]) }
        try await writeRestackState(nil)
    }

    private func run(_ start: RestackState) async throws -> RestackOutcome {
        var s = start
        while s.next < s.steps.count {
            let step = s.steps[s.next]
            guard let tip = await revParse("refs/heads/\(step.branch)") else { s.next += 1; continue }
            let backup = try await createBackup(label: "\(step.branch)-restack", sha: tip)
            s.current = RestackStep(branch: step.branch, oldBase: step.oldBase, newBase: step.newBase, commits: step.commits, remote: step.remote,
                                    remoteBranch: step.remoteBranch, expectedRemote: step.expectedRemote, oldTip: tip)
            s.next += 1
            s.currentBackup = backup
            try await writeRestackState(s)
            let r = try await Shell.run("git", ["rebase", "--autostash", "--onto", step.newBase, step.oldBase, step.branch], cwd: url)
            let state = await rebaseState()
            if state.inProgress {
                return .stopped(branch: step.branch, state: state, done: s.results, remaining: s.steps.dropFirst(s.next).map(\.branch))
            }
            guard r.ok else {
                try await writeRestackState(nil)
                throw ShellError(command: "git rebase --onto", result: r)
            }
            let newTip = await revParse("refs/heads/\(step.branch)") ?? tip
            s.results.append(RestackBranchResult(branch: step.branch, oldTip: tip, newTip: newTip, backupRef: backup, pushed: false))
            s.current = nil; s.currentBackup = nil
            try await writeRestackState(s)
        }
        // Back where the user was, then push.
        if let o = s.original, await currentBranchName() != o, await revParse("refs/heads/\(o)") != nil { _ = try? await git(["switch", o]) }
        var results = s.results
        if s.push {
            for i in results.indices {
                guard let step = s.steps.first(where: { $0.branch == results[i].branch }), let remote = step.remote,
                      let rb = step.remoteBranch, let expected = step.expectedRemote, results[i].newTip != results[i].oldTip else { continue }
                do { try await push(remote: remote, branch: rb, localBranch: step.branch, leaseOn: expected); results[i].pushed = true }
                catch { results[i].pushError = error.localizedDescription }
            }
        }
        try await writeRestackState(nil)
        return .completed(results)
    }
}
