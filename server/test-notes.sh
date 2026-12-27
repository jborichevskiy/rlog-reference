#!/bin/bash
# Exercise the real Swift client and Deno hub together on disposable local stores.
set -euo pipefail
cd "$(dirname "$0")"
tmp=$(mktemp -d)
HOST=127.0.0.1 PORT=18987 CAPTURE_TOKEN=dev DATA_DIR="$tmp" deno run \
  --allow-net=127.0.0.1:18987 --allow-env --allow-read --allow-write="$tmp" dev.ts >"$tmp/server.log" 2>&1 &
pid=$!
trap 'kill "$pid" 2>/dev/null || true; wait "$pid" || true; rm -r "$tmp"' EXIT
sleep 1
kill -0 "$pid" || { cat "$tmp/server.log"; exit 1; }
curl -fsS http://127.0.0.1:18987/api/health | grep -q '"notes":1'
cd ../ios
xcodegen generate --quiet
xcodebuild -project rlog.xcodeproj -scheme rlogMac -destination 'platform=macOS' \
  -derivedDataPath build-mac RLOG_SERVER_URL= RLOG_TOKEN= RLOG_AGENT_URL= RLOG_AGENT_TOKEN= \
  'OTHER_SWIFT_FLAGS=$(inherited) -DNOTE_LOOPBACK' test
