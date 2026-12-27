import Foundation

/// Catalog row names (`design/GIT-OPERATIONS.md`, the Operation column) the actions trace to.
enum Row {
    static let stage = "Stage and unstage file"
    static let discard = "Discard changes (file, hunk, all)"
    static let commit = "Commit (template, co-authors, signoff, sign, empty)"
    static let branchCreate = "Create from commit, tag or remote"
    static let branchRename = "Rename"
    static let branchDelete = "Delete local"
    static let remoteDelete = "Delete remote branch or tag"
    static let switchBranch = "Switch, carrying, stashing or discarding changes"
    static let merge = "Merge: fast-forward, merge commit, squash"
    static let rebase = "Rebase onto a branch (autostash)"
    static let restack = "Rebase --onto (restack a branch stack)"
    static let cleanup = "Clean up merged branches: detect (PR, then git), safe vs needs a look, 30-day log and restore"
    static let cherryPick = "Cherry-pick: one, range, -x, no-commit, merge parent"
    static let revert = "Revert: one, range, merge parent, no-commit"
    static let reset = "Reset: soft, mixed, hard, keep"
    static let reflog = "Restore a lost commit or branch from the reflog"
    static let scrub = "Remove a file or secret from all history"
    static let rerere = "Reuse recorded conflict resolutions (rerere)"
    static let fetch = "Fetch (all, prune, tags)"
    static let pull = "Pull: fast-forward only, rebase, merge"
    static let push = "Push, set upstream, push tags"
    static let forceLease = "Force push with lease (and force-if-includes)"
    static let log = "History graph, filter, search; filters remembered per repository"
    static let diff = "Diff: working, staged, commit, branches, word-level"
    static let rangeDiff = "Range-diff (compare before and after a rebase)"
    static let tagCreate = "Create: lightweight, annotated, signed"
    static let tagPushDelete = "Push, delete, move"
    static let stash = "Stash"
    static let initRepo = "Init, with main branch"
}

/// Every action an agent can invoke. UI buttons and ⌘K call the same Core functions; the ids here are the MCP tool names.
public enum Actions {
    public static var all: [Action] { inspect + working + branches + history + remotes + stashes + extras + more + tags + providers + security + ci + update + setup }

    // MARK: Read
    static let inspect: [Action] = [
        Action("list_recent_repos", "List recent repositories", "List recently used git repositories with branch and dirty state.", tier: .read, repo: false,
               trace: .spec("SPEC §3.1")) { _ in
            var out: [String] = []
            let counts = RepoCounterCache.load()
            for r in RepoStore.shared.all().prefix(15) {
                if let s = await RepoStore.shared.summary(r) {
                    let c = counts[r.path].map { " prs:\($0.openPRs) issues:\($0.openIssues) review_requested:\($0.awaitingReview) ci_failing:\($0.ciFailing)" } ?? ""
                    let dates = await RepoActivity.commitDates(s.repo) + (counts[r.path]?.events ?? [])
                    let activity = " activity_30d:" + RepoActivity.buckets(dates).map(String.init).joined(separator: ",")
                    out.append("\(r.path)  [\(s.branch)] dirty:\(s.dirty) ↑\(s.ahead) ↓\(s.behind)" + c + activity)
                }
            }
            return out.isEmpty ? "No repos known. Open one in Committo first." : out.joined(separator: "\n")
        },
        Action("repo_status", "Repository status", "Branch, upstream sync and changed files.", tier: .read, trace: .spec("SPEC §3.2")) { a in
            let s = try await a.repo().status()
            return "branch \(s.branch)" + (s.upstream.map { " → \($0) (↑\(s.ahead) ↓\(s.behind))" } ?? "") + "\n" + s.changes.map { "\($0.staged ? "S" : "W") \($0.kind.rawValue) \($0.path)" }.joined(separator: "\n")
        },
        Action("repo_log", "Commit log", "Recent commits.", tier: .read,
               params: [.integer("limit", "Max commits (default 20)", range: 1...500), .string("path", "Limit to file", maxLength: 4096)], trace: .catalog(Row.log)) { a in
            try await a.repo().log(limit: a.int("limit") ?? 20, all: false, path: a.string("path")).map { "\($0.shortHash) \($0.author): \($0.subject)" }.joined(separator: "\n")
        },
        Action("repo_diff", "Working-tree diff", "Unified diff of working tree (or staged).", tier: .read, params: [.boolean("staged", "Staged changes only")], trace: .catalog(Row.diff)) { a in
            try await Shell.check("git", ["diff", "--no-color"] + (a.bool("staged") ? ["--cached"] : []), cwd: a.repo().url)
        },
        Action("repo_show", "Show a commit", "Message, file list and patch of one commit.", tier: .read, params: [.string("commit", "Commit hash or ref", required: true, maxLength: 200)], trace: .catalog(Row.diff)) { a in
            try await Shell.check("git", ["show", "--no-color", "--stat", "--patch", try a.ref("commit"), "--"], cwd: a.repo().url)
        },
        Action("repo_branches", "List branches", "Local and remote branches with the upstream of each.", tier: .read, trace: .spec("SPEC §4")) { a in
            try await a.repo().branches().map { ($0.isCurrent ? "* " : "  ") + $0.name + ($0.isRemote ? " (remote)" : "") + ($0.upstream.map { " → \($0)" } ?? "") }.joined(separator: "\n")
        },
        Action("range_diff", "Range-diff", "Compare two versions of a series of commits (before and after a rebase). Ranges look like `main..old-tip`.", tier: .read,
               params: [.string("old", "Old range, e.g. main..feature@{1}", required: true, maxLength: 400), .string("new", "New range, e.g. main..feature", required: true, maxLength: 400)],
               trace: .catalog(Row.rangeDiff)) { a in
            let r = try await a.repo().rangeDiff(old: try a.ref("old"), new: try a.ref("new"))
            return r.summary + "\n" + r.entries.map { e in
                "\(e.kind) \(e.oldHash.map { String($0.prefix(7)) } ?? "-") → \(e.newHash.map { String($0.prefix(7)) } ?? "-") \(e.subject)" + (e.patchDiff.isEmpty ? "" : "\n" + e.patchDiff)
            }.joined(separator: "\n")
        },
        Action("reflog", "Reflog", "Recent HEAD movements, for finding a lost commit.", tier: .read, params: [.integer("limit", "Max entries (default 30)", range: 1...500)], trace: .spec("SPEC §4")) { a in
            try await a.repo().reflog(limit: a.int("limit") ?? 30).map { "\($0.selector) \($0.hash.prefix(7)) \($0.message)" }.joined(separator: "\n")
        },
        Action("worktree_list", "List worktrees", "Worktrees of the repository with their branches.", tier: .read, trace: .spec("SPEC §4")) { a in
            try await a.repo().worktrees().map { "\($0.path)  [\($0.branch ?? "detached")]" + ($0.isLocked ? " locked" : "") }.joined(separator: "\n")
        },
        Action("remote_list", "List remotes", "Configured remotes.", tier: .read, trace: .spec("SPEC §4")) { a in
            Fmt.lines(try await a.repo().remotes(), empty: "No remotes.")
        },
        Action("rerere_status", "Rerere status", "Whether git remembers conflict resolutions, and how many it has recorded.", tier: .read, trace: .spec("SPEC §5")) { a in
            let r = try a.repo()
            return "rerere \(await r.rerereEnabled() ? "on" : "off") for this repository; global \(await Rerere.globalEnabled() ? "on" : "off")"
        },
    ]

    // MARK: Working copy
    static let working: [Action] = [
        Action("stage", "Stage files", "Stage the given paths.", tier: .write, params: [.strings("paths", "Paths relative to the repo root", required: true)], trace: .catalog(Row.stage)) { a in
            let p = a.strings("paths") ?? []; try await a.repo().stage(p); return "Staged \(p.count) path(s)."
        },
        Action("unstage", "Unstage files", "Unstage the given paths.", tier: .write, params: [.strings("paths", "Paths relative to the repo root", required: true)], trace: .catalog(Row.stage)) { a in
            let p = a.strings("paths") ?? []; try await a.repo().unstage(p); return "Unstaged \(p.count) path(s)."
        },
        Action("discard", "Discard changes", "Throw away uncommitted changes in the given paths. Cannot be undone for untracked files.", tier: .destructive,
               params: [.strings("paths", "Paths to reset to HEAD", required: true), .boolean("untracked", "Also delete untracked files among them")], trace: .catalog(Row.discard)) { a in
            let p = a.strings("paths") ?? []; try await a.repo().discard(p, untracked: a.bool("untracked")); return "Discarded changes in \(p.count) path(s)."
        },
        Action("commit_all", "Commit everything", "Stage everything and commit. Refuses when the scan finds high-severity problems.", tier: .write,
               params: [.string("message", "Commit message", required: true)], trace: .catalog(Row.commit)) { a in
            let m = try a.require("message"), r = try a.repo()
            let findings = try await SecurityScanner().scanWorkingTree(r).filter { $0.severity >= .high }
            if !findings.isEmpty { throw ProviderError(message: "Refusing to commit — high-severity findings:\n" + findings.map(finding).joined(separator: "\n")) }
            try await r.stageAll(); try await r.commit(m); return "Committed."
        },
    ]

    static func finding(_ f: Finding) -> String { "[\(f.severity.label)] \(f.title) — \(f.file):\(f.line) — \(f.advice)" }

    // MARK: Branches
    static let branches: [Action] = [
        Action("create_branch", "Create branch", "Create and switch to a new branch.", tier: .write,
               params: [.string("name", "Branch name", required: true, maxLength: 200), .string("from", "Start point (default HEAD)", maxLength: 200)], trace: .catalog(Row.branchCreate)) { a in
            let n = try a.ref("name"); try await a.repo().createBranch(n, from: try a.optionalRef("from")); return "Switched to \(n)"
        },
        Action("branch_rename", "Rename branch", "Rename a local branch.", tier: .write,
               params: [.string("name", "Current name", required: true, maxLength: 200), .string("to", "New name", required: true, maxLength: 200)], trace: .catalog(Row.branchRename)) { a in
            try await a.repo().renameBranch(try a.ref("name"), to: try a.ref("to")); return "Renamed."
        },
        Action("switch_branch", "Switch branch", "Switch to a branch. Refuses when uncommitted changes would be lost.", tier: .write,
               params: [.string("name", "Branch", required: true, maxLength: 200)], trace: .catalog(Row.switchBranch)) { a in
            let n = try a.ref("name"); try await a.repo().checkout(n); return "Switched to \(n)"
        },
        Action("branch_delete", "Delete local branch", "Delete a local branch. A backup ref keeps its commits for 30 days.", tier: .destructive,
               params: [.string("name", "Branch", required: true, maxLength: 200), .boolean("force", "Delete even if not merged")], trace: .catalog(Row.branchDelete)) { a in
            let backup = try await a.repo().deleteBranchKeepingBackup(try a.ref("name"), force: a.bool("force")); return "Deleted. Backup: \(backup)"
        },
        Action("branch_cleanup_plan", "Plan branch clean-up", "Find local branches whose work is merged (pull request, then git) and say which are safe to delete and which need a look. Changes nothing.", tier: .read,
               trace: .catalog(Row.cleanup)) { a in
            let r = try a.repo()
            let plan = try await cleanupPlan(r)
            func line(_ i: CleanupItem) -> String { "\(i.name) @\(i.tip.prefix(7)) — \(i.evidence.first?.label ?? "merged")" + (i.reasons.isEmpty ? "" : " — " + i.reasons.joined(separator: "; ")) }
            var out = ["default branch: \(plan.defaultBranch)"]
            out += ["safe (\(plan.safe.count)):"] + plan.safe.map { "  " + line($0) }
            out += ["needs a look (\(plan.needsLook.count)):"] + plan.needsLook.map { "  " + line($0) }
            out += ["waiting (\(plan.waiting.count)):"] + plan.waiting.map { "  " + line($0) }
            return out.joined(separator: "\n")
        },
        Action("branch_cleanup_apply", "Apply branch clean-up", "Delete merged branches by name. Safe ones go; a branch that needs a look is only deleted when also listed in `explicit`. Each deletion keeps a backup ref and a 30-day log entry.", tier: .destructive,
               params: [.strings("names", "Branches to delete", required: true), .strings("explicit", "Needs-a-look branches the user agreed to delete"), .boolean("delete_remote", "Also delete the remote branches")],
               trace: .catalog(Row.cleanup)) { a in
            let r = try a.repo()
            let plan = try await cleanupPlan(r)
            let res = try await r.applyBranchCleanup(plan: plan, names: a.strings("names") ?? [], deleteRemote: a.bool("delete_remote"), explicit: Set(a.strings("explicit") ?? []))
            var out = ["deleted: " + (res.deleted.map(\.name).joined(separator: ", ").nonEmpty ?? "none")]
            out += res.skipped.map { "skipped \($0.name): \($0.reason)" } + res.warnings.map { "warning: \($0)" }
            if let s = res.switchedTo { out.append("switched to \(s)") }
            return out.joined(separator: "\n")
        },
        Action("branch_cleanup_log", "Deleted-branch log", "Branches removed by clean-up in the last 30 days, restorable.", tier: .read, trace: .catalog(Row.cleanup)) { a in
            Fmt.lines(await (try a.repo()).deletedBranches().map { "\($0.name) @\($0.tip.prefix(7)) deleted \($0.deletedAt)" }, empty: "Nothing deleted recently.")
        },
        Action("restack_plan", "Plan a restack", "Show how a branch (and branches stacked on it) would move onto a new base. Changes nothing.", tier: .read,
               params: [.string("branch", "Branch to move", required: true, maxLength: 200), .string("onto", "New base", required: true, maxLength: 200), .string("old_base", "Commit it was built on (default: stack parent)", maxLength: 200)],
               trace: .catalog(Row.restack)) { a in
            let plan = try await a.repo().restackPlan(branch: try a.ref("branch"), onto: try a.ref("onto"), oldBase: try a.optionalRef("old_base"))
            return plan.isEmpty ? "Nothing to move." : "\(plan.steps.count) branch(es), \(plan.totalCommits) commit(s)\n" + plan.steps.map { "\($0.branch): \($0.commits) commit(s) \($0.oldBase.prefix(7)) → \($0.newBase)" }.joined(separator: "\n")
        },
        Action("stack_restack", "Restack branches", "Rebase a branch and the branches stacked on it onto a new base. Backups are kept; pushed branches are updated with a lease.", tier: .destructive,
               params: [.string("branch", "Branch to move", required: true, maxLength: 200), .string("onto", "New base", required: true, maxLength: 200), .string("old_base", "Commit it was built on", maxLength: 200), .boolean("push", "Push the moved branches with a lease")],
               trace: .catalog(Row.restack)) { a in
            let r = try a.repo()
            let plan = try await r.restackPlan(branch: try a.ref("branch"), onto: try a.ref("onto"), oldBase: try a.optionalRef("old_base"))
            switch try await r.restack(plan, push: a.bool("push")) {
            case .completed(let rs): return "Restacked \(rs.count) branch(es):\n" + rs.map { "\($0.branch) → \($0.newTip.prefix(7)) (backup \($0.backupRef))" + ($0.pushed ? " pushed" : "") + ($0.pushError.map { " push failed: \($0)" } ?? "") }.joined(separator: "\n")
            case .stopped(let b, _, let done, let remaining): return "Stopped on a conflict in \(b). Resolve it in Committo, then continue. Done: \(done.count); remaining: \(remaining.joined(separator: ", "))"
            }
        },
    ]

    static func cleanupPlan(_ r: GitRepository) async throws -> BranchCleanupPlan {
        var merged: [MergedPR] = [], open: [OpenPRRef] = []
        if let (p, slug) = await RemoteContext.resolve(r) {
            if let prs = try? await p.pullRequests(repo: slug, state: "closed") {
                merged = prs.filter { $0.state == "merged" }.map { MergedPR(number: $0.number, headRef: $0.headRef, headSHA: $0.headSHA, baseRef: $0.baseRef, mergedAt: $0.updatedAt) }
            }
            if let prs = try? await p.pullRequests(repo: slug, state: "open") { open = prs.map { OpenPRRef(number: $0.number, headRef: $0.headRef, baseRef: $0.baseRef) } }
        }
        return try await r.branchCleanupPlan(mergedPRs: merged, openPRs: open)
    }

    // MARK: History
    static let history: [Action] = [
        Action("merge", "Merge a branch", "Merge a branch into the current one (merge commit, or fast-forward when possible).", tier: .write, params: [.string("ref", "Branch or ref to merge", required: true, maxLength: 200)], trace: .catalog(Row.merge)) { a in
            try await a.repo().merge(try a.ref("ref")); return "Merged."
        },
        Action("rebase", "Rebase onto a branch", "Rebase the current branch onto another (autostash). Rewrites history.", tier: .destructive, params: [.string("onto", "Branch or ref", required: true, maxLength: 200)], trace: .catalog(Row.rebase)) { a in
            try await a.repo().rebase(onto: try a.ref("onto")); return "Rebased."
        },
        Action("cherry_pick", "Cherry-pick", "Apply one commit on top of the current branch.", tier: .write, params: [.string("commit", "Commit hash", required: true, maxLength: 200)], trace: .catalog(Row.cherryPick)) { a in
            try await a.repo().cherryPick(try a.ref("commit")); return "Cherry-picked."
        },
        Action("revert", "Revert a commit", "Add a commit that undoes another.", tier: .write, params: [.string("commit", "Commit hash", required: true, maxLength: 200)], trace: .catalog(Row.revert)) { a in
            try await a.repo().revert(try a.ref("commit")); return "Reverted."
        },
        Action("reset_preview", "Preview a reset", "Say which commits leave the branch and how many changes a reset would lose. Changes nothing.", tier: .read,
               params: [.string("target", "Commit or ref", required: true, maxLength: 200), .string("mode", "Reset mode", required: true, choices: ResetMode.allCases.map(\.rawValue))], trace: .catalog(Row.reset)) { a in
            let p = try await a.repo().resetPreview(to: try a.ref("target"), mode: ResetMode(rawValue: try a.require("mode")) ?? .mixed)
            return "\(p.buttonTitle)\nleaving (\(p.leaving.count)): \(Fmt.refs(p.leaving))\ngaining: \(p.gaining.count); changes lost: \(p.changesLost); already pushed: \(p.publishedLeaving)"
        },
        Action("reset", "Reset", "Move the branch to another commit. A snapshot and backup ref are saved first; hard reset discards uncommitted changes.", tier: .destructive,
               params: [.string("target", "Commit or ref", required: true, maxLength: 200), .string("mode", "Reset mode", required: true, choices: ResetMode.allCases.map(\.rawValue))], trace: .catalog(Row.reset)) { a in
            let s = try await a.repo().resetSafely(to: try a.ref("target"), mode: ResetMode(rawValue: try a.require("mode")) ?? .mixed)
            return "Reset. Backup: \(s.headBackup)"
        },
        Action("history_scrub_preview", "Preview a history scrub", "List the commits, branches and tags that touch the given paths and what a scrub would rewrite. Changes nothing.", tier: .read,
               params: [.strings("paths", "Paths to remove from all history", required: true)], trace: .catalog(Row.scrub)) { a in
            let p = try await a.repo().scrubPreview(paths: a.strings("paths") ?? [])
            if p.nothingToDo { return "No commits touch those paths." }
            return "\(p.commits.count) commit(s) on \(p.localBranches.count) branch(es) and \(p.tags.count) tag(s); remote branches holding them: \(p.remoteBranches.count)\n" + p.warnings.map { "warning: \($0)" }.joined(separator: "\n")
        },
        Action("history_scrub", "Scrub history", "Remove files from every commit on every branch and tag. A bundle backup is written first. Remotes keep the old history until force-pushed.", tier: .destructive,
               params: [.strings("paths", "Paths to remove from all history", required: true), .boolean("keep_local_copy", "Keep the file in the working tree, untracked")], trace: .catalog(Row.scrub)) { a in
            let r = try await a.repo().scrubHistory(paths: a.strings("paths") ?? [], keepLocalCopy: a.bool("keep_local_copy"))
            return "Rewrote \(r.commitsRewritten) commit(s) on \(r.refsRewritten.count) ref(s). Backup bundle: \(r.bundle)\nRestore: \(r.restoreCommand)\n" + r.guidance.joined(separator: "\n")
        },
        Action("rerere_set", "Set rerere", "Turn recorded conflict resolutions on or off for this repository.", tier: .write, params: [.boolean("enabled", "On or off")], trace: .catalog(Row.rerere)) { a in
            try await a.repo().setRerere(a.bool("enabled")); return "rerere \(a.bool("enabled") ? "on" : "off")."
        },
    ]

    // MARK: Remotes
    static let remotes: [Action] = [
        Action("fetch", "Fetch", "Fetch all remotes (and prune).", tier: .read, trace: .catalog(Row.fetch)) { a in try await a.repo().fetch(); return "Fetched." },
        Action("pull", "Pull", "Pull the current branch.", tier: .write,
               params: [.string("strategy", "How to combine (default: fast-forward only)", choices: ["ff-only", "merge", "rebase"])], trace: .catalog(Row.pull)) { a in
            let s: PullStrategy = a.string("strategy") == "rebase" ? .rebase : a.string("strategy") == "merge" ? .merge : .fastForwardOnly
            try await a.repo().pull(strategy: s); return "Pulled."
        },
        Action("push", "Push", "Push a branch (never forced).", tier: .write,
               params: [.string("remote", "Remote (default origin)", maxLength: 200), .string("branch", "Branch (default current)", maxLength: 200), .boolean("set_upstream", "Set the upstream"), .boolean("tags", "Also push tags")],
               trace: .catalog(Row.push)) { a in
            _ = try await a.repo().push(remote: try a.optionalRef("remote") ?? "origin", branch: try a.optionalRef("branch"), setUpstream: a.bool("set_upstream"), tags: a.bool("tags"))
            return "Pushed."
        },
        Action("force_push_preview", "Preview a force push", "List the remote commits a lease push would overwrite. Changes nothing.", tier: .read,
               params: [.string("remote", "Remote (default origin)", maxLength: 200), .string("branch", "Branch (default current)", maxLength: 200)], trace: .catalog(Row.forceLease)) { a in
            let p = try await a.repo().forcePushPlan(remote: try a.optionalRef("remote") ?? "origin", branch: try a.optionalRef("branch"))
            return "\(p.branch): adds \(p.adds) commit(s), overwrites \(p.overwrites.count) on \(p.remote)\n" + Fmt.refs(p.overwrites)
        },
        Action("push_force_lease", "Force push with lease", "Replace the remote branch, refusing if it moved since the last fetch. The old remote tip is kept as a local backup.", tier: .destructive,
               params: [.string("remote", "Remote (default origin)", maxLength: 200), .string("branch", "Branch (default current)", maxLength: 200)], trace: .catalog(Row.forceLease)) { a in
            let r = try a.repo()
            try await r.forcePush(try await r.forcePushPlan(remote: try a.optionalRef("remote") ?? "origin", branch: try a.optionalRef("branch")), mode: .lease)
            return "Force-pushed with lease."
        },
        Action("remote_branch_delete", "Delete remote branch", "Delete a branch on the remote (e.g. `origin/feature`).", tier: .destructive,
               params: [.string("remote_branch", "remote/branch", required: true, maxLength: 300)], trace: .catalog(Row.remoteDelete)) { a in
            try await a.repo().deleteRemoteBranch(try a.ref("remote_branch")); return "Deleted."
        },
    ]

    // MARK: Stash
    static let stashes: [Action] = [
        Action("stash_list", "List stashes", "Stashes with their messages.", tier: .read, trace: .catalog(Row.stash)) { a in
            Fmt.lines(try await a.repo().stashes().map { "\($0.ref) \($0.hash.prefix(7)) \($0.message)" }, empty: "No stashes.")
        },
        Action("stash_push", "Stash changes", "Stash uncommitted changes (including untracked files).", tier: .write, params: [.string("message", "Message", maxLength: 500)], trace: .catalog(Row.stash)) { a in
            try await a.repo().stashPush(message: a.string("message")); return "Stashed."
        },
        Action("stash_pop", "Pop a stash", "Apply a stash and drop it.", tier: .write, params: [.string("hash", "Stash commit hash from stash_list", required: true, maxLength: 80)], trace: .catalog(Row.stash)) { a in
            switch try await a.repo().stashPop(try a.ref("hash")) { case .clean: return "Applied."; case .conflicts(let f): return "Applied with conflicts in: \(f.joined(separator: ", "))" }
        },
        Action("stash_drop", "Drop a stash", "Delete a stash.", tier: .destructive, params: [.string("hash", "Stash commit hash from stash_list", required: true, maxLength: 80)], trace: .catalog(Row.stash)) { a in
            try await a.repo().stashDrop(try a.ref("hash")); return "Dropped."
        },
    ]

    // MARK: Tags
    static let tags: [Action] = [
        Action("tag_list", "List tags", "Tags with their commits.", tier: .read, trace: .spec("SPEC §7.8")) { a in
            Fmt.lines(try await a.repo().tags().map { "\($0.name) \($0.hash.prefix(7))" }, empty: "No tags.")
        },
        Action("tag_create", "Create a tag", "Create a lightweight or annotated tag.", tier: .write,
               params: [.string("name", "Tag name", required: true, maxLength: 200), .string("at", "Commit (default HEAD)", maxLength: 200), .string("message", "Message (makes it annotated)", maxLength: 2000)], trace: .catalog(Row.tagCreate)) { a in
            try await a.repo().createTag(try a.ref("name"), at: try a.optionalRef("at") ?? "HEAD", message: a.string("message")); return "Tagged."
        },
        Action("tag_delete", "Delete a tag", "Delete a local tag.", tier: .destructive, params: [.string("name", "Tag name", required: true, maxLength: 200)], trace: .catalog(Row.tagPushDelete)) { a in
            try await a.repo().deleteTag(try a.ref("name")); return "Deleted."
        },
        Action("tag_push", "Push a tag", "Publish a tag to a remote. Others may pick it up at once.", tier: .destructive,
               params: [.string("name", "Tag name", required: true, maxLength: 200), .string("remote", "Remote (default origin)", maxLength: 200)], trace: .catalog(Row.tagPushDelete)) { a in
            try await a.repo().pushTag(try a.ref("name"), remote: try a.optionalRef("remote") ?? "origin"); return "Pushed."
        },
        Action("release_list", "Tag and release timeline", "Tags newest first with signed state, commits since the previous tag, and each provider release with download counts.", tier: .read,
               params: [.integer("limit", "Max tags (default 20)", range: 1...100)], trace: .spec("SPEC §7.8")) { a in
            let r = try a.repo()
            var published: [ReleaseInfo] = []
            if let (p, slug) = await RemoteContext.releases(r) { published = try await p.releases(repo: slug) }
            return Fmt.lines(try await r.tagTimeline(limit: a.int("limit") ?? 20).map { t in
                let rel = published.first { $0.tag == t.name }
                return "\(t.name) \(t.commit.prefix(7))\(t.isSigned ? " signed" : t.isAnnotated ? " annotated" : "") · \(t.commitsSincePrevious) commit(s)\(t.previous.map { " since \($0)" } ?? "")"
                    + (rel.map { " · \($0.isDraft ? "draft release" : "released")" + ($0.downloads.map { ", \($0) download(s)" } ?? "") } ?? " · no release")
            }, empty: "No tags.")
        },
        Action("release_draft", "Draft a release", "Suggested version bump (from conventional commits and pull request labels), grouped notes and pre-publish checks. Changes nothing.", tier: .read,
               params: [.string("target", "Commit to release (default HEAD)", maxLength: 200), .string("bump", "Override the suggested bump", choices: VersionBump.allCases.map(\.rawValue))],
               trace: .spec("SPEC §7.8")) { a in
            let r = try a.repo(), provider = await RemoteContext.releases(r)
            let d = try await r.releaseDraft(target: try a.optionalRef("target") ?? "HEAD", bump: a.string("bump").flatMap(VersionBump.init(rawValue:)), provider: provider)
            let checks = await r.releaseChecks(d, provider: provider)
            return "version \(d.version) (\(d.bump.rawValue)\(d.previousTag.map { " after \($0)" } ?? ", first release")), \(d.changes.count) change(s)\n"
                + checks.map { "\($0.state == .passed ? "ok" : $0.state == .failed ? "FAILED" : "unknown") \($0.title): \($0.detail)" }.joined(separator: "\n") + "\n\n" + d.notes
        },
        Action("release_publish", "Publish a release", "Tag the commit (signed when a key is set up), push the tag and publish the release on GitHub or GitLab. Public at once unless draft.", tier: .destructive,
               params: [.string("tag", "Tag to create, e.g. v1.2.0", required: true, maxLength: 200), .string("target", "Commit (default HEAD)", maxLength: 200),
                        .string("notes", "Release notes (default: generated)"), .string("name", "Release title (default: the tag)", maxLength: 300),
                        .boolean("draft", "Keep as a draft (GitHub)"), .boolean("prerelease", "Mark as pre-release")], trace: .spec("SPEC §7.8")) { a in
            let r = try a.repo(), tag = try a.ref("tag"), target = try a.optionalRef("target") ?? "HEAD"
            guard let (p, slug) = await RemoteContext.releases(r) else { throw ProviderError(message: "Releases need a connected GitHub or GitLab account for this repository's remote.") }
            var notes = a.string("notes") ?? ""
            if notes.isEmpty { notes = try await r.releaseDraft(target: target, provider: (p, slug)).notes }
            let done = try await r.publishRelease(NewRelease(tag: tag, name: a.string("name")?.nonEmpty ?? tag, notes: notes, draft: a.bool("draft"), prerelease: a.bool("prerelease")),
                                                  target: target, provider: p, slug: slug)
            return "Published \(tag)\(done.signed ? " (signed tag)" : " (unsigned tag: no signing key)"): \(done.release.url)"
        },
    ]
}

extension String { var nonEmpty: String? { isEmpty ? nil : self } }
