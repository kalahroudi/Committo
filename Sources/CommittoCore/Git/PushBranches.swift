import Foundation

public enum BranchPushState: Equatable, Sendable {
    case new
    case ahead(Int)
    case upToDate
    case behind(Int)
    case diverged(ahead: Int, behind: Int)
    case upstreamGone

    public var isPushable: Bool {
        switch self { case .new, .ahead: true; default: false }
    }
    public var label: String {
        switch self {
        case .new: "Not on the remote yet"
        case .ahead(let n): "\(n) to push"
        case .upToDate: "Up to date"
        case .behind(let n): "\(n) behind: pull first"
        case .diverged(let a, let b): "\(a) ahead, \(b) behind: pull or push with lease"
        case .upstreamGone: "Deleted on the remote"
        }
    }
}

public struct BranchPushCandidate: Identifiable, Equatable, Sendable {
    public var id: String { name }
    public let name: String
    public let remote: String
    public let remoteBranch: String
    public let state: BranchPushState
    public let hasUpstream: Bool
}

public struct BranchPushOutcome: Equatable, Sendable {
    public let name: String
    public let error: String?
}

extension GitRepository {
    static func parseTrack(_ track: String) -> BranchPushState? {
        let t = track.trimmingCharacters(in: .whitespaces)
        if t.isEmpty { return .upToDate }
        if t == "gone" { return .upstreamGone }
        var ahead = 0, behind = 0
        for part in t.split(separator: ",") {
            let w = part.split(separator: " ")
            guard w.count == 2, let n = Int(w[1]) else { return nil }
            if w[0] == "ahead" { ahead = n } else if w[0] == "behind" { behind = n } else { return nil }
        }
        if ahead > 0 && behind > 0 { return .diverged(ahead: ahead, behind: behind) }
        if ahead > 0 { return .ahead(ahead) }
        if behind > 0 { return .behind(behind) }
        return .upToDate
    }

    public func pushCandidates(newBranchRemote: String = "origin") async throws -> [BranchPushCandidate] {
        let fmt = "%(refname:short)%1f%(upstream:short)%1f%(upstream:track,nobracket)%1f%(upstream:remotename)"
        let out = try await git(["for-each-ref", "--format=\(fmt)", "refs/heads"])
        let remotes = Set(try await remotes())
        var result: [BranchPushCandidate] = []
        for line in out.split(separator: "\n") {
            let f = line.components(separatedBy: "\u{1f}")
            guard f.count >= 4 else { continue }
            let name = f[0]
            if f[1].isEmpty {
                guard remotes.contains(newBranchRemote) else { continue }
                result.append(BranchPushCandidate(name: name, remote: newBranchRemote, remoteBranch: name, state: .new, hasUpstream: false))
            } else {
                let remote = f[3]
                let remoteBranch = f[1].hasPrefix(remote + "/") ? String(f[1].dropFirst(remote.count + 1)) : f[1]
                result.append(BranchPushCandidate(name: name, remote: remote, remoteBranch: remoteBranch,
                                                  state: Self.parseTrack(f[2]) ?? .upToDate, hasUpstream: true))
            }
        }
        return result
    }

    public func pushBranches(_ branches: [BranchPushCandidate]) async -> [BranchPushOutcome] {
        var outcomes: [BranchPushOutcome] = []
        for b in branches {
            guard b.state.isPushable else { outcomes.append(BranchPushOutcome(name: b.name, error: b.state.label)); continue }
            do {
                try await push(remote: b.remote, branch: b.remoteBranch, localBranch: b.name, setUpstream: !b.hasUpstream)
                outcomes.append(BranchPushOutcome(name: b.name, error: nil))
            } catch { outcomes.append(BranchPushOutcome(name: b.name, error: error.localizedDescription)) }
        }
        return outcomes
    }
}
