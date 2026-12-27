#!/bin/zsh
# Install (or reinstall) the rlog-pi server as a LaunchDaemon on this Mac: it starts at
# boot, before anyone logs in, and restarts if it crashes. Runs as you, not root.
# Run from the repo on the Mac mini:  ./deploy/install.sh   (asks for your password, for sudo)
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
LABEL="dev.rlog-pi.server"
PLIST="/Library/LaunchDaemons/$LABEL.plist"
OLD_AGENT="$HOME/Library/LaunchAgents/$LABEL.plist"  # where earlier installs put it
NODE="$(command -v node || true)"

[[ -n "$NODE" ]] || { echo "node not found; install Node 24+ first (e.g. brew install node)"; exit 1; }
[[ "$("$NODE" -p 'process.versions.node.split(".")[0]')" -ge 24 ]] || { echo "need Node 24+, have $("$NODE" -v)"; exit 1; }
[[ -f "$REPO/.env" ]] || { echo "missing $REPO/.env (copy .env.example and fill it in)"; exit 1; }
grep -q '^PI_SERVER_TOKEN=.\+' "$REPO/.env" || echo "warning: no PI_SERVER_TOKEN in .env, so the server only listens on localhost"

cd "$REPO"
npm ci --omit=dev
mkdir -p "$REPO/logs"

tmp="$(mktemp)"
cat > "$tmp" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>UserName</key><string>$(id -un)</string>
  <key>ProgramArguments</key>
  <array>
    <string>$NODE</string>
    <string>--env-file=$REPO/.env</string>
    <string>$REPO/src/server.ts</string>
  </array>
  <key>WorkingDirectory</key><string>$REPO</string>
  <key>EnvironmentVariables</key>
  <dict>
    <key>HOME</key><string>$HOME</string>
    <key>PATH</key><string>$(dirname "$NODE"):/usr/bin:/bin:/usr/sbin:/sbin</string>
  </dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>10</integer>
  <key>StandardOutPath</key><string>$REPO/logs/server.log</string>
  <key>StandardErrorPath</key><string>$REPO/logs/server.log</string>
</dict>
</plist>
EOF

# Retire the per-login agent from earlier installs; it only started after a GUI login.
launchctl bootout "gui/$UID/$LABEL" 2>/dev/null || true
rm -f "$OLD_AGENT"

sudo launchctl bootout "system/$LABEL" 2>/dev/null || true
sudo install -m 644 -o root -g wheel "$tmp" "$PLIST"
rm -f "$tmp"
sudo launchctl bootstrap system "$PLIST"
sleep 2
echo "installed $LABEL"
curl -s "http://localhost:${PORT:-8787}/api/health" && echo || echo "not answering yet; see $REPO/logs/server.log"
