import Foundation

/// M5 gap closure: history tools, notes, patches, bisect, sparse, LFS, submodules, git-flow and clone, as registry actions.
/// Deliberately not here (see `ActionRegistryTests.notExposedYet`): anything that stores a command git or an editor later runs
/// (aliases, signing programs, external diff tools, `bisect run`), and flows that need UI-only state.
extension Actions {
    static let more: [Action] = notes + history2 + patches + bisect + repoTools + flow + cloneActions

    private static func short(_ h: String) -> String { String(h.prefix(7)) }

    // MARK: Notes, mailmap, attributes
    static let notes: [Action] = {
        let row = "Notes (git notes), mailmap, attributes"
        return [
            Action("note_get", "Read a commit note", "The git note attached to a commit, if any.", tier: .read,
                   params: [.string("commit", "Commit", required: true, maxLength: 200)], trace: .catalog(row)) { a in
                try await a.repo().note(for: try a.ref("commit")) ?? "No note."
            },
            Action("note_set", "Set a commit note", "Add or replace the note on a commit; empty text removes it. Commit hashes do not change.", tier: .write,
                   params: [.string("commit", "Commit", required: true, maxLength: 200), .string("text", "Note text; empty removes the note", required: true)], trace: .catalog(row)) { a in
                try await a.repo().setNote(a.string("text") ?? "", for: try a.ref("commit")); return "Note saved."
            },
            Action("repo_text_file_read", "Read .mailmap or .gitattributes", "Contents of the repository's .mailmap or .gitattributes.", tier: .read,
                   params: [.string("file", "Which file", required: true, choices: ["mailmap", "attributes"])], trace: .catalog(row)) { a in
                let f: RepoTextFile = a.string("file") == "mailmap" ? .mailmap : .attributes
                let t = try a.repo().readRepoFile(f); return t.isEmpty ? "(empty or missing)" : t
            },
            Action("repo_text_file_write", "Write .mailmap or .gitattributes", "Replace the working-copy file; it then shows in Changes to commit or discard.", tier: .write,
                   params: [.string("file", "Which file", required: true, choices: ["mailmap", "attributes"]), .string("text", "New contents", required: true, maxLength: 200_000)], trace: .catalog(row)) { a in
                try a.repo().writeRepoFile(a.string("file") == "mailmap" ? .mailmap : .attributes, a.string("text") ?? ""); return "Written."
            },
            Action("path_attributes", "Attributes of a path", "Every git attribute that applies to a path.", tier: .read,
                   params: [.string("path", "Path", required: true, maxLength: 4096)], trace: .catalog(row)) { a in
                Fmt.lines(try await a.repo().attributes(of: try a.require("path")).map { "\($0.name)=\($0.value)" }, empty: "No attributes.")
            },
        ]
    }()

    // MARK: History: search, blame, compare, undo, force, recover
    static let history2: [Action] = [
        Action("log_search", "Search history", "Find commits by content change (-S), diff regex (-G) or message (--grep).", tier: .read,
               params: [.string("kind", "Kind of search", required: true, choices: ["pickaxe", "regex", "message"]), .string("query", "Search text", required: true, maxLength: 500),
                        .integer("limit", "Max commits (default 30)", range: 1...500)], trace: .catalog("Search content (pickaxe -S, -G, grep)")) { a in
            let q = try a.require("query")
            let flag = a.string("kind") == "pickaxe" ? "-S\(q)" : a.string("kind") == "regex" ? "-G\(q)" : "--grep=\(q)"
            let out = try await Shell.check("git", ["log", "--no-color", "-n", "\(a.int("limit") ?? 30)", "--format=%h %an: %s", flag, "--"], cwd: a.repo().url)
            return out.isEmpty ? "No matches." : out
        },
        Action("file_history", "File history", "Commits that changed a file, following renames.", tier: .read,
               params: [.string("path", "Path", required: true, maxLength: 4096), .integer("limit", "Max commits (default 50)", range: 1...2000)], trace: .catalog("Blame and file history")) { a in
            let revs = try await a.repo().fileHistory(try a.require("path"), limit: a.int("limit") ?? 50)
            return Fmt.lines(revs.map { "\($0.commit.hash.prefix(7)) \($0.change.rawValue) \($0.path)\($0.oldPath.map { " (from \($0))" } ?? "") — \($0.commit.subject)" }, empty: "No history.")
        },
        Action("file_blame", "Blame a file", "Who last changed each line of a file.", tier: .read,
               params: [.string("path", "Path", required: true, maxLength: 4096), .string("rev", "Revision (default working tree)", maxLength: 200),
                        .boolean("ignore_whitespace", "Ignore whitespace changes"), .boolean("detect_moves", "Detect moved lines"),
                        .integer("max_lines", "Max lines (default 300)", range: 1...5000)], trace: .catalog("Blame and file history")) { a in
            let b = try await a.repo().blame(try a.require("path"), at: try a.optionalRef("rev"),
                                             options: BlameOptions(ignoreWhitespace: a.bool("ignore_whitespace"), detectMoves: a.bool("detect_moves")), maxLines: a.int("max_lines") ?? 300)
            return b.lines.map { l in let c = b.commit(of: l); return "\(l.line)\t\(c.shortHash) \(c.author)\t\(l.text)" }.joined(separator: "\n") + (b.isTruncated ? "\n… file cut" : "")
        },
        Action("branch_compare", "Compare two branches", "Commits each side lacks and the files that differ, since the fork point or tip to tip.", tier: .read,
               params: [.string("base", "Base ref", required: true, maxLength: 200), .string("head", "Head ref", required: true, maxLength: 200),
                        .string("mode", "fork_point (default) or tips", choices: ["fork_point", "tips"])], trace: .catalog("Compare two branches: commits each lacks, files since the fork point or tip to tip")) { a in
            let c = try await a.repo().compare(base: try a.ref("base"), head: try a.ref("head"), mode: a.string("mode") == "tips" ? .tips : .sinceForkPoint, limit: 50)
            return "\(c.head) is \(c.aheadCount) ahead, \(c.behindCount) behind \(c.base)\nAhead:\n" + Fmt.commits(c.ahead) + "\nBehind:\n" + Fmt.commits(c.behind)
                + "\nFiles (\(c.files.count)):\n" + c.files.map(\.path).joined(separator: "\n")
        },
        Action("undo_steps", "List undoable history changes", "Recent moves of the current branch that undo can step back over.", tier: .read, trace: .catalog("Undo last history change")) { a in
            Fmt.lines(try await a.repo().undoSteps(limit: 20).map { "\($0.index + 1): \($0.action) → \(short($0.returnsTo)) \($0.returnsToSubject)" }, empty: "Nothing to undo.")
        },
        Action("undo", "Undo history changes", "Move the current branch back by N steps from undo_steps (reset --keep, with a snapshot kept).", tier: .write,
               params: [.integer("steps", "How many steps (default 1)", range: 1...30)], trace: .catalog("Undo last history change")) { a in
            _ = try await a.repo().undo(steps: a.int("steps") ?? 1); return "Undone."
        },
        Action("push_diagnose", "Why was the push rejected", "Fetch and say whether history was rewritten here or the remote simply has new commits.", tier: .read,
               params: [.string("remote", "Remote (default origin)", maxLength: 200), .string("branch", "Remote branch (default current)", maxLength: 200)], trace: .catalog("Push rejected: pull with rebase, or merge")) { a in
            switch try await a.repo().diagnoseRejectedPush(remote: try a.optionalRef("remote") ?? "origin", remoteBranch: try a.optionalRef("branch")) {
            case nil: return "Nothing in the way: a normal push should work."
            case .rewritten(let tip, let n)?: return "History was rewritten here; the remote has \(n) commit(s) you replaced (remote tip \(short(tip))). Use push_force_lease."
            case .remoteAhead(let n)?: return "The remote has \(n) commit(s) you don't have. Run push_recover with rebase or merge."
            }
        },
        Action("push_recover", "Recover from a rejected push", "Pull the remote's new commits in with rebase or merge so a normal push works.", tier: .write,
               params: [.string("strategy", "How to combine", required: true, choices: ["rebase", "merge"])], trace: .catalog("Push rejected: pull with rebase, or merge")) { a in
            try await a.repo().pull(strategy: a.string("strategy") == "rebase" ? .rebase : .merge); return "Pulled. Push again."
        },
        Action("push_force", "Plain force push", "Advanced: overwrite a remote branch without a lease. Refused on protected branches. The old remote tip is kept as a local backup. Prefer push_force_lease.", tier: .destructive,
               params: [.string("branch", "Branch to push", required: true, maxLength: 200), .string("remote", "Remote (default origin)", maxLength: 200)], trace: .catalog("Plain force push (advanced, blocked on protected)")) { a in
            let b = try await a.repo().push(remote: try a.optionalRef("remote") ?? "origin", branch: try a.ref("branch"), localBranch: try a.ref("branch"), plainForce: true)
            return "Force-pushed." + (b.map { " Old tip kept at \($0)." } ?? "")
        },
        Action("reflog_restore", "Restore from the reflog", "Create a branch at a commit found in the reflog, without switching to it.", tier: .write,
               params: [.string("commit", "Commit hash from reflog", required: true, maxLength: 200), .string("name", "New branch name", required: true, maxLength: 200)], trace: .catalog(Row.reflog)) { a in
            try await a.repo().createBranch(try a.ref("name"), from: try a.ref("commit"), checkout: false); return "Restored as \(try a.ref("name"))."
        },
        Action("commit_fixup", "Fixup or squash commit", "Commit the staged changes as a fixup (keeps the target's message) or squash for a later autosquash rebase.", tier: .write,
               params: [.string("target", "Commit to fold into", required: true, maxLength: 200), .string("kind", "fixup (default) or squash", choices: ["fixup", "squash"]),
                        .string("message", "Extra message (squash only)", maxLength: 2000)], trace: .catalog("Fixup / squash commit for autosquash")) { a in
            let t = try a.ref("target")
            try await a.repo().commit(a.string("message") ?? "", options: CommitOptions(target: a.string("kind") == "squash" ? .squash(t) : .fixup(t))); return "Committed."
        },
        Action("rebase_plan", "Plan an interactive rebase", "The commits a rebase onto a base would replay, oldest first, all as pick.", tier: .read,
               params: [.string("onto", "Base ref", required: true, maxLength: 200)], trace: .catalog("Interactive rebase: pick, reword, edit, squash, fixup, drop, reorder")) { a in
            try await a.repo().rebasePlan(onto: try a.ref("onto")).map { "pick \($0.hash) \($0.subject)" }.joined(separator: "\n")
        },
        Action("rebase_interactive", "Interactive rebase", "Rewrite the commits above a base. A backup ref is saved first. Each step is '<action> <full hash> [new message for reword]'; use every commit from rebase_plan exactly once.", tier: .destructive,
               params: [.string("onto", "Base ref", required: true, maxLength: 200), .strings("steps", "Steps in order: pick|reword|edit|squash|fixup|drop <hash> [message]", required: true)],
               trace: .catalog("Interactive rebase: pick, reword, edit, squash, fixup, drop, reorder")) { a in
            var plan: [RebaseStep] = []
            for s in a.strings("steps") ?? [] {
                let p = s.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true).map(String.init)
                guard p.count >= 2, let act = RebaseAction(rawValue: p[0]) else { throw ProviderError(message: "bad step '\(s.prefix(60))'") }
                plan.append(RebaseStep(hash: p[1], action: act, message: p.count > 2 ? p[2] : nil))
            }
            switch try await a.repo().interactiveRebase(onto: try a.ref("onto"), plan: plan) {
            case .completed(let head, let backup, let force, _): return "Rebased to \(short(head)). Backup: \(backup ?? "none")." + (force ? " Already-pushed commits changed: needs push_force_lease." : "")
            case .stopped(let s): return "Stopped at step \(s.step)/\(s.total)" + (s.conflictedFiles.isEmpty ? " (edit step)." : " with conflicts in: " + s.conflictedFiles.joined(separator: ", ") + ". Use operation_abort to cancel.")
            }
        },
        Action("fork_sync_preview", "Preview syncing a fork", "Fetch upstream and compare its default branch with the local one.", tier: .read, trace: .catalog("Sync fork with upstream (fast-forward, or rebase/merge with preview)")) { a in
            let p = try await a.repo().forkSyncPreview()
            return "\(p.branch) vs \(p.upstreamRef): \(p.ahead) ahead, \(p.behind) behind (\(p.kind))"
        },
        Action("fork_sync", "Sync a fork with upstream", "Bring the default branch level with upstream. Anything that moves history keeps a backup ref and pushes with a lease.", tier: .destructive,
               params: [.string("strategy", "How (default fast_forward)", choices: ["fast_forward", "rebase", "merge", "reset_to_upstream"]), .boolean("push", "Push to origin afterwards")],
               trace: .catalog("Sync fork with upstream (fast-forward, or rebase/merge with preview)")) { a in
            let s: ForkSyncStrategy = switch a.string("strategy") { case "rebase": .rebase; case "merge": .merge; case "reset_to_upstream": .resetToUpstream; default: .fastForward }
            let r = try await a.repo().syncFork(strategy: s, push: a.bool("push"))
            return "\(short(r.before)) → \(short(r.after))" + (r.pushed ? ", pushed" : "") + (r.backupRef.map { ", backup \($0)" } ?? "")
        },
    ]

    // MARK: Patches, line staging, orphan
    static let patches: [Action] = [
        Action("patch_create", "Create a patch", "The commit as a mailbox-format patch (git format-patch), ready for patch_apply.", tier: .read,
               params: [.string("commit", "Commit", required: true, maxLength: 200)], trace: .catalog("Create and apply patch")) { a in
            try await Shell.check("git", ["format-patch", "-1", "--stdout", try a.ref("commit"), "--"], cwd: a.repo().url)
        },
        Action("patch_preview", "Preview a patch", "Files a patch changes and whether it applies here. Changes nothing.", tier: .read,
               params: [.string("patch", "Patch text", required: true, maxLength: 1_000_000)], trace: .catalog("Create and apply patch")) { a in
            let p = try await a.repo().previewPatch(try a.require("patch"))
            return "\(p.files.count) file(s), +\(p.added) -\(p.removed), applies cleanly: \(p.appliesCleanly), with 3-way: \(p.appliesWithThreeWay)" + (p.problem.map { "\n\($0)" } ?? "") + "\n" + p.files.map(\.path).joined(separator: "\n")
        },
        Action("patch_apply", "Apply a patch", "Apply patch text to the files, optionally staging them, or commit each mail with its author and message.", tier: .write,
               params: [.string("patch", "Patch text", required: true, maxLength: 1_000_000), .string("mode", "files (default), stage or commits", choices: ["files", "stage", "commits"]), .boolean("three_way", "Fall back to a 3-way merge")],
               trace: .catalog("Create and apply patch")) { a in
            let m: PatchApplyMode = a.string("mode") == "stage" ? .stage : a.string("mode") == "commits" ? .commits : .workTree
            try await a.repo().applyPatchFile(try a.require("patch"), mode: m, threeWay: a.bool("three_way")); return "Applied."
        },
        Action("stage_lines", "Stage or unstage lines", "Stage (or unstage) chosen changed lines of one hunk. Get hunk and line numbers from repo_diff_lines.", tier: .write,
               params: [.string("path", "File", required: true, maxLength: 4096), .integer("hunk", "Hunk number from repo_diff_lines", required: true, range: 0...100_000),
                        .strings("lines", "Line numbers from repo_diff_lines", required: true, maxItems: 5000), .boolean("unstage", "Unstage instead of stage")], trace: .catalog("Stage hunk or single lines")) { a in
            let r = try a.repo(), path = try a.require("path"), unstage = a.bool("unstage")
            guard let f = try await r.diff(path: path, staged: unstage).first(where: { $0.path == path }), let h = f.hunks.first(where: { $0.id == a.int("hunk") }) else { throw ProviderError(message: "No such hunk in \(path)") }
            let ids = Set((a.strings("lines") ?? []).compactMap(Int.init))
            if unstage { try await r.unstageLines(f, hunk: h, lines: ids) } else { try await r.stageLines(f, hunk: h, lines: ids) }
            return unstage ? "Unstaged." : "Staged."
        },
        Action("repo_diff_lines", "Diff with line numbers", "One file's diff with hunk and line numbers for stage_lines.", tier: .read,
               params: [.string("path", "File", required: true, maxLength: 4096), .boolean("staged", "Staged side")], trace: .catalog("Stage hunk or single lines")) { a in
            let path = try a.require("path")
            let fs = try await a.repo().diff(path: path, staged: a.bool("staged"))
            return fs.flatMap { f in f.hunks.map { h in "hunk \(h.id) \(h.header)\n" + h.lines.map { "\($0.id)\t\($0.kind == .added ? "+" : $0.kind == .removed ? "-" : " ")\($0.text)" }.joined(separator: "\n") } }.joined(separator: "\n")
        },
        Action("branch_orphan", "Create an orphan branch", "Start a branch with no history. Files stay as untracked unless remove_files is set, which snapshots first.", tier: .write,
               params: [.string("name", "New branch name", required: true, maxLength: 200), .boolean("remove_files", "Also remove the files from the folder (snapshot kept)")], trace: .catalog("Orphan branch")) { a in
            _ = try await a.repo().createOrphanBranch(try a.ref("name"), removeFiles: a.bool("remove_files")); return "On new orphan branch \(try a.ref("name")). Commit to give it a root."
        },
    ]

    // MARK: Bisect
    static let bisect: [Action] = {
        let row = "Bisect, guided, optionally with an agent test"
        return [
            Action("bisect_status", "Bisect status", "State of the running bisect: bad, good, current commit, steps left, first bad commit.", tier: .read, trace: .catalog(row)) { a in
                guard let s = try await a.repo().bisectState() else { return "No bisect running." }
                return "bad \(s.bad.map(short) ?? "-"), good \(s.good.map(short).joined(separator: ",")), testing \(s.current.map(short) ?? "-"), ~\(s.stepsLeft) steps left" + (s.firstBad.map { "\nFirst bad commit: \($0)" } ?? "")
            },
            Action("bisect_start", "Start a bisect", "Check out the commit halfway between a good commit and a bad one (default HEAD).", tier: .write,
                   params: [.strings("good", "Commits where it worked", required: true, maxItems: 20), .string("bad", "Commit where it is broken (default HEAD)", maxLength: 200)], trace: .catalog(row)) { a in
                let good = try (a.strings("good") ?? []).map { try ActionArgs(["x": .string($0)]).ref("x") }
                try await a.repo().startBisect(bad: try a.optionalRef("bad") ?? "HEAD", good: good); return "Started."
            },
            Action("bisect_mark", "Mark the bisect commit", "Say whether the checked-out commit is good, bad or should be skipped; returns the first bad commit when found.", tier: .write,
                   params: [.string("mark", "Verdict", required: true, choices: ["good", "bad", "skip"])], trace: .catalog(row)) { a in
                let h = try await a.repo().markBisect(BisectMark(rawValue: try a.require("mark")) ?? .skip)
                return h.map { "First bad commit: \($0)" } ?? "Marked. Test the new checkout."
            },
            Action("bisect_reset", "End the bisect", "End the bisect and return to where it started.", tier: .write, trace: .catalog(row)) { a in
                try await a.repo().resetBisect(); return "Bisect ended."
            },
        ]
    }()

    // MARK: Submodules, LFS, sparse
    static let repoTools: [Action] = [
        Action("submodule_update", "Update submodules", "Initialise and update submodules recursively (all, or the given paths). A failing one does not stop the others.", tier: .write,
               params: [.strings("paths", "Submodule paths (default all)")],
               trace: .catalog("Submodules: add, update, sync, remove", "Initialise submodules in an existing clone; keep them in step on pull and switch")) { a in
            var out: [String] = []
            for try await e in try a.repo().updateSubmodules(paths: a.strings("paths")) { if case .finished(let r) = e { out.append("\(r.path): \(r.error ?? "ok")") } }
            return Fmt.lines(out, empty: "No submodules.")
        },
        Action("submodule_sync", "Sync submodule URLs", "Copy URLs from .gitmodules into the repository config after a submodule moved host.", tier: .write,
               params: [.strings("paths", "Submodule paths (default all)")], trace: .catalog("Submodules: add, update, sync, remove")) { a in
            try await a.repo().syncSubmodules(paths: a.strings("paths") ?? []); return "Synced."
        },
        Action("lfs_fetch", "Fetch LFS files", "Download missing Git LFS files (all, or matching the include patterns) into the local store.", tier: .write,
               params: [.strings("include", "Path patterns (default all)")], trace: .catalog("LFS in an existing repo: fetch missing files, prune old ones, list locks")) { a in
            var last = "Nothing to fetch."
            for try await p in try a.repo().lfsDownload(include: a.strings("include") ?? [], fetchOnly: true) { last = "\(p.file)/\(p.files) \(p.name)" }
            return "Done. Last: \(last)"
        },
        Action("lfs_prune_preview", "Preview LFS prune", "What git lfs prune would delete. Changes nothing.", tier: .read, trace: .catalog("LFS in an existing repo: fetch missing files, prune old ones, list locks")) { a in
            try await a.repo().lfsPrunePreview().raw
        },
        Action("lfs_prune", "Prune old LFS files", "Delete old local LFS copies, only files the server still has, so they can be fetched again.", tier: .write, trace: .catalog("LFS in an existing repo: fetch missing files, prune old ones, list locks")) { a in
            try await a.repo().lfsPrune(verifyRemote: true).raw
        },
        Action("lfs_locks", "List LFS locks", "File locks on the LFS server.", tier: .read, trace: .catalog("LFS in an existing repo: fetch missing files, prune old ones, list locks")) { a in
            Fmt.lines(try await a.repo().lfsLocks().map { "\($0.path) — \($0.owner)" }, empty: "No locks.")
        },
        Action("sparse_state", "Sparse checkout state", "Whether sparse checkout is on and which folders are checked out.", tier: .read, trace: .catalog("Sparse checkout, partial clone")) { a in
            let s = try await a.repo().sparseState(); return s.enabled ? "On: " + s.directories.joined(separator: ", ") : "Off (all files)."
        },
        Action("sparse_set", "Limit checkout to folders", "Check out only these folders (cone mode). Files elsewhere stay in history; change the set to bring them back.", tier: .write,
               params: [.strings("directories", "Folders inside the repository", required: true, maxItems: 200)], trace: .catalog("Sparse checkout, partial clone")) { a in
            try await a.repo().setSparse(directories: a.strings("directories") ?? []); return "Sparse set."
        },
        Action("sparse_disable", "Turn sparse checkout off", "Bring every file back.", tier: .write, trace: .catalog("Sparse checkout, partial clone")) { a in
            try await a.repo().disableSparse(); return "Sparse checkout off."
        },
    ]

    // MARK: git-flow
    static let flow: [Action] = {
        let row = "git-flow: set up, start and finish feature / release / hotfix, undo a finish"
        return [
            Action("flow_status", "git-flow settings", "The repository's git-flow settings, or a note that it is not set up.", tier: .read, trace: .catalog(row)) { a in
                guard let c = try await a.repo().gitFlowConfig() else { return "git-flow is not set up here." }
                return "main \(c.main), develop \(c.develop), prefixes \(c.feature) \(c.release) \(c.hotfix), version tag \(c.versionTag)"
            },
            Action("flow_init", "Set up git-flow", "Save git-flow settings and create the develop branch from main if missing.", tier: .write,
                   params: [.string("main", "Main branch (default main)", maxLength: 100), .string("develop", "Develop branch (default develop)", maxLength: 100)], trace: .catalog(row)) { a in
                var c = GitFlowConfig()
                if let m = try a.optionalRef("main") { c.main = m }
                if let d = try a.optionalRef("develop") { c.develop = d }
                try await a.repo().initGitFlow(c); return "git-flow set up."
            },
            Action("flow_start", "Start a flow branch", "Start a feature, release or hotfix branch from its base.", tier: .write,
                   params: [.string("kind", "Kind", required: true, choices: ["feature", "release", "hotfix"]), .string("name", "Name", required: true, maxLength: 100)], trace: .catalog(row)) { a in
                try await a.repo().startGitFlow(GitFlowKind(rawValue: try a.require("kind")) ?? .feature, name: try a.ref("name")); return "Started."
            },
            Action("flow_finish_plan", "Plan finishing a flow branch", "The merges, tag and deletion a finish would do. Changes nothing. (Finishing itself is a UI action: its undo record only lives in the app.)", tier: .read,
                   params: [.string("branch", "Flow branch", required: true, maxLength: 200)], trace: .catalog(row)) { a in
                try await a.repo().gitFlowFinishPlan(try a.ref("branch")).map { "\($0)" }.joined(separator: "\n")
            },
        ]
    }()

    // MARK: Clone
    static let cloneActions: [Action] = [
        Action("repo_clone", "Clone a repository", "Clone a remote into a new folder, with optional shallow depth, partial filter, sparse paths, LFS and submodule handling.", tier: .write, repo: false,
               params: [.string("url", "Remote URL", required: true, maxLength: 2000), .string("dest", "Destination folder (must be new or empty)", required: true, maxLength: 4096),
                        .string("branch", "Branch", maxLength: 200), .integer("depth", "Shallow depth", range: 1...100_000), .string("filter", "Partial-clone filter, e.g. blob:none", maxLength: 100),
                        .strings("sparse_paths", "Folders to check out", maxItems: 200), .string("lfs", "LFS files: now (default) or on_demand", choices: ["now", "on_demand"]),
                        .boolean("no_submodules", "Skip submodules"), .boolean("shallow_submodules", "Clone submodules shallow")],
               trace: .catalog("Clone: URL or provider picker, shallow, partial, sparse",
                               "Clone with LFS: detect, install git-lfs, download now, on demand or chosen paths, size shown first",
                               "Clone with submodules: init and update recursively, parallel, shallow, HTTPS rewrite, retry failed")) { a in
            let url = try a.require("url")
            // Only network and local-path remotes: `ext::` and `fd::` would run a command.
            guard !url.hasPrefix("-"), !url.contains("::") else { throw ProviderError(message: "That URL scheme is not allowed.") }
            let dest = URL(fileURLWithPath: (try a.require("dest") as NSString).expandingTildeInPath)
            var o = CloneOptions()
            o.branch = try a.optionalRef("branch"); o.depth = a.int("depth"); o.filter = a.string("filter"); o.sparsePaths = a.strings("sparse_paths") ?? []
            if a.string("lfs") == "on_demand" { o.lfs = .onDemand }
            o.submodules = !a.bool("no_submodules"); o.shallowSubmodules = a.bool("shallow_submodules")
            var failed: [String] = []
            for try await e in Clone.run(url, into: dest, options: o) { if case .finished(let f) = e { failed = f } }
            return "Cloned into \(dest.path)." + (failed.isEmpty ? "" : " Submodules that failed: " + failed.joined(separator: ", "))
        },
    ]
}
