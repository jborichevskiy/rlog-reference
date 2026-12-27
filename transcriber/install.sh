#!/bin/zsh
# Install (or reinstall) the transcriber as a LaunchDaemon on this Mac (the mini): it starts
# at boot, before anyone logs in, and restarts if it crashes. Runs as you, not root.
#   ./transcriber/install.sh              (asks for your password once, for sudo)
# Needs whisper.cpp and ffmpeg (brew install whisper-cpp ffmpeg) and a model:
#   curl -L -o ~/rlog-hub/models/ggml-large-v3-turbo.bin \
#     https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo.bin
#   curl -L -o ~/rlog-hub/models/ggml-silero-v5.1.2.bin \
#     https://huggingface.co/ggml-org/whisper-vad/resolve/main/ggml-silero-v5.1.2.bin
# Config, in $HUB (default ~/rlog-hub):
#   transcriber.env   TRANSCRIBE_TOKEN, WHISPER_MODEL, WHISPER_VAD_MODEL, PORT (8791), HOST,
#                     WHISPER_LANGUAGE   (chmod 600)
#   logs/transcriber.log
# A hub uses it by setting TRANSCRIBE_URL (http://<this Mac on Tailscale>:8791) and the same
# TRANSCRIBE_TOKEN in its hub.env.
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
HUB="${HUB:-$HOME/rlog-hub}"
LABEL="dev.rlog.transcriber"
PLIST="/Library/LaunchDaemons/$LABEL.plist"
DENO="$(command -v deno || true)"
BIN="$(dirname "$(command -v whisper-cli || echo /opt/homebrew/bin/whisper-cli)")"

[[ -n "$DENO" ]] || { echo "deno not found (brew install deno)"; exit 1; }
[[ -x "$BIN/whisper-cli" && -x "$BIN/ffmpeg" ]] || { echo "whisper-cli or ffmpeg not found (brew install whisper-cpp ffmpeg)"; exit 1; }
[[ -f "$HUB/transcriber.env" ]] || { echo "missing $HUB/transcriber.env"; exit 1; }
mkdir -p "$HUB/logs"
PORT="$(sed -n 's/^PORT=//p' "$HUB/transcriber.env")"; PORT="${PORT:-8791}"

"$DENO" cache "$REPO/transcriber/serve.ts"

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
    <string>--allow-run=ffmpeg,whisper-cli</string>
    <string>--env-file=$HUB/transcriber.env</string>
    <string>$REPO/transcriber/serve.ts</string>
  </array>
  <key>WorkingDirectory</key><string>$REPO/transcriber</string>
  <key>EnvironmentVariables</key>
  <dict>
    <key>HOME</key><string>$HOME</string>
    <key>PATH</key><string>$BIN:$(dirname "$DENO"):/usr/bin:/bin:/usr/sbin:/sbin</string>
  </dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>10</integer>
  <key>StandardOutPath</key><string>$HUB/logs/transcriber.log</string>
  <key>StandardErrorPath</key><string>$HUB/logs/transcriber.log</string>
</dict>
</plist>
EOF

sudo launchctl bootout "system/$LABEL" 2>/dev/null || true
sudo install -m 644 -o root -g wheel "$tmp" "$PLIST"
rm -f "$tmp"
sudo launchctl bootstrap system "$PLIST"
sleep 3
echo "installed $LABEL"
curl -s "http://localhost:$PORT/health" && echo || echo "not answering yet; see $HUB/logs/transcriber.log"
