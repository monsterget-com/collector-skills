#!/usr/bin/env bash
# run-scrape.sh — run one scrape end-to-end and download the CSV.
#
# Usage:  bash run-scrape.sh <pagePath> <param> <value> [count] [key=value ...]
#   bash run-scrape.sh /tiktok-search-video query "mike tyson" 20
#   bash run-scrape.sh /tiktok-tag query beauty 30
#   bash run-scrape.sh /tiktok-profile usernames "mike,jenifer,tiktok" 3
#   bash run-scrape.sh /x-tweet-comments values "url1,url2" 200 comment_sort=recent
#   bash run-scrape.sh /x-home-timeline - "" 50 feed=following
#
# Reads:  state.json (browser_pref) — which browser the user chose during installation
# Writes: state.json (last_task_id, last_scrape_url)
# Stdout: {"status":"ready","taskId":"...","file":"...csv","rowCount":20,"empty":false,"url":"..."}
# Exit:   0 = CSV downloaded, 1 = failed (stdout has status + error)
#
# Fire-and-forget: opens the browser, verifies the process started, polls until ready,
# downloads. Never asks the user anything.
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$SCRIPT_DIR/lib.sh"

# --params <pagePath>: print the parameter contract before scraping
if [ "${1:-}" = "--params" ]; then
  print_params "${2:-}"
  exit $?
fi

if [ $# -lt 3 ]; then
  echo '{"status":"failed","error":"usage: run-scrape.sh <pagePath> <param> <value> [count] [key=value ...]"}'
  exit 2
fi

PAGEPATH="$1"
PARAM="$2"
VALUE="$3"

# Fail in ~1s on a wrong parameter name instead of after a 5-minute timeout.
if ! validate_param "$PAGEPATH" "$PARAM"; then
  exit 2
fi

# A batch param carrying one value is a page-contract mistake: the batch branch
# needs >=2 values, so the page falls through to an empty singular param and
# reports "missing query parameters" while the form already shows the account.
# Normalise it (usernames=a -> username=a, profileUrls=<one> -> profileUrl).
PARAM="$(normalize_param "$PAGEPATH" "$PARAM" "$VALUE")"
COUNT="${4:-}"
if [ $# -ge 4 ]; then
  shift 4
else
  shift $#
fi

# Extra options: key=value pairs (e.g. sort=latest, comment_sort=recent, pages=2)
EXTRA_QS=""
for kv in "$@"; do
  case "$kv" in
    *=*)
      k="${kv%%=*}"
      v="${kv#*=}"
      [ -n "$k" ] && EXTRA_QS="${EXTRA_QS}&${k}=$(urlencode "$v")"
      ;;
    *)
      echo '{"status":"failed","error":"extra options must be key=value"}'
      exit 2
      ;;
  esac
done

# A batch of N values, or a pages=N chain, runs N sub-tasks under one parent, so
# the 20-minute default only covers small runs. Scale the budget with N unless
# the caller set MONSTERGET_POLL_TIMEOUT explicitly.
PAGE_ITEMS=1
case "$EXTRA_QS" in
  *"&pages="*)
    PAGE_ITEMS="${EXTRA_QS#*&pages=}"
    PAGE_ITEMS="${PAGE_ITEMS%%&*}"
    case "$PAGE_ITEMS" in ''|*[!0-9]*) PAGE_ITEMS=1 ;; esac
    [ "$PAGE_ITEMS" -lt 2 ] && PAGE_ITEMS=1
    ;;
esac
POLL_TIMEOUT_SEC="$(poll_timeout_for "$PAGEPATH" "$PARAM" "$VALUE" "$PAGE_ITEMS")"

# 本地 E2E：human=1 让页面只准备 agent shim + 填表，不自动点击；
# 由外部 CDP/Playwright 派发可信点击（isTrusted=true）。默认关闭。
if [ "${MONSTERGET_HUMAN_CLICK:-0}" = "1" ]; then
  EXTRA_QS="${EXTRA_QS}&human=1"
fi

detect_browser
if [ "$BROWSER" = "none" ]; then
  printf '{"status":"failed","error":"no browser preference saved — run choose-browser.sh first","browser":"","installed":%s,"hint":"ask the user which browser has the extension, then save it"}\n' \
    "$(installed_browsers_json)"
  exit 1
fi

# Fail in one second — not after a 20-minute poll — when the chosen build is not
# even installed on this machine. This is the "you opened the wrong Edge" case.
if ! _browser_binary_exists "$BROWSER"; then
  printf '{"status":"failed","error":"%s is not installed on this machine","browser":"%s","installed":%s,"hint":"ask the user to pick one of the installed browsers, or install the one they use"}\n' \
    "$BROWSER" "$BROWSER" "$(installed_browsers_json)"
  exit 1
fi

TASK_ID="$(generate_task_id)"
if [ -z "$TASK_ID" ]; then
  echo '{"status":"failed","error":"platform unreachable"}'
  exit 1
fi
state_set last_task_id "$TASK_ID"

COUNT_ARG=""
[ -n "$COUNT" ] && [ "$COUNT" != "-" ] && COUNT_ARG="&count=$COUNT"

# App Store: the page/extension needs a full store URL. A bare numeric id is
# accepted by the form but the extension opens the store homepage instead of the
# app page, which looks like "the app has no reviews". Normalise here.
if [ "$PAGEPATH" = "/app-store-reviews" ]; then
  case "$VALUE" in
    *[!0-9]*) : ;;                                   # already a URL / not numeric
    *) COUNTRY_FIRST="$(printf '%s' "${EXTRA_QS#*countries=}" | cut -d'&' -f1 | cut -d',' -f1)"
       if [ -n "$COUNTRY_FIRST" ] && [ "$COUNTRY_FIRST" != "$EXTRA_QS" ]; then
         VALUE="https://apps.apple.com/${COUNTRY_FIRST}/app/id${VALUE}"
       else
         VALUE="https://apps.apple.com/app/id${VALUE}"
       fi ;;
  esac
  # strip tracking params some share sheets add
  VALUE="$(printf '%s' "$VALUE" | sed 's/[?&]uo=[0-9]*//g')"
fi

VALUE_ARG=""
if [ -n "$PARAM" ] && [ "$PARAM" != "-" ] && [ -n "$VALUE" ]; then
  VALUE_ARG="&${PARAM}=$(urlencode "$VALUE")"
fi

URL="$SITE_URL${PAGEPATH}?auto=1&agentTaskId=${TASK_ID}${VALUE_ARG}${COUNT_ARG}${EXTRA_QS}"
state_set last_scrape_url "$URL"

log_line "start task=$TASK_ID page=$PAGEPATH count=${COUNT:--} budget=${POLL_TIMEOUT_SEC}s browser=$BROWSER bin=$BROWSER_FULLPATH url=$URL"

# ---- open + verify the browser process actually started (never ask the user) ----
open_url "$URL"
STARTED=false
for _ in 1 2 3; do
  if browser_running; then STARTED=true; break; fi
  sleep 1
done
if [ "$STARTED" != true ]; then
  # the launch can fail silently (exe not in PATH) — retry via the full path
  open_url "$URL"
  sleep 2
  browser_running && STARTED=true
fi
log_line "browser started=$STARTED procs=$(pgrep -f "$BROWSER_EXE" 2>/dev/null | wc -l | tr -d ' ')"
if [ "$STARTED" != true ]; then
  printf '{"status":"failed","taskId":"%s","url":"%s","error":"browser did not start — open the URL manually in the extension browser"}\n' \
    "$TASK_ID" "$URL"
  exit 1
fi

# ---- poll until ready (default 20 min, batch can set MONSTERGET_POLL_TIMEOUT=1800) ----
# `not_found` (task not created YET) is NOT terminal — the page may be waiting for
# a concurrency slot (429 backoff, up to ~5 min) before it POSTs the task.
STATUS="{}"
MAX_POLLS=$(( POLL_TIMEOUT_SEC / POLL_INTERVAL ))
[ "$MAX_POLLS" -lt 1 ] && MAX_POLLS=1
# Fast path: if the page never even creates the task, say so within
# MONSTERGET_START_TIMEOUT seconds instead of burning the full poll budget.
# A task that exists but is queued keeps the long timeout.
# 5 minutes: the page may be waiting for a concurrency slot (429 backoff) before
# it POSTs the task, and that is not an extension problem.
START_TIMEOUT="${MONSTERGET_START_TIMEOUT:-300}"
START_DEADLINE=$(( $(date +%s) + START_TIMEOUT ))
SEEN=false
POLL_N=0
for _ in $(seq 1 "$MAX_POLLS"); do
  POLL_N=$((POLL_N + 1))
  STATUS="$(curl -s --max-time 10 "$BASE_URL/api/agent/delivery/task/$TASK_ID/status" 2>/dev/null)"
  if [ "${MONSTERGET_DEBUG:-}" = "1" ] || [ $((POLL_N % 6)) -eq 1 ]; then
    log_line "poll $POLL_N status=$(printf '%s' "$STATUS" | cut -c1-160)"
  fi
  case "$STATUS" in
    *'"status":"ready"'*)      break ;;
    *'"status":"downloaded"'*) break ;;
  esac
  echo "$STATUS" | grep -q 'not_found' || SEEN=true
  if [ "$SEEN" != true ] && [ "$(date +%s)" -ge "$START_DEADLINE" ]; then
    break
  fi
  sleep "$POLL_INTERVAL"
done

FILENAME="$(echo "$STATUS" | sed -n 's/.*"filename":"\([^"]*\)".*/\1/p')"
ROWCOUNT="$(echo "$STATUS" | sed -n 's/.*"resultCount":\([0-9]*\).*/\1/p')"
STATUSVAL="$(echo "$STATUS" | sed -n 's/.*"status":"\([^"]*\)".*/\1/p')"

case "$STATUSVAL" in
  ready)
    log_line "ready task=$TASK_ID rows=${ROWCOUNT:-0} file=$FILENAME"
    DL_DIR="$(resolve_download_dir)"
    if ! mkdir -p "$DL_DIR" 2>/dev/null; then
      printf '{"status":"failed","taskId":"%s","url":"%s","error":"cannot create download dir: %s"}\n' \
        "$TASK_ID" "$URL" "$DL_DIR"
      exit 1
    fi
    if OUT="$(download_delivery "$TASK_ID" "$DL_DIR" "$FILENAME")"; then
      state_set browser_last_ok "$BROWSER"
      EMPTY=false
      [ "${ROWCOUNT:-0}" = "0" ] && EMPTY=true
      printf '{"status":"ready","taskId":"%s","file":"%s","dir":"%s","rowCount":%s,"empty":%s,"url":"%s"}\n' \
        "$TASK_ID" "$(basename "$OUT")" "$DL_DIR" "${ROWCOUNT:-0}" "$EMPTY" "$URL"
    else
      rc=$?
      case "$rc" in
        3) ERR="downloaded file is empty" ;;
        4) ERR="data buffer unavailable after retries — run again (new taskId)" ;;
        5) ERR="CSV is tombstoned (one download only) — generate a new taskId and scrape again" ;;
        *) ERR="download failed — check platform reachability" ;;
      esac
      if [ "$rc" = "5" ]; then
        printf '{"status":"already_downloaded","taskId":"%s","error":"%s"}\n' "$TASK_ID" "$ERR"
      else
        printf '{"status":"failed","taskId":"%s","url":"%s","error":"%s"}\n' "$TASK_ID" "$URL" "$ERR"
      fi
      exit 1
    fi
    ;;
  downloaded)
    printf '{"status":"already_downloaded","taskId":"%s","error":"CSV is tombstoned (one download only) — generate a new taskId and scrape again"}\n' \
      "$TASK_ID"
    exit 1
    ;;
  *)
    LAST_OK="$(state_get browser_last_ok)"
    log_line "failed task=$TASK_ID polls=$POLL_N seen=$SEEN status=$(printf '%s' "$STATUS" | cut -c1-160)"
    if echo "$STATUS" | grep -q 'not_found' && [ "$SEEN" != true ]; then
      # The page never reached the platform: extension, login, or wrong browser.
      if [ -n "$LAST_OK" ] && [ "$LAST_OK" != "$BROWSER" ]; then
        HINT="the last browser that worked was $LAST_OK — offer it"
      else
        HINT="ask the user to confirm the extension and monsterget.com login in $BROWSER"
      fi
      printf '{"status":"no_task","taskId":"%s","url":"%s","browser":"%s","installed":%s,"last_ok":"%s","waited":%s,"error":"no task was created in %s seconds — the page never reached the platform","causes":["the extension is not installed in %s","monsterget.com is not logged in in %s","a different build was opened (Edge vs Edge Beta/Dev)"],"hint":"%s"}\n' \
        "$TASK_ID" "$URL" "$BROWSER" "$(installed_browsers_json)" "$LAST_OK" "$START_TIMEOUT" \
        "$START_TIMEOUT" "$BROWSER" "$BROWSER" "$HINT"
    else
      printf '{"status":"timeout","taskId":"%s","url":"%s","browser":"%s","installed":%s,"last_ok":"%s","waited":%s,"resume":"bash %s/poll-task.sh %s","error":"not ready within %s seconds — the task is still running on the server, this is not a failure","hint":"resume with poll-task.sh; do not start a new scrape, the running batch still holds the concurrency slot"}\n' \
        "$TASK_ID" "$URL" "$BROWSER" "$(installed_browsers_json)" "$LAST_OK" "$POLL_TIMEOUT_SEC" "$SCRIPT_DIR" "$TASK_ID" "$POLL_TIMEOUT_SEC"
    fi
    exit 1
    ;;
esac
