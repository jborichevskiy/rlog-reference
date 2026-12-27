#!/bin/zsh
# Nightly encrypted backup of the hub and the agent's files to a restic repository (Cloudflare R2).
# Run by the LaunchDaemon dev.rlog.backup (see dev.rlog.backup.plist); also fine to run by hand.
# Setup and restore are in server/README.md.
#   $HUB/backup.env   RESTIC_REPOSITORY, RESTIC_PASSWORD, AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY   (chmod 600)
#   $HUB/backup-status.json   the last run: ok, time, and the snapshot id or the step that failed
set -euo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
HUB="${HUB:-$HOME/rlog-hub}"
HUB_DATA="${HUB_DATA:-$HUB/data}"
AGENT="${AGENT:-$REPO/agent}"
STAGING="$HUB/backup-staging"
STATUS="$HUB/backup-status.json"

now() { date -u +%Y-%m-%dT%H:%M:%SZ; }
step="start"
snapshot=""
finish() {
  local code=$?
  if (( code == 0 )); then
    echo "{\"ok\":true,\"time\":\"$(now)\",\"snapshot\":\"$snapshot\"}" > "$STATUS"
    echo "$(now) backup ok, snapshot $snapshot"
  else
    echo "{\"ok\":false,\"time\":\"$(now)\",\"error\":\"failed at: $step\"}" > "$STATUS"
    echo "$(now) backup FAILED at: $step"
  fi
}
trap finish EXIT

echo "$(now) backup starting"

step="load backup.env"
[[ -f "$HUB/backup.env" ]] || { echo "missing $HUB/backup.env"; exit 1; }
set -a; source "$HUB/backup.env"; set +a

# Copy the live databases with sqlite's own backup, which gives a consistent copy even while
# the hub is writing. Copying a WAL database's files directly can give a torn one.
step="copy databases"
[[ -f "$HUB_DATA/capture.db" && -d "$HUB_DATA/blobs" ]] || { echo "no capture.db or blobs/ in $HUB_DATA"; exit 1; }
rm -rf "$STAGING"; mkdir -p "$STAGING/workspace"
sqlite3 "$HUB_DATA/capture.db" ".backup '$STAGING/capture.db'"
[[ -f "$AGENT/data/pi.sqlite" ]] && sqlite3 "$AGENT/data/pi.sqlite" ".backup '$STAGING/pi.sqlite'"
for db in "$AGENT"/workspace/*.sqlite(N); do
  sqlite3 "$db" ".backup '$STAGING/workspace/${db:t}'"
done

step="restic backup"
paths=("$STAGING" "$HUB_DATA/blobs")
for p in "$AGENT/workspace" "$HUB/hub.env" "$AGENT/.env"; do
  [[ -e "$p" ]] && paths+=("$p")
done
out="$(restic backup --exclude "$AGENT/workspace/*.sqlite*" "${paths[@]}" 2>&1)" || { echo "$out"; exit 1; }
echo "$out"
snapshot="$(echo "$out" | sed -n 's/^snapshot \([0-9a-f]*\) saved$/\1/p')"

step="restic forget"
restic forget --quiet --prune --keep-daily 7 --keep-weekly 4 --keep-monthly 12
