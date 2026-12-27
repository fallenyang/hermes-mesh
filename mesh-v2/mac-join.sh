#!/usr/bin/env bash
# macOS onboarding for Hermes Mesh v2: join the fleet, then install a launchd
# timer (join-fleet.sh has no launchd mode). Idempotent.
set -euo pipefail
MESH_HUB="${MESH_HUB:-ubuntu@165.1.79.185}"
MACHINE="${MACHINE:-MacBook-Air}"
HERMES="${HERMES_HOME:-$HOME/.hermes}"
mkdir -p "$HOME/mesh-v2" "$HOME/Library/LaunchAgents" "$HERMES/bin" "$HERMES/logs"
# </dev/null on every stdin reader: when this script is piped (ssh ... | bash),
# ssh/scp would otherwise eat the rest of the script from stdin.
scp -q -o StrictHostKeyChecking=accept-new "$MESH_HUB:hermes/mesh-deploy/join-fleet.sh" \
    "$MESH_HUB:hermes/mesh-deploy/mesh-sync.sh" "$HOME/mesh-v2/" </dev/null
MESH_HUB="$MESH_HUB" bash "$HOME/mesh-v2/join-fleet.sh" --machine "$MACHINE" --scheduler none </dev/null
PLIST="$HOME/Library/LaunchAgents/com.hermes.mesh-sync.plist"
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
launchctl kickstart -k "gui/$(id -u)/com.hermes.mesh-sync"
sleep 3
tail -3 "$HERMES/logs/mesh-sync.log"