# Replacing Tower: parity and gaps

Goal: Committo replaces Tower as the daily git client. This page tracks what a Tower user reaches for, what is delivered, and the backlog that closes the rest. The per-operation detail is in [`GIT-OPERATIONS.md`](GIT-OPERATIONS.md) (App / Engine / Mock columns). The milestone plan is in [`SPEC.md` §14](SPEC.md).

**Legend:** ✅ delivered · 🟡 partial (the gap is named) · ❌ not built
**Priority:** P0 blocks daily use · P1 noticed within a week · P2 nice to have

## Delivered so far

M0, M1 and M1.5 are merged (PRs #1–#20). Highlights:

- **Daily-driver shell:**
  - Icon-first toolbar (Fetch / Pull / Push with ahead/behind badges).
  - Activity bar with progress, elapsed time and Cancel.
  - Notices instead of alerts.
  - Operation states on every button.
  - Searchable repo switcher (⇧⌘O), ⌘1–9 panes, ⌘K palette.
- **Getting a repo in:**
  - Clone sheet: shallow, branch, submodules, LFS mode, progress, cancel.
  - Add Project with the Rust engine: scan, ignore and LFS suggestions, staged first commit with progress.
  - Fork and sync with upstream.
  - New Repository wizard (M4): files, create on GitHub/GitLab/Bitbucket, push, branch protection presets, first CI run; resumes after a failure.
- **Everyday work:**
  - Line and hunk staging, discard with confirmation.
  - Commit composer: templates, co-author picker, signoff, message history (↑ recalls, failed attempts kept), 50/72 hints, fixup/squash for autosquash, empty commit, amend keeping the message, skip hooks once.
  - Who commits: identity profiles applied per repository (suggested by remote or folder), shown under the message; signing with an SSH key file, 1Password or GPG; hooks view.
  - History paging and filters: branch, author, path, message/hash, content (`-S` / `-G`); filters remembered per repository.
  - Side-by-side or unified diffs, image diffs (side by side, swipe, onion skin), compare two branches.
  - File history (follows renames) and blame.
  - Stash with message or only some files, stash diff, stash to branch.
  - Clean untracked/ignored files from a dry-run checklist; rename, move, delete; restore a file from any commit. Each saves a snapshot first (Undo, Time Machine).
  - Cherry-pick or revert several commits at once with order, `-x`, no-commit and merge parent.
- **Sync:**
  - Push sheet with force-with-lease that shows what the remote loses.
  - Lease offered after a rebase and on rejected pushes.
  - Pull strategies with a per-repo default.
  - Auto-fetch.
- **Rewriting and recovery:**
  - Interactive rebase sheet.
  - Conflict banner with Continue / Skip / Abort; use mine / theirs; mark resolved.
  - Built-in 3-way merge editor (M2): mine | result | theirs with base on demand, per-hunk choices, edit the result, AI suggestion, undo resolution.
  - Reset soft / mixed / hard; undo (⌥⌘Z); reflog Time Machine.

## Where Committo is already ahead

- **Large projects:**
  - `committo-engine` (Rust) scans 150k files in ~0.3 s using ~10 MB.
  - It suggests `.gitignore` and LFS patterns before the first commit.
  - It stages with live progress at background priority.
- **Bounded memory:**
  - Capped status (5,000 rows, exact totals), capped diffs and blame.
  - Streamed git output, ring-buffer logs.
  - Paged history with a resumable lane layout.
- **Safety:** every rewrite saves a backup ref. Force pushes are leased by default and show what the remote loses; plain `--force` is an advanced option refused on protected branches. Destructive actions say what is lost.
- **Agents and MCP:** Agent Lens, AI commit messages, PR review, MCP server.
- **No licence server:** Apache 2.0.

## Parity table

| Area | Committo | Gap left | Priority |
|---|---|---|---|
| Open / recent repos | ✅ switcher, popover, ⌘K, pins and groups (rename, ungroup, remove with Undo) | none | done |
| Multiple windows / tabs | ✅ ⌘N or "Open in New Window"; ⌘T or the tab bar’s + for window tabs; each window or tab has its own repository, titled by name | — | — |
| Clone | ✅ incl. LFS size prompt (on-demand clones), git-lfs install offer, and picking from your GitHub/GitLab repositories (all pages, search, HTTPS or SSH); depth, partial-clone filter, sparse folders, LFS now / on demand / chosen paths, shallow and parallel submodules with Retry failed | — | — |
| Add existing folder / init | ✅ | — | — |
| Status, stage, discard | ✅ incl. line/hunk staging; flat list or folder tree (single-child folders joined, stage or unstage a whole folder, remembered); selection, folder and section actions from the right-click menu and keyboard (Space stages, ⌫ discards, double-click stages): stage, unstage, stash, discard (staged too; saved first, Undo), ignore file / extension / folder, stop tracking, delete, resolve conflicts, reveal, copy paths | — | — |
| Commit, amend | ✅ commit composer: templates (`commit.template` + per-repo), co-author picker, signoff remembered per repo, message history with ↑ recall, subject/body hints, empty commit, amend keeping the message | — | — |
| Signing | ✅ SSH key file, 1Password (op-ssh-sign), GPG; diagnosis, public key upload to GitHub/GitLab (SSH and GPG) | — | — |
| Fetch / pull / push | ✅ incl. lease, pull strategies, push several branches at once (new and ahead branches ticked, behind and diverged ones listed but never forced); plain `--force` under Advanced, refused on protected branches | — | — |
| History graph | ✅ paging and filters, content search (`-S` text / `-G` regex), filters remembered per repo; ↑ ↓ (⇧ extends), ⌘C copies hashes, check out a commit (detached) | — | — |
| Commit details / diff | ✅ unified or side-by-side (changed span highlighted), image diff with side by side / swipe / onion skin, compare two branches (commits each lacks, files, merge from there) | none | — |
| File history / blame | ✅ blame options: ignore whitespace, follow moved or copied lines, skip `.git-blame-ignore-revs` | — | — |
| Branches | ✅ create/switch/rename/delete, remote tracking, switch sheet (carry / stash / discard with snapshot, per-file outcome and conflicts) on every switch path, detached-HEAD banner (save to branch, back to last branch), set/unset upstream, one right-click menu on every branch row and History branch label (new branch or tag from it, merge, rebase, reset, cherry-pick, push, pull, fetch, upstream, compare, create PR, rename, delete local or remote with restore); select several to delete (unmerged kept unless confirmed, Restore in the notice); ⌫ deletes, ↩ switches | none | — |
| Merge / rebase | ✅ merge preview sheet: merge commit / fast-forward only / squash / rebase, before/after graph, files with result diff, conflicts with region counts, from Branches and History (menu, drag one branch onto another) and ⌘K; provider merges from the PR view with ruleset locks, the repository’s usual method and auto-merge | — | — |
| Conflict resolution | ✅ banner, built-in 3-way merge editor (per-hunk choices, edit, AI suggestion, undo resolution), mine/theirs, mark resolved, external tool | — | — |
| Interactive rebase | ✅ incl. fixup/squash commits from History and the composer; one-step Edit message, Squash into parent / Squash selected, Drop from the commit menu | — | — |
| Cherry-pick / revert | ✅ one or many (⌘/⇧-click in History), order, `-x`, no-commit, merge parent, conflicts to the banner, undo | — | — |
| Reset / undo / reflog | ✅ undo history: go back several steps at once from the branch's reflog (local changes kept), Redo in the notice | — | — |
| Stash | ✅ incl. stashing a single hunk or chosen lines from the diff (the rest stays; files with staged changes are refused); restore a single file from a stash; drop several | — | — |
| Tags | ✅ create lightweight / annotated / signed (message field), push, delete, move (backup ref; pushed tags are rewritten with a lease after asking twice); check out, branch from, merge, show in History, push all, delete on a remote, several at once; same menu on History tag labels | — | — |
| Remotes | ✅ list with fetch/push URLs; add / rename / remove (names the tracking branches affected) / change fetch or push URL, validated as you type; prune on fetch per remote; fetch one remote | — | — |
| Submodules | ✅ Branches › Submodules: path, URL (flags a changed URL), recorded vs checked-out commit, modified / untracked / not-initialised badges; init + update recursively (per-submodule progress, failures listed with Retry), sync URLs, open in Committo, reveal in Finder; add a submodule (URL, folder, branch), remove one (names uncommitted or unpushed work first; history stays in .git/modules), toggle to keep submodules in step on pull and switch (`submodule.recurse`) | — | — |
| Repo maintenance | ✅ gc, repack, prune, fsck from Branches › ⋯ and ⌘K with before/after size and plain-language findings; orphan branch (files kept or removed with a snapshot); sparse checkout and partial-clone filter for an existing repo; git notes, `.mailmap` and `.gitattributes`; export ZIP, patch, bundle | — | — |
| Worktrees | ✅ list, open, agent dispatch; add (new branch, existing branch, commit), lock with reason, move, remove that protects uncommitted changes, prune missing folders | — | — |
| Git LFS | ✅ Branches › Git LFS: track (lockable) / untrack patterns via `git lfs track/untrack`, set up the filter in a clone, download missing files with per-file progress, locks list with lock / unlock and confirmed force-unlock; git-lfs missing is said plainly with Install (Homebrew) / copy command; after an on-demand clone a notice gives the LFS size and offers the download; Clean up old local files (`git lfs prune`, preview of count and size, verified against the server) | — | — |
| Pull requests | 🟡 GitHub/GitLab list and review; create from a branch (title and body suggested from its commits, push first when needed, draft); merge with the methods the provider supports; inline review comments on any changed line, approve / request changes (GitHub both, GitLab approve), link an issue (“Closes #n”); issues for GitHub/GitLab (filter by state, label, text; create; comment; Issue to agent on `agent/<n>-<slug>` in its own worktree); “Ready to merge?” card (mergeability, checks, approvals, ruleset, local CI, agent review, agent test, security scan); agent test in a throwaway worktree with “Add tests to PR”; Bitbucket Cloud list, read and comment (create, merge, issues and verdicts hidden) | — | — |
| Working-copy extras | ✅ clean with a dry-run checklist and sizes (untracked / ignored / folders), rename/move/delete, restore a file from a commit (in place or as a new file); snapshots first, Undo and Time Machine restore | — | — |
| External diff/merge tools | ✅ merge tool for conflicts; external diff tool (FileMerge, Kaleidoscope, Beyond Compare, VS Code, Cursor, Zed, DeltaWalker or a custom command) from any diff | — | — |
| Identities / config | ✅ identity profiles (name, email, signing) applied per repository, suggested by remote or folder; hooks view with turn off/on and skip once for a commit or push; Settings › Aliases (global or per repository) | — | — |
| Git-flow | ✅ set up (git-flow's own config keys), start feature / release / hotfix, finish with conflicts checked first, version tag, undo | — | — |
| Patches | ✅ copy or save commits as patch files; apply a file or the clipboard with preview (files, commits, applies cleanly or with 3-way), to files, staged, or as commits (`git am`, stops on conflicts like a rebase) | — | — |
| Bisect | ✅ guided bisect: start from History or ⌘K, banner with steps left, good / bad / skip, automatic run with a test command, an agent as the test (each step in a throwaway worktree), end returns to the start | — | — |
| Shortcuts help | ✅ ⌘/ (Help menu, ⌘K): every shortcut, filterable | none | done |

**Reachability rule:** an action counts only when it can be reached from the pane where a user looks for it (button, multi-selection, right-click or keyboard), not only from ⌘K or another pane.

## Backlog to close the gap (in order)

1. ~~**M2 built-in 3-way merge editor** (P0)~~: done (`MergeEditorSheet`, `MergeDocument`, `ConflictResolution.swift`). No P0 left.
2. ~~**Merge preview** (P1)~~: done (`MergeSheet`, `GitRepository.previewIntegration(_:mode:)`, `integrate(_:mode:)`; tested equal to the real fast-forward, merge commit, squash and rebase).
3. ~~**Commit composer** (P1)~~: done (`CommitComposer.swift` in Core and Views/Changes): templates, co-authors, message history, signoff, subject checks, fixup/squash, empty commit.
4. ~~**Branch and remote management** (P1)~~: done. Switch sheet (`SwitchSheet`, `switchPreview` / `switchTo`), detached-HEAD banner, Remotes section with upstream (`Remotes.swift`), tag sheet with annotated / signed / move (`TagManagement.swift`).
5. ~~**Working-copy extras** (P1)~~: done (`WorkingCopy.swift`; `CleanSheet`, `FileActionSheet`, `RestoreFileSheet`, `MultiPickSheet`). Clean with dry run, rename/move/delete, restore a file from a commit, multi-commit cherry-pick/revert.
6. ~~**Submodules and LFS screens** (P1)~~: done. Submodules and Git LFS sections in Branches (`Submodules.swift`, `LFS.swift`, `Views/Submodules/SubmodulesLFSView.swift`), LFS size prompt and install offer after clone.
7. ~~**Diff upgrades** (P1)~~: done (`DiffUpgrades.swift`, `Views/Components/DiffUpgradeViews.swift`, `CompareSheet`). Side-by-side layout with changed-span highlight (one switch for every diff), image diff (side by side, swipe, onion skin), compare two branches (since fork point or tip to tip), content search (`-S` / `-G`) in History, History filters remembered per repository.
8. ~~**GPG / 1Password signing and identity profiles** (P1)~~: done (`Signing.swift`, `Identity.swift`, `Hooks.swift`; Settings → Signing and Identities, `RepoSetupSheet`). GPG and 1Password signing, per-repository identity profiles with suggestions, hooks view (turn off/on, skip once for a commit or push).
9. ~~**P2 polish** (P2)~~: done.
   - Repo groups and pinning, multiple windows (`RepoSection`, `Views/Sheets/RepoWindowViews.swift`, `WindowManager`).
   - Worktree add/remove (`Worktrees.swift`, Branches → Worktrees).
   - Git-flow presets, external diff tool (`GitFlow.swift`, `ExternalDiffTool.swift`).
   - Bisect, patch apply (`Bisect.swift`, `Patches.swift`, bisect banner, Apply patch sheet).
   - Shortcut help (`ShortcutsSheet`, ⌘/).

10. **Branch lifecycle and restack** (SPEC §7.12): done in Core and Branches. Merged detection (provider PR, then git ancestry, patch-equivalence, squash tree check, upstream gone), safe vs needs-a-look, Clean Up sheet, offer after an in-app PR merge, 30-day deletion log with restore in Time Machine, and Rebase --onto for stacks (backup refs, lease push, PR retarget, conflict stop and resume).

After the P1 items, Tower parity is done. Product milestones M3–M6 (PRs and CI, repo wizard, action registry and MCP tiers, updates and beta) continue as in `SPEC.md` §14.

## UX rules every new screen follows

- **Buttons:**
  - Every button that starts work is an `ActionButton` / `RowAction` keyed to its operation: spinner while it runs, second click ignored, disabled when it can't run, tooltip says why.
  - Icon-first: SF Symbols with tooltips, text only where the words carry meaning (Commit, Apply, Continue). Menus and context menus carry icons too.
- **Repository writes:** they queue one at a time (`OperationCenter`), so clicks never race on `index.lock`.
- **Long work:** anything that can take more than a moment shows in the activity bar with progress, elapsed time after 2 s, and Cancel when cancellable.
- **Failures:** non-blocking notices with a plain title, the next step, and raw git output behind "Details". No modal alerts for errors.
- **Destructive actions:** confirm, and say what is lost and how to get it back. Names are asked for, never invented.
- **Loading:** panes show a loading state until their data is in; "empty" is only shown when it is true.
- **Hit targets:** at least 24 pt (rows 26–34 pt); whole rows and tiles are clickable, not just the glyph.
