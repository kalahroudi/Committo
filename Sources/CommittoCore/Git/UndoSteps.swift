import Foundation

public struct UndoStep: Identifiable, Equatable, Sendable {
    public var id: Int { index }
    public let index: Int
    public let action: String
    public let date: Date
    public let resultingSubject: String
    public let returnsTo: String
    public let returnsToSubject: String
}

extension GitRepository {
    public func undoSteps(limit: Int = 30) async throws -> [UndoStep] {
        guard let branch = await currentBranchName() else { return [] }
        let out = try await git(["reflog", "show", "-n", "\(limit + 1)", "--format=%H%x1f%gs%x1f%ct%x1f%s", "refs/heads/\(branch)"])
        let rows = out.split(separator: "\n").map { $0.components(separatedBy: "\u{1f}") }.filter { $0.count >= 4 }
        guard rows.count > 1 else { return [] }
        return (0..<(rows.count - 1)).map { i in
            let r = rows[i], prev = rows[i + 1]
            let prefix = r[1].split(separator: ":", maxSplits: 1).first.map(String.init) ?? r[1]
            return UndoStep(index: i, action: prefix, date: Date(timeIntervalSince1970: Double(r[2]) ?? 0), resultingSubject: r[3],
                            returnsTo: prev[0], returnsToSubject: prev[3])
        }
    }

    @discardableResult
    public func undo(steps: Int) async throws -> OperationSnapshot {
        let available = try await undoSteps(limit: max(steps, 1))
        guard steps >= 1, steps <= available.count else { throw ResetFlowError.nothingToUndo }
        let target = available[steps - 1].returnsTo
        let snap = try await takeSnapshot(label: "\(await currentBranchName() ?? "detached")-undo")
        do { try await git(["reset", "--keep", target]) } catch { await discardSnapshot(snap); throw error }
        return snap
    }
}
