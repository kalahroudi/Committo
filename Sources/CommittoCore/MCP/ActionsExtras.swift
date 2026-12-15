import Foundation

extension Actions {
    /// Working-copy, remote, worktree and repo-maintenance actions.
    static let extras: [Action] = [
        Action("ignore_add", "Ignore a pattern", "Add a pattern to .gitignore.", tier: .write, params: [.string("pattern", "Pattern, e.g. build/", required: true, maxLength: 500)], trace: .catalog("Ignore file or pattern")) { a in
            try a.repo().gitignoreAdd(try a.require("pattern")); return "Added to .gitignore."
        },
        Action("file_move", "Move or rename a file", "Move a tracked file.", tier: .write,
               params: [.string("from", "Current path", required: true, maxLength: 4096), .string("to", "New path", required: true, maxLength: 4096)], trace: .catalog("Rename, move, delete tracked file")) { a in
            try await a.repo().moveFile(try a.require("from"), to: try a.require("to")); return "Moved."
        },
        Action("file_delete", "Delete a tracked file", "Delete a tracked file; a snapshot of it is kept so the delete can be undone.", tier: .write,
               params: [.string("path", "Path", required: true, maxLength: 4096)], trace: .catalog("Rename, move, delete tracked file")) { a in
            _ = try await a.repo().deleteFile(try a.require("path")); return "Deleted (snapshot kept)."
        },
        Action("file_restore", "Restore a file from a commit", "Bring a file back as it was in a commit; the current version is snapshotted first.", tier: .write,
               params: [.string("path", "Path", required: true, maxLength: 4096), .string("commit", "Commit", required: true, maxLength: 200)], trace: .catalog("Restore file from a commit")) { a in
            _ = try await a.repo().restoreFile(try a.require("path"), from: try a.ref("commit")); return "Restored."
        },
        Action("clean_preview", "Preview cleaning untracked files", "List the untracked files a clean would delete, with sizes. Changes nothing.", tier: .read, trace: .catalog("Clean untracked files, with a dry-run list")) { a in
            Fmt.lines(try await a.repo().cleanPreview().map { "\($0.path) (\($0.size) bytes)\($0.isDirectory ? " dir" : "")" }, empty: "Nothing to clean.")
        },
        Action("clean_untracked", "Delete untracked files", "Delete the given untracked files (from clean_preview). A snapshot is kept for undo.", tier: .destructive,
               params: [.strings("paths", "Paths from clean_preview", required: true)], trace: .catalog("Clean untracked files, with a dry-run list")) { a in
            let r = try await a.repo().clean(a.strings("paths") ?? []); return "Removed \(r.removed.count) item(s)."
        },
        Action("amend", "Amend the last commit", "Replace the last commit with the staged changes and a new message. Rewrites history; if it was pushed, the branch then needs a force push.", tier: .destructive,
               params: [.string("message", "New commit message", required: true)], trace: .catalog("Amend (message, add files, keep message)")) { a in
            try await a.repo().commit(try a.require("message"), amend: true); return "Amended."
        },
        Action("branch_upstream", "Set a branch's upstream", "Make a local branch track a remote branch.", tier: .write,
               params: [.string("upstream", "remote/branch", required: true, maxLength: 300), .string("branch", "Local branch (default current)", maxLength: 200)], trace: .catalog("Set or unset upstream")) { a in
            try await a.repo().setUpstream(try a.ref("upstream"), for: try a.optionalRef("branch")); return "Upstream set."
        },
        Action("head_save", "Save a detached HEAD", "Create a branch at a detached HEAD so its commits are not lost.", tier: .write,
               params: [.string("name", "New branch name", required: true, maxLength: 200)], trace: .catalog("Detached HEAD: save to branch, go back")) { a in
            try await a.repo().saveDetachedHead(as: try a.ref("name")); return "Saved as \(try a.ref("name"))."
        },
        Action("operation_abort", "Abort the operation in progress", "Abort a merge, rebase, cherry-pick or revert that is stopped on a conflict.", tier: .write, trace: .catalog("Continue, skip, abort any operation in progress")) { a in
            try await a.repo().abortOperation(); return "Aborted."
        },
        Action("remote_add", "Add a remote", "Add a named remote.", tier: .write,
               params: [.string("name", "Remote name", required: true, maxLength: 100), .string("url", "URL", required: true, maxLength: 2000), .boolean("fetch", "Fetch it now")], trace: .catalog("Add, rename, remove, change URL")) { a in
            try await a.repo().addRemote(try a.ref("name"), url: try a.require("url"), fetch: a.bool("fetch")); return "Added."
        },
        Action("remote_set_url", "Change a remote's URL", "Change where a remote fetches from.", tier: .write,
               params: [.string("name", "Remote name", required: true, maxLength: 100), .string("url", "New URL", required: true, maxLength: 2000)], trace: .catalog("Add, rename, remove, change URL")) { a in
            try await a.repo().setRemoteURL(try a.ref("name"), url: try a.require("url")); return "Updated."
        },
        Action("worktree_add", "Add a worktree", "Check out a branch in a separate folder.", tier: .write,
               params: [.string("path", "Folder", required: true, maxLength: 4096), .string("branch", "Branch", required: true, maxLength: 200), .boolean("create_branch", "Create the branch")], trace: .catalog("Worktrees: add, remove, lock, prune")) { a in
            try await a.repo().addWorktree(path: try a.require("path"), branch: try a.ref("branch"), createBranch: a.bool("create_branch")); return "Added."
        },
        Action("worktree_remove", "Remove a worktree", "Remove a clean worktree. Refuses when it has uncommitted changes.", tier: .write,
               params: [.string("path", "Worktree folder", required: true, maxLength: 4096)], trace: .catalog("Worktrees: add, remove, lock, prune")) { a in
            try await a.repo().removeWorktree(try a.require("path")); return "Removed."
        },
        Action("maintenance", "Repository maintenance", "Run fsck (check), repack or gc (clean up) and report in plain language.", tier: .write,
               params: [.string("task", "Task", required: true, choices: ["fsck", "repack", "gc"])], trace: .catalog("Maintenance: gc, repack, prune, fsck")) { a in
            let r = try await a.repo().runMaintenance(MaintenanceTask(rawValue: try a.require("task")) ?? .fsck)
            return r.headline + (r.findings.isEmpty ? "" : "\n" + r.findings.joined(separator: "\n"))
        },
        Action("submodule_list", "List submodules", "Submodules with their paths and URLs.", tier: .read,
               trace: .catalog("Submodule list: URL, recorded vs checked-out commit, dirty or uninitialised, open in Committo, reveal in Finder")) { a in
            Fmt.lines(try await a.repo().submoduleList().map { "\($0.path) \($0.url ?? "")" }, empty: "No submodules.")
        },
        Action("lfs_track", "Track files with LFS", "Add a Git LFS tracking pattern (edits .gitattributes).", tier: .write,
               params: [.string("pattern", "Pattern, e.g. *.psd", required: true, maxLength: 300)], trace: .catalog("LFS: track, pull, lock")) { a in
            try await a.repo().lfsTrack(try a.require("pattern")); return "Tracking."
        },
        Action("hook_set", "Turn a git hook on or off", "Enable or disable an installed hook by name.", tier: .write,
               params: [.string("name", "Hook name, e.g. pre-commit", required: true, maxLength: 60), .boolean("enabled", "On or off")], trace: .catalog("Hooks: view, turn off and on, skip once for a commit or push")) { a in
            try await a.repo().setHook(try a.require("name"), enabled: a.bool("enabled")); return "Updated."
        },
        Action("repo_contributors", "Contributors", "Commit counts per author.", tier: .read, trace: .catalog("Stats, contributors, describe")) { a in
            Fmt.lines(try await a.repo().contributors().prefix(30).map { "\($0.commits)  \($0.name)" }, empty: "No commits.")
        },
        Action("export_patch", "Export a commit as a patch", "The commit as a mailbox-format patch.", tier: .read, params: [.string("commit", "Commit", required: true, maxLength: 200)], trace: .catalog("Export: ZIP, patch, bundle")) { a in
            try await a.repo().exportPatch(try a.ref("commit"))
        },
    ]
}
