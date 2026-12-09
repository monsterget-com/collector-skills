#!/usr/bin/env bash
# poll-task.sh — resume an existing agent scrape: poll its delivery status and
# download the CSV. Use it after run-scrape.sh printed status=timeout.
#
# A timeout on the client does NOT kill the task: the batch keeps running on the
# server and its CSV stays available for 24h. Starting a new scrape instead is
# the wrong move — the old batch still holds the concurrency slot, so the new
# one queues behind a 429 and often reports no_task after five minutes.
#
# Usage:  bash poll-task.sh [--status] <taskId>
#   --status   print the current delivery status once; do not wait, do not download
#
# Reads:  state.json (download_dir) — where to save the CSV
# Writes: state.json (last_task_id)
# Stdout: one JSON object
#   ready:      {"status":"ready","taskId":"...","file":"...","dir":"...","rowCount":N,"empty":false,"resumed":true}
#   timeout:    {"status":"timeout","taskId":"...","resume":"...","error":"..."}
#   status:     the raw status object from /api/agent/delivery/task/<id>/status
# Exit:   0 = CSV downloaded or status printed, 1 = failed / not ready in time
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$SCRIPT_DIR/lib.sh"

STATUS_ONLY=0
if [ "${1:-}" = "--status" ]; then
  STATUS_ONLY=1
  shift
fi

TASK_ID="${1:-}"
if [ -z "$TASK_ID" ]; then
  echo '{"status":"failed","error":"usage: poll-task.sh [--status] <taskId>"}'
  exit 2
fi
case "$TASK_ID" in
  *[!A-Za-z0-9-]*)
    echo '{"status":"failed","error":"invalid taskId — expected the uuid printed by run-scrape.sh"}'
    exit 2
    ;;
esac

state_set last_task_id "$TASK_ID"
STATUS_URL="$BASE_URL/api/agent/delivery/task/$TASK_ID/status"

fetch_status() {
  curl -s --max-time 10 "$STATUS_URL" 2>/dev/null
}

# ---- --status: one query, no waiting --------------------------------------
if [ "$STATUS_ONLY" = 1 ]; then
  S="$(fetch_status)"
  if [ -z "$S" ]; then
    printf '{"status":"failed","taskId":"%s","error":"platform unreachable"}\n' "$TASK_ID"
    exit 1
  fi
  case "$S" in
    *delivery_not_found*)
      printf '{"status":"failed","taskId":"%s","error":"delivery not found — check the taskId, or it was already downloaded"}\n' "$TASK_ID"
      exit 1
      ;;
  esac
  printf '%s\n' "$S"
  exit 0
fi

# ---- poll until ready / downloaded ---------------------------------------
MAX_POLLS=$(( POLL_TIMEOUT_SEC / POLL_INTERVAL ))
[ "$MAX_POLLS" -lt 1 ] && MAX_POLLS=1
STATUS=""
SEEN=false
POLL_N=0
for _ in $(seq 1 "$MAX_POLLS"); do
  POLL_N=$((POLL_N + 1))
  STATUS="$(fetch_status)"
  [ -n "$STATUS" ] && SEEN=true
  case "$STATUS" in
    *'"status":"ready"'*)      break ;;
    *'"status":"downloaded"'*) break ;;
    *delivery_not_found*)
      printf '{"status":"failed","taskId":"%s","error":"delivery not found — check the taskId, or it was already downloaded"}\n' "$TASK_ID"
      exit 1
      ;;
  esac
  sleep "$POLL_INTERVAL"
done

if [ "$SEEN" != true ]; then
  printf '{"status":"failed","taskId":"%s","error":"platform unreachable"}\n' "$TASK_ID"
  exit 1
fi

FILENAME="$(echo "$STATUS" | sed -n 's/.*"filename":"\([^"]*\)".*/\1/p')"
ROWCOUNT="$(echo "$STATUS" | sed -n 's/.*"resultCount":\([0-9]*\).*/\1/p')"
STATUSVAL="$(echo "$STATUS" | sed -n 's/.*"status":"\([^"]*\)".*/\1/p')"

case "$STATUSVAL" in
  ready)
    DL_DIR="$(resolve_download_dir)"
    if ! mkdir -p "$DL_DIR" 2>/dev/null; then
      printf '{"status":"failed","taskId":"%s","error":"cannot create download dir: %s"}\n' "$TASK_ID" "$DL_DIR"
      exit 1
    fi
    if OUT="$(download_delivery "$TASK_ID" "$DL_DIR" "$FILENAME")"; then
      EMPTY=false
      [ "${ROWCOUNT:-0}" = "0" ] && EMPTY=true
      printf '{"status":"ready","taskId":"%s","file":"%s","dir":"%s","rowCount":%s,"empty":%s,"resumed":true}\n' \
        "$TASK_ID" "$(basename "$OUT")" "$DL_DIR" "${ROWCOUNT:-0}" "$EMPTY"
    else
      rc=$?
      case "$rc" in
        3) ERR="downloaded file is empty" ;;
        4) ERR="data buffer unavailable after retries — run again (new taskId)" ;;
        5) ERR="CSV is tombstoned (one download only) — it was already downloaded" ;;
        *) ERR="download failed — check platform reachability" ;;
      esac
      if [ "$rc" = "5" ]; then
        printf '{"status":"already_downloaded","taskId":"%s","error":"%s"}\n' "$TASK_ID" "$ERR"
      else
        printf '{"status":"failed","taskId":"%s","error":"%s"}\n' "$TASK_ID" "$ERR"
      fi
      exit 1
    fi
    ;;
  downloaded)
    printf '{"status":"already_downloaded","taskId":"%s","error":"CSV is tombstoned (one download only) — it was already downloaded"}\n' "$TASK_ID"
    exit 1
    ;;
  *)
    printf '{"status":"timeout","taskId":"%s","waited":%s,"resume":"bash %s/poll-task.sh %s","error":"still processing after %s seconds — the task is alive, this is not a failure","hint":"poll again later, or raise MONSTERGET_POLL_TIMEOUT"}\n' \
      "$TASK_ID" "$POLL_TIMEOUT_SEC" "$SCRIPT_DIR" "$TASK_ID" "$POLL_TIMEOUT_SEC"
    exit 1
    ;;
esac
