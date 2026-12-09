#!/usr/bin/env bash
# run-scrape-exact.sh — deliver the requested number of *matching* reviews.
#
# `since` is applied AFTER fetching: `count` is the number of raw reviews fetched,
# so a 90-day window can return fewer rows than asked. This wrapper keeps fetching
# with a larger count until it has the target number of surviving rows, then merges,
# de-dupes and trims.
#
# The star filter has been removed from both scrapers: collection is always all
# ratings, and app-reviews-analyst picks the band with options.rating_max.
#
# Usage:
#   bash run-scrape-exact.sh <pagePath> <param> <value> <target> [key=value ...]
#   bash run-scrape-exact.sh /app-store-reviews value "https://apps.apple.com/cn/app/id741292507" 20 countries=cn since=2026-08-30
#
# Env:
#   MONSTERGET_MAX_FETCH      upper bound for one request's count (default 1000)
#   MONSTERGET_EXACT_ATTEMPTS max number of requests (default 5)
#
# Stdout: one JSON object, same shape as run-scrape.sh plus:
#   "requested": target, "attempts": N, "fetched": raw rows, "files": [ ... ]
#   "status":"exhausted" when the store ran out before reaching the target.
#
# Without `since` this delegates to run-scrape.sh unchanged.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$SCRIPT_DIR/lib.sh"

if [ $# -lt 4 ]; then
  echo '{"status":"failed","error":"usage: run-scrape-exact.sh <pagePath> <param> <value> <target> [key=value ...]"}'
  exit 2
fi

PAGEPATH="$1"; PARAM="$2"; VALUE="$3"; TARGET="$4"
shift 4

# `since` is applied AFTER fetching, so the delivered rows can be fewer than
# `count`. That is the only case this wrapper is for: collection is otherwise
# unfiltered, and the analyst picks the rating band with rating_max.
CLIENT_FILTER=""
for kv in "$@"; do
  case "$kv" in since=*) CLIENT_FILTER=1 ;; esac
done

if [ -z "$CLIENT_FILTER" ]; then
  exec bash "$SCRIPT_DIR/run-scrape.sh" "$PAGEPATH" "$PARAM" "$VALUE" "$TARGET" "$@"
fi

MAX_FETCH="${MONSTERGET_MAX_FETCH:-1000}"
MAX_ATTEMPTS="${MONSTERGET_EXACT_ATTEMPTS:-5}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

ATTEMPT=0
# First request already overshoots: the star filter keeps ~60-80%, so asking for
# 1.7x the target usually lands in one attempt instead of two.
FETCH=$(( (TARGET * 17 + 9) / 10 ))
[ "$FETCH" -lt "$TARGET" ] && FETCH="$TARGET"
[ "$FETCH" -gt "$MAX_FETCH" ] && FETCH="$MAX_FETCH"
MERGED=0
FILES_JSON=""
LAST_COUNT=0

while [ "$ATTEMPT" -lt "$MAX_ATTEMPTS" ]; do
  ATTEMPT=$((ATTEMPT + 1))
  echo "exact: attempt $ATTEMPT, fetching $FETCH raw reviews (target $TARGET matching) ..." >&2

  if ! OUT="$(bash "$SCRIPT_DIR/run-scrape.sh" "$PAGEPATH" "$PARAM" "$VALUE" "$FETCH" "$@")"; then
    # no_task / timeout / not installed: retrying with a bigger count cannot help.
    printf '%s\n' "$OUT"
    exit 1
  fi

  FILE="$(printf '%s' "$OUT" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("file",""))' 2>/dev/null)"
  DIR="$(printf '%s' "$OUT" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("dir",""))' 2>/dev/null)"
  [ -n "$FILE" ] && [ -f "$DIR/$FILE" ] || { printf '%s\n' "$OUT"; exit 1; }
  cp "$DIR/$FILE" "$WORK/attempt-$ATTEMPT.csv"

  if [ -n "$FILES_JSON" ]; then FILES_JSON="$FILES_JSON,"; fi
  FILES_JSON="$FILES_JSON\"$(basename "$WORK/attempt-$ATTEMPT.csv")\""

  # Merge + de-dupe + trim to the target (most recent first).
  MERGED="$(python3 - "$WORK" "$TARGET" "$PAGEPATH" <<'PY'
import csv, glob, os, sys
work, target, pagepath = sys.argv[1], int(sys.argv[2]), sys.argv[3]
rows, seen = [], set()
key = "评论ID" if "app-store" in pagepath else None

for path in sorted(glob.glob(os.path.join(work, "attempt-*.csv"))):
    with open(path, encoding="utf-8-sig", newline="") as fh:
        reader = csv.DictReader(fh)
        fields = reader.fieldnames or []
        for r in reader:
            k = (r.get(key) or "") if key else "\x1f".join(str(v) for v in r.values())
            if k and k in seen:
                continue
            seen.add(k)
            rows.append(r)

out = os.path.join(work, "merged.csv")
with open(out, "w", encoding="utf-8-sig", newline="") as fh:
    w = csv.DictWriter(fh, fieldnames=fields)
    w.writeheader()
    w.writerows(rows)

print(len(rows))
PY
)"
  MERGED="${MERGED:-0}"

  echo "exact: attempt $ATTEMPT returned $MERGED matching rows (target $TARGET)" >&2
  # Enough matching rows?
  [ "$MERGED" -ge "$TARGET" ] && break
  # No growth → the store has nothing more to give.
  [ "$MERGED" -le "$LAST_COUNT" ] && break
  LAST_COUNT="$MERGED"
  # Grow the raw fetch, capped.
  NEXT=$((FETCH * 2))
  [ "$NEXT" -gt "$MAX_FETCH" ] && NEXT="$MAX_FETCH"
  [ "$NEXT" -le "$FETCH" ] && break
  FETCH="$NEXT"
done

FINAL="$WORK/merged.csv"
[ -f "$FINAL" ] || { echo '{"status":"failed","error":"no CSV produced"}'; exit 1; }

# Trim to the requested number of matching rows, keeping the newest.
python3 - "$FINAL" "$TARGET" "$PAGEPATH" <<'PY'
import csv, sys
path, target, pagepath = sys.argv[1], int(sys.argv[2]), sys.argv[3]
with open(path, encoding="utf-8-sig", newline="") as fh:
    reader = csv.DictReader(fh)
    fields = reader.fieldnames or []
    rows = list(reader)
if "app-store" in pagepath and rows and "时间" in rows[0]:
    rows.sort(key=lambda r: r.get("时间") or "", reverse=True)
with open(path, "w", encoding="utf-8-sig", newline="") as fh:
    w = csv.DictWriter(fh, fieldnames=fields)
    w.writeheader()
    w.writerows(rows[:target])
PY

DL_DIR="$(resolve_download_dir)"
mkdir -p "$DL_DIR" 2>/dev/null || true
APP_HINT="$(printf '%s' "$VALUE" | sed -n 's#.*/id\([0-9][0-9]*\).*#\1#p')"
[ -n "$APP_HINT" ] || APP_HINT="$(printf '%s' "$VALUE" | tr -c 'A-Za-z0-9._-' '_')"
STAMP="$(date +%Y%m%d)"
OUT_NAME="reviews-${APP_HINT}-${TARGET}-${STAMP}.csv"
cp "$FINAL" "$DL_DIR/$OUT_NAME"
ROWCOUNT="$(python3 -c "
import csv,sys
with open(sys.argv[1],encoding='utf-8-sig',newline='') as fh:
    print(sum(1 for _ in csv.DictReader(fh)))
" "$FINAL")"

if [ "$ROWCOUNT" -ge "$TARGET" ]; then STATUS="ready"; else STATUS="exhausted"; fi

printf '{"status":"%s","file":"%s","dir":"%s","rowCount":%s,"requested":%s,"attempts":%s,"fetchedLast":%s,"files":[%s],"empty":%s}\n' \
  "$STATUS" "$OUT_NAME" "$DL_DIR" "$ROWCOUNT" "$TARGET" "$ATTEMPT" "$FETCH" "$FILES_JSON" \
  "$([ "$ROWCOUNT" = "0" ] && echo true || echo false)"

[ "$STATUS" = "ready" ] && exit 0 || exit 1
