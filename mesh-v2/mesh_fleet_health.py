#!/usr/bin/env python3
"""Fleet health watchdog for Hermes Mesh v2.

`mesh-sync.sh` already exits non-zero on `CONFLICT`, but the cron line ends in
`>/dev/null 2>&1`, so nothing ever surfaces: a worker that filed a conflict aborts
its rebase and then silently stops pushing, while every other worker still logs
`HEALTH: OK`. The state heartbeat is the only fleet-wide record of that, and nobody
reads it. This script reads it and prints a line ONLY for a machine in trouble:

  * `health` is not `OK` (a CONFLICT: that machine has been unable to push since
    its last commit on the hub, so its skills exist only on it),
  * a skills sha the hub has never seen (the same situation, caught by sha when a
    heartbeat was written before the health field was),
  * far behind the hub tip,
  * no heartbeat for longer than the staleness window.

Silence means the fleet is fine, which is what makes it usable as a `no_agent`
Hermes cron job (`script` this file, empty stdout sends nothing). Exit is always 0:
an alert is the output, not a failure.

Configuration is by environment variable:

  MESH_HUB        ssh target of the hub          (required, e.g. ubuntu@hub-host)
  MESH_STATE_GIT  hub path to hermes-state.git   (default: git/hermes-state.git)
  MESH_SKILLS_GIT hub path to hermes-skills.git  (default: git/hermes-skills.git)

Read-only: it runs `git cat-file`, `rev-list`, `log` and `show` against the bare
repos over SSH. It never fetches, pushes or writes.
"""

import json
import os
import shlex
import subprocess
import sys
from datetime import datetime, timezone

HUB = os.environ.get("MESH_HUB", "")
STATE_DIR = os.environ.get("MESH_STATE_GIT", "git/hermes-state.git")
SKILLS_DIR = os.environ.get("MESH_SKILLS_GIT", "git/hermes-skills.git")

# A laptop that sleeps is normal, not a fault: only a machine that has been gone
# for three days is worth a message.
STALE_HOURS = 72
# A worker on a */15 timer is routinely a commit or three behind mid-cycle. Below
# this, "behind" is the timer working, not a worker falling out of the fleet.
BEHIND_ALERT = 10

def ssh(cmd, timeout=60):
    return subprocess.run(
        ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=15", HUB, cmd],
        capture_output=True, text=True, timeout=timeout)


def gitdir(path, *args, timeout=60):
    # the far side is a shell: quote every argument, `%(refname)` and `*` included
    return ssh("git --git-dir=" + shlex.quote(path) + " "
               + " ".join(shlex.quote(a) for a in args), timeout=timeout)


def machines():
    """{machine: heartbeat json text} for every state/<machine> branch on the hub."""
    out = gitdir(STATE_DIR, "for-each-ref", "--format=%(refname:short)", "refs/heads/state/*")
    if out.returncode != 0:
        raise RuntimeError((out.stderr or "").strip()[:200] or "for-each-ref failed")
    found = {}
    for ref in out.stdout.split():
        name = ref.split("/", 1)[1]
        body = gitdir(STATE_DIR, "show", ref + ":" + name + ".json")
        if body.returncode == 0:
            found[name] = body.stdout.strip()
    return found


def hub_tip():
    out = gitdir(SKILLS_DIR, "rev-parse", "--short", "main")
    return out.stdout.strip() if out.returncode == 0 else ""


def resolves(sha):
    return gitdir(SKILLS_DIR, "cat-file", "-t", sha).returncode == 0


def behind(sha):
    out = gitdir(SKILLS_DIR, "rev-list", "--count", sha + "..main")
    return out.stdout.strip() if out.returncode == 0 else "?"


def last_push(machine):
    out = gitdir(SKILLS_DIR, "log", "main", "--format=%ad", "--date=short",
                 "-1", "--fixed-strings", "--grep=" + machine + ":")
    return out.stdout.strip() or "never"


def main():
    if not HUB:
        print("MESH WARNING  mesh-fleet-health: MESH_HUB is not set")
        return 0
    try:
        states = machines()
        tip = hub_tip()
    except Exception as exc:  # an unreachable hub is the alert
        print("MESH WARNING  mesh-fleet-health: cannot read the hub (" + str(exc) + ")")
        return 0
    if not tip:
        print("MESH WARNING  mesh-fleet-health: cannot read the hub (no main tip)")
        return 0

    # This machine's own heartbeat only refreshes in minute 0-4, so its recorded
    # sha lags whatever it pushed a minute ago. Judge the local box by its HEAD.
    here = os.uname().nodename
    local_sha = ""
    if os.path.isdir(os.path.expanduser("~/.hermes/skills/.git")):
        local_sha = subprocess.run(
            ["git", "-C", os.path.expanduser("~/.hermes/skills"), "rev-parse", "--short", "HEAD"],
            capture_output=True, text=True).stdout.strip()

    now = datetime.now(timezone.utc)
    problems = []
    for name in sorted(states):
        try:
            st = json.loads(states[name])
        except ValueError:
            problems.append(name + ": unreadable heartbeat json")
            continue

        sha = (st.get("skills") or "none").strip()
        if name == here and local_sha:
            sha = local_sha
        health = (st.get("health") or "?").strip()
        try:
            age_h = (now - datetime.fromisoformat(st["ts"])).total_seconds() / 3600.0
        except Exception:
            age_h = None

        bits = []
        if health != "OK":
            bits.append("health " + health)
        if sha in ("none", ""):
            bits.append("no skills repo")
        elif not resolves(sha):
            bits.append("skills " + sha + " never reached the hub (stranded since "
                        + last_push(name) + ")")
        else:
            n = behind(sha)
            if n.isdigit() and int(n) >= BEHIND_ALERT:
                bits.append("behind " + n + " commits (" + sha + " vs " + tip + ")")
        if age_h is None:
            bits.append("no timestamp")
        elif age_h > STALE_HOURS:
            bits.append("silent for " + str(int(age_h)) + "h")

        if bits:
            problems.append(name + ": " + "; ".join(bits))

    for line in problems:
        print("MESH WARNING  " + line)
    return 0


if __name__ == "__main__":
    sys.exit(main())
