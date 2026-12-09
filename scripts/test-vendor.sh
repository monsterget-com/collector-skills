#!/usr/bin/env bash
# test-vendor.sh — prove sync-vendor.sh detects drift and repairs it.
#
# Runs against a throwaway tree so the real repo is never touched:
#   1. a clean tree passes
#   2. a byte change is reported as drift (exit 1)
#   3. --write restores the file and the tree passes again
#   4. a missing target file is reported, not silently skipped
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SYNC="$ROOT/scripts/sync-vendor.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

pass=0
fail=0
check() {
  local name="$1" want="$2" got="$3"
  if [ "$want" = "$got" ]; then
    pass=$((pass + 1))
    printf 'ok   %s\n' "$name"
  else
    fail=$((fail + 1))
    printf 'FAIL %s (want %s, got %s)\n' "$name" "$want" "$got"
  fi
}

# A miniature repo: one group, two targets, two files.
mkdir -p "$TMP/vendor/collectors" "$TMP/skills/a/scripts" "$TMP/skills/b/scripts"
printf 'shared\n' > "$TMP/vendor/collectors/lib.sh"
printf 'poll\n' > "$TMP/vendor/collectors/poll.sh"
cp "$TMP/vendor/collectors/lib.sh" "$TMP/vendor/collectors/poll.sh" "$TMP/skills/a/scripts/"
cp "$TMP/vendor/collectors/lib.sh" "$TMP/vendor/collectors/poll.sh" "$TMP/skills/b/scripts/"
cat > "$TMP/vendor/MANIFEST.json" <<'JSON'
{
  "schema_version": "1.0",
  "groups": [
    {
      "id": "mini",
      "source": "vendor/collectors",
      "dest": "skills/{target}/scripts",
      "targets": ["a", "b"],
      "files": ["lib.sh", "poll.sh"],
      "executable": ["poll.sh"]
    }
  ]
}
JSON
chmod +x "$TMP/skills/a/scripts/poll.sh" "$TMP/skills/b/scripts/poll.sh"

# 1. clean
bash "$SYNC" --root "$TMP" --check >/dev/null 2>&1
check "clean tree passes" 0 $?

# 2. drift
printf 'edited\n' > "$TMP/skills/b/scripts/lib.sh"
out="$(bash "$SYNC" --root "$TMP" --check 2>&1)"
check "byte change fails" 1 $?
case "$out" in
  *"DRIFT b/scripts/lib.sh"*) check "drift names the file" yes yes ;;
  *) check "drift names the file" yes no ;;
esac

# 3. repair
bash "$SYNC" --root "$TMP" --write >/dev/null 2>&1
bash "$SYNC" --root "$TMP" --check >/dev/null 2>&1
check "write repairs drift" 0 $?
cmp -s "$TMP/skills/b/scripts/lib.sh" "$TMP/vendor/collectors/lib.sh"
check "repaired content matches source" 0 $?

# 4. missing target file is drift, not a crash
rm -f "$TMP/skills/a/scripts/poll.sh"
out="$(bash "$SYNC" --root "$TMP" --check 2>&1)"
check "missing target fails" 1 $?
case "$out" in
  *"missing in target"*) check "missing target is named" yes yes ;;
  *) check "missing target is named" yes no ;;
esac

# 5. the real repo is clean
bash "$SYNC" --root "$ROOT" --check >/dev/null 2>&1
check "real repo is in sync" 0 $?

echo
if [ "$fail" -gt 0 ]; then
  echo "$fail failed, $pass passed"
  exit 1
fi
echo "$pass passed"
