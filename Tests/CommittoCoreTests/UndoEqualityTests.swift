import XCTest
@testable import CommittoCore

/// Property: for every working-copy and history operation, snapshot → operation → undo gives back the identical HEAD,
/// index, working tree, untracked files and refs. Each operation runs from several random dirty states (seeded).
final class UndoEqualityTests: XCTestCase {
    var root: URL!, dir: URL!
    var saved: [String: String?] = [:]
    var repo: GitRepository { GitRepository(url: dir) }
    var env: [String: String] {
        ["HOME": root.path, "GIT_CONFIG_GLOBAL": root.appendingPathComponent("gitconfig").path, "GIT_CONFIG_NOSYSTEM": "1",
         "GIT_AUTHOR_NAME": "T", "GIT_AUTHOR_EMAIL": "t@example.com", "GIT_COMMITTER_NAME": "T", "GIT_COMMITTER_EMAIL": "t@example.com"]
    }

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("committo-undo-\(UUID().uuidString)")
        dir = root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for (k, v) in env { saved.updateValue(getenv(k).map { String(cString: $0) }, forKey: k); setenv(k, v, 1) }
        try await g(["init", "-q", "-b", "main"])
        for i in 1...4 { try await commit("f\(i).txt", "v\(i)\n", "c\(i)") }
        try await g(["checkout", "-q", "-b", "side", "HEAD~2"])
        try await commit("side.txt", "side\n", "side work")
        try await g(["checkout", "-q", "main"])
    }
    override func tearDown() async throws {
        for (k, v) in saved { if let v { setenv(k, v, 1) } else { unsetenv(k) } }
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    @discardableResult func g(_ a: [String]) async throws -> String { try await Shell.check("git", a, cwd: dir, env: env) }
    func write(_ f: String, _ c: String) throws { try c.write(to: dir.appendingPathComponent(f), atomically: true, encoding: .utf8) }
    func commit(_ f: String, _ c: String, _ m: String) async throws { try write(f, c); try await g(["add", "-A"]); try await g(["commit", "-q", "-m", m]) }

    /// Everything a user could notice: HEAD, index tree, staged and unstaged diffs, untracked files, current branch, all refs.
    func fingerprint() async throws -> String {
        [try await g(["rev-parse", "HEAD"]), try await g(["write-tree"]), try await g(["diff", "--cached"]), try await g(["diff"]),
         try await g(["ls-files", "--others", "--exclude-standard"]), try await g(["branch", "--show-current"]),
         try await g(["for-each-ref", "--format=%(refname) %(objectname)", "refs/heads", "refs/tags"])].joined(separator: "\u{1}")
    }

    /// A seeded random mix of staged edits, unstaged edits and an untracked file. `stageSomething` guarantees a staged change.
    func dirty(seed: UInt64, stageSomething: Bool = false, avoid: Set<String> = [], unstagedOnly: Bool = false) async throws {
        var rng = UndoSplitMix(seed)
        var staged = false
        for i in 1...4 where !avoid.contains("f\(i).txt") {
            var pick = rng.next() % 4
            if unstagedOnly && pick != 0 { pick = 2 }
            switch pick {
            case 0: break
            case 1: try write("f\(i).txt", "staged \(seed)\n"); try await g(["add", "f\(i).txt"]); staged = true
            case 2: try write("f\(i).txt", "unstaged \(seed)\n")
            default: try write("f\(i).txt", "both \(seed)\n"); try await g(["add", "f\(i).txt"]); try write("f\(i).txt", "both \(seed) more\n"); staged = true
            }
        }
        if rng.next() % 2 == 0 { try write("untracked-\(seed).txt", "u\n") }
        if stageSomething && !staged { try write("new-\(seed).txt", "n\n"); try await g(["add", "new-\(seed).txt"]) }
    }

    /// Runs `op` under `undoable` from several random states and checks that undo restores the exact fingerprint.
    func assertUndoRestores(_ name: String, seeds: Range<UInt64> = 1..<6, stage: Bool = false, avoid: Set<String> = [], unstagedOnly: Bool = false,
                            _ op: @escaping (GitRepository) async throws -> Void, line: UInt = #line) async throws {
        for seed in seeds {
            try await g(["reset", "-q", "--hard", "main"]); try await g(["clean", "-qfd"])
            try await dirty(seed: seed, stageSomething: stage, avoid: avoid, unstagedOnly: unstagedOnly)
            let before = try await fingerprint()
            let (_, snap) = try await repo.undoable(name, op)
            let during = try await fingerprint()
            XCTAssertNotEqual(before, during, "\(name) seed \(seed) changed nothing", line: line)
            try await repo.restore(snap)
            let after = try await fingerprint()
            XCTAssertEqual(before, after, "\(name) seed \(seed): undo did not restore the original state", line: line)
            if before != after { return }
        }
    }

    func testCommitUndo() async throws {
        try await assertUndoRestores("commit", stage: true) { try await $0.commit("undo me") }
    }

    func testAmendUndo() async throws {
        try await assertUndoRestores("amend") { try await $0.commit("amended message", amend: true) }
    }

    func testResetUndoForEveryMode() async throws {
        try await assertUndoRestores("reset-soft") { try await $0.git(["reset", "--soft", "HEAD~2"]) }
        try await assertUndoRestores("reset-mixed") { try await $0.reset("HEAD~1") }
        try await assertUndoRestores("reset-hard") { try await $0.reset("HEAD~2", hard: true) }
        // --keep refuses when local changes touch the files it would move; only states where it succeeds are checked.
        try await assertUndoRestores("reset-keep", avoid: ["f3.txt", "f4.txt"]) { try await $0.git(["reset", "--keep", "HEAD~2"]) }
    }

    func testCherryPickUndo() async throws {
        let side = try await g(["rev-parse", "side"]).trimmingCharacters(in: .whitespacesAndNewlines)
        // git refuses to cherry-pick or revert over a dirty index, so these start from unstaged edits and untracked files only.
        try await assertUndoRestores("cherry-pick", unstagedOnly: true) { try await $0.cherryPick(side) }
    }

    func testRevertUndo() async throws {
        // Reverting c4 touches f4.txt, so the dirty state leaves f4 alone (git refuses to revert over local edits to it).
        try await assertUndoRestores("revert", avoid: ["f4.txt"], unstagedOnly: true) { try await $0.revert("HEAD") }
    }

    func testBranchDeleteUndo() async throws {
        for seed in UInt64(1)..<4 {
            try await g(["reset", "-q", "--hard", "main"]); try await g(["clean", "-qfd"])
            try await dirty(seed: seed)
            let before = try await fingerprint()
            let backup = try await repo.deleteBranchKeepingBackup("side", force: true)
            let during = try await fingerprint()
            XCTAssertNotEqual(before, during)
            try await repo.restoreBranch("side", from: backup)
            let after = try await fingerprint()
            XCTAssertEqual(before, after, "seed \(seed)")
        }
    }

    func testRestoreBranchRefusesWhenTheNameIsTakenAgain() async throws {
        let backup = try await repo.deleteBranchKeepingBackup("side", force: true)
        try await g(["branch", "side", "main"])
        do { try await repo.restoreBranch("side", from: backup); XCTFail("expected refusal") } catch {}
        let tip = try await g(["rev-parse", "side"]); let main = try await g(["rev-parse", "main"])
        XCTAssertEqual(tip, main, "the new branch is left alone")
    }

    func testFailedOperationLeavesNoSnapshotBehind() async throws {
        let before = try await repo.listBackups().count
        do { _ = try await repo.undoable("fail") { try await $0.cherryPick("does-not-exist") }; XCTFail("expected failure") } catch {}
        let after = try await repo.listBackups().count
        XCTAssertEqual(before, after)
    }
}

/// Small deterministic RNG so the property tests are reproducible.
struct UndoSplitMix {
    var state: UInt64
    init(_ seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
