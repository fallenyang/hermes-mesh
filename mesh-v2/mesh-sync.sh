#!/usr/bin/env bash
# Hermes Mesh v2 — single-copy git sync.
# ~/.hermes/skills and ~/.hermes/memories are git worktrees: the live files ARE
# the repo. No rsync, no force, no merge engine. A conflict is never a dead end:
# the work is committed to a per-machine branch, pushed to the hub, and the
# worker returns to the hub tip so it keeps syncing.
set -uo pipefail

HERMES="${HERMES_HOME:-$HOME/.hermes}"
LOG="$HERMES/logs/mesh-sync.log"
CONF="$HERMES/mesh.conf"
MACHINE="${MACHINE:-$(hostname)}"
[ -f "$CONF" ] && . "$CONF"
mkdir -p "$(dirname "$LOG")"

log() { printf '[%s] %s\n' "$(date '+%F %T')" "$*" >>"$LOG"; }
HEALTH="OK"
CONFLICT_REPOS=""
GITID=(-c user.name="Hermes Mesh" -c user.email=mesh@localhost)

# One run at a time: a manual run landing on a cron tick would rebase twice.
if command -v flock >/dev/null; then
    exec 9>"$HERMES/.mesh-sync.lock"
    flock -n 9 || { log "skip: another mesh-sync is already running"; exit 0; }
fi

commit_local() {   # repo-dir
    local d="$1"
    [ -d "$d" ] || return 0
    if [ -n "$(git -C "$d" status --porcelain 2>/dev/null)" ]; then
        git -C "$d" add -A
        if git -C "$d" "${GITID[@]}" \
             commit -q -m "$MACHINE: $(date '+%F %T')" 2>>"$LOG"; then
            log "$(basename "$d"): committed local changes"
        fi
    fi
}

in_progress() {    # repo-dir -> 0 if a rebase/cherry-pick or unresolved conflict is pending
    local d="$1"
    [ -e "$(git -C "$d" rev-parse --git-path rebase-merge 2>/dev/null)" ] && return 0
    [ -e "$(git -C "$d" rev-parse --git-path rebase-apply 2>/dev/null)" ] && return 0
    [ -e "$(git -C "$d" rev-parse --git-path CHERRY_PICK_HEAD 2>/dev/null)" ] && return 0
    [ -e "$(git -C "$d" rev-parse --git-path MERGE_HEAD 2>/dev/null)" ] && return 0
    [ -e "$(git -C "$d" rev-parse --git-path REVERT_HEAD 2>/dev/null)" ] && return 0
    [ -n "$(git -C "$d" ls-files -u 2>/dev/null)" ] && return 0
    return 1
}

rescue() {         # repo-dir name reason -> park the work on the hub, return to hub tip
    local d="$1" name="$2" reason="$3" br n=2
    br="mesh/${MACHINE}-${reason}-$(date '+%Y%m%d-%H%M%S')"
    while git -C "$d" show-ref --verify --quiet "refs/heads/$br"; do
        br="mesh/${MACHINE}-${reason}-$(date '+%Y%m%d-%H%M%S')-$n"; n=$((n + 1))
    done
    if ! git -C "$d" checkout -q -b "$br" 2>>"$LOG"; then
        log "$name: RESCUE FAILED to create $br"
        return 1
    fi
    git -C "$d" add -A
    git -C "$d" "${GITID[@]}" commit -q -m "$MACHINE: rescued $reason $(date '+%F %T')" 2>>"$LOG" || true
    if git -C "$d" push -q origin "HEAD:refs/heads/$br" 2>>"$LOG"; then
        log "$name: RESCUED to $br on hub"
    else
        log "$name: rescue push FAILED — work kept on local branch $br"
    fi
    # The branch holds the commits either way, so the worktree can return to the hub tip.
    if git -C "$d" checkout -q main 2>>"$LOG" && git -C "$d" reset --hard -q origin/main 2>>"$LOG"; then
        return 0
    fi
    log "$name: could not return to origin/main — left on $br"
    return 1
}

pull_rebase() {    # repo-dir -> 0 ok, 1 conflict, 2 network/other
    local d="$1" i
    git -C "$d" rebase --abort 2>/dev/null || true
    git -C "$d" cherry-pick --abort 2>/dev/null || true
    for i in 1 2 3; do
        if git -C "$d" "${GITID[@]}" pull --rebase --autostash -q origin main 2>>"$LOG"; then
            return 0
        fi
        if [ -n "$(git -C "$d" ls-files -u 2>/dev/null)" ]; then
            git -C "$d" rebase --abort 2>/dev/null
            return 1
        fi
        sleep $((i * 5))
    done
    git -C "$d" rebase --abort 2>/dev/null
    return 2
}

push_retry() {     # repo-dir -> 0 pushed, 1 failed (caller decides whether to rescue)
    local d="$1" i rc
    for i in 1 2 3; do
        if git -C "$d" push -q origin main 2>>"$LOG"; then return 0; fi
        pull_rebase "$d"; rc=$?
        [ $rc -eq 1 ] && return 1
        sleep $((i * 5))
    done
    return 1
}

for NAME in skills memories; do
    D="$HERMES/$NAME"
    if [ ! -e "$D/.git" ]; then
        log "$NAME: not a git worktree — skipped"
        [ "$HEALTH" = "OK" ] && HEALTH="WARN"; continue
    fi
    # Never commit over a half-finished rebase or unresolved conflict (that
    # stages conflict markers into history). Abort first; rescue only if stuck.
    if in_progress "$D"; then
        log "$NAME: leftover in-progress operation"
        git -C "$D" rebase --abort 2>/dev/null || true
        git -C "$D" cherry-pick --abort 2>/dev/null || true
        if git -C "$D" stash list 2>/dev/null | grep -q autostash; then
            git -C "$D" stash pop 2>>"$LOG" || true
        fi
        if [ -n "$(git -C "$D" ls-files -u 2>/dev/null)" ]; then
            HEALTH="CONFLICT"; CONFLICT_REPOS="$CONFLICT_REPOS $NAME"
            rescue "$D" "$NAME" leftover
            continue
        fi
    fi
    commit_local "$D"
    pull_rebase "$D"; RC=$?
    case $RC in
        1) log "$NAME: CONFLICT"
           HEALTH="CONFLICT"; CONFLICT_REPOS="$CONFLICT_REPOS $NAME"
           rescue "$D" "$NAME" conflict
           continue ;;
        2) log "$NAME: pull failed after 3 attempts"
           [ "$HEALTH" = "OK" ] && HEALTH="WARN"; continue ;;
    esac
    if push_retry "$D"; then
        log "$NAME: pushed $(git -C "$D" rev-parse --short HEAD)"
    else
        log "$NAME: push failed after 3 attempts"
        [ "$HEALTH" = "OK" ] && HEALTH="WARN"
        if in_progress "$D"; then
            git -C "$D" rebase --abort 2>/dev/null || true
        fi
        if [ -n "$(git -C "$D" ls-files -u 2>/dev/null)" ]; then
            rescue "$D" "$NAME" pushconflict
        fi
    fi
done

# Heartbeat into the state repo. Each machine owns one branch and one file, so
# heartbeats can never race or conflict with each other. Hourly when healthy,
# immediately whenever something is wrong (a stale heartbeat hides a stranded
# machine for hours otherwise).
STATE="$HERMES/mesh-state"
if [ -e "$STATE/.git" ] && { [ "$(date +%M)" -lt 5 ] || [ "$HEALTH" != "OK" ]; }; then
    MB="state/$(hostname)"
    git -C "$STATE" rebase --abort 2>/dev/null || true
    git -C "$STATE" cherry-pick --abort 2>/dev/null || true
    HEAD_SHA=$(git -C "$HERMES/skills" rev-parse --short HEAD 2>/dev/null || echo none)
    BEHIND=$(git -C "$HERMES/skills" rev-list --count HEAD..origin/main 2>/dev/null || echo -1)
    git -C "$STATE" checkout -q -B "$MB" 2>/dev/null || true
    printf '{"machine":"%s","hostname":"%s","ts":"%s","skills":"%s","behind":%s,"health":"%s"}\n' \
        "$MACHINE" "$(hostname)" "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$HEAD_SHA" "$BEHIND" "$HEALTH" \
        >"$STATE/$(hostname).json"
    git -C "$STATE" add -A
    git -C "$STATE" "${GITID[@]}" \
        commit -q -m "$MACHINE heartbeat $(date '+%F %T')" 2>/dev/null || true
    if git -C "$STATE" push -q --force origin "$MB" 2>>"$LOG"; then
        log "state: heartbeat pushed to $MB"
    else
        log "state: heartbeat push failed"
    fi
fi

log "HEALTH: ${HEALTH}${CONFLICT_REPOS:+ conflicts:$CONFLICT_REPOS}"
[ "$HEALTH" = "CONFLICT" ] && exit 1
exit 0
