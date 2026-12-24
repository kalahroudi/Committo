# Git operations catalog

Every git operation Committo will support, where it lives, how risky it is, how to undo it, and its MCP tool. Tiers: **R** read, **W** write, **D** destructive (agents blocked by default, always confirmed). *Mock* = shown in the clickable mockup. *Engine* = a working wrapper exists in `CommittoCore` today (Linux-tested), where "partial" means a basic form only.

**76 operations.** In the app: 75 done, 1 partly, 0 not yet. Engine (`CommittoCore`): 76 done, 0 basic, 0 not started. Mock: 35 shown, 8 partly, 33 not yet. *App* = reachable from a screen or ⌘K today.

| Area | Operation | Where | Tier | Undo | MCP tool | Mock | Engine | App |
|---|---|---|---|---|---|---|---|---|
| Repository | Init, with main branch | New repo | W | delete folder | `repo_create` | yes | yes | yes |
| Repository | Clone: URL or provider picker, shallow, partial, sparse | Clone sheet | W | delete folder | `repo_clone` | partial | yes | yes |
| Repository | Clone with LFS: detect, install git-lfs, download now, on demand or chosen paths, size shown first | Clone sheet | W | delete folder | `repo_clone` (lfs) | no | yes | yes |
| Repository | Clone with submodules: init and update recursively, parallel, shallow, HTTPS rewrite, retry failed | Clone sheet | W | delete folder | `repo_clone` (submodules) | no | yes | yes |
| Repository | Import existing | New repo | W | none needed | `repo_import` | yes | yes | yes |
| Repository | Fork on the provider, clone it, add `upstream` | Clone sheet / PR screen | W | delete fork on provider | `repo_fork` | no | yes | yes |
| Repository | Sync fork with upstream (fast-forward, or rebase/merge with preview) | Branches | W / D | Undo | `fork_sync` | no | yes | yes |
| Working copy | Stage and unstage file | Changes | W | unstage | `stage / unstage` | yes | yes | yes |
| Working copy | Stage hunk or single lines | Changes | W | unstage | `stage_lines` | yes | yes | yes |
| Working copy | Discard changes (file, hunk, all) | Changes | D | snapshot restore | `discard` | partial | yes | yes |
| Working copy | Clean untracked files, with a dry-run list | Changes | D | snapshot restore | `clean` | no | yes | yes |
| Working copy | Ignore file or pattern | Changes menu | W | edit .gitignore | `ignore_add` | yes | yes | yes |
| Working copy | Rename, move, delete tracked file | Changes menu | W | undo | `file_move / file_delete` | no | yes | yes |
| Working copy | Restore file from a commit | History menu | W | snapshot restore | `file_restore` | no | yes | yes |
| Working copy | Create and apply patch | History → Patch, ⌘K Apply patch | W | reverse patch | `patch_create / patch_apply` | no | yes | yes |
| Stash | Push, apply, pop, drop | Branches | W / D (drop) | drop kept 30 days | `stash_*` | yes | yes | yes |
| Stash | Stash to branch, show diff | Branches | W | none needed | `stash_branch / stash_show` | no | yes | yes |
| Stash | Stash individual hunks or lines | Changes diff | W | apply the stash | `stash_hunks` | no | yes | yes |
| Commit | Commit (template, co-authors, signoff, sign, empty) | Changes | W | Undo | `commit` | yes | yes | yes |
| Commit | Amend (message, add files, keep message) | Changes | D if pushed | Undo | `amend` | yes | yes | yes |
| Commit | Fixup / squash commit for autosquash | History menu / Changes options | W | Undo | `commit_fixup` | yes | yes | yes |
| Branches | Create from commit, tag or remote | Branches / History | W | delete | `branch_create` | yes | yes | yes |
| Branches | Rename | Branches menu | W | rename back | `branch_rename` | no | yes | yes |
| Branches | Delete local | Branches | D | restore 30 days | `branch_delete` | yes | yes | yes |
| Branches | Delete remote branch or tag | Branches | D | restore 30 days | `remote_delete` | no | yes | yes |
| Branches | Set or unset upstream | Branches → Remotes | W | set again | `branch_upstream` | no | yes | yes |
| Branches | Switch, carrying, stashing or discarding changes | Switch sheet | W / D | snapshot restore | `switch` | yes | yes | yes |
| Branches | Detached HEAD: save to branch, go back | Banner | W | none needed | `head_save / head_return` | yes | yes | yes |
| Branches | Orphan branch | Branches → ⋯ menu, ⌘K | W | go back (snapshot if files removed) | `branch_orphan` | no | yes | yes |
| History rewrite | Merge: fast-forward, merge commit, squash | Merge preview | W | Undo | `merge` | yes | yes | yes |
| History rewrite | Continue, skip, abort any operation in progress | Banner | W | n/a | `op_continue / op_skip / op_abort` | yes | yes | yes |
| History rewrite | Rebase onto a branch (autostash) | Branches | D if pushed | Undo | `rebase` | yes | yes | yes |
| History rewrite | Interactive rebase: pick, reword, edit, squash, fixup, drop, reorder | Interactive rebase | D | backup restore | `rebase_interactive` | yes | yes | yes |
| History rewrite | Rebase --onto (restack a branch stack) | Branches | D | backup restore | `stack_restack` | yes | yes | yes |
| Branches | Clean up merged branches: detect (PR, then git), safe vs needs a look, 30-day log and restore | Branches → Clean Up, Time Machine | D | restore from the deletion log | `branch_cleanup_plan / branch_cleanup_apply` | yes | yes | yes |
| History rewrite | Cherry-pick: one, range, -x, no-commit, merge parent | Reset & force push | W | Undo | `cherry_pick` | yes | yes | yes |
| History rewrite | Revert: one, range, merge parent, no-commit | Reset & force push | W | Undo | `revert` | yes | yes | yes |
| History rewrite | Reset: soft, mixed, hard, keep | Reset & force push | D (hard) | backup restore | `reset` | yes | yes | yes |
| History rewrite | Restore a lost commit or branch from the reflog | Time Machine | W | n/a | `reflog_restore` | no | yes | yes |
| History rewrite | Undo last history change | Toolbar | W | redo | `undo` | yes | yes | yes |
| History rewrite | Remove a file or secret from all history | Security (per finding and header), ⌘K | D | backup bundle | `history_scrub` | no | yes | yes |
| History rewrite | Reuse recorded conflict resolutions (rerere) | Settings → General (global; per-repository count and forget) | W | off | `config_set` | no | yes | yes |
| Remotes | Add, rename, remove, change URL | Branches → Remotes | W | reverse | `remote_*` | no | yes | yes |
| Remotes | Fetch (all, prune, tags) | Toolbar | R | n/a | `fetch` | yes | yes | yes |
| Remotes | Pull: fast-forward only, rebase, merge | Toolbar | W | Undo | `pull` | partial | yes | yes |
| Remotes | Push, set upstream, push tags | Toolbar | W | n/a | `push` | yes | yes | yes |
| Remotes | Push rejected: pull with rebase, or merge | Banner | W | Undo | `push_recover` | yes | yes | yes |
| Remotes | Force push with lease (and force-if-includes) | Reset & force push | D | remote old SHA logged 30 days | `push_force_lease` | yes | yes | yes |
| Remotes | Plain force push (advanced, blocked on protected) | Reset & force push | D | remote old SHA logged 30 days | `push_force` | yes | yes | yes |
| Inspect | History graph, filter, search; filters remembered per repository | History | R | n/a | `log` | yes | yes | yes |
| Inspect | Search content (pickaxe -S, -G, grep) | History | R | n/a | `log_search` | no | yes | yes |
| Inspect | Blame and file history | History menu | R | n/a | `blame / file_history` | partial | yes | yes |
| Inspect | Open a diff in an external tool (FileMerge, Kaleidoscope, Beyond Compare, VS Code, custom command) | Diff headers; Settings → General | R | n/a | `difftool` | no | yes | yes |
| Inspect | Diff: working, staged, commit, branches, word-level | Many | R | n/a | `diff` | yes | yes | yes |
| Inspect | Side-by-side and image diff (side by side, swipe, onion skin) | Changes / History / Compare | R | n/a | `diff` (layout) | no | yes | yes |
| Inspect | Compare two branches: commits each lacks, files since the fork point or tip to tip | Compare sheet (Branches, History, ⌘K) | R | n/a | `compare` | no | yes | yes |
| Inspect | Range-diff (compare before and after a rebase) | Notice after a rebase; PR view → Compare with an earlier version | R | n/a | `range_diff` | no | yes | yes |
| Inspect | Bisect, guided, optionally with an agent test | History → Bisect, bisect banner | W | bisect reset | `bisect_*` | no | yes | partial |
| Inspect | Stats, contributors, describe | Insights | R | n/a | `stats` | yes | yes | yes |
| Tags | Create: lightweight, annotated, signed | Tag sheet | W | delete | `tag_create` | yes | yes | yes |
| Tags | Push, delete, move | Branches → Tags | D | restore 30 days | `tag_push / tag_delete / tag_move` | yes | yes | yes |
| Extras | Submodules: add, update, sync, remove | Branches → Submodules | W | reverse | `submodule_*` | partial | yes | yes |
| Extras | Submodule list: URL, recorded vs checked-out commit, dirty or uninitialised, open in Committo, reveal in Finder | Branches → Submodules | R | n/a | `submodule_list` | no | yes | yes |
| Extras | Initialise submodules in an existing clone; keep them in step on pull and switch | Branches → Submodules | W | deinit | `submodule_init` | no | yes | yes |
| Extras | Worktrees: add, remove, lock, prune | Branches → Worktrees | W | re-add | `worktree_*` | yes | yes | yes |
| Extras | LFS: track, pull, lock | Branches → Git LFS | W | untrack | `lfs_*` | partial | yes | yes |
| Extras | LFS in an existing repo: fetch missing files, prune old ones, list locks | Branches → Git LFS | W | refetch | `lfs_fetch` / `lfs_prune` | no | yes | yes |
| Extras | Sparse checkout, partial clone | Clone sheet, Branches → ⋯ menu | W | reset sparse set | `sparse_*` | no | yes | yes |
| Extras | Hooks: view, turn off and on, skip once for a commit or push | Identity & Hooks sheet, Commit options, Push sheet | W | turn back on | `hooks_*` | no | yes | yes |
| Extras | Identity profiles per repository: name, email, signing; suggested by remote or folder | Settings → Identities, Identity & Hooks sheet | W | use global identity | `config_*` | partial | yes | yes |
| Extras | Config: aliases | Settings → Aliases | W | remove or edit it | `config_*` | no | yes | yes |
| Extras | Signing: SSH, GPG, 1Password | Settings → Signing | W | turn off | `signing_*` | yes | yes | yes |
| Extras | Maintenance: gc, repack, prune, fsck | Branches → ⋯ menu, ⌘K | W / D (gc, prune) | n/a | `maintenance` | no | yes | yes |
| Extras | git-flow: set up, start and finish feature / release / hotfix, undo a finish | Branches → git-flow menu, ⌘K | W | undo in the notice | `flow_*` | partial | yes | yes |
| Extras | Export: ZIP, patch, bundle | History menu, Branches → ⋯ menu, ⌘K | R | n/a | `export` | no | yes | yes |
| Extras | Notes (git notes), mailmap, attributes | History menu (Note…), Branches → ⋯ menu, ⌘K | W | revert | `notes_* / config_set` | no | yes | yes |

## Branch menu and drag and drop

Every branch row (Branches, local and remote), the branch detail, and every branch label in History has the same right-click menu; in History a commit's menu also has one submenu per branch pointing at it. Which entries appear is decided in Core (`BranchActions`).

| Group | Local branch | Current branch | Remote branch |
|---|---|---|---|
| Start | Switch, new branch from it (switch or not), new tag | new branch, new tag | Check out, new branch, new tag |
| Integrate | Merge into current, rebase current onto it, reset current to it, cherry-pick its latest commit | | the same |
| Sync | Push or publish, pull (fast-forward, no switch), fetch, set or remove upstream | Push, pull, fetch, set or remove upstream | Fetch, make current track it |
| Review | Compare with current or upstream, create pull request | Compare with upstream, create pull request | Compare, create pull request (when a local branch of that name exists) |
| Edit | Restack, rename, delete | Rename | Delete on remote |
| Copy | Name, SHA | Name, SHA | Name, SHA |

Dropping one branch onto another (rows or History labels) only opens a choice of merge or rebase; each choice leads to the merge preview, so nothing runs on the drop. Merge, rebase and cherry-pick go through their preview sheets; reset asks for soft, mixed or hard, names what is lost, and backs up first. Deleting keeps the tip as a backup ref for 30 days with a Restore button; deleting on the remote asks twice and is leased on the last fetched tip, so unseen commits are never removed.

## Safety model for risky operations

Applies to every **D** row and to any operation that can lose uncommitted work.

1. **Preview.** Show what changes: commits that move, become unreachable, or get new hashes (the same before/after graph as the merge preview).
2. **Snapshot first.** Before reset --hard, forced switch, discard, clean, rebase or amend: save uncommitted work (including untracked files) to a stash-like snapshot and record the old HEAD in `refs/committo/backup/<time>`. Kept 30 days. Undo and Time Machine restore from it.
3. **Force push means lease.** Always `--force-with-lease` with the expected remote SHA (plus `--force-if-includes` where available). If the remote has commits you have not fetched, the push is blocked and the app offers Fetch and review. Plain `--force` is an advanced option, never the default, and is refused on protected branches.
4. **Name the loss.** The button says what is lost ("Reset hard, 4 changes lost"). Irreversible-on-remote actions (delete remote branch, move a pushed tag) ask twice.
5. **Operations in progress are first-class.** Merge, rebase, cherry-pick, revert and stash-apply show one banner with Continue, Skip and Abort, and conflicts open the merge tool.
6. **Agents.** Destructive tools are off for agents until enabled, and then still require in-app confirmation.

"Force HEAD" in practice means: reset --hard, forced switch/checkout that discards changes, detaching HEAD, and moving a branch pointer. All four follow the rules above.
