# Quality plan: testing, memory, release gates

"Bug free" is not a claim anyone can make. The goal is narrower and checkable: **every operation has a test, every risky invariant has an automated check, memory and process growth are measured continuously, and nothing ships if a gate is red.**

## Where we are today

- 638 tests in `CommittoCoreTests` (plus app tests). They use real git throughout and run on macOS plain and under address, thread and undefined-behaviour sanitizers, and on Linux with strict concurrency, ASan and TSan. Two network tests are opt-in.
- `committo-engine` (Rust) has `cargo test`, clippy and fmt in CI.
- The app is built, bundled and used daily. UI behaviour is checked by hand; there are no automated UI tests yet.
- Every git operation's status (App / Engine / Mock) is in `GIT-OPERATIONS.md`. `CatalogTests` adds a real-git test per catalog row that had none.
- Run `Scripts/ci-local.sh` (macOS, Linux via act, engine) before pushing. GitHub CI runs core-linux, app-macos and engine.

## Known risks in the current code

Found by reading the code. Each became a test first, then a fix; all nine are fixed. New risks go here as they are found.

| Risk | Where | Fix | By |
|---|---|---|---|
| Whole output of `git log/diff/blame` is buffered in memory | `Shell.run` (unbounded buffer) | Stream and parse incrementally; hard cap with "truncated" result | M1 — **done**: `Shell.records`, `StatusParser`/`DiffParser`, 64 MB run cap, 20k-line file cap, 32 MB diff cap |
| Process cancel kills only the direct child; agents and `act` spawn trees | `Shell.stream`, `MCPClient.stop` | One `ProcessSupervisor` owns every child, uses process groups, kills the tree on cancel, timeout and app quit | M1 — **done**: `ProcessSupervisor` (`Shell` and `MCPClient`) |
| CI log and agent console lines grow forever | `CIModel.log`, `AgentRunModel.lines` | Ring buffer (about 5,000 lines) with a "saved to file" link | M1 — ring buffers **done** (`RingBuffer`: CI 5,000, console 2,000); "saved to file" link still open |
| Filesystem scan runs on the main actor at launch | `AppModel.bootstrap` → `RepoStore.discover` | Move off the main actor, cancellable, incremental results | M0 — **done** (off-main; not yet incremental) |
| Graph layout holds per-row lane arrays for every commit | `CommitGraph.layout` | Page by range, cache by commit range, release off-screen rows | M1 — **done**: `HistoryStore` pages 400 commits at a time with a resumable `CommitGraph.Layout` (page N equals the whole-range layout, tested) |
| Lens scan spawns many git processes per refresh | `AgentLens.scan` | Batch with one `for-each-ref`/`log` call; bounded concurrency | M1 — **done**: one `log --boundary` over all tips + one `diff-tree --stdin`; merge-base fallbacks and worktree status capped at 4 in flight; 60 branches in ≤10 git calls (`AgentLensTests`) |
| Parallel writes to one repo can collide on `index.lock` | all write ops | Per-repo serial queue for write operations | M1 — **done**: `OperationCenter` queues writes one at a time and ignores duplicate clicks per operation key |
| 12 `@unchecked Sendable` escape hatches | `Shell`, `RepoStore`, others | Replace with actors or document and test each | M1 — **done**: all 12 are checked `Sendable`; shared state lives in `Locked<State>` (the one audited Mutex stand-in until macOS 15), hammered under TSan in `LockedTests` |
| Timers and handlers never torn down | `StatusItemController` | Invalidate in `deinit`; weak-reference tests | M0 — **done**: `tearDown()` on quit plus deinit canaries |

## Test layers

| Layer | What it proves | Runs |
|---|---|---|
| Unit | Parsers, graph layout, scanner rules, JSON-RPC, version logic. Includes malformed and hostile input (fuzzing). | every push, Linux and macOS |
| Property tests | Graph: every edge links two real rows, parents follow children, lanes stay bounded. Undo: **snapshot, operation, undo gives back identical HEAD, index and working tree hashes**. | every push |
| Real-git integration | Each catalog operation against scripted repos: conflicts, rebase, cherry-pick, reset, stash, submodules, worktrees, LFS, signed commits, 100k-commit and 10k-file repos built with `fast-import`. Clone matrix: plain, shallow, partial, sparse; LFS (now, on demand, chosen paths, git-lfs missing, quota error); nested and private submodules (one failing, then retry); fork then sync (fast-forward and diverged). | every push (small), nightly (large) |
| Preview equals reality | The merge/squash/rebase preview is compared with what git actually produces in a throwaway clone. | every push |
| Differential | Our parsed status/log/diff compared with git plumbing on random repos. | nightly |
| Safety | Hostile file, branch and commit names (spaces, quotes, leading `-`, newlines, ANSI escapes) never reach a shell; secrets never appear in logs; PR code is always scanned as untrusted; destructive tools are blocked for agents by default. A test fails if any action lacks a tier or schema. | every push |
| Providers | Recorded GitHub/GitLab responses (rate limits, errors, pagination) plus a nightly live run against a throwaway repo. | every push, nightly |
| Agents and MCP | Fake agent CLIs that emit bad JSON, hang, or flood output; cancellation; cost accounting; MCP protocol conformance. | every push |
| Network features | CI server and Tailscale paths: auth, oversized and malformed requests, path traversal in remote URLs. | every push |
| Updater | Tampered archive rejected, downgrade refused, rollback works. | every release |
| UI | XCUITest flows for the main journeys; snapshot tests in light and dark; keyboard-only run; accessibility audit. | every push (macOS) |

Traceability: every row of `GIT-OPERATIONS.md` carries a test id, and a test fails if a row has none.

## Memory and resource plan

**Design rules.** Stream, never slurp. Every buffer has a cap. Lists are virtualised. Caches are `NSCache` with a cost limit. Closures that outlive a call capture `self` weakly. One owner per child process. No unsafe pointers (we shell out to `git`, we do not link libgit2).

**Tools.**
- Address, Thread and Undefined-behaviour sanitizers in CI, each as its own job.
- Swift strict concurrency set to complete, so data races become compile errors.
- `leaks --atExit` after UI and integration runs; Malloc Stack Logging when it flags something.
- Instruments (Allocations, Leaks, VM Tracker) for each release candidate.
- `XCTMemoryMetric` and clock metrics with stored baselines; more than 15% regression fails.

**Tests that target memory.**
- *Deinit canaries:* every long-lived object (view models, process wrappers, MCP client, CI server connections, popover and window controllers) is created, used, released, and asserted gone through a weak reference. This catches retain cycles directly.
- *Process hygiene:* after every operation and every cancel, the child-process count returns to the baseline (no orphans or zombies).
- *Big-input tests:* a 50 MB diff, a 1 GB log, a 100k-commit graph. Peak memory must stay under its budget, and results are truncated or paged, never crash.
- *Soak:* 24 to 72 hours on a macOS runner, scripted to open and close the popover, switch repos, fetch, scroll the graph, stream CI logs and run a fake agent. Footprint is sampled each minute with `footprint`/`vmmap`. Fails if growth exceeds 5 MB per hour after warm-up or if peak exceeds budget; `leaks` snapshots at 0, 12 and 24 hours are diffed.

**Budgets** (also in spec §16): idle under 150 MB; 100k-commit repo under 300 MB peak; child processes back to baseline after each operation.

**Memory pressure.** On a system memory-pressure signal (warning or critical) the app drops graph, diff and provider caches and keeps working: history pages below the row last shown and any selected commit (never fewer than the first page), commit signatures past the newest 100, file-history diffs and blame that are off screen, the popover's counter cache (re-read from disk) and cached provider responses. What is on screen, selections, drafts, merge-editor choices and console and CI output stay. `MemoryPressureTests` simulates the signal; a debug build also responds to `kill -USR2 <pid>`.

**Failure injection.** Git killed mid-operation, disk full, permission denied, repo corruption (`fsck`), network drop, a worktree deleted underneath us. Operations either finish atomically or leave a recoverable snapshot, and the UI never blocks forever (every call has a timeout).

## Benchmarks (SPEC §16)

`Scripts/bench.sh` builds a repository with `git fast-import` (100,000 commits with merges, 10,000 tracked files, 200 changes) and times the Core calls the app makes; sizes can be changed with `BENCH_*` variables. It is opt-in: not part of `swift test` and not in CI (it writes about 200,000 files, and shared runners are too noisy for a 15% gate without stored baselines).

Measured on an M4 Max, macOS 27, release build, medians of 5 warm runs, two runs on a busy machine (load average 7 to 19), so ranges are given.

| Measure | Result | Budget |
|---|---|---|
| Status refresh (10,000 tracked, 200 changes) | 26–27 ms | <100 ms |
| Log, first page (400 commits) | 12–13 ms | <150 ms repo switch |
| Log, page at commit 99,000 | 29–32 ms | none |
| Graph layout, one page | 0.06 ms | <16 ms |
| Graph layout, all 100,000 commits | 12–13 ms | none |
| Peak memory holding all 100,000 rows | 107–108 MB | <300 MB |
| Clean preview, 50,000 untracked files, Swift walk (before) | 329–929 ms | none |
| Clean preview, 50,000 untracked files, `committo-engine du` (after) | 185–196 ms | none |
| Engine scan, 150,000 files | 310–608 ms | <1 s |
| Engine scan, peak memory | 5 MB | <50 MB |
| Secret scan of the working tree, 10,100 small files | 229 ms | none |

No budget is missed, so diff, merge and graph stay in Swift. Not measured: popover, cold launch, scrolling, merge preview redraw and idle app memory, which need the running app.

## Gates

| Gate | Must be true |
|---|---|
| Every pull request (required checks) | Build with warnings as errors, lint, Core tests on Linux and macOS, sanitizer jobs, UI smoke and snapshot tests, catalog traceability |
| Nightly | Large-repo suite, differential tests, live provider run, performance baselines |
| Weekly | 24-hour soak, leak diff, dependency and security scan (SecurityCage on our own code) |
| Release candidate | 72-hour soak clean, Instruments pass, updater tests, manual checklist for destructive operations (reset hard, force push with lease, interactive rebase, branch cleanup) |
| Public beta exit | Two weeks of dogfooding on the beta channel, crash-free sessions at or above 99.5%, no open data-loss bug |

Crash and hang reporting is opt-in and local first (MetricKit diagnostics). Any data-loss report outranks every other work item.

## Milestone exits

The same items are tracked in the roadmap table in `SPEC.md` §14.

- **M0 (done):** app compiles; sanitizers wired in CI; deinit canaries for controllers; main-thread scan fixed.
- **M1 (done):** process supervisor, streaming parsers, ring buffers, per-repo write queue; undo-equality property tests for every working-copy and history operation (**done** for commit, amend, reset, cherry-pick, revert, branch delete: `UndoEqualityTests`); every catalog row with an engine has a test, enforced by `CatalogCoverageTests`.
- **M2:** merge tool tests, including "result never contains conflict markers" and undo.
- **M3:** provider contract tests; CI and agent cancellation tests; soak starts running weekly.
- **M4:** wizard and ruleset tests: mock-HTTP provider contract tests for GitHub, GitLab and Bitbucket plus failure injection (disk full, network drop between steps, git killed mid-push, per-rule ruleset refusal) are in `RepoWizardTests`; renovate, the README draft and the local `act` run are in `RepoWizardChecksTests`, which also runs the starter CI script for every language with stand-in toolchains (empty project passes, failing code fails) and checks the runner mappings. `RepoWizardLiveTests` creates, checks and deletes a real GitHub repository when `COMMITTO_NETWORK_TESTS=1` and `COMMITTO_GITHUB_TOKEN` are set; it has not been run yet (needs the maintainer's account).
- **M5:** registry test enforces tiers, schemas and traceability.
- **M6:** updater tests; release-candidate gate; beta exit criteria.
