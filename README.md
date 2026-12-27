# Hermes Mesh

Keep the skills and the durable memory of every [Hermes
Agent](https://github.com/NousResearch/hermes-agent) you run in sync: laptop,
desktop, VPS, scraper box. The agent you talk to knows what the others learned.

This fork runs the 2.x engine. The hub is only a git server; every machine is a
worker running the same loop.

## How it works

```
hub (bare git repos)              worker
  hermes-skills.git  ──────►  ~/.hermes/skills      (the live dir IS the worktree)
  hermes-memory.git  ──────►  ~/.hermes/memories
  hermes-state.git   ──────►  ~/.hermes/mesh-state  (one heartbeat branch per machine)

every 15 minutes:  commit local changes → pull --rebase → push
```

- **One copy of every file.** A delete is an explicit commit, never a side effect
  of someone's stale tree.
- **A conflict never strands a worker.** The work is saved on a
  `mesh/<machine>-conflict-<ts>` branch on the hub and the worker returns to the
  hub tip, so it keeps syncing. Resolve the branch when you get to it.
- **No LLM, no rsync, no force.** Sync costs nothing and cannot be broken by a
  model being unavailable.

## What syncs

| Syncs | Stays local |
|---|---|
| `skills/` (the whole skill tree) | `.env`, `auth.json`, API keys |
| `MEMORY.md` / `USER.md` | `state.db`, `sessions/`, `logs/` |
| Heartbeats (`mesh-state`) | `cron/` |

Every worker sees the same memory. Depth belongs in skills (no size cap);
`MEMORY.md` and `USER.md` are capped by Hermes, so they hold top facts only.

## Join a machine

Requirements: `git`, and this machine's SSH key in the hub user's
`authorized_keys` (one key per machine).

```bash
git clone https://github.com/fallenyang/hermes-mesh.git
cd hermes-mesh
MESH_HUB=ubuntu@hub-host ./mesh-v2/join-fleet.sh
```

That clones the three repos into `~/.hermes`, installs `mesh-sync.sh`, adds the
15-minute cron line, and runs one cycle. It is idempotent, and an existing
non-mesh `skills/` or `memories/` directory is moved aside (never deleted).

Options:

```bash
--scheduler auto      # default: launchd LaunchAgent on macOS, cron on Linux
--scheduler systemd   # Linux laptops: the timer catches up after suspend
--machine NAME        # default: hostname
--hub-git PATH        # bare repos on the hub (default: git, i.e. ~/git)
--dry-run             # show what would happen
```

`MESH_HUB` can also be a local directory holding the bare repos, which is how
the script is tested without a fleet.

## Everyday facts

- Check who is alive (a branch older than a couple of hours means that machine
  is not syncing):

  ```bash
  git -C ~/.hermes/mesh-state fetch -q origin
  git -C ~/.hermes/mesh-state for-each-ref \
    --format='%(refname:short) %(committerdate:relative)' refs/remotes/origin/state/
  ```

- Update the loop: copy the new `mesh-v2/mesh-sync.sh` over
  `~/.hermes/bin/mesh-sync.sh`. Skills and memory update themselves.
- Uninstall: remove the cron line or timer. Nothing in 2.x deletes data.

## Security

Memory and skills are shared with every machine in the fleet, and their git
history is permanent. Never put API keys, passwords or tokens in `MEMORY.md`,
`USER.md` or a skill: keep them in the Hermes env file.

## Design notes

Why 1.x lost data, what the migration does, the conflict and heartbeat contract:
see [mesh-v2/README.md](mesh-v2/README.md).

## Licence and credit

MIT © 2026 [B1Z0N](https://github.com/B1Z0N). This fork keeps the original
licence and history; 2.x is a rewrite of the sync engine.
