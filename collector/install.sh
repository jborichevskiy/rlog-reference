#!/usr/bin/env bash
# Runs the history collector every 5 minutes on this computer, as a LaunchAgent
# (dev.rlog.history). Safe to run again after moving the repo or changing this file.
#   ./install.sh             install or update
#   ./install.sh uninstall   stop and remove
# macOS keeps background programs out of other apps' data, so deno needs Full Disk Access
# (System Settings → Privacy & Security) before this can read Brave's history.
# Log: ~/Library/Logs/rlog-collector.log (a line only when something was new, or failed).
set -euo pipefail
cd "$(dirname "$0")"
LABEL=dev.rlog.history
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
if [ "${1:-}" = "uninstall" ]; then
  rm -f "$PLIST"
  echo "removed $LABEL"
  exit 0
fi
DENO="$(command -v deno)"
mkdir -p "$HOME/Library/LaunchAgents" "$HOME/Library/Logs"
cat > "$PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>WorkingDirectory</key><string>$PWD</string>
  <key>ProgramArguments</key>
  <array>
    <string>$DENO</string><string>run</string>
    <string>--allow-read</string><string>--allow-write</string><string>--allow-env</string>
    <string>--allow-net</string><string>--allow-sys=hostname</string>
    <string>history.ts</string><string>--quiet</string>
  </array>
  <key>EnvironmentVariables</key><dict><key>NO_COLOR</key><string>1</string></dict>
  <key>StartInterval</key><integer>300</integer>
  <key>RunAtLoad</key><true/>
  <key>ProcessType</key><string>Background</string>
  <key>StandardOutPath</key><string>$HOME/Library/Logs/rlog-collector.log</string>
  <key>StandardErrorPath</key><string>$HOME/Library/Logs/rlog-collector.log</string>
</dict>
</plist>
PLIST
launchctl bootstrap "gui/$(id -u)" "$PLIST"
echo "installed $LABEL: every 5 minutes, log in ~/Library/Logs/rlog-collector.log"
