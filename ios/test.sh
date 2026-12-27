#!/usr/bin/env bash
# Run the unit/layout tests on a simulator.
#   ./test.sh                      default simulator
#   SIM="iPhone 17e" ./test.sh     a specific one
set -euo pipefail
cd "$(dirname "$0")"

[ -f Config/Local.xcconfig ] || ./scripts/gen-local-config.sh
xcodegen generate --quiet

xcodebuild -project rlog.xcodeproj -scheme rlog -configuration Debug \
  -destination "platform=iOS Simulator,name=${SIM:-iPhone 18 Pro}" -derivedDataPath build-sim \
  -quiet test
# The shared tests again, on the Mac.
xcodebuild -project rlog.xcodeproj -scheme rlogMac -destination 'platform=macOS' -derivedDataPath build-mac \
  -allowProvisioningUpdates -quiet test
