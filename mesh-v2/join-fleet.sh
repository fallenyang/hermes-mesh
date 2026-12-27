#!/usr/bin/env bash
# Join a new machine to a Hermes Mesh v2 fleet.
#
# It clones the three hub repos into place (skills, memories, heartbeats),
# installs the sync loop, schedules it, and runs one cycle. Idempotent: running
# it again on an existing worker only verifies and updates.
#
# Usage:
#   MESH_HUB=ubuntu@hub-host ./join-fleet.sh [options]
#
# Options:
#   --machine NAME        machine tag (default: hostname)
#   --scheduler auto|cron|systemd|darwin|none
#                          auto (default): LaunchAgent on macOS, cron on Linux;
#                          use systemd on Linux laptops, its timer catches up
#                          after suspend
#   --hub-git PATH        path of the bare repos on the hub
#                         (default: git, relative to the hub user's home)
#   --no-run              do not run a sync cycle at the end
#   --dry-run             show what would happen, change nothing
#   -h, --help
#
# MESH_HUB may be an ssh target (ubuntu@hub-host) or a local directory
# containing the bare repos (useful for testing).
set -euo pipefail

HERMES="${HERMES_HOME:-$HOME/.hermes}"
MACHINE="${MACHINE:-$(hostname)}"
HUB_GIT="${HUB_GIT:-git}"
SCHEDULER="auto"
RUN=1
DRY=0
TARGET="$(hostname)"

say()  { printf '%s\n' "$*"; }
warn() { printf 'WARN  %s\n' "$*" >&2; }
die()  { printf 'ERROR %s\n' "$*" >&2; exit 1; }
run()  { if [ "$DRY" = 1 ]; then say "would: $*"; else "$@"; fi; }

usage() { sed -n '7,/^set -euo/{/^set -euo/q; p}' "$0" | sed 's/^# \{0,1\}//'; }

while [ $# -gt 0 ]; do
    case "$1" in
        --machine)   MACHINE="$2"; shift 2 ;;
        --scheduler) SCHEDULER="$2"; shift 2 ;;
        --hub-git)   HUB_GIT="$2"; shift 2 ;;
        --no-run)    RUN=0; shift ;;
        --dry-run)   DRY=1; shift ;;
        -h|--help)   usage; exit 0 ;;
        *) die "unknown option: $1 (try --help)" ;;
    esac
done

case "$SCHEDULER" in auto|cron|systemd|darwin|none) ;; *) die "--scheduler must be auto, cron, systemd, darwin or none" ;; esac
if [ "$SCHEDULER" = auto ]; then
    if [ "$(uname -s)" = Darwin ]; then SCHEDULER=darwin; else SCHEDULER=cron; fi
fi
[ -n "${MESH_HUB:-}" ] || die "set MESH_HUB (e.g. MESH_HUB=ubuntu@hub-host) or pass a local hub dir"

if [ -d "$MESH_HUB" ]; then
    REMOTE_BASE="${MESH_HUB%/}/${HUB_GIT#/}"
    say "hub: $REMOTE_BASE (local)"
else
    REMOTE_BASE="${MESH_HUB}:${HUB_GIT}"
    say "hub: $REMOTE_BASE (ssh)"
    if ! ssh -o BatchMode=yes -o ConnectTimeout=10 "$MESH_HUB" true </dev/null 2>/dev/null; then
        die "cannot ssh to $MESH_HUB. Put this machine's key on the hub first:
      ssh-copy-id $MESH_HUB        # or append ~/.ssh/id_ed25519.pub to the hub's authorized_keys"
    fi
fi

command -v git >/dev/null || die "git is required"
mkdir -p "$HERMES"

# 1. the three repos: live directory == git worktree
join_repo() {  # name remote-name
    local name="$1" repo="$2" target="$HERMES/$1" remote="$REMOTE_BASE/$2.git"
    if [ -e "$target/.git" ]; then
        say "$name: already joined ($(git -C "$target" remote get-url origin 2>/dev/null || echo 'no remote'))"
        run git -C "$target" fetch -q origin || true
        return 0
    fi
    if [ -e "$target" ] && [ -n "$(ls -A "$target" 2>/dev/null)" ]; then
        local bak="$target.bak-$(date +%Y%m%d-%H%M%S)"
        warn "$target exists and is not a mesh worktree; moving it to $bak"
        warn "copy anything unique from it into the clone afterwards"
        run mv "$target" "$bak"
    fi
    say "$name: cloning $remote"
    run git clone -q "$remote" "$target" </dev/null
}
join_repo skills     hermes-skills
join_repo memories   hermes-memory
join_repo mesh-state hermes-state

# A worker needs a git identity: without one, a pull that has to autostash dies
# with "Committer identity unknown". Repo-local only, never global.
for name in skills memories mesh-state; do
    d="$HERMES/$name"
    if [ -e "$d/.git" ] && ! git -C "$d" var GIT_COMMITTER_IDENT >/dev/null 2>&1; then
        say "$name: setting repo-local git identity (Hermes Mesh)"
        run git -C "$d" config user.name "Hermes Mesh"
        run git -C "$d" config user.email mesh@localhost
    fi
done

# 2. machine tag
if [ -f "$HERMES/mesh.conf" ]; then
    say "mesh.conf: kept ($(grep '^MACHINE=' "$HERMES/mesh.conf" || echo 'no MACHINE'))"
else
    say "mesh.conf: MACHINE=\"$MACHINE\""
    [ "$DRY" = 1 ] || printf 'MACHINE="%s"\n' "$MACHINE" >"$HERMES/mesh.conf"
fi

# 3. the loop itself
SRC="$(cd "$(dirname "$0")" 2>/dev/null && pwd)/mesh-sync.sh"
if [ ! -f "$SRC" ] && [ "$DRY" = 0 ] && [ ! -d "${MESH_HUB:-}" ]; then
    # Script piped straight to bash (no file next to it): fetch the loop from
    # the hub's deploy dir. </dev/null keeps ssh from eating a piped script.
    SRC="$HERMES/bin/mesh-sync.sh.hub"
    say "mesh-sync.sh: not next to this script; fetching from $MESH_HUB"
    mkdir -p "$HERMES/bin"
    scp -q "$MESH_HUB:hermes/mesh-deploy/mesh-sync.sh" "$SRC" </dev/null
fi
[ -f "$SRC" ] || die "mesh-sync.sh not found next to this script ($SRC)"
say "install: $SRC -> $HERMES/bin/mesh-sync.sh"
run mkdir -p "$HERMES/bin"
run install -m 755 "$SRC" "$HERMES/bin/mesh-sync.sh"
case "$SRC" in *.hub) [ "$DRY" = 1 ] || rm -f "$SRC" ;; esac

# 4. schedule exactly one way
CRON_LINE="*/15 * * * * $HERMES/bin/mesh-sync.sh >/dev/null 2>&1"
cron_remove() {
    if crontab -l 2>/dev/null | grep -q 'mesh-sync.sh'; then
        if [ "$DRY" = 1 ]; then say "would: remove mesh-sync from crontab"; else
            ( crontab -l 2>/dev/null | grep -v 'mesh-sync.sh' || true ) | crontab -
        fi
    fi
}
systemd_remove() {
    if systemctl --user list-unit-files 2>/dev/null | grep -q '^mesh-sync.timer'; then
        run systemctl --user disable --now mesh-sync.timer || true
    fi
}
case "$SCHEDULER" in
  cron)
    systemd_remove
    if crontab -l 2>/dev/null | grep -q 'mesh-sync.sh'; then
        say "schedule: cron already installed"
    else
        say "schedule: cron every 15 min"
        if [ "$DRY" = 1 ]; then say "would: crontab += $CRON_LINE"; else
            ( crontab -l 2>/dev/null || true; echo "$CRON_LINE" ) | crontab -
        fi
    fi ;;
  systemd)
    cron_remove
    UNIT="$HOME/.config/systemd/user"
    say "schedule: systemd user timer (Persistent=true, catches up after suspend)"
    if [ "$DRY" = 1 ]; then say "would write $UNIT/mesh-sync.{service,timer} and enable"; else
        mkdir -p "$UNIT"
        cat >"$UNIT/mesh-sync.service" <<EOF
[Unit]
Description=Hermes Mesh sync

[Service]
Type=oneshot
ExecStart=$HERMES/bin/mesh-sync.sh
EOF
        cat >"$UNIT/mesh-sync.timer" <<EOF
[Unit]
Description=Hermes Mesh sync every 15 minutes

[Timer]
OnCalendar=*:0/15
Persistent=true

[Install]
WantedBy=timers.target
EOF
        systemctl --user daemon-reload
        systemctl --user enable --now mesh-sync.timer
        loginctl enable-linger "$USER" 2>/dev/null || warn "could not enable-linger (timer stops when you log out)"
    fi ;;
  darwin)
    cron_remove
    PLIST="$HOME/Library/LaunchAgents/com.hermes.mesh-sync.plist"
    say "schedule: launchd LaunchAgent (every 15 min, catches up after sleep)"
    if [ "$DRY" = 1 ]; then say "would write $PLIST and bootstrap gui/$(id -u)"; else
        mkdir -p "$(dirname "$PLIST")"
        printf '%s\n' \
            '<?xml version="1.0" encoding="UTF-8"?>' \
            '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">' \
            '<plist version="1.0"><dict>' \
            '<key>Label</key><string>com.hermes.mesh-sync</string>' \
            "<key>ProgramArguments</key><array><string>/bin/bash</string><string>$HERMES/bin/mesh-sync.sh</string></array>" \
            '<key>StartInterval</key><integer>900</integer>' \
            "<key>StandardOutPath</key><string>$HERMES/logs/mesh-sync.launchd.log</string>" \
            "<key>StandardErrorPath</key><string>$HERMES/logs/mesh-sync.launchd.log</string>" \
            '</dict></plist>' >"$PLIST"
        plutil -lint "$PLIST"
        launchctl bootout "gui/$(id -u)/com.hermes.mesh-sync" 2>/dev/null || true
        launchctl bootstrap "gui/$(id -u)" "$PLIST"
        # no kickstart: step 5 runs one cycle synchronously, and macOS has no
        # flock, so firing the agent at the same time would race the rebase
    fi ;;
  none) say "schedule: skipped" ;;
esac

# 5. one cycle, so the result is visible now
if [ "$RUN" = 1 ] && [ "$DRY" = 0 ]; then
    say "running one sync cycle..."
    "$HERMES/bin/mesh-sync.sh" </dev/null || true
    tail -3 "$HERMES/logs/mesh-sync.log" 2>/dev/null || true
fi

say "done. heartbeat for state/$TARGET appears on the hub within the hour."
