# mesh-v2 — design notes and migration detail

Joining a machine is `MESH_HUB=... ./mesh-v2/join-fleet.sh`; the [root
README](../README.md) has the usage. This file holds the parts worth keeping: why
the 1.x engine failed, what the migration actually does, how to verify it, and how
to get out.

## Why the 1.x engine failed

Both defects come from the same root cause: **every machine kept two copies of the
same state** (the live tree Hermes reads, and a git worktree) and mirrored them
with `rsync --delete`, local wins.

**Skills.** `sync.sh` exported live → worktree (no `--delete`), then imported
worktree → live (`--delete`), then committed whatever the export produced. A
machine whose live tree was older than the hub therefore wrote the older tree into
the worktree and committed it. Nothing flagged it as a conflict, because the
detector built its "what changed remotely" list from `OLD_HEAD..POST_PULL` — only
the current cycle. A worker that had already fast-forwarded, or pulled a large
batch at once, saw an empty deletion window, and the deletions propagated as edits.
Measured cost in one afternoon: 584 lines, then 722 lines, from two different
workers.

**Memory.** `memory-merge.py` keyed entries by `(machine tag, normalized body)`.
A patch to an entry is therefore a delete of one key plus an add of another, and
the `--ensure-contains` guard (added to stop the merge dropping entries) re-added
the superseded text verbatim. Thirteen consolidated entries re-inflated to
thirty-eight (8.2 kB) against a 2,200-character limit within one cycle, and the
run still reported `HEALTH: OK`.

Adding more guards to a mirror cannot fix a mirror. 2.x deletes it.

## What the migration does

`join-fleet.sh` covers a **new** machine: it clones the hub repos into
`~/.hermes`, installs the loop, schedules it (cron, a `Persistent=true` systemd timer
on Linux laptops, or a launchd LaunchAgent on macOS) and runs one cycle. Idempotent, and an existing
non-mesh `skills/` or `memories/` is moved to a timestamped backup, never deleted.

An **existing** machine that already has skills worth keeping is migrated in
place instead, with no copying of content:

```bash
tar czf ~/pre-mesh-v2-$(date +%F).tar.gz -C ~/.hermes skills memories
git init --separate-git-dir ~/.hermes/git/skills.git -b main -- ~/.hermes/skills
git init --separate-git-dir ~/.hermes/git/memory.git -b main -- ~/.hermes/memories
```

`--separate-git-dir` leaves a small `.git` **file** in the live directory instead of
a `.git` directory. Hermes and the skill curator tolerate that — verified by
enumerating every skill (`skills_list`) after conversion, and by a full agent turn.

`.gitignore` in the skills repo, so per-machine counters stop being commits:

```
.usage.json
.curator_state
.curator_ledger.jsonl
.bundled_manifest
.hub/
.locks/
*.lock
```

And in the memory repo: `*.lock`.

## Verifying a migration

```bash
git -C ~/.hermes/skills   rev-parse --short HEAD   # same sha on every worker
git -C ~/.hermes/memories rev-parse --short HEAD
md5sum ~/.hermes/memories/MEMORY.md                # identical on every worker
~/.hermes/bin/mesh-sync.sh && tail -3 ~/.hermes/logs/mesh-sync.log
```

Then a round trip, which is the only test that proves both directions:

```bash
echo probe > ~/.hermes/memories/ROUNDTRIP.md
~/.hermes/bin/mesh-sync.sh                      # on machine A
ssh B '~/.hermes/bin/mesh-sync.sh'; ssh B 'md5sum ~/.hermes/memories/ROUNDTRIP.md'
ssh B 'rm ~/.hermes/memories/ROUNDTRIP.md; ~/.hermes/bin/mesh-sync.sh'
~/.hermes/bin/mesh-sync.sh                      # deletion must propagate to A
```

## Keeping it healthy: four changes after 2.0.0

2.0.0 is correct and silent. Correct-and-silent is not the same as safe: every worker
pushes to one branch on its own timer, so two machines editing the same file is the
normal case, and the loser of that race aborts its rebase and stops pushing *without
telling anyone*. A worker sat stranded for eleven days in 2026-12; the only trace was
`"health":"CONFLICT"` inside its own heartbeat, which nothing read. Three changes:

### 1. `*.md merge=union` in both data repos

`.gitattributes` at the root of `~/.hermes/skills` and `~/.hermes/memories`:

```
*.md merge=union
```

Git's built-in union driver keeps both sides' changed hunks instead of refusing the
merge. Reproduce the failure and the fix in a throwaway repo before trusting it: two
branches append a different bullet to one `SKILL.md`, and `git merge` produces
`CONFLICT (content)` without the attribute and a clean merge with both bullets with it.
Knowledge files are append-mostly, so a duplicated bullet is cheap to prune while a
stranded machine's work is not. The file travels with the repo, so committing it once
arms every worker on its next pull — no rollout.

### 2. `flock` around the cycle

```bash
exec 9>"$HERMES/.mesh-sync.lock"
if ! flock -n 9; then
    log "skipped: another mesh-sync cycle is running"
    exit 0
fi
```

A manual run landing on a timer tick rebases twice at once and dies with
`fatal: Cannot rebase onto multiple branches`, leaving that repo mid-rebase. The
second cycle now exits quietly: the first is already doing the work.

### 3. `mesh-v2/mesh_fleet_health.py`: the watchdog

Read-only, over SSH, against the hub's bare repos. Prints a line only for a machine in
trouble and nothing at all when the fleet is fine, which is what lets it run as a Hermes
`no_agent` cron job (`script`, every 6h) that delivers nothing on a healthy fleet:

```
MESH WARNING  laptop-a: health CONFLICT; skills e9c1baa never reached the hub (stranded since 2026-11-25)
```

It flags `health != OK`, a skills sha `git cat-file -t` does not resolve (the stranded
case, dated by that machine's last commit on the hub), `>= 10` commits behind, and no
heartbeat in 72 hours. The threshold matters: a worker on a `*/15` timer is routinely a
commit or three behind mid-cycle, and alerting on that is how a watchdog gets ignored.
The machine running the check is judged by its live `HEAD`, not by its heartbeat sha,
because the heartbeat only refreshes in minute 0-4.

Overrides: `MESH_HUB` (required), `MESH_STATE_GIT`, `MESH_SKILLS_GIT`.

### 4. Conflicts are rescued, not stranded

The loop used to abort on a conflict and simply stop pushing that repo. Now, on
`CONFLICT`, it commits the worker's side to `mesh/<machine>-conflict-<ts>`, pushes
that branch to the hub, and resets the worktree to `origin/main`. The work is
preserved, the worker keeps syncing, and the conflict becomes a branch someone
resolves when they get to it instead of a machine that silently rots.

Two related hardenings in the same loop:

- A leftover rebase/cherry-pick is aborted **before** committing. The old order
  ran `git add -A && git commit` first, so unresolved conflict markers could be
  committed into history.
- The heartbeat is pushed immediately when health is not `OK` (not only in minute
  0-4), and it records a `behind` count, so the watchdog sees a problem the hour
  it happens.

### Repairing a stranded worker without letting it improvise

A worker stranded before the rescue was rolled out still needs this: the only
copy of its commits is on that machine, but the **merge** does not have to happen
there:

```bash
# on the stranded machine
cd ~/.hermes/skills
git status --porcelain        # empty; a dirty tree means the cycle will commit it for you
git fetch origin
git branch mesh/$(hostname)-wip HEAD
git push origin HEAD:refs/heads/mesh/$(hostname)-wip
```

Then on a machine whose skill tree is current, merge that branch into `main` and push;
the stranded worker fast-forwards on its next cycle. Prefer this to pointing an agent at
the stuck machine: its local copy of the operations skill is exactly as stale as its git
history, so it would resolve conflicts from first principles and may pick a side.

## Operational notes

- **Bare repos need `HEAD -> refs/heads/main`.** Otherwise `git clone` checks out
  nothing and the only signal is `warning: remote HEAD refers to nonexistent ref`;
  the live tree ends up empty and the failure looks like a broken agent.
- **Do not share one heartbeat branch across machines.** A single `main` in the
  state repo makes every worker race; the losers end up detached or wedged in
  `CHERRY_PICK_HEAD`. One branch per machine, force-pushed, cannot conflict.
- **`~/.hermes/state` is Hermes's own runtime directory** (gateway heartbeats).
  Mesh state belongs in `~/.hermes/mesh-state`.
- **Restart the gateway after editing `MEMORY.md` by hand.** A running gateway
  holds memory in memory and will re-materialise its copy over the file on the next
  memory write; the file looks like it "re-inflated by itself".
- **Never carry secrets in the synced files.** A memory repo's history is permanent
  and replicated to every worker; scrub the history, do not just delete the line.
- **A worker needs a git identity.** With no `user.name`/`user.email`, a pull that
  has to autostash dies with `Committer identity unknown` and the worker stalls as
  `HEALTH: WARN`. The loop passes its own identity to every commit and pull, and
  `join-fleet.sh` sets a repo-local one as a fallback.

## Rollback

The tarball from the migration restores the previous layout, and the 1.x hub keeps
the full history. Nothing in 2.x is destructive, so rollback is unlinking the cron
line and unpacking a tarball.
