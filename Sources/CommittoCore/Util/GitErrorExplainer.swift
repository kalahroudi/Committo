import Foundation

/// Turns raw git failures into one plain sentence plus what to do next. The raw text stays available
/// as `details` for "Copy details".
public struct ExplainedError: Sendable, Equatable {
    public let title: String
    public let suggestion: String?
    public let details: String
}

public enum GitErrorExplainer {
    /// Ordered: the first rule whose needle appears in the message wins.
    static let rules: [(needles: [String], title: String, suggestion: String?)] = [
        (["Could not resolve host", "Network is unreachable", "Operation timed out", "Connection timed out", "unable to access"],
         "Can't reach the remote", "Check your network or VPN, then try again."),
        (["Authentication failed", "Permission denied (publickey)", "could not read Username", "error: 403", "returned error: 403", "HTTP 403", "Repository not found"],
         "The remote refused your credentials", "Check the account in Settings → Accounts, or your SSH key."),
        // Before "[rejected]": a refused lease is reported as "[rejected] … (stale info)".
        (["stale info", "--force-with-lease"],
         "The remote branch moved since you last fetched", "Fetch, look at what changed, then push again."),
        (["[rejected]", "non-fast-forward", "fetch first", "Updates were rejected"],
         "The remote has commits you don't have", "Pull first, then push again."),
        (["Not possible to fast-forward", "Diverging branches", "have diverged"],
         "Your branch and the remote have both moved on", "Pull with rebase, or merge the remote branch."),
        (["would be overwritten by", "Please commit your changes or stash them"],
         "Your uncommitted changes are in the way", "Commit or stash them first (stashing is safe and undoable)."),
        (["CONFLICT", "Merge conflict", "could not apply", "after resolving the conflicts"],
         "Stopped on a conflict", "Resolve the conflicted files in Changes, then Continue."),
        (["index.lock"],
         "Another git process is using this repository", "Wait for it to finish. If nothing else is running, remove .git/index.lock."),
        (["no upstream", "has no upstream branch"],
         "This branch isn't on the remote yet", "Push it once to publish it."),
        (["not fully merged"],
         "That branch has commits that aren't merged anywhere", "Merge it first, or delete it anyway (you can restore it from Time Machine)."),
        (["nothing to commit"],
         "Nothing to commit", "Stage some changes first."),
        (["Please tell me who you are", "empty ident"],
         "Git doesn't know your name and email yet", "Set them in Settings → Signing, or run git config --global user.name / user.email."),
        (["gpg failed", "error: Load key", "failed to sign"],
         "Signing the commit failed", "Check Settings → Signing, or turn signing off for this repository."),
        (["is not a git repository", "not a git repository"],
         "This folder isn't a git repository", "Use Add Project to set it up."),
    ]

    public static func explain(_ error: Error) -> ExplainedError {
        let raw = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        return explain(message: raw)
    }

    public static func explain(message raw: String) -> ExplainedError {
        for r in rules where r.needles.contains(where: { raw.localizedCaseInsensitiveContains($0) }) {
            return ExplainedError(title: r.title, suggestion: r.suggestion, details: raw)
        }
        // Fall back to git's own last meaningful line, without the "`git …` failed (1):" prefix.
        var body = raw
        if let r = raw.range(of: "): ") { body = String(raw[r.upperBound...]) }
        let line = body.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty && !$0.hasPrefix("hint:") } ?? body
        let cleaned = line.replacingOccurrences(of: "fatal: ", with: "").replacingOccurrences(of: "error: ", with: "")
        return ExplainedError(title: cleaned.isEmpty ? "Something went wrong" : cleaned.prefix(1).uppercased() + cleaned.dropFirst(),
                              suggestion: nil, details: raw)
    }
}

/// Parses git's `--progress` lines ("Receiving objects:  45% (450/1000), 1.2 MiB | 3 MiB/s").
public enum GitProgress {
    /// Phases weighted into one 0…1 bar for clone/fetch.
    static let weights: [(String, Double, Double)] = [
        ("Counting objects", 0.00, 0.05), ("Compressing objects", 0.05, 0.10),
        ("Receiving objects", 0.10, 0.80), ("Resolving deltas", 0.80, 0.95), ("Updating files", 0.95, 1.0),
    ]
    public static func parse(_ line: String) -> (phase: String, fraction: Double)? {
        let l = line.replacingOccurrences(of: "remote: ", with: "")
        guard let colon = l.range(of: ":"), let pct = l.range(of: "%") , colon.upperBound <= pct.lowerBound else { return nil }
        let phase = l[..<colon.lowerBound].trimmingCharacters(in: .whitespaces)
        let num = l[colon.upperBound..<pct.lowerBound].trimmingCharacters(in: .whitespaces)
        guard let p = Double(num), let w = weights.first(where: { $0.0 == phase }) else { return nil }
        return (phase, w.1 + (w.2 - w.1) * min(max(p / 100, 0), 1))
    }
}
