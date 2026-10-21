# Handover

State of Committo at the end of the M1 engine work (2026-10-21). Read this first, then `design/SPEC.md` (§14 is the milestone list), `design/GIT-OPERATIONS.md` (the operation catalog and the safety model) and `design/QUALITY.md`.

## Where things stand

- **M0 done:** the app builds, launches, uses the approved logo in the menu bar and popover.
- **M1 engine work merged to `main`:** process supervisor with tree-kill; streaming parsers with output caps; ring buffers for CI and agent logs; line-level staging; SSH commit signing (setup, verified badges, key upload); clone with LFS modes and submodules; fork and sync; interactive rebase.
- **PR #11 is open and not merged:** reset and force-push flows (`Sources/CommittoCore/Git/ResetFlow.swift`). CI is green on both jobs. Merge it first: `gh pr merge 11 --squash --admin --delete-branch`. **Ask the user before each admin merge**; approval is per PR. This file is committed on that branch, so it reaches `main` with #11.
- **Tests:** about 134 in `CommittoCoreTests` plus 2 in `CommittoAppTests`, all passing in the last local and GitHub runs. Real git is used throughout; nothing is mocked.

## What is engine-only (no screen yet)

This is the biggest gap. **The user cannot reach most of the new work from the app.**

| Area | Engine | UI |
|---|---|---|
| Clone options (branch, depth, filter, sparse, LFS mode, submodules, SSH→HTTPS) | `Git/Clone.swift` | Basic options in the popover Clone sheet only |
| Fork, sync fork | `Git/Fork.swift`, provider `fork` / `isForkReady` | None |
| Interactive rebase | `Git/InteractiveRebase.swift` | None |
| Reset, restore, force push, switch policies, backups | `Git/ResetFlow.swift` (PR #11) | None |
| Line staging | `Git/PatchBuilder.swift` | Done (diff checkboxes) |
| SSH signing | `Git/Signing.swift` | Done (Settings → Signing, history badges) |

None of the new UI has been looked at on screen. I can't take screenshots. The user only said "ui looks fine" about the earlier screens. Ask them to open Settings → Signing, the diff view with line checkboxes, History badges, and the Clone sheet and report what looks wrong.

## Remaining M1 items (SPEC §14)

1. Paged graph layout with a cache.
2. Batched Lens scan.
3. Per-repo write queue.
4. Replace or test the `@unchecked Sendable` spots (the SPEC says 8).
5. Undo-equality tests for every working-copy and history operation. Done so far: line staging, reset/restore, fork sync reset, rebase abort and backup. Not done: stash, cherry-pick, revert, amend, clean, discard of whole files.
6. "Every catalog row has a test" (`design/COVERAGE.md`) is not met.

Suggested order: the user's choice between the structural items (1–4) and building the screens. The last question to them was unanswered.

## Known gaps in what was built

- **Clone:** no LFS size prompt before download, no git-lfs install offer, no `submodule.recurse` offer, no UI for "selected paths" LFS. The real LFS download path has never run (git-lfs isn't installed on the dev machine or in CI); only detection and pointer-file behaviour are covered, and the pointer-file test skips.
- **Fork:** never run against real GitHub or GitLab; only request shapes and the polling loop are tested. No fork-then-clone in one step; no `owner:branch` PRs from a fork.
- **Rebase:** merges in the range are refused. No `rebase --onto`. The randomized test only covers independent commits.
- **Reset / force push:** no `--force-if-includes`; branch protection isn't looked up from the provider (the caller passes it); untracked files aren't snapshotted.
- **Signing:** GPG and 1Password not done; "require signed commits" ruleset (§6.3) not done; key upload never run against a real provider.
- **MCP tools** for clone, fork, rebase, reset and force push (`repo_clone`, `fork_sync`, `rebase_interactive`, `reset`, `push_force_lease`, …) are not wired.
- **Open since M0:** a flaky `testStatusStageCommitLogAndGraph` was seen once and never reproduced (diagnostics added); the "saved to file" link for CI logs; repo discovery is off the main thread but not incremental; untracked files can't be line-staged.

## How to work in this repo

- **Local CI first:** `Scripts/ci-local.sh all` runs the Linux job through `act` (Colima) and the macOS job natively with address, thread and undefined sanitizers. It takes a few minutes. Run it before pushing.
- **Build only inside `~/Committo`.** The user does not want stray files in `~`. Tests use temp dirs and clean up after themselves.
- **Layout:** `CommittoCore` (Foundation-only; builds and tests on Linux, strict concurrency with warnings-as-errors in CI), `committo-cli`, `CommittoApp` (SwiftUI, macOS only), tests in `Tests/`. Everything shells out to the system `git` through `ProcessSupervisor` / `Shell`.
- **Case-insensitive filesystem:** the app target is `CommittoApp`, not `Committo`, to avoid a clash with the `committo` CLI product. `Scripts/bundle.sh` still produces `Committo.app`.
- **Testing conventions that paid off:**
  - Tests that touch git set `HOME` and `GIT_CONFIG_GLOBAL` to a temp dir and restore them in `tearDown`.
  - XCTest autoclosures can't contain `await`; hoist the call into a `let` first.
  - Check that a guard test can fail: break the guard on purpose, see the test fail, restore. This caught real bugs earlier (the signal-mask SIGTERM bug) and confirmed the lease, drop and restore tests.
  - New engine files are untracked until committed, so `git checkout <file>` will not undo an experiment on them. Copy the file aside first.
- **Safety model** (`design/GIT-OPERATIONS.md`): preview, snapshot first (`refs/committo/backup/<stamp>-<label>-<sha7>`, 30 days), force push only with a lease on the SHA the user reviewed, name the loss in the button text. New destructive operations must follow it.

## Git, signing and merging

- Remote: `github.com/kalahroudi/Committo` (Apache-2.0). `main` is protected; a normal merge is blocked, so merges use `gh pr merge N --squash --admin --delete-branch`, **with the user's explicit approval for each PR**. The ruleset itself was never read (the read was denied), so I don't know exactly what it requires.
- Commits are signed with `~/.ssh/committo_signing` (registered on GitHub as a signing key) and are made as `kalahroudi`. Squash merges done on GitHub are signed by GitHub, so locally `git log --format=%G?` shows `N` for them unless the repo is set to verify with SSH.
- The user has not turned signing on globally. The Signing tab in Settings does that when they click "Turn on signing".
- Commit and PR trailer lines: see the attribution reminder in the session (Co-Authored-By for commits; the "Generated with Claude Code" line for PR bodies).

## Memory

Two notes exist in the assistant's memory directory (`run-local-ci-before-push`, `committo-repo-hygiene`). They are not in the repo. The rules they hold are repeated above.
