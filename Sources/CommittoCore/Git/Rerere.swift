import Foundation

// rerere ("reuse recorded resolution"): git remembers how you resolved a conflict and replays it next time.

public struct RerereStats: Sendable, Equatable {
    /// Conflicts git has a recorded resolution for.
    public let resolved: Int
    /// Conflicts seen but not yet resolved (no resolution to replay).
    public let pending: Int
    public init(resolved: Int, pending: Int) { self.resolved = resolved; self.pending = pending }
}

public enum Rerere {
    /// The user-level setting (`git config --global rerere.enabled`).
    public static func globalEnabled() async -> Bool {
        let r = try? await Shell.run("git", ["config", "--global", "--type=bool", "--get", "rerere.enabled"])
        return r?.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "true"
    }

    public static func setGlobal(_ on: Bool) async throws {
        _ = try await Shell.check("git", ["config", "--global", "rerere.enabled", on ? "true" : "false"])
        if on { _ = try? await Shell.run("git", ["config", "--global", "rerere.autoupdate", "false"]) }
    }

    /// The plain-words note shown beside the toggle.
    public static let note = "With rerere on, git records how you resolve each conflict and applies the same resolution when that conflict comes back, for example when you rebase the same branch again. It is applied to the files but not staged, so you can review it."
}

extension GitRepository {
    /// Whether rerere is on for this repository (its own setting, else the user-level one; git also treats an existing `rr-cache` as on).
    public func rerereEnabled() async -> Bool {
        if let v = try? await Shell.run("git", ["config", "--type=bool", "--get", "rerere.enabled"], cwd: url), v.ok {
            return v.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "true"
        }
        if let dir = try? await gitPath("rr-cache") { return FileManager.default.fileExists(atPath: dir.path) }
        return false
    }

    /// Sets rerere for this repository only. `nil` removes the repository's own setting so the user-level one applies.
    public func setRerere(_ on: Bool?) async throws {
        if let on { try await git(["config", "--local", "rerere.enabled", on ? "true" : "false"]) }
        else { _ = try? await Shell.run("git", ["config", "--local", "--unset", "rerere.enabled"], cwd: url) }
    }

    public func rerereStats() async -> RerereStats {
        guard let dir = try? await gitPath("rr-cache"),
              let items = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return RerereStats(resolved: 0, pending: 0) }
        var resolved = 0, pending = 0
        for i in items where i.count >= 8 {
            let d = dir.appendingPathComponent(i)
            if FileManager.default.fileExists(atPath: d.appendingPathComponent("postimage").path) { resolved += 1 }
            else if FileManager.default.fileExists(atPath: d.appendingPathComponent("preimage").path) { pending += 1 }
        }
        return RerereStats(resolved: resolved, pending: pending)
    }

    /// Forgets every recorded resolution of this repository (the conflicts will be asked again). Cannot be undone.
    public func clearRerere() async throws {
        let dir = try await gitPath("rr-cache")
        for i in (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [] { try FileManager.default.removeItem(at: dir.appendingPathComponent(i)) }
    }
}
