<p align="center">
  <img src="docs/assets/logo.svg" width="128" alt="Committo logo">
</p>

<h1 align="center">Committo</h1>

<p align="center">
  A native macOS git companion for people who build with AI agents.<br>
  Menu-bar popover · built-in diff &amp; merge with AI help · PRs and issues with local CI and agent review · every feature exposed over MCP.
</p>

<p align="center">
  <a href="https://kalahroudi.github.io/Committo/">Live preview</a> ·
  <a href="design/SPEC.md">Spec</a> ·
  <a href="design/mockup/index.html">Mockup</a> ·
  <a href="design/COVERAGE.md">Coverage</a> ·
  <a href="design/GIT-OPERATIONS.md">Git operations</a> ·
  <a href="design/QUALITY.md">Quality plan</a> ·
  <a href="design/TOWER-PARITY.md">Tower parity</a> ·
  <a href="LICENSE">Apache 2.0</a>
</p>

## Prompt for coding agents

Paste this into Claude Code, Codex, Cursor or any agent that has access to this repo on a Mac.

```text
You are continuing development of Committo, a native macOS git client (Swift 5.9+, SwiftUI, macOS 14+).

Read first, in order: README.md (status table), design/SPEC.md (product + technical spec),
design/mockup/index.html (approved screens; open in a browser), Package.swift.

Ground rules
- Modules: CommittoCore (Foundation-only; must build and test on Linux and macOS), Committo (SwiftUI app,
  macOS only), committo-cli. Keep UI logic out of Core.
- Run `swift build && swift test` before every commit. Do not mark work done on code you have not compiled.
- Every user-facing action goes through the single action registry (SPEC section 11) so it is automatically
  a button, a command-palette entry and an MCP tool, with a JSON schema and a risk tier (read/write/destructive).
  Destructive tools stay disabled for agents by default.
- Never embed secrets or OAuth client secrets. Tokens live in the Keychain.
- AI features are read-only until the user clicks Apply. Show what context will be sent on first use.
- Shell out to the system `git`; do not reimplement git.
- Work in small PRs against `main`. `main` is protected: open a PR, wait for CI (core-linux, app-macos), sign commits.

Current state: M0, M1, M1.5 (daily driver to replace Tower) and M2 (built-in 3-way merge editor) are done: the app builds, launches and is used daily;
Core has 669 tests (real git, plain and under ASan/TSan/UBSan; Linux with strict concurrency); the Rust engine
(`engine/`) handles large projects. See the status table below and design/TOWER-PARITY.md. Merge preview, the commit composer and branch and remote management (switch sheet, detached-HEAD banner, remotes, annotated and moved tags) are done too. M4 (repo wizard and rulesets), M5 (action registry and MCP tiers) and most of M3 (PRs, issues, gates) are done. M6 (SPEC section 12) is started: Sparkle updates, release scripts and workflow exist; notarization and the public beta need credentials (docs/RELEASE.md). Run Scripts/ci-local.sh before pushing.

Then proceed with M6. After each milestone update the status table in README.md and add tests for any
logic that does not need a UI. Ask before changing anything under design/SPEC.md sections 1 and 11.
```

## Screenshots

These are mockups of the intended UI (see [design/mockup](design/mockup/index.html)). The app builds and runs from source; there is no signed release yet (M6).

<table>
  <tr>
    <td width="50%"><img src="docs/screenshots/popover.png" alt="Menu-bar popover"><br><sub><b>Menu-bar popover</b>: PR and issue counters for your most active repos</sub></td>
    <td width="50%"><img src="docs/screenshots/merge.png" alt="Merge tool with AI help"><br><sub><b>Diff &amp; merge</b>: 3-way merge with an AI link</sub></td>
  </tr>
  <tr>
    <td><img src="docs/screenshots/prs.png" alt="Pull request with local CI and agent review"><br><sub><b>Pull requests</b>: local CI, agent review, agent test, security</sub></td>
    <td><img src="docs/screenshots/new.png" alt="New repository wizard"><br><sub><b>New repo</b>: main branch, rules, license, README, CI</sub></td>
  </tr>
  <tr>
    <td><img src="docs/screenshots/changes.png" alt="Changes and commit"><br><sub><b>Changes</b>: line-level staging, AI commit message, signing</sub></td>
    <td><img src="docs/screenshots/lens.png" alt="Agent Lens"><br><sub><b>Agent Lens</b>: what every agent is doing, live</sub></td>
  </tr>
  <tr>
    <td><img src="docs/screenshots/mcp.png" alt="MCP surface"><br><sub><b>MCP</b>: every feature as a tool, with risk tiers</sub></td>
    <td><img src="docs/screenshots/settings.png" alt="Updates and signing"><br><sub><b>Settings</b>: self-update, signing, accounts</sub></td>
  </tr>
  <tr>
    <td><img src="docs/screenshots/history.png" alt="History and graph"><br><sub><b>History</b>: lane graph, agent and signature badges</sub></td>
    <td><img src="docs/screenshots/branches.png" alt="Branches and stacks"><br><sub><b>Branches</b>: stacks, stash, worktrees, compare</sub></td>
  </tr>
  <tr>
    <td><img src="docs/screenshots/insights.png" alt="Insights and security"><br><sub><b>Insights</b>: activity, authorship, hotspots, security</sub></td>
    <td><img src="docs/screenshots/integrations.png" alt="Accounts, agents and CI runners"><br><sub><b>Integrations</b>: accounts, agents, LAN CI runners</sub></td>
  </tr>
  <tr>
    <td><img src="docs/screenshots/first.png" alt="First run and command bar"><br><sub><b>First run</b> and the plain-language ⌘K bar</sub></td>
    <td></td>
  </tr>
  <tr>
    <td><img src="docs/screenshots/mergeviz.png" alt="Merge preview"><br><sub><b>Merge preview</b>: see how commits land on main before you merge</sub></td>
    <td><img src="docs/screenshots/releases.png" alt="Tags and releases"><br><sub><b>Releases</b>: tags, notes, artifacts, one-click publish</sub></td>
  </tr>
  <tr>
    <td><img src="docs/screenshots/ci.png" alt="CI live board"><br><sub><b>CI live</b>: every run on every runner, in one place</sub></td>
    <td><img src="docs/screenshots/securitycage.png" alt="SecurityCage setup"><br><sub><b>SecurityCage</b>: one-click pinned install, updates, auto PR scans</sub></td>
  </tr>
  <tr>
    <td><img src="docs/screenshots/rebase.png" alt="Interactive rebase"><br><sub><b>Interactive rebase</b>: plan on the left, result on the right</sub></td>
    <td><img src="docs/screenshots/rewrite.png" alt="Reset and force push"><br><sub><b>Reset and force push</b>: backups, leases, recovery</sub></td>
  </tr>
  <tr>
    <td><img src="docs/screenshots/tailscale.png" alt="Tailscale runners"><br><sub><b>Tailscale</b>: turn any of your machines into a CI runner, set up by the app</sub></td>
    <td></td>
  </tr>
</table>

A native macOS (SwiftUI, macOS 14+) git companion that lives in your menu bar, built for people who code with agents.

- **Menu-bar popover** (NSPopover, so it has the native arrow pointing at the icon): your most active repos first, with a 30-day activity sparkline and branch / dirty / ahead-behind, hover actions (Terminal, editor, Finder), quick tiles (Open, Clone, Fetch all, Lens, Scan, CI), open PR and issue counters, and a "Live now" card for running and failed CI and working agents. While CI runs the menu-bar icon spins (a red dot marks a failure), and every window's sidebar shows the same status.
- **Main window**: Changes (line/hunk staging, AI commit messages), History (lane-routed commit graph), Branches / stashes / worktrees / tags, Reflog "Time Machine", ⌘K command palette, ⌘Z undo of the last history change.
- **Agent Lens** (built for agents): every branch/worktree attributed to Claude, Codex, Cursor, Copilot, Gemini, Aider, Command Code, Devin…, with live "working" pulse, commit timeline, churn bars. Dispatch an agent into its own worktree and watch tool calls stream in.
- **PR deep dive**: risk score, offline security scan of added lines, check runs, agent review, post as comment (GitHub + GitLab).
- **Security scan**: secrets, risky code patterns, CI/workflow red flags, sensitive files; OSV.dev client for dependency CVEs.
- **Agents**: Claude Code headless (`claude -p --output-format stream-json`), direct APIs (Anthropic, OpenAI-compatible), CLI adapters (Codex, Gemini CLI, Aider, Command Code, dsh — editable templates), and an **MCP bridge** that wraps any MCP server tool as an agent.
- **MCP server for agents** (`committo mcp`): 148 tools generated from one action registry (repos, status, log, diff, branches, stash, tags, push, history tools, releases, branch clean-up, restack, range-diff, history scrub, pull requests, issues, repo wizard, fork, import, identities, aliases, signing, security scan, Agent Lens, local and hosted CI). The same list drives ⌘K and the toolbar **Actions** menu, with a form for actions that take inputs. Three risk tiers (read, write, destructive) you switch in Settings → MCP; destructive is off by default, and each call needs `confirm: true` plus your approval in a Committo prompt; per-agent scopes (tier ceiling, repository allowlist); optional localhost HTTP transport with a Keychain bearer token; resources and prompts; every call is audited.
- **Local CI**: [`act`](https://github.com/nektos/act) integration, plus `committo ci-serve` to turn any box on your LAN into a runner (Bonjour-discoverable, bearer-token auth). PR-card, agent and LAN runs stay in containers in the machine's own architecture and never run macOS jobs on the host; a run that skips a job, or runs none, is reported as failed.
- **Auth**: `gh` CLI reuse / `gh auth login --web`, OAuth device flow (GitHub, GitLab; bring your own OAuth client id), PKCE helper for others, personal access tokens for GitHub, GitLab, Bitbucket, Azure DevOps, Gitea. Secrets live in the Keychain.
- Insights: contribution heatmap, contributors, churn hotspots (Swift Charts / Canvas).

## Build

```sh
(cd engine && cargo build --release)   # optional Rust engine for large projects; the app finds it in engine/target in dev
swift build            # core + CLI on Linux or macOS; app target on macOS only
swift test             # 669 tests incl. real-git integration; COMMITTO_NETWORK_TESTS=1 adds the live tests (the repo wizard one also needs COMMITTO_GITHUB_TOKEN)
Scripts/bundle.sh      # macOS: universal Committo.app in ./dist (generates the icon)
```

`CommittoCore` is Foundation-only and builds/tests on Linux; the SwiftUI app is macOS-only.

## Status — read this

| Area | State |
|---|---|
| Milestones | **M0, M1, M1.5, M2, M4 and M5 done; M3 features done** (PR create, review, merge and gates, issues, offline PR checkouts; memory-pressure response; open: weekly soak, skipped for now). M6 started (Sparkle updates, MCP `update_check`/`update_install`, signing/notarization/appcast scripts and release workflow built; nothing run against real credentials, so notarization and the beta are open). Next: finishing M6 ([SPEC §14](design/SPEC.md)) |
| CommittoCore, `committo` CLI, MCP server, tests | **Compiled and tested** on Linux (Swift 6.0, strict concurrency, ASan/TSan) and macOS (ASan/TSan/UBSan): 669 tests |
| SecurityCage installer (pin, verify, self-test, update, rollback), scan, MCP tools | **Compiled and tested live** against github.com/kalahroudi/securitycage; UI is mock only |
| SwiftUI app, status item, icon script | **Builds, launches and is used daily on macOS** (`Scripts/bundle.sh` → `dist/Committo.app`) |
| `CIServer` (Network.framework) | Compiles; untested |
| Tailscale CI runners | Mock and spec only; not tested against a real tailnet |
| Bitbucket / Azure DevOps / Gitea | Bitbucket: PR list, review, comment and merge (no create). Gitea / Forgejo: PRs, reviews, merge and issues. Azure DevOps: auth and clone only |
| Daily-driver UI: operation states and queue, activity bar with progress/cancel, notices, repo switcher, ⌘1–9 / ⌘K navigation, clone and Add Project sheets, conflict resolution banner, interactive rebase sheet, named branch/tag prompts, reset modes, icon-first toolbar | **Built**; verified by hand on macOS. See [design/TOWER-PARITY.md](design/TOWER-PARITY.md) for what is left |
| Branch and remote management: switch sheet (carry / stash / discard with snapshot) on every switch path, detached-HEAD banner, Remotes section (add / rename / remove / URLs / prune on fetch, set or unset upstream), tag sheet (annotated, signed, move with lease) | **Built**; engine tested (`BranchRemoteTests`); in-app check by hand still to do |
| `committo-engine` (Rust): large-project scan and staging with progress | **Built and tested** (cargo test + Swift tests); bundled universal by `Scripts/bundle.sh`; app falls back to plain git without it |
| History: paging (400 per page, resumable lane layout) and branch / author / path / message filters run by `git log` | **Built and tested** |
| Diff upgrades (Tower parity item 7): side-by-side layout with changed-span highlight, image diff (side by side / swipe / onion skin), compare two branches (since fork point or tip to tip, commits each lacks, files with diffs, merge from there), content search in History (`-S` text, `-G` regex), History filters remembered per repository | **Built and tested** (`DiffUpgradeTests`); in-app check by hand |
| Signing, identities and hooks (Tower parity item 8): sign with an SSH key file, 1Password (`op-ssh-sign`) or GPG (`gpg.program` set to its full path), diagnosis and public key upload (SSH and GPG) to GitHub/GitLab; identity profiles applied per repository and suggested by remote or folder; hooks view (turn off/on, script preview, shared hook folders left alone) and skip once for a commit or push | **Built and tested** (`IdentityHooksTests`, real gpg and ssh-agent); in-app check by hand, 1Password not tested on a Mac that has it |
| Worktrees, patches and bisect (Tower parity item 9, first part): add worktrees (new or existing branch, commit), lock, move, remove without losing changes, prune; apply a patch file or the clipboard with preview, to files, staged or as commits (`git am`), save commits as patch files; guided bisect with good / bad / skip and an automatic test command | **Built and tested** (`WorktreePatchBisectTests`); in-app check by hand |
| git-flow and external diff tool (Tower parity item 9, second part): set up git-flow (its own config keys), start feature / release / hotfix, finish with every merge checked for conflicts first, version tag and undo; open any diff in FileMerge, Kaleidoscope, Beyond Compare, VS Code, Cursor, Zed, DeltaWalker or a custom command | **Built and tested** (`GitFlowDiffToolTests`); in-app check by hand |
| Repositories and windows (Tower parity item 9, last part): pin and group repositories in the switcher (rename, ungroup, remove with Undo), more windows (⌘N, "Open in New Window"), each with its own repository, keyboard shortcut reference (⌘/) | **Built and tested** (`RepoGroupsTests`); in-app check by hand |
| File history (follows renames) and blame sheet, from Changes, History and ⌘K | **Built and tested**; checked on a 50k-line file |
| Push sheet: remote, branch, upstream, tags, force-with-lease with “what the remote loses” preview; pull strategies and per-repo default | **Built and tested** against local bare remotes |
| Everyday actions where you look for them: multi-select, right-click and keyboard in Changes, History and Branches (discard / ignore / resolve many files; squash, drop, export many commits; delete many branches, tags, stashes) | **Built**; engine tested (`FileOpsTests`); menus and ⌫ / Space checked in an off-screen harness, in-app check by hand still to do |
| Stash sheet (message, untracked, keep index, only some files), stash diff, apply / pop / to new branch / drop; select-all, Stash and Restore (keep or delete) in Changes | **Built and tested** |
| Merge preview (SPEC §7.6) | **Built and tested**: Merge sheet replaces direct merge/rebase; pick branch and mode (merge commit, fast-forward only, squash, rebase), before/after mini graph, one-line summary, ahead/behind, commits that get new hashes, files with result diff, conflicts with region counts; live recompute; conflicts open the merge editor, squash prepares the commit message. Opened from Branches (menu or drag onto current), History and ⌘K |
| Fork and sync with upstream | **Built and tested**: Fork sheet (fork → clone → add upstream), Add upstream, Sync with upstream (preview, fast-forward / rebase / merge / reset, backup ref, leased push); verified by hand against local repos |
| M1 quality: batched Agent Lens scan, checked `Sendable` everywhere in Core, undo-equality property tests, catalog coverage check | **Done**; `CatalogCoverageTests` prints the catalog rows still not built |
| Commit composer (Tower parity item 3) | **Built and tested**: `commit.template` and per-repo templates in `.committo/commit-templates/<name>.txt`, co-author picker from `git shortlog` (authors and existing Co-authored-by), trailers parsed and added without duplicates, signoff remembered per repo (`committo.signoff`), message history per repo in Application Support (last 30, failed attempts kept, secrets refused, ↑ recalls), 50/72 subject hints, fixup / squash commits (composer and History menu), empty commit, amend keeping the message |
| Built-in 3-way merge editor (M2) | **Built and tested**: base/mine/theirs read from index stages; diff3 regions with per-hunk mine / theirs / both (either order) / base / edit; whole-file editing; save refuses markers and stages; undo puts the exact conflict back (stages and working file); delete/modify, add/add, binary and >4 MB files handled; AI suggestion per hunk (shows what is sent on first use, applies only on click); `merge-tree` preview matches real merge, squash and rebase. External merge tool kept as an option |
| Working-copy extras: clean untracked/ignored with a dry-run checklist and sizes, rename/move/delete, restore a file from a commit (in place or as a new file), multi-commit cherry-pick/revert (⌘/⇧-click, order, `-x`, no-commit, merge parent) | **Built and tested**: files are snapshotted under `refs/committo/backup/` first; Undo in the notice and “Saved files” in Time Machine restore them; multi-pick conflicts use the banner and merge editor |
| Secret scan of the whole working tree (not history): `committo secrets [path]`, Security pane, ⌘K | **Built and tested** (`EngineJobTests`, engine tests); in-app check by hand still to do |
| Performance budgets (SPEC §16) | `Scripts/bench.sh` measures status, log, graph, clean preview and scans; results in [design/QUALITY.md](design/QUALITY.md). UI budgets (popover, launch, scrolling, idle memory) not measured; not run in CI |
| Advanced workflows | Stacked branches (restack), branch clean-up with PR-based merge detection: built; scheduled auto-clean and self-hosted provider presets not started |
| Agent CLI flags (Codex, Gemini, Aider, Command Code, dsh) | Defaults are best guesses — verify with each tool's `--help` |
| LAN CI runner | HTTP + token only (no TLS); remote runs need the work pushed to `origin` |

## Git feature coverage

Done/partial: clone & accounts (clone options: branch, depth, sparse, LFS modes, submodules with per-item results), status w/ diffs, hunk and line-level staging, SSH commit signing with verified badges, commit/amend with the commit composer (templates, co-authors, signoff, message history, fixup/squash, empty), AI commit messages, discard, ignore, stash, branches/tags/remotes, merge/rebase/cherry-pick/revert, force-with-lease, history search, undo, reflog, worktrees, submodules (engine), dark mode, command-line tool, PRs (GitHub/GitLab).
Also done: conflict resolution (built-in 3-way merge editor, ours/theirs/mark resolved/undo resolution/external merge tool, Continue/Skip/Abort), interactive rebase UI, large-project setup with the Rust engine, history paging and filters, file history and blame, push options and force-with-lease UI, stash with message / partial stash / stash diff, fork and sync UI, clean with dry run, rename/move/delete, restore file from a commit, multi-commit cherry-pick/revert.
Also done: git-flow, external diff tools, LFS size prompt and install offer, identity profiles, GPG and 1Password signing, repository groups, multiple windows and tabs.
Missing: git-svn.

## Share the mockup (GitHub Pages)

The site lives in `docs/`: a landing page with all screenshots (`docs/index.html`) and the clickable mockup as a standalone page (`docs/demo/`). To publish it once:

1. GitHub: **Settings → Pages → Build and deployment → Source: Deploy from a branch**, branch `main`, folder `/docs`.
2. After a minute it is live at **https://kalahroudi.github.io/Committo/** (mockup at `/demo/`).

After editing `design/mockup/index.html`, run `python3 Scripts/build-pages.py` to refresh `docs/demo/index.html` before committing.

## License

Apache License 2.0. See [LICENSE](LICENSE).
