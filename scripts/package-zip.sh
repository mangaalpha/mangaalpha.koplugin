#!/usr/bin/env bash
# Package clean KOReader plugin zip with top-level mangaalpha.koplugin/ directory.
# Excludes git metadata, tests, CI workflows, scripts, and internal docs.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
OUT_PATH="${1:-$REPO_ROOT/dist/mangaalpha.koplugin.zip}"
mkdir -p "$(dirname "$OUT_PATH")"

python3 - "$REPO_ROOT" "$OUT_PATH" <<'PY'
import hashlib
import os
import sys
import zipfile

repo_root = sys.argv[1]
out_path = sys.argv[2]

INCLUDE_TOP_FILES = [
    "LICENSE",
    "NOTICE",
    "README.md",
    "_meta.lua",
    "main.lua",
    "storage.lua",
    "usb_auth.lua",
    "launcher.lua",
    "http_worker.lua",
    "api_client.lua",
    "diag_logger.lua",
    "remote_control.lua",
]
INCLUDE_DIRS = ["net", "ui", "reader", "offline"]

files = []
for name in INCLUDE_TOP_FILES:
    src = os.path.join(repo_root, name)
    if not os.path.isfile(src):
        raise SystemExit(f"Missing required plugin file: {name}")
    files.append((src, f"mangaalpha.koplugin/{name}"))

for d in INCLUDE_DIRS:
    dir_path = os.path.join(repo_root, d)
    if not os.path.isdir(dir_path):
        raise SystemExit(f"Missing required plugin directory: {d}")
    for root, dirs, names in os.walk(dir_path):
        dirs.sort()
        for fname in sorted(names):
            if not fname.endswith(".lua"):
                continue
            src = os.path.join(root, fname)
            rel = os.path.relpath(src, repo_root).replace(os.sep, "/")
            files.append((src, f"mangaalpha.koplugin/{rel}"))

with zipfile.ZipFile(out_path, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as zf:
    for src, arcname in files:
        zi = zipfile.ZipInfo(arcname, date_time=(2026, 12, 21, 0, 0, 0))
        zi.compress_type = zipfile.ZIP_DEFLATED
        zi.external_attr = 0o644 << 16
        with open(src, "rb") as fh:
            zf.writestr(zi, fh.read())

sha = hashlib.sha256()
with open(out_path, "rb") as fh:
    for chunk in iter(lambda: fh.read(65536), b""):
        sha.update(chunk)

size = os.path.getsize(out_path)
print(f"PACKAGED: {out_path}")
print(f"FILES: {len(files)}  SIZE: {size} bytes  SHA256: {sha.hexdigest()}")
for _, arcname in files:
    print(f"  - {arcname}")
PY
