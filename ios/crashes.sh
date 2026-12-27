#!/usr/bin/env bash
# Pull what the phone knows about rlog's crashes into ios/crashes/<time>/:
#   reports/     the crash reports iOS wrote (.ips), with function names filled in
#   app/         the app's own trail: events.log (what it was doing), metrickit/*.json
# then print the newest report's summary (scripts/crash-summary.ts does any other one)
# and the event log around each launch.
#   ./crashes.sh            pull and summarize
#   ./crashes.sh --all      every rlog report on the phone, not only the newest 10
# The phone has to be unlocked and reachable (cable, or the same Wi-Fi).
set -euo pipefail
cd "$(dirname "$0")"
BUNDLE_ID=com.example.rlog
KEEP=10; [ "${1:-}" = "--all" ] && KEEP=100000

DEVICE=${DEVICE:-$(xcrun devicectl list devices --json-output /dev/stdout 2>/dev/null \
  | deno eval 'const j=JSON.parse(await new Response(Deno.stdin.readable).text());
      const d=j.result.devices.find(d=>d.hardwareProperties?.platform==="iOS"
        && d.deviceProperties?.developerModeStatus==="enabled");
      console.log(d?.hardwareProperties?.udid ?? "")')}
[ -n "$DEVICE" ] || { echo "No iPhone with Developer Mode enabled found."; exit 1; }

OUT=crashes/$(date +%Y%m%d-%H%M%S)
mkdir -p "$OUT/reports" "$OUT/app"

# --- the app's own log ---
xcrun devicectl device copy from --device "$DEVICE" --quiet \
  --domain-type appDataContainer --domain-identifier "$BUNDLE_ID" \
  --source Library/Logs/rlog --destination "$OUT/app" \
  || echo "No app log yet (the build on the phone predates it, or the phone is locked)."

# --- iOS's crash reports ---
LIST=$(mktemp)
xcrun devicectl device info files --device "$DEVICE" --domain-type systemCrashLogs \
  --json-output "$LIST" >/dev/null
NAMES=$(deno eval 'const j=JSON.parse(Deno.readTextFileSync(Deno.args[0]));
    const names=(j.result?.files??[]).map(f=>f.relativePath??f.name??f.path??"")
      .filter(n=>/(^|\/)rlog(Share)?[-_.]/.test(n) && !/\/$/.test(n));
    console.log(names.sort().slice(-Number(Deno.args[1])).join("\n"))' "$LIST" "$KEEP")
rm -f "$LIST"
while IFS= read -r name; do
  [ -n "$name" ] || continue
  xcrun devicectl device copy from --device "$DEVICE" --quiet --domain-type systemCrashLogs \
    --source "$name" --destination "$OUT/reports/$(basename "$name")" || echo "couldn't copy $name"
done <<< "$NAMES"

# --- names on the frames ---
SYMBOLICATOR=$(xcode-select -p)/../SharedFrameworks/CoreSymbolicationDT.framework/Versions/A/Resources/CrashSymbolicator.py
for ips in "$OUT"/reports/*.ips; do
  [ -e "$ips" ] || continue
  python3 "$SYMBOLICATOR" -d symbols -d build/Build/Products/Debug-iphoneos \
    -o "${ips%.ips}.symbolicated.ips" -p "$ips" >/dev/null 2>&1 || true
done

# --- summary ---
echo "== $OUT =="
echo; echo "-- crash reports (newest last) --"
ls -1 "$OUT/reports" 2>/dev/null | grep -v symbolicated || true
[ -n "$(ls -A "$OUT/reports" 2>/dev/null)" ] || echo "(none)"
NEWEST=$(ls "$OUT"/reports/*.symbolicated.ips 2>/dev/null | tail -1)
if [ -n "$NEWEST" ]; then
  echo; echo "-- the newest one --"
  deno run --allow-read scripts/crash-summary.ts "$NEWEST" || true
fi
if [ -d "$OUT/app/metrickit" ] || [ -d "$OUT/app/rlog/metrickit" ]; then
  echo; echo "-- MetricKit --"; ls -1 "$OUT"/app/metrickit "$OUT"/app/rlog/metrickit 2>/dev/null || true
fi
EVENTS=$(find "$OUT/app" -name events.log | head -1)
if [ -n "$EVENTS" ]; then
  echo; echo "-- events.log: the 25 lines before each of the last 3 launches, and the tail --"
  awk '{ line[NR]=$0 } / launch +────/ { at[++n]=NR }
       END { for (i=(n>3?n-2:1); i<=n; i++) { s=at[i]-25; if (s<1) s=1
               for (k=s; k<=at[i]+1 && k<=NR; k++) print line[k]; print "" } }' "$EVENTS"
  echo "…"; tail -15 "$EVENTS"
fi
