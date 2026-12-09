#!/usr/bin/env bash
# lib.sh — shared helpers for MonsterGet skill scripts.
# Source this file from other scripts; it only defines functions/variables, runs nothing.
#
# Configuration via environment (all optional):
#   MONSTERGET_BASE_URL   API host           (default https://monsterget.com)
#   MONSTERGET_SITE_URL   page host          (default = BASE_URL)
#   MONSTERGET_STATE_DIR  state directory    (default ~/.monsterget)
#   MONSTERGET_STATE_FILE state file         (default $STATE_DIR/state.json)
#   MONSTERGET_POLLS      login-check polls  (default 12 × 5s)

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKILL_DIR="$(dirname "$SCRIPT_DIR")"
STATE_DIR="${MONSTERGET_STATE_DIR:-${MONSTERGET_HOME:-$HOME/.monsterget}}"
STATE_FILE="${MONSTERGET_STATE_FILE:-$STATE_DIR/state.json}"
BASE_URL="${MONSTERGET_BASE_URL:-https://monsterget.com}"
SITE_URL="${MONSTERGET_SITE_URL:-$BASE_URL}"
POLLS="${MONSTERGET_POLLS:-12}"
# 轮询总时长（秒）。Agent 任务可能因 429 排队（页面自愈最多 ~5min）+
# 批量串联休息（LinkedIn 每 8~15 个档案 20~30s）+ 实际抓取，5min 远远不够。
POLL_TIMEOUT_SEC="${MONSTERGET_POLL_TIMEOUT:-1200}"
POLL_INTERVAL="${MONSTERGET_POLL_INTERVAL:-5}"

# ---------------------------------------------------------------------------
# OS detection — windows | macos | linux | unknown
# ---------------------------------------------------------------------------
detect_os() {
  case "$(uname -s 2>/dev/null)" in
    MINGW*|MSYS*|CYGWIN*) echo "windows" ;;
    Darwin*)              echo "macos"   ;;
    Linux*)               echo "linux"   ;;
    *)                    echo "unknown" ;;
  esac
}

# ---------------------------------------------------------------------------
# Logging — one append-only file per machine, plus optional debug detail.
#   MONSTERGET_LOG_DIR   where to write (default $STATE_DIR/logs)
#   MONSTERGET_DEBUG=1   log every poll instead of every 30s
# Never fails the caller.
# ---------------------------------------------------------------------------
log_line() {
  local dir="${MONSTERGET_LOG_DIR:-$STATE_DIR/logs}"
  mkdir -p "$dir" 2>/dev/null || return 0
  printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >> "$dir/scrape.log" 2>/dev/null || true
}

# ---------------------------------------------------------------------------
# State persistence — tiny JSON key/value store (string values only)
# ---------------------------------------------------------------------------
state_init() {
  mkdir -p "$STATE_DIR" 2>/dev/null
  [ -f "$STATE_FILE" ] || printf '{}' > "$STATE_FILE"
}

# state_get <key>  → prints the value (or nothing if missing)
#
# Tolerant on purpose: other MonsterGet skills write the same file. The front
# door (scripts/state.py) used to emit pretty JSON — `"key": "value"` with a
# space after the colon — while this script only matched the compact form, so
# a front-door write silently hid `browser_pref` from every collector.
state_get() {
  state_init
  grep -o "\"$1\"[[:space:]]*:[[:space:]]*\"[^\"]*\"" "$STATE_FILE" 2>/dev/null \
    | head -n1 \
    | sed -e "s/^\"$1\"[[:space:]]*:[[:space:]]*\"//" -e 's/"$//'
}

# state_set <key> <value>  → upsert a string value, keeps other keys intact.
# The state file is single-line JSON, so grep -v (line-based) would delete the whole
# line when the key exists — use awk for a true in-place key replacement instead.
#
# v1.2.1 fix — awk sub() replacement treats unescaped & as "matched text",
# causing exponential corruption when values contain & (e.g. scrape URLs:
# "...?auto=1&agentTaskId=..."). Using match() + substr() string concatenation
# avoids any replacement-string semantics. Value passed via ENVIRON rather than
# -v to avoid -v expanding backslash escapes.
state_set() {
  local key="$1" value="${2//\"/\\\"}"
  state_init
  # Line-buffered: the key may sit on its own line (pretty JSON) or share a line
  # with the closing brace (compact JSON). Append the new key only when no line
  # matched, otherwise a pretty file grows a duplicate entry.
  MGS_K="$key" MGS_V="$value" awk '
    BEGIN { k=ENVIRON["MGS_K"]; v=ENVIRON["MGS_V"]; found=0; n=0 }
    {
      n++
      if (match($0, "\"" k "\"[[:space:]]*:[[:space:]]*\"[^\"]*\"")) {
        $0 = substr($0, 1, RSTART-1) "\"" k "\":\"" v "\"" substr($0, RSTART+RLENGTH)
        found=1
      }
      line[n] = $0
    }
    END {
      if (found) {
        for (i = 1; i <= n; i++) print line[i]
        exit
      }

      entry = "\"" k "\":\"" v "\""
      last = 0
      for (i = n; i >= 1; i--) if (index(line[i], "}") > 0) { last = i; break }

      if (last == 0) {
        print "{" entry "}"
        exit
      }

      brace_only = (line[last] ~ /^[[:space:]]*\}[[:space:]]*$/)
      empty_obj  = (line[last] ~ /^[[:space:]]*\{[[:space:]]*\}[[:space:]]*$/)

      if (empty_obj) {
        line[last] = "{" entry "}"
      } else if (brace_only && last > 1 && line[last-1] ~ /\{[[:space:]]*$/) {
        line[last-1] = line[last-1] entry
      } else if (brace_only && last > 1) {
        line[last-1] = line[last-1] "," entry
      } else if (brace_only) {
        line[last] = "{" entry "}"
      } else {
        pos = index(line[last], "}")
        line[last] = substr(line[last], 1, pos-1) "," entry substr(line[last], pos)
      }

      for (i = 1; i <= n; i++) print line[i]
    }' "$STATE_FILE" > "$STATE_FILE.tmp" && mv "$STATE_FILE.tmp" "$STATE_FILE"
}

# ---------------------------------------------------------------------------
# Browser selection — pure manual flow (no disk detection).
# The user manually confirms which browser has the MonsterGet extension
# installed (SKILL.md). We only read the saved `browser_pref` from state and
# look up that browser's launch paths:
#   BROWSER         the chosen one (edge|chrome|none)
#   BROWSER_EXE     process/exe name for the chosen one
#   BROWSER_FULLPATH absolute path to the chosen one's binary (may be empty)
#   CHOSEN_BY       preference (always, in pure manual flow)
#
# ARCHIVED: `_probe_browser` (disk scan for the extension) is kept below as
# reference only — the AI must never call it, and it always returns 1.
# ---------------------------------------------------------------------------
BROWSER="none"; BROWSER_EXE=""; BROWSER_FULLPATH=""; BROWSERS=""; CHOSEN_BY="none"

# _browser_conf <name> → "<user_data_dir>|<full_binary_path>|<exe_name>"
# First field is the browser's USER DATA dir (Default profile inside) —
# historically used by the archived `_probe_browser` for extension scanning.
# In pure manual flow we only use the path fields to launch the browser.
_browser_conf() {
  local os; os="$(detect_os)"
  case "$os:$1" in
    windows:edge)
      printf '%s|%s|%s' "$HOME/AppData/Local/Microsoft/Edge/User Data" \
        "/c/Program Files (x86)/Microsoft/Edge/Application/msedge.exe" "msedge" ;;
    windows:edge-beta)
      printf '%s|%s|%s' "$HOME/AppData/Local/Microsoft/Edge Beta/User Data" \
        "/c/Program Files (x86)/Microsoft/Edge Beta/Application/msedge.exe" "msedge" ;;
    windows:edge-dev)
      printf '%s|%s|%s' "$HOME/AppData/Local/Microsoft/Edge Dev/User Data" \
        "/c/Program Files (x86)/Microsoft/Edge Dev/Application/msedge.exe" "msedge" ;;
    windows:edge-canary)
      printf '%s|%s|%s' "$HOME/AppData/Local/Microsoft/Edge SxS/User Data" \
        "$HOME/AppData/Local/Microsoft/Edge SxS/Application/msedge.exe" "msedge" ;;
    windows:chrome)
      printf '%s|%s|%s' "$HOME/AppData/Local/Google/Chrome/User Data" \
        "/c/Program Files/Google/Chrome/Application/chrome.exe" "chrome" ;;
    windows:chrome-beta)
      printf '%s|%s|%s' "$HOME/AppData/Local/Google/Chrome Beta/User Data" \
        "/c/Program Files/Google/Chrome Beta/Application/chrome.exe" "chrome" ;;
    windows:chrome-dev)
      printf '%s|%s|%s' "$HOME/AppData/Local/Google/Chrome Dev/User Data" \
        "/c/Program Files/Google/Chrome Dev/Application/chrome.exe" "chrome" ;;
    windows:chrome-canary)
      printf '%s|%s|%s' "$HOME/AppData/Local/Google/Chrome SxS/User Data" \
        "$HOME/AppData/Local/Google/Chrome SxS/Application/chrome.exe" "chrome" ;;
    windows:chromium)
      printf '%s|%s|%s' "$HOME/AppData/Local/Chromium/User Data" \
        "/c/Program Files/Chromium/Application/chrome.exe" "chromium" ;;
    macos:edge)
      printf '%s|%s|%s' "$HOME/Library/Application Support/Microsoft Edge" \
        "/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge" "Microsoft Edge" ;;
    macos:edge-beta)
      printf '%s|%s|%s' "$HOME/Library/Application Support/Microsoft Edge Beta" \
        "/Applications/Microsoft Edge Beta.app/Contents/MacOS/Microsoft Edge Beta" "Microsoft Edge Beta" ;;
    macos:edge-dev)
      printf '%s|%s|%s' "$HOME/Library/Application Support/Microsoft Edge Dev" \
        "/Applications/Microsoft Edge Dev.app/Contents/MacOS/Microsoft Edge Dev" "Microsoft Edge Dev" ;;
    macos:edge-canary)
      printf '%s|%s|%s' "$HOME/Library/Application Support/Microsoft Edge Canary" \
        "/Applications/Microsoft Edge Canary.app/Contents/MacOS/Microsoft Edge Canary" "Microsoft Edge Canary" ;;
    macos:chrome)
      printf '%s|%s|%s' "$HOME/Library/Application Support/Google/Chrome" \
        "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" "Google Chrome" ;;
    macos:chrome-beta)
      printf '%s|%s|%s' "$HOME/Library/Application Support/Google/Chrome Beta" \
        "/Applications/Google Chrome Beta.app/Contents/MacOS/Google Chrome Beta" "Google Chrome Beta" ;;
    macos:chrome-dev)
      printf '%s|%s|%s' "$HOME/Library/Application Support/Google/Chrome Dev" \
        "/Applications/Google Chrome Dev.app/Contents/MacOS/Google Chrome Dev" "Google Chrome Dev" ;;
    macos:chrome-canary)
      printf '%s|%s|%s' "$HOME/Library/Application Support/Google/Chrome Canary" \
        "/Applications/Google Chrome Canary.app/Contents/MacOS/Google Chrome Canary" "Google Chrome Canary" ;;
    macos:chromium)
      printf '%s|%s|%s' "$HOME/Library/Application Support/Chromium" \
        "/Applications/Chromium.app/Contents/MacOS/Chromium" "Chromium" ;;
    linux:edge)
      printf '%s|%s|%s' "$HOME/.config/microsoft-edge" "" "microsoft-edge" ;;
    linux:edge-beta)
      printf '%s|%s|%s' "$HOME/.config/microsoft-edge-beta" "" "microsoft-edge-beta" ;;
    linux:edge-dev)
      printf '%s|%s|%s' "$HOME/.config/microsoft-edge-dev" "" "microsoft-edge-dev" ;;
    linux:edge-canary)
      printf '%s|%s|%s' "$HOME/.config/microsoft-edge-canary" "" "microsoft-edge-canary" ;;
    linux:chrome)
      printf '%s|%s|%s' "$HOME/.config/google-chrome" "" "google-chrome" ;;
    linux:chrome-beta)
      printf '%s|%s|%s' "$HOME/.config/google-chrome-beta" "" "google-chrome-beta" ;;
    linux:chrome-dev)
      printf '%s|%s|%s' "$HOME/.config/google-chrome-dev" "" "google-chrome-dev" ;;
    linux:chrome-canary)
      printf '%s|%s|%s' "$HOME/.config/google-chrome-unstable" "" "google-chrome-unstable" ;;
    linux:chromium)
      printf '%s|%s|%s' "$HOME/.config/chromium" "" "chromium" ;;
    *) return 1 ;;
  esac
}

# Browser names a user may choose. Keep in sync with _browser_conf().
BROWSER_NAMES="edge edge-beta edge-dev edge-canary chrome chrome-beta chrome-dev chrome-canary chromium"

# _browser_app_name <name> — macOS .app name for `open -a`
_browser_app_name() {
  case "$1" in
    edge) echo "Microsoft Edge" ;;
    edge-beta) echo "Microsoft Edge Beta" ;;
    edge-dev) echo "Microsoft Edge Dev" ;;
    edge-canary) echo "Microsoft Edge Canary" ;;
    chrome) echo "Google Chrome" ;;
    chrome-beta) echo "Google Chrome Beta" ;;
    chrome-dev) echo "Google Chrome Dev" ;;
    chrome-canary) echo "Google Chrome Canary" ;;
    chromium) echo "Chromium" ;;
    *) return 1 ;;
  esac
}

# _browser_binary_exists <name> → 0 if the binary/app is present.
# Checks ONLY known install paths. Never touches the user profile, never looks
# for the extension — that stays a manual confirmation (see SKILL.md).
_browser_binary_exists() {
  local conf full exe
  conf="$(_browser_conf "$1")" || return 1
  full="$(printf '%s' "$conf" | cut -d'|' -f2)"
  exe="$(printf '%s' "$conf" | cut -d'|' -f3)"
  if [ -n "$full" ]; then
    [ -f "$full" ] && return 0
    case "$full" in
      /Applications/*) [ -f "$HOME/Applications/${full#/Applications/}" ] && return 0 ;;
    esac
  fi
  [ -n "$exe" ] && command -v "$exe" >/dev/null 2>&1 && return 0
  return 1
}

# installed_browsers → space-separated names present on this machine
installed_browsers() {
  local n out=""
  for n in $BROWSER_NAMES; do
    if _browser_binary_exists "$n"; then
      [ -n "$out" ] && out="$out "
      out="$out$n"
    fi
  done
  printf '%s' "$out"
}

# installed_browsers_json → ["edge","chrome"]
installed_browsers_json() {
  local out="" n
  for n in $(installed_browsers); do
    [ -n "$out" ] && out="$out,"
    out="$out\"$n\""
  done
  printf '[%s]' "$out"
}

# _probe_browser <name> → 0 if that browser has the MonsterGet extension
# ══════════════════════════════════════════════════════════════════════
# ARCHIVED — pure manual flow. The AI never scans the disk for the extension;
# the user confirms manually which browser they installed it in (SKILL.md).
# Kept only as reference; always returns 1 (nothing detected).
# --------------------------------------------------------------------------
# OLD DISK SCAN (reference only — do not re-enable):
#   Covers BOTH install types (they land in different places on disk):
#   ① Preferences manifest snapshot — Chrome/Edge embed the extension manifest
#      (incl. "name") inside Default/Preferences (and Edge's Secure Preferences),
#      for store-installed AND load-unpacked alike. Match the escaped form
#      \"name\": \"MonsterGet so a download-path hit cannot false-positive.
#   ② Physical Extensions/<id>/manifest.json — store-installed only; fallback
#      in case the Preferences snapshot is not flushed yet.
_probe_browser() {
  # local udir pref m
  # udir="$(_browser_conf "$1" | cut -d'|' -f1)"
  # [ -n "$udir" ] || return 1
  #
  # # ① manifest name snapshot in Preferences / Secure Preferences (Default profile)
  # for pref in "$udir/Default/Preferences" "$udir/Default/Secure Preferences"; do
  #   [ -f "$pref" ] && grep -aqE '\\"name\\": ?\\"MonsterGet' "$pref" 2>/dev/null && return 0
  # done
  #
  # # ② physical folder (store-installed fallback)
  # for m in "$udir/Default/Extensions/"*/*/manifest.json; do
  #   [ -f "$m" ] && grep -q 'MonsterGet' "$m" 2>/dev/null && return 0
  # done
  #
  # return 1
  return 1
}

# _select_browser <name> → point the globals at that browser
_select_browser() {
  local conf
  conf="$(_browser_conf "$1")" || return 1
  BROWSER="$1"
  BROWSER_FULLPATH="$(printf '%s' "$conf" | cut -d'|' -f2)"
  BROWSER_EXE="$(printf '%s' "$conf" | cut -d'|' -f3)"
  # macOS: a per-user install lives in ~/Applications, not /Applications.
  if [ -n "$BROWSER_FULLPATH" ] && [ ! -f "$BROWSER_FULLPATH" ]; then
    case "$BROWSER_FULLPATH" in
      /Applications/*)
        if [ -f "$HOME/Applications/${BROWSER_FULLPATH#/Applications/}" ]; then
          BROWSER_FULLPATH="$HOME/Applications/${BROWSER_FULLPATH#/Applications/}"
        fi
        ;;
    esac
  fi
  # 本地测试覆盖：允许指向自定义 profile 的浏览器（例如已登录的 Debug Edge）。
  # 正式用户不设置这两个变量 → 行为完全不变。
  [ -n "${MONSTERGET_BROWSER_FULLPATH:-}" ] && BROWSER_FULLPATH="$MONSTERGET_BROWSER_FULLPATH"
  [ -n "${MONSTERGET_BROWSER_EXE:-}" ] && BROWSER_EXE="$MONSTERGET_BROWSER_EXE"
  # Must not fall through with the status of the last `[ -n … ]` test: callers
  # use the return code to decide whether the saved preference is usable.
  return 0
}

# detect_browser — select the user's saved browser preference.
# ═══════════════════════════════════════════════════════════════
# Pure manual flow: no disk scan, no extension probe. The user
# has manually confirmed which browser has the extension installed
# (see SKILL.md Step I-II). We just read browser_pref from state
# and look up the hardcoded paths for that browser.
detect_browser() {
  BROWSER="none"; BROWSER_EXE=""; BROWSER_FULLPATH=""; BROWSERS=""; CHOSEN_BY="none"
  local pref
  pref="$(state_get browser_pref)"
  if [ -n "$pref" ] && _select_browser "$pref" 2>/dev/null; then
    CHOSEN_BY="preference"
    BROWSERS="$pref"
    return 0
  fi
  return 1
}

# browser_choices_json — the detected browsers as a JSON array literal
# ARCHIVED — pure manual flow never builds a multi-browser list.
# Kept for backward compatibility; always returns [BROWSERS] (one element).
browser_choices_json() {
  local list
  list="$(installed_browsers)"
  [ -z "$list" ] && list="$BROWSERS"
  local out="" n
  for n in $list; do
    [ -n "$out" ] && out="$out,"
    out="$out\"$n\""
  done
  printf '[%s]' "$out"
}

# ---------------------------------------------------------------------------
# Browser launch & process verification
# ---------------------------------------------------------------------------
# _focus_browser — raise the extension browser's window to the foreground (Windows).
# A URL opened from a background shell lands in the EXISTING window without raising
# it, so the user — often in another app (an AI client) — never sees the page, and
# the scraper popup it later triggers stays hidden too. Raising the browser here is
# what makes the whole flow visible: page opens → browser in front → popup on top.
#
# A .ps1 sibling does the heavy lifting: AttachThreadInput + SetForegroundWindow
# bypasses Windows' foreground-lock (AppActivate silently fails when this script runs
# as a background child of an AI client — see focus-browser.ps1).
_focus_browser() {
  if [ "$(detect_os)" = "macos" ]; then
    # macOS: `open`/binary launch puts the tab in the existing window without
    # raising it when this script is a background child of an AI client.
    local app
    app="$(_browser_app_name "$BROWSER" 2>/dev/null)" || app=""
    [ -z "$app" ] && return 0
    if command -v osascript >/dev/null 2>&1; then
      osascript -e "tell application \"$app\" to activate" >/dev/null 2>&1 || true
    fi
    return 0
  fi
  [ "$(detect_os)" = "windows" ] || return 0
  [ -z "$BROWSER_EXE" ] && return 0
  command -v powershell >/dev/null 2>&1 || return 0
  local script_dir
  script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  powershell -NoProfile -File "$script_dir/focus-browser.ps1" -ExeName "$BROWSER_EXE" >/dev/null 2>&1
  return 0
}

# open_url <url> — open in the EXTENSION browser, not the system default, and bring
# that browser to the foreground (see _focus_browser).
# Windows: `cmd /c start` would open the DEFAULT browser — never use it first,
# or a URL meant for the extension browser ends up in the wrong one.
open_url() {
  local url="$1" opened=1
  case "$(detect_os)" in
    windows)
      if [ -n "$BROWSER_FULLPATH" ] && [ -f "$BROWSER_FULLPATH" ]; then
        if [ -n "${MONSTERGET_BROWSER_ARGS:-}" ]; then
          # shellcheck disable=SC2086
          "$BROWSER_FULLPATH" $MONSTERGET_BROWSER_ARGS "$url" >/dev/null 2>&1 &
          opened=0
        else
          "$BROWSER_FULLPATH" "$url" >/dev/null 2>&1 && opened=0
        fi
      fi
      if [ "$opened" != 0 ] && [ -n "$BROWSER_EXE" ] && command -v "$BROWSER_EXE" >/dev/null 2>&1; then
        if [ -n "${MONSTERGET_BROWSER_ARGS:-}" ]; then
          # shellcheck disable=SC2086
          "$BROWSER_EXE" $MONSTERGET_BROWSER_ARGS "$url" >/dev/null 2>&1 &
          opened=0
        else
          "$BROWSER_EXE" "$url" >/dev/null 2>&1 && opened=0
        fi
      fi
      # Deliberately NO `cmd /c start` fallback: it opens the system default
      # browser, which is usually not the one the user chose.
      [ "$opened" = 0 ] && _focus_browser
      return "$opened"
      ;;
    macos)
      if [ -n "$BROWSER_FULLPATH" ] && [ -f "$BROWSER_FULLPATH" ]; then
        "$BROWSER_FULLPATH" "$url" >/dev/null 2>&1 && { _focus_browser; return 0; }
      fi
      local app
      if app="$(_browser_app_name "$BROWSER")" && [ -n "$app" ]; then
        open -a "$app" "$url" >/dev/null 2>&1 && { _focus_browser; return 0; }
      fi
      # Deliberately NO bare `open "$url"` fallback for the same reason.
      return 1
      ;;
    linux)
      if [ -n "$BROWSER_EXE" ] && command -v "$BROWSER_EXE" >/dev/null 2>&1; then
        "$BROWSER_EXE" "$url" >/dev/null 2>&1 && return 0
      fi
      # No xdg-open fallback: it opens the default browser.
      return 1
      ;;
    *) return 1 ;;
  esac
}

# browser_running — exit 0 if the extension browser's process is alive
browser_running() {
  local exe="$BROWSER_EXE"
  [ -z "$exe" ] && return 1
  case "$(detect_os)" in
    windows)
      MSYS_NO_PATHCONV=1 tasklist /fi "IMAGENAME eq $exe.exe" 2>/dev/null | grep -qi "$exe"
      ;;
    macos|linux)
      pgrep -x "$exe" >/dev/null 2>&1 || pgrep -f "$exe" >/dev/null 2>&1
      ;;
    *) return 1 ;;
  esac
}

# ---------------------------------------------------------------------------
# Pacing
# ---------------------------------------------------------------------------
# random_delay [min] [max] — sleep a random whole number of seconds in [min,max].
# Used between consecutive scrapes so a batch does not look like a machine
# opening window after window. The chosen value is left in RAND_DELAY.
RAND_DELAY=0
random_delay() {
  local min="${1:-15}" max="${2:-45}" span
  span=$(( max - min + 1 ))
  [ "$span" -lt 1 ] && span=1
  RAND_DELAY=$(( min + RANDOM % span ))
  sleep "$RAND_DELAY"
}

# ---------------------------------------------------------------------------
# Download directory — where scraped CSVs are saved.
# ---------------------------------------------------------------------------
# detect_download_dir — the OS's default downloads folder.
detect_download_dir() {
  local d
  case "$(detect_os)" in
    linux)
      if command -v xdg-user-dir >/dev/null 2>&1; then
        d="$(xdg-user-dir DOWNLOAD 2>/dev/null)"
        [ -n "$d" ] && { printf '%s' "$d"; return 0; }
      fi
      printf '%s' "$HOME/Downloads" ;;
    *) printf '%s' "$HOME/Downloads" ;;
  esac
}

# resolve_download_dir — precedence: env override > saved choice > OS default.
# Prints the directory (never empty).
resolve_download_dir() {
  local d="${MONSTERGET_DOWNLOAD_DIR:-}"
  [ -z "$d" ] && d="$(state_get download_dir)"
  [ -z "$d" ] && d="$(detect_download_dir)"
  case "$d" in "~"*) d="$HOME${d#\~}" ;; esac   # expand a leading ~
  printf '%s' "$d"
}

# ---------------------------------------------------------------------------
# API helpers
# ---------------------------------------------------------------------------
generate_task_id() {
  curl -s --max-time 10 "$BASE_URL/api/agent/generate-task-id" 2>/dev/null | sed -n 's/.*"taskId":"\([^"]*\)".*/\1/p'
}

# urlencode <string> — RFC 3986 percent-encoding, byte-safe for UTF-8
urlencode() {
  local LC_ALL=C
  local s="$1" c out="" i hex=""
  for ((i=0; i<${#s}; i++)); do
    c="${s:i:1}"
    case "$c" in
      [a-zA-Z0-9._~-]) out+="$c" ;;
      "'")             out+="%27" ;;
      *)               printf -v hex '%%%02X' "'$c"; out+="$hex" ;;
    esac
  done
  printf '%s' "$out"
}

# download_delivery <taskId> <dir> <filename> — 下载 agent CSV，校验 HTTP 状态与文件。
# stdout: 保存后的绝对/相对路径
# return: 0 ok / 3 empty file / 4 not_ready-or-buffer / 5 already_downloaded / 6 download failed
download_delivery() {
  local task_id="$1" dir="$2" filename="${3:-}"
  [ -n "$filename" ] || filename="$task_id.csv"
  local out="$dir/$filename"
  local url="$BASE_URL/api/agent/delivery/task/$task_id/data"
  local attempt=0 code
  while [ "$attempt" -lt 4 ]; do
    attempt=$((attempt + 1))
    code="$(curl -sS --max-time 120 -o "$out" -w '%{http_code}' "$url" 2>/dev/null)" || code="000"
    case "$code" in
      200)
        if [ ! -s "$out" ]; then
          rm -f "$out"
          return 3
        fi
        printf '%s' "$out"
        return 0
        ;;
      409)
        # ready 后仍可能遇到 buffer_unavailable/not_ready 的短竞态 → 重试几次
        if [ "$attempt" -lt 4 ]; then
          rm -f "$out"
          sleep 3
          continue
        fi
        rm -f "$out"
        return 4
        ;;
      410)
        rm -f "$out"
        return 5
        ;;
      *)
        rm -f "$out"
        return 6
        ;;
    esac
  done
  return 6
}

# ── platform catalog: the parameter contract ────────────────────────
# The platform publishes param / batchParam / count / usage per scraper. Reading
# it here means a wrong parameter fails in about a second with the correct usage,
# instead of creating no task and waiting out a five-minute timeout.
CATALOG_URL="https://monsterget.com/api/agent/scrapers"

fetch_catalog() {
  local f="${STATE_DIR}/catalog.json"
  mkdir -p "$STATE_DIR" 2>/dev/null
  if curl -s --max-time 5 "$CATALOG_URL" -o "${f}.tmp" 2>/dev/null && [ -s "${f}.tmp" ]; then
    mv "${f}.tmp" "$f"
  fi
  [ -s "$f" ] && printf '%s' "$f"
}

print_params() {
  local page="$1" file
  file="$(fetch_catalog)"
  if [ -z "$file" ]; then
    echo '{"status":"failed","error":"catalog unavailable; check the network"}'
    return 1
  fi
  python3 - "$file" "$page" <<'PY'
import json, sys
cat, page = sys.argv[1], sys.argv[2]
data = json.load(open(cat))
entry = next((s for s in data.get("scrapers", []) if s.get("page") == page), None)
if not entry:
    print(json.dumps({"status": "failed", "error": "unknown page", "page": page}, ensure_ascii=False))
    sys.exit(3)
print(json.dumps({
    "page": page,
    "param": entry.get("param"),
    "batchParam": entry.get("batchParam") or None,
    "count": entry.get("count"),
    "options": entry.get("options"),
    "usage": entry.get("usage"),
}, ensure_ascii=False, indent=1))
PY
}

validate_param() {
  local page="$1" param="$2" file
  file="$(fetch_catalog)"
  [ -n "$file" ] || return 0          # offline: do not block the scrape
  python3 - "$file" "$page" "$param" <<'PY'
import json, sys
cat, page, param = sys.argv[1], sys.argv[2], sys.argv[3]
data = json.load(open(cat))
entry = next((s for s in data.get("scrapers", []) if s.get("page") == page), None)
if not entry:
    sys.exit(0)                      # unknown page: let the platform decide
allowed = [x for x in (entry.get("param"), entry.get("batchParam")) if x]
if param == "-" or param in allowed:
    sys.exit(0)
print(json.dumps({
    "status": "failed",
    "error": f"wrong param for {page}: got {param!r}",
    "allowed": allowed,
    "usage": entry.get("usage", ""),
}, ensure_ascii=False))
sys.exit(3)
PY
}

# ── single value for a batch param ──────────────────────────────────
# The page treats a batch param as batch only when it carries >=2 values; one
# value falls through to the singular param, which is empty, and the page shows
# "missing query parameters" while the form already displays the account.
# Normalise usernames=a -> username=a (same for profileUrls -> profileUrl).
normalize_param() {
  local page="$1" param="$2" value="$3" file
  file="$(fetch_catalog)"
  [ -n "$file" ] || { printf '%s' "$param"; return 0; }
  python3 - "$file" "$page" "$param" "$value" <<'PY'
import json, sys
cat, page, param, value = sys.argv[1:5]
try:
    data = json.load(open(cat))
except Exception:
    print(param); sys.exit(0)
entry = next((s for s in data.get("scrapers", []) if s.get("page") == page), None)
if not entry or entry.get("api") not in (None, "legacy"):
    print(param); sys.exit(0)
items = [x for x in (i.strip() for i in value.split(",")) if x]
single = entry.get("param")
if param == entry.get("batchParam") and single and len(items) == 1:
    print(single)
else:
    print(param)
PY
}

# ── poll budget ─────────────────────────────────────────────────────
# A batch of N values runs N sub-tasks one after another under one parent task,
# so the 20-minute default only covers small batches. Unless the caller set
# MONSTERGET_POLL_TIMEOUT explicitly, scale the budget with the number of
# values: 10 minutes of queue/setup plus MONSTERGET_ITEM_TIMEOUT per value.
batch_item_count() {
  local page="$1" param="$2" value="$3" file
  file="$(fetch_catalog)"
  python3 - "$file" "$page" "$param" "$value" <<'PY'
import json, sys
cat, page, param, value = sys.argv[1:5]
items = [x for x in (i.strip() for i in value.split(",")) if x]
if len(items) < 2:
    print(1); sys.exit(0)
data = {}
try:
    data = json.load(open(cat))
except Exception:
    pass
entry = next((s for s in data.get("scrapers", []) if s.get("page") == page), None)
if entry:
    # The catalog is the contract: only its batchParam is comma-separated.
    is_batch = param != "-" and param == entry.get("batchParam")
else:
    # Offline fallback: the known plural parameter names.
    is_batch = param in ("usernames", "values", "profileUrls", "urls")
print(len(items) if is_batch else 1)
PY
}

# poll_timeout_for <pagePath> <param> <value> [extra_items] — seconds to wait
# for one scrape. Extra items cover a `pages=N` chain (a single value can still
# spawn N sub-tasks). Explicit MONSTERGET_POLL_TIMEOUT always wins.
poll_timeout_for() {
  local page="$1" param="$2" value="$3" extra="${4:-1}" items budget item cap
  if [ -n "${MONSTERGET_POLL_TIMEOUT:-}" ]; then
    printf '%s' "$MONSTERGET_POLL_TIMEOUT"
    return 0
  fi
  items="$(batch_item_count "$page" "$param" "$value" 2>/dev/null || printf '1')"
  case "$items" in ''|*[!0-9]*) items=1 ;; esac
  case "$extra" in ''|*[!0-9]*) extra=1 ;; esac
  [ "$extra" -gt "$items" ] && items="$extra"
  item="${MONSTERGET_ITEM_TIMEOUT:-180}"
  cap="${MONSTERGET_MAX_POLL_TIMEOUT:-14400}"
  budget="$POLL_TIMEOUT_SEC"
  if [ "$items" -gt 1 ]; then
    budget=$(( items * item + 600 ))
    [ "$budget" -gt "$cap" ] && budget="$cap"
    [ "$budget" -lt "$POLL_TIMEOUT_SEC" ] && budget="$POLL_TIMEOUT_SEC"
  fi
  printf '%s' "$budget"
}
