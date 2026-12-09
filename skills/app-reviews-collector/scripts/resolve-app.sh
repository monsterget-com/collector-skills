#!/usr/bin/env bash
# resolve-app.sh — resolve a user's app name / store link / numeric ID into a
# concrete App Store app BEFORE any review collection starts.
#
# Why this exists: a wrong (invented) app id does not fail loudly. The platform
# simply returns a few unrelated rows, and the report looks like "a small
# sample" instead of "the wrong app".
#
# Usage:
#   bash resolve-app.sh "<name>"            # search, up to 5 candidates
#   bash resolve-app.sh "<store url|id>"    # lookup, exactly one app
#   bash resolve-app.sh "<name>" us         # country code, default cn
#
# Stdout (JSON):
#   {"mode":"lookup","found":true,"appId":"1458072671","name":"剪映…",
#    "seller":"Shenzhen …","country":"cn","url":"https://apps.apple.com/…"}
#   {"mode":"search","found":true,"country":"cn","candidates":[{…},…]}
#   {"mode":"lookup","found":false,"appId":"1500855883","country":"cn"}
#
# Exit: 0 = at least one app resolved, 1 = nothing found, 2 = bad usage
# Network: itunes.apple.com public lookup/search API — no auth, no key.
set -u

INPUT="${1:-}"
COUNTRY="${2:-cn}"
[ -z "$INPUT" ] && { echo '{"found":false,"error":"usage: resolve-app.sh <name|url|id> [country]"}' >&2; exit 2; }

# Numeric id, or an apps.apple.com URL containing /id<digits>.
APP_ID=""
case "$INPUT" in
  *apps.apple.com*)
    APP_ID="$(printf '%s' "$INPUT" | sed -n 's#.*/id\([0-9][0-9]*\).*#\1#p')"
    ;;
  *[!0-9]*)
    : ;;                       # not numeric → treat as a search term
  *)
    APP_ID="$INPUT"
    ;;
esac

# Offline mode for tests: report what was parsed, make no network call.
if [ "${MONSTERGET_RESOLVE_DRY_RUN:-}" = "1" ]; then
  if [ -n "$APP_ID" ]; then
    printf '{"mode":"parsed","kind":"lookup","appId":"%s","country":"%s"}\n' "$APP_ID" "$COUNTRY"
  else
    printf '{"mode":"parsed","kind":"search","term":"%s","country":"%s"}\n' "$INPUT" "$COUNTRY"
  fi
  exit 0
fi

HEREDOC_PY="$(cat <<'PY'
import json, sys

mode, payload = sys.argv[1], json.load(sys.stdin)

def clean(x):
    return (str(x).replace('\\', '\\\\').replace('"', '\\"')
            if x is not None else "")

if mode == "lookup":
    results = payload.get("results") or []
    if not results:
        print(json.dumps({"mode": "lookup", "found": False,
                          "appId": sys.argv[2], "country": sys.argv[3]},
                         ensure_ascii=False))
        sys.exit(1)
    a = results[0]
    print(json.dumps({
        "mode": "lookup", "found": True,
        "appId": str(a.get("trackId", sys.argv[2])),
        "name": a.get("trackName", ""),
        "seller": a.get("sellerName", ""),
        "bundleId": a.get("bundleId", ""),
        "version": a.get("version", ""),
        "releasedAt": a.get("currentVersionReleaseDate", ""),
        "country": sys.argv[3],
        "url": a.get("trackViewUrl", ""),
    }, ensure_ascii=False))
    sys.exit(0)

results = payload.get("results") or []
if not results:
    print(json.dumps({"mode": "search", "found": False,
                      "term": sys.argv[2], "country": sys.argv[3]},
                     ensure_ascii=False))
    sys.exit(1)

def norm(s):
    s = (s or "").lower()
    s = s.replace(" ", "").replace("　", "")
    for ch in ":：-—–_|,，.。!！?？'\"“”()（）[]【】":
        s = s.replace(ch, "")
    return s

term = norm(sys.argv[2])
cands = []
hits = 0
for a in results[:5]:
    name = a.get("trackName", "")
    n = norm(name)
    if n == term:
        match = "exact"
    elif term and term in n:
        match = "contains"
    else:
        match = "other"
    if match != "other":
        hits += 1
    cands.append({
        "appId": str(a.get("trackId", "")),
        "name": name,
        "seller": a.get("sellerName", ""),
        "bundleId": a.get("bundleId", ""),
        "match": match,
        "url": a.get("trackViewUrl", ""),
    })

matching = [c for c in cands if c["match"] != "other"]

if hits == 0:
    # Nothing in this storefront actually matches the name. The top hit may be a
    # different app with a similar name (剪映→CapCut, CapCut→剪映). Ask for a link.
    disambiguation = "ask_for_link"
elif hits == 1:
    disambiguation = "confirm"
else:
    disambiguation = "pick"

print(json.dumps({"mode": "search", "found": hits > 0, "term": sys.argv[2],
                  "country": sys.argv[3], "disambiguation": disambiguation,
                  "candidates": matching}, ensure_ascii=False))
sys.exit(0 if hits > 0 else 1)
PY
)"

run_json() { # run_json <mode> <term> [stdin-derived]
  if command -v python3 >/dev/null 2>&1; then
    python3 -c "$HEREDOC_PY" "$1" "$2" "$COUNTRY"
    return $?
  fi
  return 9   # no python3 → caller falls back
}

if [ -n "$APP_ID" ]; then
  BODY="$(curl -s --max-time 20 "https://itunes.apple.com/lookup?id=${APP_ID}&country=${COUNTRY}" 2>/dev/null)"
  printf '%s' "$BODY" | run_json lookup "$APP_ID"
  rc=$?
  if [ "$rc" != 9 ]; then exit "$rc"; fi

  # Fallback without python3: single-app lookup only.
  NAME="$(printf '%s' "$BODY" | sed -n 's/.*"trackName":"\([^"]*\)".*/\1/p' | head -n1)"
  if [ -z "$NAME" ]; then
    printf '{"mode":"lookup","found":false,"appId":"%s","country":"%s"}\n' "$APP_ID" "$COUNTRY"
    exit 1
  fi
  SELLER="$(printf '%s' "$BODY" | sed -n 's/.*"sellerName":"\([^"]*\)".*/\1/p' | head -n1)"
  URL="$(printf '%s' "$BODY" | sed -n 's/.*"trackViewUrl":"\([^"]*\)".*/\1/p' | head -n1)"
  printf '{"mode":"lookup","found":true,"appId":"%s","name":"%s","seller":"%s","country":"%s","url":"%s"}\n' \
    "$APP_ID" "$NAME" "$SELLER" "$COUNTRY" "$URL"
  exit 0
fi

BODY="$(curl -sG --max-time 20 "https://itunes.apple.com/search" \
  --data-urlencode "term=${INPUT}" \
  --data-urlencode "country=${COUNTRY}" \
  --data-urlencode "entity=software" \
  --data-urlencode "limit=5" 2>/dev/null)"
printf '%s' "$BODY" | run_json search "$INPUT"
rc=$?
if [ "$rc" = 9 ]; then
  printf '{"mode":"search","found":false,"term":"%s","country":"%s","hint":"python3 is required to list candidates — ask the user for the App Store link instead"}\n' \
    "$INPUT" "$COUNTRY"
  exit 1
fi
exit "$rc"
