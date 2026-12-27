#!/bin/zsh
# Install (or reinstall) the rlog hub as a LaunchDaemon on this Mac: it starts at boot,
# before anyone logs in, and restarts if it crashes. Runs as you, not root.
#   ./server/deploy/install.sh            (asks for your password once, for sudo)
# Config and data live outside the repo, in $HUB (default ~/rlog-hub):
#   hub.env   CAPTURE_TOKEN, CAPTURE_READ_TOKEN, PORT, DATA_DIR, HOST   (chmod 600)
#             and for the blog: BLOG_REPO, BLOG_PREVIEW_URL, BLOG_GITHUB_REPO, BLOG_TOKEN_FILE
#   data/     capture.db + blobs/
#   logs/     hub.log
set -euo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
HUB="${HUB:-$HOME/rlog-hub}"
LABEL="dev.rlog.hub"
PLIST="/Library/LaunchDaemons/$LABEL.plist"
DENO="$(command -v deno || true)"

[[ -n "$DENO" ]] || { echo "deno not found (brew install deno)"; exit 1; }
[[ -f "$HUB/hub.env" ]] || { echo "missing $HUB/hub.env"; exit 1; }
mkdir -p "$HUB/logs"
PORT="$(sed -n 's/^PORT=//p' "$HUB/hub.env")"; PORT="${PORT:-8788}"

# With a blog checkout configured, the hub runs its preview (`hugo serve`), and for that
# may run exactly one program: the Hugo the blog's justfile pins.
BLOG="$(sed -n 's/^BLOG_REPO=//p' "$HUB/hub.env")"
RUN=""
if [[ -n "$BLOG" ]]; then
  HUGO="$BLOG/.bin/hugo-$(sed -n 's/^hugo_version := "\(.*\)"/\1/p' "$BLOG/justfile")"
  [[ -x "$HUGO" ]] || { echo "missing $HUGO (the blog's justfile downloads it: just install-hugo)"; exit 1; }
  RUN="    <string>--allow-run=$HUGO</string>"
fi

# Fetch dependencies now, as you, so the daemon starts without the network.
"$DENO" cache "$REPO/server/dev.ts"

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
    <string>$DENO</string>
    <string>run</string>
    <string>--allow-net</string>
    <string>--allow-env</string>
    <string>--allow-read</string>
    <string>--allow-write</string>
$RUN
    <string>--env-file=$HUB/hub.env</string>
    <string>$REPO/server/dev.ts</string>
  </array>
  <key>WorkingDirectory</key><string>$REPO/server</string>
  <key>EnvironmentVariables</key>
  <dict>
    <key>HOME</key><string>$HOME</string>
    <key>PATH</key><string>$(dirname "$DENO"):/usr/bin:/bin:/usr/sbin:/sbin</string>
  </dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>10</integer>
  <key>StandardOutPath</key><string>$HUB/logs/hub.log</string>
  <key>StandardErrorPath</key><string>$HUB/logs/hub.log</string>
</dict>
</plist>
EOF

# The preview used to be its own daemon; the hub runs it now.
sudo launchctl bootout system/dev.rlog.blog-preview 2>/dev/null || true
sudo rm -f /Library/LaunchDaemons/dev.rlog.blog-preview.plist
pkill -f "hugo-.* serve" 2>/dev/null || true
sudo launchctl bootout "system/$LABEL" 2>/dev/null || true
sudo install -m 644 -o root -g wheel "$tmp" "$PLIST"
rm -f "$tmp"
sudo launchctl bootstrap system "$PLIST"
sleep 3
echo "installed $LABEL"
curl -s "http://localhost:$PORT/api/health" && echo || echo "not answering yet; see $HUB/logs/hub.log"
