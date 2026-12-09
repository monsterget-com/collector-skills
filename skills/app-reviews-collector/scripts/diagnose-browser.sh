#!/usr/bin/env bash
# diagnose-browser.sh — find out why a scrape never created a task.
#
# Prints one JSON object with:
#   - resolved browser, binary path, whether it exists
#   - whether the browser process is running
#   - platform reachability (HTTP status of generate-task-id)
#   - saved state (browser_pref / browser_last_ok)
#   - front tab URL + title (macOS, via AppleScript) — tells you whether the page
#     is open and whether it landed on a login screen
#
# Usage:
#   bash diagnose-browser.sh                 # inspect the saved browser
#   bash diagnose-browser.sh edge            # inspect a specific build
#   bash diagnose-browser.sh edge --open URL # open URL first, then inspect
#
# Read-only: it never edits state, never scans the extension, never reads profiles.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$SCRIPT_DIR/lib.sh"

WANT="${1:-}"
[ -z "$WANT" ] && WANT="$(state_get browser_pref)"
[ -z "$WANT" ] && WANT="none"
shift || true

OPEN_URL=""
if [ "${1:-}" = "--open" ] && [ -n "${2:-}" ]; then
  OPEN_URL="$2"
fi

# Resolve without persisting anything.
BROWSER="none"; BROWSER_EXE=""; BROWSER_FULLPATH=""
_select_browser "$WANT" 2>/dev/null || true

BIN_EXISTS=false
[ -n "$BROWSER_FULLPATH" ] && [ -f "$BROWSER_FULLPATH" ] && BIN_EXISTS=true

RUNNING=false
PROC_COUNT=0
if [ -n "$BROWSER_EXE" ]; then
  PROC_COUNT="$(pgrep -f "$BROWSER_EXE" 2>/dev/null | wc -l | tr -d ' ')"
  [ "${PROC_COUNT:-0}" -gt 0 ] && RUNNING=true
fi

HTTP="$(curl -s -o /dev/null -w "%{http_code}" --max-time 10 "$BASE_URL/api/agent/generate-task-id" 2>/dev/null)"

if [ -n "$OPEN_URL" ]; then
  open_url "$OPEN_URL"
  sleep 6
fi

# Front tab (macOS only). Tells us whether the page is open and where it landed.
TAB_URL=""
TAB_TITLE=""
if [ "$(detect_os)" = "macos" ] && [ "$RUNNING" = true ]; then
  APP="$(_browser_app_name "$WANT" 2>/dev/null)"
  if [ -n "$APP" ]; then
    TAB_INFO="$(osascript 2>/dev/null <<OSA
tell application "$APP"
  if (count of windows) > 0 then
    set u to URL of active tab of front window
    set t to title of active tab of front window
    return u & "\t" & t
  else
    return "NO_WINDOW"
  end if
end tell
OSA
)"
    case "$TAB_INFO" in
      NO_WINDOW|"") : ;;
      *) TAB_URL="${TAB_INFO%%$'\t'*}"; TAB_TITLE="${TAB_INFO#*$'\t'}" ;;
    esac
  fi
fi

json_escape() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'; }

printf '{"browser":"%s","exe":"%s","binary":"%s","binary_exists":%s,"running":%s,"processes":%s,"platform_http":"%s","browser_pref":"%s","browser_last_ok":"%s","front_tab_url":"%s","front_tab_title":"%s"}\n' \
  "$WANT" "$(json_escape "$BROWSER_EXE")" "$(json_escape "$BROWSER_FULLPATH")" \
  "$BIN_EXISTS" "$RUNNING" "${PROC_COUNT:-0}" "$HTTP" \
  "$(json_escape "$(state_get browser_pref)")" "$(json_escape "$(state_get browser_last_ok)")" \
  "$(json_escape "$TAB_URL")" "$(json_escape "$TAB_TITLE")"
