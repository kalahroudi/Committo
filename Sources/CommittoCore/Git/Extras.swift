import Foundation

// Git notes, mailmap, attributes, partial-clone filter on an existing repository, and exports.

/// The two repository files edited from the Advanced sheet.
public enum RepoTextFile: String, Sendable, CaseIterable, Identifiable {
    case mailmap = ".mailmap", attributes = ".gitattributes"
    public var id: String { rawValue }
}

public struct PathAttribute: Sendable, Equatable {
    public let name: String, value: String
}

extension GitRepository {
    // MARK: Notes

    /// The note on `commit` (refs/notes/commits), or nil.
    public func note(for commit: String) async -> String? {
        guard let r = try? await Shell.run("git", ["notes", "show", commit], cwd: url), r.ok else { return nil }
        return r.stdout.trimmingCharacters(in: .newlines)
    }

    /// Adds or replaces the note; empty text removes it. Commit hashes don't change.
    public func setNote(_ text: String, for commit: String) async throws {
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            try await git(["notes", "remove", "--ignore-missing", commit])
        } else {
            let r = try await Shell.run("git", ["notes", "add", "-f", "-F", "-", commit], cwd: url, stdin: text)
            guard r.ok else { throw ShellError(command: "git notes add", result: r) }
        }
    }

    public func pushNotes(remote: String) async throws { try await git(["push", remote, "refs/notes/commits"]) }

    /// Brings the remote's notes in. Notes written on both sides are concatenated, so none are lost.
    public func fetchNotes(remote: String) async throws {
        let incoming = "refs/notes/committo-incoming/\(remote)"
        try await git(["fetch", "--no-tags", remote, "+refs/notes/commits:\(incoming)"])
        try await git(["notes", "merge", "-s", "cat_sort_uniq", incoming])
    }

    // MARK: Mailmap and attributes

    public func readRepoFile(_ file: RepoTextFile) -> String {
        (try? String(contentsOf: url.appendingPathComponent(file.rawValue), encoding: .utf8)) ?? ""
    }

    /// Writes the file in the working copy (it shows in Changes, to commit or discard). Empty text on a missing file does nothing.
    public func writeRepoFile(_ file: RepoTextFile, _ text: String) throws {
        let target = url.appendingPathComponent(file.rawValue)
        if text.isEmpty, !FileManager.default.fileExists(atPath: target.path) { return }
        try (text.isEmpty || text.hasSuffix("\n") ? text : text + "\n").write(to: target, atomically: true, encoding: .utf8)
    }

    /// Every attribute git applies to `path`, from all attribute files.
    public func attributes(of path: String) async throws -> [PathAttribute] {
        let f = try await git(["check-attr", "-a", "-z", "--", path]).split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
        return stride(from: 0, to: f.count - 2, by: 3).map { PathAttribute(name: f[$0 + 1], value: f[$0 + 2]) }
    }

    // MARK: Partial clone

    /// The filter later fetches from `remote` use (e.g. "blob:none"), or nil for everything.
    public func partialCloneFilter(remote: String) async -> String? {
        let v = (try? await git(["config", "--get", "remote.\(remote).partialclonefilter"]))?.trimmingCharacters(in: .whitespacesAndNewlines)
        return v?.isEmpty == false ? v : nil
    }

    /// With a filter: later fetches skip those objects and git downloads them when needed. Objects already here stay.
    /// With nil: downloads everything that was left out (`fetch --refetch`), then makes the remote a normal one again.
    public func setPartialCloneFilter(_ filter: String?, remote: String) async throws {
        if let filter {
            let r = try await Shell.run("git", ["fetch", "--filter=\(filter)", remote], cwd: url)
            guard r.ok else { throw ShellError(command: "git fetch --filter", result: r) }
            if r.stderr.contains("filtering not recognized by server") {
                throw EngineError(message: "\(remote) doesn't support partial clone, so nothing changed for future fetches.")
            }
            try await git(["config", "remote.\(remote).promisor", "true"])
            try await git(["config", "remote.\(remote).partialclonefilter", filter])
        } else {
            guard let old = await partialCloneFilter(remote: remote) else { return }
            try await git(["config", "--unset", "remote.\(remote).partialclonefilter"])
            do { try await git(["fetch", "--refetch", remote]) } catch {
                _ = try? await git(["config", "remote.\(remote).partialclonefilter", old])
                throw error
            }
            _ = try? await git(["config", "--unset", "remote.\(remote).promisor"])
            _ = try? await git(["config", "--unset", "extensions.partialclone"])
        }
    }

    // MARK: Export

    /// A ZIP of the files at `ref`, inside a folder named `prefix` (no history, no .git).
    public func exportZip(_ ref: String, to file: URL, prefix: String) async throws {
        try await git(["archive", "--format=zip", "--prefix=\(prefix)/", "-o", file.path, ref, "--"])
    }

    /// A bundle (one file that can be cloned or fetched from) of `branch` with its history, or every branch and tag when nil.
    public func exportBundle(to file: URL, branch: String? = nil) async throws {
        try await git(["bundle", "create", file.path] + (branch.map { ["refs/heads/\($0)"] } ?? ["HEAD", "--branches", "--tags"]))
        try await git(["bundle", "verify", "-q", file.path])
    }
}
