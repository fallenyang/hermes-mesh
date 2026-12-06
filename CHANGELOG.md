# Changelog

## 2.1.0 — 2026-12-06

Hardening for the failure that 2.0.0 handles correctly but reports to nobody: a worker
that loses the push race conflicts, aborts its rebase, and then silently stops pushing
while every other worker keeps logging `HEALTH: OK`.

### Added
- `mesh-v2/mesh_fleet_health.py`: read-only watchdog over the hub's bare repos. Prints a
  line only for a machine whose heartbeat says `health != OK`, whose skills sha the hub
  has never seen (stranded), that is `>= 10` commits behind, or that has been silent for
  72h. Silent on a healthy fleet, so it runs as a `no_agent` cron job. Env overrides
  `MESH_HUB`, `MESH_STATE_GIT`, `MESH_SKILLS_GIT`.
- `mesh-v2/README.md`: why the union merge driver, the flock, and the watchdog exist, plus
  the export-a-branch procedure for repairing a stranded worker from a current machine.

### Changed
- `mesh-v2/mesh-sync.sh`: `flock -n` on `$HERMES/.mesh-sync.lock` at the top of the cycle.
  A manual run on a timer tick used to rebase twice at once and die with
  `Cannot rebase onto multiple branches`; the second cycle now exits quietly.

### Documented (data repos, not this one)
- `.gitattributes` with `*.md merge=union` at the root of the skills and memory repos, so
  two workers appending to the same `SKILL.md` merge instead of stranding the later one.

## 2.0.0 — 2026-11-18

Architecture change: one copy of every file, git as the only transport.

### Removed
- `rsync` export/import mirroring of the live tree and the worktree. This was the
  data-loss path: a worker with a stale tree deleted newer hub files, and the
  conflict detector could not see it because it only inspected the current cycle.
- `--force-pull`, `--force-push`, `--squash`, `--resolve-skills`.
- The LLM three-way memory merge (`memory-merge.py`) and both drop guards. Keying
  entries by content made a patch look like delete+add, so the guard re-added
  superseded text and memory grew unbounded (13 entries -> 38, 8.2 kB against a
  2,200-char limit).
- Tracked per-machine bookkeeping (`.usage.json`, `.curator_state`,
  `.curator_ledger.jsonl`, `.bundled_manifest`, `.hub/`, `.locks/`).

### Added
- `mesh-v2/mesh-sync.sh`: commit, `pull --rebase --autostash`, push with backoff;
  conflicts abort and are reported, never resolved by picking a side.
- `$HERMES_HOME/skills` and `$HERMES_HOME/memories` are the git worktrees
  themselves (`--separate-git-dir`), so there is no second copy to mirror.
- `hermes-state.git` heartbeats on one branch per machine, so liveness cannot be
  lost silently.
- Per-machine filtering is gone: every worker sees the same memory.

## 1.1.1 — 2026-11-03

Field fix, found while rolling 1.1.0 across a four-machine fleet.

### Fixed — a machine with less memory can no longer delete the fleet's
When a machine is already **up to date**, the merge base equals the remote side.
Any entry the hub holds but that machine's live memory lacks then reads as a
*deliberate local deletion* and is pushed to every other machine. A laptop
joining the mesh with a one-entry `USER.md` truncated the 6-entry profile on
three workers; the hub only survived because the 1.1.0 guard happened to fire
on the machine that was still whole.

The merge guard now runs against **both** sides: the merged result must contain
every entry that was in live memory *and* every entry the hub held before the
merge. Drops are restored and reported as
`memory-drop-prevented:FILE/local(n)` and `memory-drop-prevented:FILE/remote(n)`.

Consequence, stated plainly: a sync cycle will no longer propagate a *deletion*.
Removing a fact fleet-wide is an explicit operation (`--force-push` from the
machine whose copy is authoritative, or edit the hub). Deleting knowledge by
accident is worse than deleting it deliberately.

### Tests
- 61 → 64 assertions, including a regression test for that truncation case: an
  up-to-date machine holding 1 of the hub's 3 entries must end with all 3.
  It fails against 1.1.0's single-sided guard (3 failures) and passes here.

## 1.1.0 — 2026-11-03

Hardening release. Every fix below was found in a live three-machine mesh and
each one has a regression test that fails against 1.0.2.

### Fixed — memory safety
- **Local memory could be silently deleted.** The three-way merge used the
  pre-pull `HEAD` as its merge base. As soon as a rebase had rewritten local
  history, entries that existed only on that machine looked like *remote
  deletions* and were dropped without a warning. The merge base is now the true
  `git merge-base` of local and remote, captured before any pull.
- **New `--ensure-contains` guard.** After merging, any entry present in live
  memory but missing from the merged result is restored verbatim and reported
  as `memory-drop-prevented`. A sync can no longer remove a fact the machine
  already knew.
- If the guard itself cannot run, live memory is left untouched
  (`memory-guard-failed`) instead of being overwritten from an unverified merge.

### Fixed — sync loops
- **Failed rebases looped forever.** `git rebase --abort` ran *after*
  `git reset --hard origin/BRANCH`; the abort restores the branch to its
  pre-rebase tip, which silently undid the reset. HEAD stayed on the diverged
  commit and every subsequent cycle replayed the same failing rebase. Abort now
  runs first, then the reset.
- **`sync.sh --dry-run` crashed.** The cleanup path referenced `$EXCLUDE_FILE`
  before it was assigned and `set -u` turned that into `unbound variable`, so
  the documented safe preview exited 1 whenever both skills directories
  existed.

### Fixed — scheduling
- **Silent no-op scheduler on systems without cron.** `setup.sh` installed a
  crontab as long as the `crontab` binary existed, without checking that a cron
  daemon was running. On Arch/CachyOS the job never fired and the log simply
  stopped. A crontab binary is no longer treated as proof: the installer
  detects a running daemon (`cron` / `crond` / `cronie`, or the process) and
  falls back to a **systemd user timer** (`OnUnitActiveSec`, `Persistent=true`),
  warning when lingering is disabled. Override with
  `HERMES_MESH_SCHEDULER=cron|systemd|auto`.
- `uninstall.sh` removes the systemd timer units as well.

### Fixed — installation
- **`bash setup.sh < answers` installed a different version than the one it was
  running.** Any non-TTY stdin was treated as `curl | bash` and re-cloned the
  scripts from GitHub, so automation and CI seeded worktrees from upstream
  instead of the working tree. setup.sh now prefers the scripts beside itself
  and only clones when there is no script file on disk. Pin explicitly with
  `HERMES_MESH_SOURCE_DIR`.

### Fixed — observability
- Skill drift after import is now detected and reported (`skill-drift:N`) with
  the offending paths, instead of logging `HEALTH: OK` over a diverging tree.

### Tests
- 48 → 61 assertions. New coverage for the dry-run crash, failed-rebase memory
  preservation, the merge guard, and the systemd timer fallback.
- The harness mocks `systemctl`/`loginctl`, pins `HERMES_MESH_SOURCE_DIR`, and
  isolates `HOME` and the sync lock (`HERMES_MESH_LOCK`) per test — results no
  longer depend on whether the host runs cron, and a test run can no longer
  write to the operator's real sync log or block their scheduled cycle.

## 1.0.2 — 2026-06-27

### Added
- `sync.sh --resolve-skills` flag — auto-resolves skill conflicts by keeping local versions (suppresses warnings, logs resolution count). Pair with `--force-pull` on other machines.

### Fixed
- `setup.sh` now exports actual memory content during bootstrap — if `MEMORY.md` or `USER.md` already have real data, they're copied into the worktree instead of being replaced with empty placeholders. Prevents memory loss on first sync.

## 1.0.1 — 2026-06-06

### Fixes (peer review)
- LLM fallback now writes `warn("llm-fallback")` to the health log summary instead of only stderr
- Added `-c` (checksum) to all 5 rsync calls — prevents spurious commits from timestamp-only diffs
- Added GitHub Actions CI: shellcheck + test suite on every push
- Added git version tags (v1.0.1)
- Added `curl | bash` integrity note to setup.sh

## 1.0.0 — 2026-06-06

Initial stable release.

### Features
- One-liner interactive setup (`curl | bash`)
- Coordinator + worker architecture with bare Git repo hub
- Three-way `§`-delimited memory merge with machine-tag awareness
- LLM fallback for conflicting edits on the same entry
- Skills rsync with conflict detection and non-blocking warnings
- Auto-tagging: new memory entries default to `⟨machine:NAME⟩` unless global
- `sync.sh --force-push` / `--force-pull` for one-sided conflict resolution
- `sync.sh --squash` to periodically collapse history noise
- `update.sh` with full-rebase or scripts-only modes
- `uninstall.sh` that reads from config and preserves user data
- `test.sh` — 42 tests covering setup, merge, sync, uninstall, edge cases
- macOS (launchd) and Linux (cron) scheduler support
- `§` delimiter escaping: `\§` for literal section signs in memory entries

### Fixes since pre-release
- `prompt()` helper deduplicates 9 identical prompt blocks
- `expand_path()` replaces unsafe `eval echo` tilde expansion
- `validate_interval()` rejects negative, zero, and out-of-range sync intervals
- `seed_worktree()` function extracts 50-line monolithic block
- `SCRIPT_DIR` computed at top, cloned from GitHub when piped
- TTY detection handles CI/non-interactive environments gracefully
- Uninstall derives worktree path from `config.toml` directory
- Memory merge: local deletions now propagate correctly (removed broken first-sync heuristic)
- All `read` calls use `-r` for safety, all prompts use `echo -n` + `read` instead of `read -p`
