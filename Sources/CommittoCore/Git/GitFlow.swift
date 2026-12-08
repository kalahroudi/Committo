import Foundation

/// git-flow branch kinds.
public enum GitFlowKind: String, Sendable, CaseIterable, Identifiable, Codable {
    case feature, release, hotfix
    public var id: String { rawValue }
    public var title: String { rawValue.capitalized }
    /// Release and hotfix names are versions and get a tag on finish.
    public var tags: Bool { self != .feature }
}

/// git-flow settings, stored in the repository config under the keys git-flow (AVH) uses, so both tools agree.
public struct GitFlowConfig: Sendable, Equatable {
    public var main = "main"
    public var develop = "develop"
    public var feature = "feature/"
    public var release = "release/"
    public var hotfix = "hotfix/"
    public var versionTag = "v"
    public init() {}

    public func prefix(_ k: GitFlowKind) -> String {
        switch k { case .feature: feature; case .release: release; case .hotfix: hotfix }
    }
    /// Where a kind starts.
    public func base(_ k: GitFlowKind) -> String { k == .hotfix ? main : develop }
    /// The kind of a branch by its prefix, and its short name.
    public func classify(_ branch: String) -> (GitFlowKind, String)? {
        for k in GitFlowKind.allCases {
            let p = prefix(k)
            if !p.isEmpty, branch.hasPrefix(p), branch.count > p.count { return (k, String(branch.dropFirst(p.count))) }
        }
        return nil
    }

    /// Computed, not stored: key paths aren't `Sendable`, so a stored static array would be shared mutable state.
    static var keys: [(WritableKeyPath<GitFlowConfig, String>, String)] {
        [(\.main, "gitflow.branch.master"), (\.develop, "gitflow.branch.develop"), (\.feature, "gitflow.prefix.feature"),
         (\.release, "gitflow.prefix.release"), (\.hotfix, "gitflow.prefix.hotfix"), (\.versionTag, "gitflow.prefix.versiontag")]
    }
}

/// One step of finishing a branch, shown before it runs.
public struct GitFlowStep: Hashable, Sendable {
    public enum Action: Hashable, Sendable {
        case merge(source: String, into: String)
        case tag(String)
        case deleteBranch(String)
        case switchTo(String)
    }
    public let action: Action
    public var text: String {
        switch action {
        case .merge(let s, let t): "Merge \(s) into \(t) (merge commit)"
        case .tag(let t): "Tag the result \(t)"
        case .deleteBranch(let b): "Delete branch \(b)"
        case .switchTo(let b): "Switch to \(b)"
        }
    }
}

/// What finishing changed, so it can be undone while nothing else has moved those branches.
public struct GitFlowFinishRecord: Sendable, Equatable {
    public let branch: String
    public let branchTip: String
    /// Tip of each merged-into branch before and after.
    public let moved: [String: (before: String, after: String)]
    public let tag: String?
    public let startedOn: String
    public static func == (a: Self, b: Self) -> Bool {
        a.branch == b.branch && a.branchTip == b.branchTip && a.tag == b.tag && a.startedOn == b.startedOn
            && a.moved.mapValues { [$0.before, $0.after] } == b.moved.mapValues { [$0.before, $0.after] }
    }
}

public enum GitFlowError: LocalizedError, Equatable, Sendable {
    case notInitialized
    case badName(String)
    case missingBranch(String)
    case notAFlowBranch(String)
    case uncommittedChanges
    case operationInProgress
    case wouldConflict(source: String, into: String, files: [String])
    case tagExists(String)
    case moved(String)

    public var errorDescription: String? {
        switch self {
        case .notInitialized: "git-flow isn't set up in this repository yet."
        case .badName(let n): "“\(n)” can't be used as a branch name."
        case .missingBranch(let b): "Branch \(b) doesn't exist."
        case .notAFlowBranch(let b): "\(b) is not a feature, release or hotfix branch."
        case .uncommittedChanges: "Commit or stash your changes first: finishing switches branches."
        case .operationInProgress: "Finish the merge, rebase or other operation in progress first."
        case .wouldConflict(let s, let t, let f):
            "Merging \(s) into \(t) would conflict in \(f.prefix(3).joined(separator: ", "))\(f.count > 3 ? " and \(f.count - 3) more" : ""). Merge it by hand (Merge sheet), then delete the branch."
        case .tagExists(let t): "Tag \(t) already exists."
        case .moved(let b): "\(b) has changed since, so undo would lose those commits. Undo by hand from Time Machine."
        }
    }
}

extension GitRepository {
    /// The saved settings, or nil when git-flow isn't set up here.
    public func gitFlowConfig() async -> GitFlowConfig? {
        var c = GitFlowConfig(), found = false
        for (kp, key) in GitFlowConfig.keys {
            if let v = try? await git(["config", "--get", key]) {
                c[keyPath: kp] = v.trimmingCharacters(in: .whitespacesAndNewlines); found = true
            }
        }
        return found ? c : nil
    }

    /// Saves the settings and creates the develop branch from main when it is missing.
    public func initGitFlow(_ c: GitFlowConfig) async throws {
        for b in [c.main, c.develop] {
            let ok = await isValidBranchName(b)
            if !ok { throw GitFlowError.badName(b) }
        }
        guard await branchExists(c.main) else { throw GitFlowError.missingBranch(c.main) }
        for (kp, key) in GitFlowConfig.keys { try await git(["config", "--local", key, c[keyPath: kp]]) }
        let hasDevelop = await branchExists(c.develop)
        if !hasDevelop { try await git(["branch", c.develop, c.main]) }
    }

    func branchExists(_ b: String) async -> Bool { (try? await git(["show-ref", "--verify", "--quiet", "refs/heads/\(b)"])) != nil }
    func isValidBranchName(_ b: String) async -> Bool {
        guard !b.isEmpty else { return false }
        return (try? await git(["check-ref-format", "--branch", b])) != nil
    }

    /// Creates `<prefix><name>` from the kind's base (or `base`) and switches to it. Uncommitted changes come along.
    public func startGitFlow(_ kind: GitFlowKind, name: String, base: String? = nil) async throws {
        guard let c = await gitFlowConfig() else { throw GitFlowError.notInitialized }
        let n = name.trimmingCharacters(in: .whitespaces)
        let branch = c.prefix(kind) + n
        guard !n.isEmpty, await isValidBranchName(branch) else { throw GitFlowError.badName(branch) }
        let from = base ?? c.base(kind)
        let fromExists = (try? await git(["rev-parse", "--verify", "--quiet", from + "^{commit}"])) != nil
        guard fromExists else { throw GitFlowError.missingBranch(from) }
        if kind.tags, (try? await git(["rev-parse", "--verify", "--quiet", "refs/tags/\(c.versionTag)\(n)"])) != nil {
            throw GitFlowError.tagExists(c.versionTag + n)
        }
        try await git(["switch", "-c", branch, from])
    }

    /// The steps finishing `branch` takes, in order.
    public func gitFlowFinishPlan(_ branch: String, keepBranch: Bool = false) async throws -> [GitFlowStep] {
        guard let c = await gitFlowConfig() else { throw GitFlowError.notInitialized }
        guard let (kind, name) = c.classify(branch) else { throw GitFlowError.notAFlowBranch(branch) }
        var steps: [GitFlowStep] = []
        switch kind {
        case .feature:
            steps.append(.init(action: .merge(source: branch, into: c.develop)))
        case .release, .hotfix:
            steps.append(.init(action: .merge(source: branch, into: c.main)))
            steps.append(.init(action: .tag(c.versionTag + name)))
            steps.append(.init(action: .merge(source: branch, into: c.develop)))
        }
        if !keepBranch { steps.append(.init(action: .deleteBranch(branch))) }
        steps.append(.init(action: .switchTo(c.develop)))
        return steps
    }

    /// Finishes a feature, release or hotfix: merges (no fast-forward) into develop, and for release/hotfix also into main
    /// with a tag; deletes the branch unless kept. Every merge is checked first; if any would conflict nothing changes.
    public func finishGitFlow(_ branch: String, tagMessage: String? = nil, keepBranch: Bool = false) async throws -> GitFlowFinishRecord {
        guard let c = await gitFlowConfig() else { throw GitFlowError.notInitialized }
        guard c.classify(branch) != nil else { throw GitFlowError.notAFlowBranch(branch) }
        guard await branchExists(branch) else { throw GitFlowError.missingBranch(branch) }
        if await operationInProgress() != nil { throw GitFlowError.operationInProgress }
        guard try await status().isClean else { throw GitFlowError.uncommittedChanges }
        let steps = try await gitFlowFinishPlan(branch, keepBranch: keepBranch)

        // Check everything before touching anything.
        for case .merge(let s, let t) in steps.map(\.action) {
            guard await branchExists(t) else { throw GitFlowError.missingBranch(t) }
            let p = try await previewIntegration(from: "refs/heads/\(t)", "refs/heads/\(s)", strategy: .merge)
            if !p.isClean { throw GitFlowError.wouldConflict(source: s, into: t, files: p.conflicts) }
        }
        for case .tag(let t) in steps.map(\.action) {
            let exists = (try? await git(["rev-parse", "--verify", "--quiet", "refs/tags/\(t)"])) != nil
            if exists { throw GitFlowError.tagExists(t) }
        }

        let startedOn = (try? await git(["branch", "--show-current"]))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let tip = try await revParseCommit(branch)
        var moved: [String: (before: String, after: String)] = [:]
        var tag: String?
        for step in steps {
            switch step.action {
            case .merge(let s, let t):
                let before: String
                if let b = moved[t]?.before { before = b } else { before = try await revParseCommit(t) }
                try await git(["switch", "--quiet", t])
                try await git(["merge", "--no-ff", "--no-edit", "-m", "Merge branch '\(s)' into \(t)", s])
                moved[t] = (before, try await revParseCommit(t))
            case .tag(let t):
                let msg = tagMessage?.trimmingCharacters(in: .whitespacesAndNewlines)
                try await git(["tag", "-a", t, "-m", (msg?.isEmpty == false ? msg! : t)])
                tag = t
            case .deleteBranch(let b):
                try await git(["branch", "-D", b])     // merged above with --no-ff, so nothing is lost
            case .switchTo(let b):
                try await git(["switch", "--quiet", b])
            }
        }
        return GitFlowFinishRecord(branch: branch, branchTip: tip, moved: moved, tag: tag, startedOn: startedOn)
    }

    /// Puts the branches, tag and finished branch back as they were, if nothing has moved them since.
    public func undoGitFlowFinish(_ r: GitFlowFinishRecord) async throws {
        for (b, m) in r.moved where try await revParseCommit(b) != m.after { throw GitFlowError.moved(b) }
        guard try await status().isClean else { throw GitFlowError.uncommittedChanges }
        if !(await branchExists(r.branch)) { try await git(["branch", r.branch, r.branchTip]) }
        try await git(["switch", "--quiet", r.branch])
        for (b, m) in r.moved { try await git(["update-ref", "refs/heads/\(b)", m.before, m.after]) }
        if let t = r.tag { _ = try? await git(["tag", "-d", t]) }
        if !r.startedOn.isEmpty, r.startedOn != r.branch, await branchExists(r.startedOn) { try await git(["switch", "--quiet", r.startedOn]) }
    }

    func revParseCommit(_ ref: String) async throws -> String {
        try await git(["rev-parse", "--verify", ref + "^{commit}"]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
