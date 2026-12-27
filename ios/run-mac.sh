#!/usr/bin/env bash
# Build and launch the Mac app (rlogMac). Its data lives in the sandbox container:
# ~/Library/Containers/com.example.rlog.mac/Data/Library/Application Support/
#   ./run-mac.sh            build + launch
#   ./run-mac.sh build      build only
set -euo pipefail
cd "$(dirname "$0")"
[ -f Config/Local.xcconfig ] || ./scripts/gen-local-config.sh
xcodegen generate --quiet
xcodebuild -project rlog.xcodeproj -scheme rlogMac -configuration Debug -destination 'platform=macOS' \
  -derivedDataPath build-mac -allowProvisioningUpdates -quiet build
[ "${1:-}" = "build" ] && exit 0
pkill -x rlog || true
while pgrep -x rlog >/dev/null; do sleep 0.2; done # let the old copy quit first
open build-mac/Build/Products/Debug/rlog.app
