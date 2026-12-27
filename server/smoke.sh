#!/usr/bin/env bash
# Phase 1 acceptance: create a capture, upload audio + photo, post breadcrumbs, read it all back.
#   BASE=http://localhost:8787 TOKEN=dev ./smoke.sh
#   BASE=http://<mini>.<tailnet>.ts.net:8788 TOKEN=... ./smoke.sh
set -euo pipefail
: "${BASE:?set BASE}" "${TOKEN:?set TOKEN}"
AUTH=(-H "Authorization: Bearer $TOKEN")
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
uuid() { uuidgen | tr A-Z a-z; }

# Test media: a real AAC .m4a (macOS `say` + `afconvert`) and a small JPEG.
say -o "$tmp/note.aiff" "This is a capture smoke test."
afconvert -f m4af -d aac -b 64000 -c 1 "$tmp/note.aiff" "$tmp/note.m4a"
sips -s format jpeg -Z 800 /System/Library/CoreServices/CoreTypes.bundle/Contents/Resources/TrashIcon.icns \
  --out "$tmp/photo.jpg" >/dev/null 2>&1 || true
[ -s "$tmp/photo.jpg" ] || printf '\xff\xd8\xff\xd9' >"$tmp/photo.jpg"

CID=$(uuid); AID=$(uuid); PID=$(uuid); L1=$(uuid); L2=$(uuid)
NOW=$(date -u +%Y-%m-%dT%H:%M:%S.000Z)
ABYTES=$(stat -f%z "$tmp/note.m4a"); PBYTES=$(stat -f%z "$tmp/photo.jpg")

echo "== health";      curl -fsS "$BASE/api/health"; echo
echo "== no auth -> 401"; curl -s -o /dev/null -w '%{http_code}\n' -X POST "$BASE/api/captures"

echo "== upsert capture $CID"
curl -fsS "${AUTH[@]}" -H 'content-type: application/json' "$BASE/api/captures" -d @- <<JSON; echo
{"id":"$CID","created_at":"$NOW","updated_at":"$NOW","lat":37.7749,"lon":-122.4194,"h_accuracy":8,"altitude":12,
 "text":"smoke test <b>escaped?</b>","transcript":null,
 "attachments":[
   {"id":"$AID","kind":"audio","mime":"audio/mp4","bytes":$ABYTES,"duration_s":2.5},
   {"id":"$PID","kind":"photo","mime":"image/jpeg","bytes":$PBYTES}]}
JSON

echo "== upload audio";  UP=$(curl -fsS "${AUTH[@]}" -X PUT -H 'content-type: audio/mp4' --data-binary @"$tmp/note.m4a" "$BASE/api/captures/$CID/attachments/$AID"); echo "$UP"
KEY=$(printf '%s' "$UP" | sed -n 's/.*"key":"\([^"]*\)".*/\1/p') # files are stored by their sha256
echo "== upload again (idempotent)"; curl -fsS "${AUTH[@]}" -X PUT -H 'content-type: audio/mp4' --data-binary @"$tmp/note.m4a" "$BASE/api/captures/$CID/attachments/$AID"; echo
echo "== upload photo";  curl -fsS "${AUTH[@]}" -X PUT -H 'content-type: image/jpeg' --data-binary @"$tmp/photo.jpg" "$BASE/api/captures/$CID/attachments/$PID"; echo

echo "== stale update ignored, newer update applied"
OLD=$(date -u -v-1H +%Y-%m-%dT%H:%M:%S.000Z); NEW=$(date -u -v+1S +%Y-%m-%dT%H:%M:%S.000Z)
curl -fsS "${AUTH[@]}" -H 'content-type: application/json' "$BASE/api/captures" \
  -d "{\"id\":\"$CID\",\"created_at\":\"$NOW\",\"updated_at\":\"$OLD\",\"text\":\"STALE\"}" >/dev/null
curl -fsS "${AUTH[@]}" -H 'content-type: application/json' "$BASE/api/captures" \
  -d "{\"id\":\"$CID\",\"created_at\":\"$NOW\",\"updated_at\":\"$NEW\",\"lat\":37.7749,\"lon\":-122.4194,\"h_accuracy\":8,\"text\":\"smoke test <b>escaped?</b>\",\"transcript\":\"This is a capture smoke test.\",\"attachments\":[{\"id\":\"$AID\",\"kind\":\"audio\",\"mime\":\"audio/mp4\",\"duration_s\":2.5},{\"id\":\"$PID\",\"kind\":\"photo\",\"mime\":\"image/jpeg\",\"caption\":\"A red mug on a desk\"}]}"
echo

echo "== breadcrumbs (posted twice, insert-or-ignore)"
LOCS="[{\"id\":\"$L1\",\"ts\":\"$NOW\",\"lat\":37.7749,\"lon\":-122.4194,\"h_accuracy\":5,\"speed\":1.2,\"course\":90},
       {\"id\":\"$L2\",\"ts\":\"$NEW\",\"lat\":37.7752,\"lon\":-122.4190,\"h_accuracy\":6}]"
curl -fsS "${AUTH[@]}" -H 'content-type: application/json' "$BASE/api/locations" -d "$LOCS"; echo
curl -fsS "${AUTH[@]}" -H 'content-type: application/json' "$BASE/api/locations" -d "$LOCS"; echo

echo "== change feed has it, with a revision"
curl -fsS "${AUTH[@]}" "$BASE/api/changes?since=0&limit=500" | grep -q "\"id\":\"$CID\".*\"rev\":\"" && echo "in /api/changes"
curl -fsS "${AUTH[@]}" "$BASE/api/captures/$CID/revisions" | grep -o '"device":"[a-z]*"' | sort | uniq -c

echo "== feed"
curl -fsS "${AUTH[@]}" "$BASE/api/captures?limit=1"; echo
curl -fsS "${AUTH[@]}" "$BASE/api/captures?limit=1" | grep -o '"caption":"A red mug on a desk"' || { echo "caption missing from feed"; exit 1; }
echo "== caption kept when a later post omits it"
curl -fsS "${AUTH[@]}" -H 'content-type: application/json' "$BASE/api/captures" \
  -d "{\"id\":\"$CID\",\"created_at\":\"$NOW\",\"updated_at\":\"$NEW\",\"attachments\":[{\"id\":\"$PID\",\"kind\":\"photo\",\"mime\":\"image/jpeg\"}]}" >/dev/null
curl -fsS "${AUTH[@]}" "$BASE/api/captures?limit=1" | grep -o '"caption":"A red mug on a desk"' || { echo "caption was wiped"; exit 1; }

echo "== media full / range"
curl -fsS "${AUTH[@]}" -o "$tmp/back.m4a" -w '%{http_code} %{content_type} %{size_download}B\n' "$BASE/media/$KEY"
cmp "$tmp/note.m4a" "$tmp/back.m4a" && echo "audio round-trips byte-identical"
curl -fsS "${AUTH[@]}" -H 'Range: bytes=0-1' -o /dev/null -w '%{http_code} range\n' "$BASE/media/$KEY"

echo "== inbox via cookie"
curl -fsS -c "$tmp/jar" -o /dev/null -w 'login %{http_code} -> %{redirect_url}\n' "$BASE/login?token=$TOKEN"
curl -fsS -b "$tmp/jar" "$BASE/" | grep -c "$CID" | sed 's/^/inbox mentions capture: /'
if [ "${KEEP:-}" = 1 ]; then
  echo "OK — KEEP=1, test data left in place. Open $BASE/login?token=… to see it."
else
  echo "== cleanup"
  curl -fsS "${AUTH[@]}" -X DELETE "$BASE/api/captures/$CID"; echo
  curl -fsS "${AUTH[@]}" -X DELETE -H 'content-type: application/json' "$BASE/api/locations" -d "[\"$L1\",\"$L2\"]"; echo
  echo "OK (set KEEP=1 to leave the test data in place)"
fi
