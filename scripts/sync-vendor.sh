#!/usr/bin/env bash
# sync-vendor.sh — keep shared files identical across skills.
#
# Why this exists: a skill must be installable on its own, so it cannot import
# from a sibling skill. That means a file used by five collectors is copied five
# times. Fixing a bug then means editing five copies, and the sixth copy is
# always the one you forgot. This script makes one copy the source of truth.
#
# Usage:
#   bash scripts/sync-vendor.sh                 # check (default); exit 1 on drift
#   bash scripts/sync-vendor.sh --check
#   bash scripts/sync-vendor.sh --write         # copy source -> every target
#   bash scripts/sync-vendor.sh --list
#   bash scripts/sync-vendor.sh --root /tmp/x --check
#
# The manifest (vendor/MANIFEST.json) is the only place a mapping is declared.
# Adding a file is a manifest edit, not a script edit.
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MODE="check"

while [ $# -gt 0 ]; do
  case "$1" in
    --check) MODE="check" ;;
    --write) MODE="write" ;;
    --list)  MODE="list" ;;
    --root)  shift; ROOT="${1:-}" ;;
    -h|--help)
      sed -n '2,18p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
      exit 0 ;;
    *)
      echo "unknown option: $1" >&2
      exit 2 ;;
  esac
  shift
done

[ -d "$ROOT" ] || { echo "root not found: $ROOT" >&2; exit 2; }
MANIFEST="$ROOT/vendor/MANIFEST.json"
[ -f "$MANIFEST" ] || { echo "manifest not found: $MANIFEST" >&2; exit 2; }

# The manifest is small and line-oriented; parse it with python so we do not
# depend on jq (the collectors run on machines without it).
python3 - "$ROOT" "$MANIFEST" "$MODE" <<'PY'
import json
import shutil
import stat
import sys
from pathlib import Path

root, manifest_path, mode = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3]
data = json.loads(manifest_path.read_text("utf-8"))

groups = data.get("groups") or []
if not groups:
    print("manifest has no groups", file=sys.stderr)
    raise SystemExit(2)

drift = []
missing = []
rows = []

for group in groups:
    source_dir = root / group["source"]
    dest_pattern = group["dest"]
    files = group.get("files") or []
    executable = set(group.get("executable") or [])
    if not source_dir.is_dir():
        print(f"source dir missing: {source_dir}", file=sys.stderr)
        raise SystemExit(2)
    for target in group.get("targets") or []:
        dest_dir = root / dest_pattern.format(target=target)
        for name in files:
            src = source_dir / name
            dst = dest_dir / name
            if not src.exists():
                missing.append(str(src))
                continue
            rows.append((group["id"], target, name, str(src.relative_to(root)), str(dst.relative_to(root))))
            if not dst.exists():
                drift.append((target, name, "missing in target"))
                continue
            if src.read_bytes() != dst.read_bytes():
                drift.append((target, name, "differs"))
                continue
            if name in executable and not (dst.stat().st_mode & stat.S_IXUSR):
                drift.append((target, name, "not executable"))

if missing:
    for path in missing:
        print(f"missing source file: {path}", file=sys.stderr)
    raise SystemExit(2)

if mode == "list":
    current = None
    for gid, target, name, src, dst in rows:
        if gid != current:
            print(f"{gid}: {src.split('/', 1)[1]}")
            current = gid
        print(f"  {target}/scripts/{name}")
    raise SystemExit(0)

if mode == "write":
    written = 0
    for group in groups:
        source_dir = root / group["source"]
        executable = set(group.get("executable") or [])
        for target in group.get("targets") or []:
            dest_dir = root / group["dest"].format(target=target)
            dest_dir.mkdir(parents=True, exist_ok=True)
            for name in group.get("files") or []:
                src = source_dir / name
                dst = dest_dir / name
                shutil.copyfile(src, dst)
                if name in executable:
                    dst.chmod(dst.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
                written += 1
    print(f"wrote {written} file(s) from {len(groups)} group(s)")
    raise SystemExit(0)

if drift:
    for target, name, why in drift:
        print(f"DRIFT {target}/scripts/{name}: {why}")
    print()
    print(f"{len(drift)} drift(s). Fix the source of truth in vendor/ then run:")
    print("  bash scripts/sync-vendor.sh --write")
    raise SystemExit(1)

print(f"clean: {len(rows)} file(s) match vendor/")
raise SystemExit(0)
PY
