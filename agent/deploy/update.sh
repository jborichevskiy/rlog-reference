#!/bin/zsh
# Pull the latest code and restart the server. Run on the Mac mini:  ./deploy/update.sh  (sudo, for the restart)
set -euo pipefail
REPO="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO"
# Use the same node the launchd service runs with, not whatever the shell's nvm default is.
PLIST="/Library/LaunchDaemons/dev.rlog-pi.server.plist"
NODE_DIR="$(plutil -extract ProgramArguments.0 raw -o - "$PLIST" 2>/dev/null | xargs dirname || true)"
[[ -n "$NODE_DIR" ]] && export PATH="$NODE_DIR:$PATH"
git pull --ff-only
npm ci --omit=dev
# A restart is safe: pi-durable resumes unfinished work from its last checkpoint.
sudo launchctl kickstart -k "system/dev.rlog-pi.server"
echo "restarted; tail -f $REPO/logs/server.log"
