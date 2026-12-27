# Vision coverage

Every request made so far, mapped to where it appears. Legend: **M** = in the mockup, **S** = in the spec, **Code** = what exists today (everything compiles and Core is tested; the app is in daily use), **–** = not covered. Updated after M5.

| # | Request | Mock | Spec | Code today |
|---|---|---|---|---|
| 1 | Native Mac app, Swift | – | §2 | Done: app builds and runs (macOS 14+) |
| 2 | Menu-bar popover with arrow, recent repos, quick actions | 1 | §3.1 | Done |
| 3 | **PR and issue counters on most active repos (popover)** | 1 | §3.1 | Done: repositories ranked by commits plus PR and issue updates of the last 30 days, a six-point sparkline per row, open PR and issue counters for the six most active (GitHub, GitLab), cached with stale-while-revalidate, header totals, click opens the list; counts and `activity_30d` in `list_recent_repos` (`HostedCITests`, `AmbientCITests`). Sparklines and ranking clicked through; counters not checked against a live provider |
| 4 | OAuth and tokens for popular providers, gh auth | 8, 12 | §10 | Done (gh, device flow, tokens; Keychain) |
| 5 | MCP server for agents; **all features MCP-exposed** | 7 | §11 | Done (M5): 148 registry actions generate every MCP tool (`ActionRegistry`, `Sources/CommittoCore/MCP`); read / write / destructive tiers enforced per call (destructive off by default and needs `confirm: true`); JSON-schema validation; bounded audit log; Settings → MCP; 74 of 76 built catalog rows exposed (the two left are an external diff tool, which starts a program, and visual side-by-side/image diff); per-agent scopes, in-app confirmation prompt, HTTP transport, resources and prompts; ⌘K, the toolbar Actions menu and its forms are generated from the same registry |
| 6 | Agent lens view (what every agent is doing, per branch) | 6, 9 | §8 | Done (batched scan) |
| 7 | PR deep dive: security scan, agent review | 4, 11 | §7 | Done (GitHub/GitLab) |
| 8 | PR hooks into local CI, agent review, **agent test** | 4 | §7.2–7.3 | Done: the ready-to-merge card runs local CI (`act`), agent review and agent test, and can push the tests to the PR |
| 9 | Claude headless CLI; other agents via MCP bridge and API (Command Code, dsh…) | 6, 12 | §8.2 | Done |
| 10 | Full-featured git client and advanced workflows | 2, 3, 9, 10 | §4, §13 | Most of it: see `TOWER-PARITY.md` and the App column in `GIT-OPERATIONS.md` |
| 11 | Visualization | 9, 11 | §4.4, §4.8 | Done (graph, heatmap, charts) |
| 12 | Modern UI, easy for vibe coders | 13 | §3.3 | Partial: plain-language ⌘K, notices, icon-first UI; guided mode not built |
| 13 | Icon | – | §2 | Done |
| 14 | Local CI runners like act; MCP link; LAN server option | 4, 12 | §7.2 | act runner built; LAN server compiles, untested |
| 15 | Mockup + spec first | all | all | Done |
| 16 | Self-update | 1, 8 | §12 | In progress (M6): Sparkle 2 wired in (launch + 24 h checks, background download, install on quit or from the popover banner, stable/beta channels, Settings → Updates); `update_check` / `update_install` MCP actions; version, channel, downgrade, appcast and safe-to-update logic tested (`UpdateTests`); `bundle.sh` signing/notarization and `make-appcast.sh`, `release.yml` written but never run. Needs the credentials, feed host and a second Mac in `docs/RELEASE.md` |
| 17 | Built-in diff and merge tool | 2, 3 | §5 | Done (M2): 3-way merge editor, unified and side-by-side diffs, image diff, external tools. Diffs mark moved lines (within a file), colour syntax (built-in lexer) and can hide whitespace changes (`DiffReadingTests`) |
| 18 | **AI link in diff and merge** | 2, 3, 9, 10 | §5.4 | Done: AI suggestion per conflict hunk; ✦ explain and ask on diffs and conflicts, showing what is sent on first use per repository |
| 19 | Pull PRs and issues, local management | 4, 10 | §7.1 | Done for GitHub/GitLab: PR list/files/review, inline comments, approve/request changes, issues (list/filter, create, comment, Issue to agent, link PR); Bitbucket list/read/comment/merge; Gitea and Forgejo PRs, reviews, merge and issues; `pr/<n>` checkouts in their own worktree and offline browsing of synced PRs (`PullRequestCheckout`, `pr_checkout`; mock-server and local-remote tests, not run against a live Bitbucket or Gitea) |
| 20 | New repo: main branch, rulesets/protection | 5 | §6.2–6.3 | Done (M4): New Repository wizard (menu ⇧⌘N, ⌘K, welcome tile, popover); Solo/Team/Strict presets; per-provider capability model and "what will exist" preview; GitHub rulesets, GitLab protected branches and project settings, Bitbucket branch restrictions; per-rule results. `RepoWizardTests` |
| 21 | Auto license, .gitignore, README and other setup | 5 | §6.4 | Done (M4): README by stack, SPDX license picker (auto-picked; short licences full text, long ones notice plus link), .gitignore from stack and engine scan, CONTRIBUTING, SECURITY, CODEOWNERS, editorconfig, PR template, Dependabot or Renovate, starter CI (names fill required checks), LFS rules, AI-drafted README (prompt shown, reviewed before writing, template as fallback), one local `act` run of the generated GitHub workflow (`LocalCI`; says when act or Docker is missing). The starter CI passes on an empty project in every language (checked with `act`; Swift directly on the Mac) and builds and tests once sources exist. The wizard and the CI Runners pane share one run setup (`ActRunner.forThisMac`): no image prompt, macOS jobs on the host, containers in the Mac's architecture, Colima-style Docker contexts found. `RepoWizardChecksTests`; live GitHub test written, not yet run |
| 22 | Create local repo, import, clone | 1, 5 | §6.1 | Done (init, Add Project, clone, fork) |
| 23 | Signing and the usual git flows | 2, 8, 9, 10 | §4, §9 | Partial: SSH signing done; GPG/1Password not built; flows done |
| 24 | Canvas view of the mock | – | – | done |
| 26 | **Merge options visualize how commits land on main; educational for students** | 14 | §7.6, §3.4 | Done: before/after graph per mode in the local Merge sheet and in the pull request merge card |
| 27 | **Tags, tag management, releases** | 15 | §7.8 | Partial: tags create/push/move/delete; tag timeline (signed state, commits since previous, release and downloads), release draft (bump from conventional commits and PR labels, grouped notes, ✦ polish, checks) and publish to GitHub and GitLab (`Releases.swift`, `ReleasesSheet`; `release_list` / `release_draft` / `release_publish`), tested with a mock server and a bare remote. Not built: artifact upload, notarization status, checksums, appcast |
| 28 | **Light, fast, effective, a delight** | 14 (keyboard, instant preview) | §16 | Core budgets met and measured (`Scripts/bench.sh`, see QUALITY.md); UI budgets (popover, launch, scrolling, idle memory) not measured |
| 29 | **Better logo than a generic "C"** | 18 | §2 | Done |
| 30 | **CI status highlighted: running, local, remote, self-hosted** | 1, 15 | §7.9 | Partial: act + LAN runner; GitHub Actions and GitLab CI runs on the CI screen (jobs, steps, log tail, polling backoff, re-run, cancel; `ci_status`, `ci_logs`, `ci_rerun`, `ci_cancel`; `HostedCITests` against a mock server). Ambient status: popover "Live now" card (runs and working agents), sidebar footer in every window, menu-bar icon spinner and red dot, red PR counter; covers runs this app starts (CI pane, PR card, wizard, MCP over HTTP) and hosted runs of the six most active and open repositories (`AmbientCITests`; local runs clicked through with a stand-in `act`, hosted and LAN runs not checked live). Not built: webhooks, ETA and progress, runner health, the all-runners board; runs started by `committo mcp` in its own process do not appear |
| 31 | **SecurityCage integration: setup, install, auto-appearing scan, pinned latest, updates** | 4, 5, 13, 16 | §7.10 | Engine done and tested live; app: Settings → SecurityCage (enable, update on request, roll back, remove), auto-scanning PR card and a merge-gate row. Not built: first-run and new-repo wizard offers, daily update check, auto-update, workflow bump PR, "Fix with agent" (the fix prompt can be copied), Deep scan / Prove levels |
| 32 | **Tailscale: local machines/servers connect as CI runners; setup automated in-app** | 15, 16, 12 | §7.11 | – (mock and spec only) |
| 33 | **Managing branches whose PRs are merged** | 10 | §7.12 | Done in Core and app (`BranchCleanup.swift`, `Restack.swift`, Branches → Clean Up, Time Machine → Deleted branches); settings screen for auto-clean modes, weekly sweep counter, remote auto-delete tier and MCP tools not built |
| 34 | **GitHub Pages so the mockup and screenshots can be shared** | – | README | site built in `docs/`; needs the one-time Pages setting |
| 35 | **All git operations: cherry-pick, interactive rebase, reset, force push and the rest** | 6, 7 (new) | §4.9, GIT-OPERATIONS.md | Catalog of 69: 28 done in the app, 19 partly, 22 not yet (see `GIT-OPERATIONS.md`) |
| 36 | **Everything tested; memory management** | – | §16, QUALITY.md | 653 Core tests under sanitizers on macOS and Linux; engine tests; app checked by hand |
| 37 | **Apache 2.0 license; no pricing yet** | – | §15 | Done |
| 25 | main branch, protected; Apache 2.0; README with agent prompt, logo, screenshots | – | – | main protected; README, LICENSE, agent prompt done |

## Screens in the mockup (21)

1 Menu bar · 2 Changes · 3 Diff & merge · 4 PRs & issues · 5 New repo · 6 Agent Lens · 7 MCP surface · 8 Updates & signing · 9 History & graph · 10 Branches & stacks · 11 Insights & security · 12 Accounts, agents & CI · 13 First run & ⌘K · 14 Merge preview · 15 CI live · 16 Tailscale runners · 17 SecurityCage · 18 Tags & releases · 19 Logo

## Remaining mock screens

Screens still to mock, from the App = "no" rows in `GIT-OPERATIONS.md`, in backlog order (`TOWER-PARITY.md`):

1. **Merge editor details and merge preview** (M2): hunk choices, AI suggestion, how commits land.
2. **Pull request: create and review** (M3): create form, inline comments, suggested changes, approve / request changes.
3. **Issue: detail and create** (M3): labels, linked PRs, start an agent on it.
4. **Working-copy extras:** clean untracked with a dry-run list, rename/move/delete, restore a file from a commit, apply patch.
5. **Remotes, submodules and LFS:** remote add/rename/URL; submodule list; LFS track, locks, fetch missing, size prompt.
6. **Recover:** remove a file or secret from all history, rerere.
7. **Search and compare:** content search (pickaxe, grep), range-diff, compare branches.
8. **Bisect:** guided good/bad, optionally with an agent test as the oracle.
9. **Repo settings:** hooks, identity profiles and aliases, git-flow, maintenance (gc, fsck), notes, mailmap, attributes, export.
10. **Smaller pieces:** rename/delete conflict card, image diff, multiple windows, repo groups.
