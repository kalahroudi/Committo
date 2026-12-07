# Replacing Tower: parity and gaps

Goal: use Committo as the daily git client instead of Tower. This lists what a Tower user reaches for, where Committo stands, and what is left, in the order it blocks switching.

**Legend:** ✅ built and tested · 🟡 partial (what's missing is named) · ❌ not built
**Priority:** P0 blocks daily use · P1 noticed within a week · P2 nice to have

Last updated with the "daily driver" pass: Rust engine, operation states, conflict resolution, clone/add-project sheets, interactive rebase UI.

## Where Committo is already ahead

- **Large projects.** `committo-engine` (Rust) scans 150k files in ~0.3 s using ~10 MB, suggests `.gitignore` entries (node_modules, build output, venvs) and Git LFS patterns *before* the first commit, then stages with live "n of total" progress at background CPU/IO priority. Tower shows a frozen window for minutes and can balloon in memory on the same folder.
- **Bounded memory.** Status keeps at most 5,000 rows (totals stay exact), diffs are capped per file, git output is streamed with caps, logs are ring buffers.
- **Agents and MCP.** Agent Lens, AI commit messages, PR review, MCP server. Tower has none.
- **No licence server.** Apache 2.0.

## Parity table

| Area | Tower | Committo | Priority | Gap |
|---|---|---|---|---|
| Open / recent repos | ✓ | ✅ searchable switcher (⇧⌘O), popover, ⌘K | — | — |
| Clone | ✓ | ✅ sheet with folder picker, shallow, branch, submodules, LFS mode, progress, cancel | — | Pick from account repo lists (P1) |
| Add existing folder / init | ✓ | ✅ Add Project: scan, ignore suggestions, LFS, large-repo settings, staged first commit with progress | — | — |
| Repository groups / favourites | ✓ | ❌ | P2 | Pin + groups in the switcher (`RepoStore.togglePin` exists) |
| Multiple windows / tabs | ✓ | ❌ | P2 | One window per repo |
| Status, stage/unstage files | ✓ | ✅ per-row spinners, stage all with progress | — | Tree view for folders (P1) |
| Hunk and line staging | ✓ | ✅ | — | — |
| Discard | ✓ | ✅ with confirmation | — | — |
| Commit, amend | ✓ | ✅ message kept until git accepts it | — | Commit templates, co-author picker, message history (P1) |
| Signing (SSH/GPG) | ✓ | 🟡 SSH done | P1 | GPG and 1Password signing |
| Fetch / pull / push | ✓ | ✅ live state, ahead/behind badges, publish for new branches, plain-language errors; push sheet (⌥-click / chevron / ⌘K “Push to…”): remote, remote branch, upstream, tags, force-with-lease that lists what the remote loses first (never plain `--force`, old tip kept as backup ref); rejected pushes say why (rewritten here → “Push with lease…”, remote ahead → pull buttons); pull chevron: rebase / merge / ff-only and per-repo default (`pull.rebase`) | — | Push several branches at once (P2) |
| Auto-fetch | ✓ | ✅ every 5/10/30 min or never | — | — |
| History graph | ✓ | ✅ lane graph, signatures, agent badges; pages of 400 on scroll with a resumable lane layout; branch / author / path / message-or-hash filters run by `git log` (debounced, superseded queries cancelled) | — | Path filter shows a flat list (no simplified-history graph); remember filters per repo |
| Commit details | ✓ | ✅ with loading state | — | Side-by-side diff, image diff (P2) |
| File history / blame | ✓ | ✅ sheet from Changes/History context menus and ⌘K: history follows renames with per-commit diffs; blame gutter (hash, author, age, colour bands), blame before a change, jump to History; 100k-line cap | — | Blame ignoring whitespace/moves (`-w -M -C`) (P2) |
| Branches: create/switch/rename/delete | ✓ | ✅ named prompts, double-click to switch, safe delete then confirm force | — | Drag-and-drop merge/rebase (P2) |
| Remote branches | ✓ | ✅ check out as tracking branch, delete on remote | — | — |
| Merge / rebase | ✓ | ✅ | — | Merge preview before running (mock exists) (P1) |
| Conflict wizard | ✓ | ✅ in-progress banner (Continue/Skip/Abort), use mine/theirs, mark resolved (refuses markers), merge tool | — | Built-in 3-way merge editor (M2) |
| Interactive rebase | ✓ (drag in history) | ✅ plan sheet: reorder, pick/reword/edit/squash/fixup/drop, autosquash, preview, backup; “Push with lease…” offered when rewritten commits were already pushed (lease on the SHA seen before the rebase) | — | — |
| Cherry-pick / revert | ✓ | ✅ | — | Multi-commit selection (P2) |
| Reset | ✓ | ✅ soft/mixed/hard with plain wording | — | — |
| Undo | ✓ (⌘Z) | ✅ ⌥⌘Z (plain ⌘Z stays text undo) | — | Undo for more than the last history change (P1) |
| Stash | ✓ | ✅ sheet (message, untracked, keep index, only selected files); list with branch/date/file count; diff incl. untracked; apply/pop/to new branch/drop; conflicts go to Changes | — | Stash individual hunks (P2) |
| Tags | ✓ | ✅ create (named), push, delete | — | Annotated tag message field (P2) |
| Reflog | ✓ | ✅ Time Machine | — | — |
| Submodules | ✓ | 🟡 clone and update in engine | P1 | Submodule list with update/open |
| Worktrees | ✓ | 🟡 list and open | P2 | Add/remove UI (engine done) |
| Git LFS | ✓ | 🟡 clone modes, track at setup | P1 | Lock/unlock, size prompt after fetch |
| Git-flow | ✓ | ❌ | P2 | Branch naming presets |
| Pull requests | ✓ | 🟡 GitHub/GitLab list and review | P1 | Create PR from branch, merge, Bitbucket |
| External diff/merge tools | ✓ | 🟡 `merge.tool` for conflicts | P2 | Diff tool setting, open any file in it |
| Command palette | Quick Actions | ✅ ⌘K, arrow keys, running state | — | — |
| Keyboard navigation | ✓ | ✅ ⌘1–9 panes, ⇧⌘F/L/P, ⌥⇧⌘P push options, ⌘R, ⌘O | — | Shortcut list in Help (P2) |
| Patches | ✓ | 🟡 copy commit as patch | P2 | Apply patch file |
| Git config / identities | ✓ | 🟡 signing tab | P1 | Per-repo identity profiles |

## What to build next (in order)

1. ~~**History paging and filters** (P0)~~: done (`HistoryStore`, `CommitGraph.Layout`, `GitRepository.history`).
2. ~~**File history and blame sheet** (P1)~~: done.
3. ~~**Push options** (P1)~~: done — push sheet, force-with-lease with loss preview, lease offers after rebase and rejected pushes, pull strategies and per-repo default.
4. ~~**Stash with message, stash diff, partial stash** (P1).~~ Done.
5. **Built-in merge tool (M2, next)**: 3-way compare of base / mine / theirs per conflict, pick or combine hunks, edit the result, AI suggestion; replaces the external merge tool (`SPEC.md` §5).
6. **Merge preview** (P1): mock 3b exists; runs `merge-tree` without touching the work tree (shares the M2 diff engine).
7. **Commit composer extras** (P1): templates, co-authors, message history.
8. **Repo groups and pinning** (P2), multiple windows (P2), then M3–M6 as in `SPEC.md` §14.

## UX rules every new screen follows

- Every button that starts work is an `ActionButton` / `RowAction` keyed to its operation: spinner while it runs, second click ignored, disabled when it can't run, tooltip says why.
- Writes to a repository queue one at a time (`OperationCenter`), so clicks never race on `index.lock`.
- Anything that can take more than a moment shows in the activity bar with progress, elapsed time after 2 s, and Cancel when cancellable.
- Failures are non-blocking notices: plain title, next step, raw git output behind "Details". No modal alerts for errors.
- Destructive actions confirm and say what is lost and how to get it back. Names are asked for, never invented.
- Panes show a loading state until their data is in; "empty" is only shown when it is true.
- Hit targets are at least 24 pt (rows 26–34 pt); whole rows and tiles are clickable, not just the glyph.
