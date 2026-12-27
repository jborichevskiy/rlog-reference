#!/usr/bin/env bash
# Generate, build, install, and launch on the connected iPhone.
#   ./run.sh                    rlog: build + install + launch
#   ./run.sh build              rlog: build only
#   ./run.sh playground         the playground app, the same way
#   ./run.sh playground build
set -euo pipefail
cd "$(dirname "$0")"
APP_NAME=rlog
if [ "${1:-}" = rlog ] || [ "${1:-}" = playground ]; then APP_NAME=$1; shift; fi
BUNDLE_ID=com.example.$APP_NAME

# First USB/network-connected physical iPhone with Developer Mode on, unless DEVICE is set.
DEVICE=${DEVICE:-$(xcrun devicectl list devices --json-output /dev/stdout 2>/dev/null \
  | deno eval 'const j=JSON.parse(await new Response(Deno.stdin.readable).text());
      const d=j.result.devices.find(d=>d.hardwareProperties?.platform==="iOS"
        && d.deviceProperties?.developerModeStatus==="enabled");
      console.log(d?.hardwareProperties?.udid ?? "")')}
[ -n "$DEVICE" ] || { echo "No iPhone with Developer Mode enabled found."; exit 1; }

[ -f Config/Local.xcconfig ] || ./scripts/gen-local-config.sh
xcodegen generate --quiet

xcodebuild -project rlog.xcodeproj -scheme "$APP_NAME" -configuration Debug \
  -destination "id=$DEVICE" -derivedDataPath build -allowProvisioningUpdates \
  -quiet build

[ "${1:-}" = "build" ] && exit 0

APP=build/Build/Products/Debug-iphoneos/$APP_NAME.app
xcrun devicectl device install app --device "$DEVICE" "$APP"

# Keep this build's symbols: a crash report only names functions with the dSYM of the
# exact build that crashed, and the next build overwrites it. crashes.sh reads these.
if [ -d "$APP.dSYM" ]; then
  STAMP=$(date +%Y%m%d-%H%M%S)
  mkdir -p "symbols/$STAMP"
  cp -R "$APP.dSYM" "symbols/$STAMP/"
  ls -1d symbols/*/ | sort | tail -r | tail -n +31 | xargs rm -rf   # newest 30
fi
xcrun devicectl device process launch --device "$DEVICE" --terminate-existing "$BUNDLE_ID" \
  || echo "Installed. If launch failed: trust the developer profile in Settings → General → VPN & Device Management."
