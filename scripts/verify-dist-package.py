#!/usr/bin/env python3
"""Authoritative dist_package_integrity gate runner for mangaalpha.koplugin.

Rebuilds the plugin zip via scripts/package-zip.sh into a temporary path,
enforces exact whitelist & forbidden-content checks, validates _meta.lua /
LICENSE / NOTICE invariants, checks zero-drift SHA-256 against an existing
dist zip (or updates it on --rebuild), and issues a Schema v2 HMAC receipt
when the git worktree is clean and --no-receipt is not set.
"""

from __future__ import annotations

import argparse
import hashlib
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import zipfile

SCRIPTS_DIR = Path(__file__).resolve().parent
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

from lib import gate_attestation as ga  # noqa: E402

TOP_DIR = "mangaalpha.koplugin"

INCLUDE_TOP_FILES: tuple[str, ...] = (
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
)

INCLUDE_LUA_DIRS: tuple[str, ...] = ("net", "ui", "reader", "offline")

FORBIDDEN_DIRS: frozenset[str] = frozenset({
    "scripts",
    "spec",
    "docs",
    "fixtures",
    ".git",
    ".github",
})

FORBIDDEN_EXTS: tuple[str, ...] = (
    ".so",
    ".c",
    ".h",
    ".o",
    ".a",
    ".dylib",
    ".dll",
    ".exe",
    ".pyc",
    ".pyo",
)

SEMVER_RE = re.compile(
    r"^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)"
    r"(?:-[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?"
    r"(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$"
)
LUA_LONG_COMMENT_RE = re.compile(r"--\[\[.*?\]\]", re.DOTALL)
LUA_LINE_COMMENT_RE = re.compile(r"--[^\n]*")
DEPRECATED_NAME_FIELD_RE = re.compile(r"(?<![A-Za-z0-9_])name\s*=")
META_VERSION_RE = re.compile(r"""(?<![A-Za-z0-9_])version\s*=\s*["']([^"']+)["']""")
META_FULLNAME_RE = re.compile(r"(?<![A-Za-z0-9_])fullname\s*=")
META_DESC_RE = re.compile(r"(?<![A-Za-z0-9_])description\s*=")


class DistPackageError(RuntimeError):
    """Raised when dist package integrity verification fails."""


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def collect_expected_files(repo: Path) -> dict[str, Path]:
    """Build exact whitelist mapping archive path -> source file path."""
    expected: dict[str, Path] = {}
    for name in INCLUDE_TOP_FILES:
        src = repo / name
        if not src.is_file():
            raise DistPackageError(f"Missing required top-level plugin file: {name}")
        expected[f"{TOP_DIR}/{name}"] = src

    for sub in INCLUDE_LUA_DIRS:
        sub_dir = repo / sub
        if not sub_dir.is_dir():
            raise DistPackageError(f"Missing required plugin directory: {sub}/")
        found_in_dir = 0
        for root, dirs, names in os.walk(sub_dir):
            dirs.sort()
            for fname in sorted(names):
                if not fname.endswith(".lua"):
                    continue
                src = Path(root) / fname
                rel = src.relative_to(repo).as_posix()
                expected[f"{TOP_DIR}/{rel}"] = src
                found_in_dir += 1
        if found_in_dir == 0:
            raise DistPackageError(f"No .lua files found under required directory: {sub}/")
    return expected


def _check_forbidden_entry(arcname: str) -> str | None:
    norm = arcname.replace("\\", "/")
    if norm.startswith("/") or ".." in norm.split("/"):
        return f"unsafe archive path: {arcname!r}"
    if "selftest_canary" in norm.lower():
        return f"forbidden selftest_canary artifact: {arcname!r}"

    parts = [p for p in norm.split("/") if p]
    if not parts:
        return f"empty archive entry: {arcname!r}"

    for seg in parts:
        if seg.startswith("."):
            return f"forbidden hidden entry {seg!r} in {arcname!r}"

    # Check forbidden directory names both at root and under top-level dir.
    check_parts = parts[1:] if parts[0] == TOP_DIR else parts
    if check_parts and check_parts[0] in FORBIDDEN_DIRS:
        return f"forbidden directory {check_parts[0]!r} in {arcname!r}"
    for seg in check_parts[:-1]:
        if seg in FORBIDDEN_DIRS:
            return f"forbidden nested directory {seg!r} in {arcname!r}"

    fname = parts[-1].lower()
    if any(fname.endswith(ext) for ext in FORBIDDEN_EXTS) or ".so." in fname:
        return f"forbidden binary/source artifact in {arcname!r}"
    return None


def _strip_lua_comments(text: str) -> str:
    text = LUA_LONG_COMMENT_RE.sub("", text)
    return LUA_LINE_COMMENT_RE.sub("", text)


def validate_zip(zip_path: Path, expected_files: dict[str, Path]) -> tuple[dict[str, str], str]:
    """Validate zip structure, forbidden list, whitelist, _meta.lua, LICENSE, and NOTICE."""
    if not zip_path.is_file():
        raise DistPackageError(f"Zip archive not found: {zip_path}")
    try:
        zf = zipfile.ZipFile(zip_path, "r")
    except zipfile.BadZipFile as exc:
        raise DistPackageError(f"Corrupted zip file {zip_path}: {exc}") from exc

    with zf:
        bad_member = zf.testzip()
        if bad_member is not None:
            raise DistPackageError(f"Zip CRC check failed on member {bad_member!r} in {zip_path}")

        infos = zf.infolist()
        seen_names: set[str] = set()
        actual_hashes: dict[str, str] = {}
        errors: list[str] = []

        for zi in infos:
            name = zi.filename
            if name in seen_names:
                errors.append(f"duplicate archive entry: {name!r}")
                continue
            seen_names.add(name)

            mode = zi.external_attr >> 16
            if stat.S_ISLNK(mode):
                errors.append(f"symlink entry is forbidden: {name!r}")

            forb = _check_forbidden_entry(name)
            if forb is not None:
                errors.append(forb)
                continue

            if zi.is_dir():
                if name != f"{TOP_DIR}/":
                    errors.append(f"unexpected directory entry: {name!r}")
                continue

            if not name.startswith(f"{TOP_DIR}/"):
                errors.append(f"entry outside top-level {TOP_DIR}/ directory: {name!r}")
                continue

            actual_hashes[name] = sha256_bytes(zf.read(zi))

        if errors:
            raise DistPackageError(
                f"Zip integrity check failed for {zip_path}:\n  - " + "\n  - ".join(errors)
            )

        expected_set = set(expected_files.keys())
        actual_set = set(actual_hashes.keys())
        missing = sorted(expected_set - actual_set)
        extra = sorted(actual_set - expected_set)
        if missing or extra:
            parts: list[str] = []
            if missing:
                parts.append(f"missing whitelist files ({len(missing)}): " + ", ".join(missing))
            if extra:
                parts.append(f"unexpected non-whitelist files ({len(extra)}): " + ", ".join(extra))
            raise DistPackageError(f"Whitelist mismatch in {zip_path}:\n  - " + "\n  - ".join(parts))

        # Validate _meta.lua
        meta_raw = zf.read(f"{TOP_DIR}/_meta.lua").decode("utf-8", errors="replace")
        meta_clean = _strip_lua_comments(meta_raw)
        if DEPRECATED_NAME_FIELD_RE.search(meta_clean):
            raise DistPackageError("_meta.lua contains deprecated 'name' field (forbidden by KOReader)")
        m_ver = META_VERSION_RE.search(meta_clean)
        if not m_ver:
            raise DistPackageError("_meta.lua missing 'version = \"X.Y.Z\"' field")
        meta_version = m_ver.group(1).strip()
        if not SEMVER_RE.match(meta_version):
            raise DistPackageError(f"_meta.lua version is not valid SemVer X.Y.Z: {meta_version!r}")
        if not META_FULLNAME_RE.search(meta_clean) or not META_DESC_RE.search(meta_clean):
            raise DistPackageError("_meta.lua must declare both 'fullname' and 'description'")

        # Validate LICENSE
        license_text = zf.read(f"{TOP_DIR}/LICENSE").decode("utf-8", errors="replace")
        if "GNU AFFERO GENERAL PUBLIC LICENSE" not in license_text:
            raise DistPackageError("LICENSE missing 'GNU AFFERO GENERAL PUBLIC LICENSE' text")

        # Validate NOTICE
        notice_text = zf.read(f"{TOP_DIR}/NOTICE").decode("utf-8", errors="replace")
        if "KOReader" not in notice_text or "hugo1120" not in notice_text:
            raise DistPackageError("NOTICE missing required 'KOReader' and/or 'hugo1120' attribution")

        return actual_hashes, meta_version


def verify_dist_package(
    repo: Path,
    zip_path: Path,
    *,
    rebuild: bool = False,
    receipts_dir: str | None = None,
    no_receipt: bool = False,
) -> dict[str, object]:
    repo = repo.resolve()
    pkg_script = repo / "scripts" / "package-zip.sh"
    if not pkg_script.is_file():
        raise DistPackageError(f"Missing packager script: {pkg_script}")

    expected_files = collect_expected_files(repo)
    expected_src_hashes = {arc: sha256_file(src) for arc, src in expected_files.items()}

    with tempfile.TemporaryDirectory(prefix="koplugin-dist-verify-") as tmpdir:
        rebuilt_zip = Path(tmpdir) / "mangaalpha.koplugin.zip"
        proc = subprocess.run(
            ["bash", str(pkg_script), str(rebuilt_zip)],
            cwd=str(repo),
            capture_output=True,
            text=True,
        )
        if proc.returncode != 0:
            raise DistPackageError(
                f"scripts/package-zip.sh failed (rc={proc.returncode}):\n{proc.stdout}\n{proc.stderr}"
            )

        rebuilt_hashes, meta_version = validate_zip(rebuilt_zip, expected_files)
        drift_vs_src = [
            arc for arc, exp_h in expected_src_hashes.items() if rebuilt_hashes.get(arc) != exp_h
        ]
        if drift_vs_src:
            raise DistPackageError(
                "Rebuilt zip content differs from repo source files: " + ", ".join(drift_vs_src)
            )
        rebuilt_zip_sha = sha256_file(rebuilt_zip)

        target_checked = False
        if rebuild:
            zip_path.parent.mkdir(parents=True, exist_ok=True)
            tmp_dest = zip_path.parent / f".{zip_path.name}.{os.getpid()}.tmp"
            shutil.copyfile(rebuilt_zip, tmp_dest)
            os.replace(tmp_dest, zip_path)
            target_checked = True
        elif zip_path.is_file():
            target_hashes, target_ver = validate_zip(zip_path, expected_files)
            if target_ver != meta_version:
                raise DistPackageError(
                    f"Existing zip _meta.lua version ({target_ver!r}) drifts from source ({meta_version!r})"
                )
            drifted = sorted(
                arc for arc, h in rebuilt_hashes.items() if target_hashes.get(arc) != h
            )
            if drifted:
                raise DistPackageError(
                    f"Existing zip {zip_path} has SHA-256 drift vs current source ({len(drifted)} file(s)): "
                    + ", ".join(drifted)
                )
            target_checked = True

    receipt_recorded = False
    if not no_receipt:
        if ga.git_is_clean(repo):
            ga.record_gate_receipt(
                repo,
                "dist_package_integrity",
                status="PASS",
                runner="scripts/verify-dist-package.py",
                receipts_dir=receipts_dir,
                details={
                    "file_count": len(expected_files),
                    "meta_version": meta_version,
                    "rebuilt_zip_sha256": rebuilt_zip_sha,
                    "target_zip_checked": target_checked,
                },
            )
            receipt_recorded = True
        else:
            print(
                "[verify-dist-package] WARN: Working tree is dirty; skipping dist_package_integrity receipt issuance.",
                file=sys.stderr,
            )

    return {
        "file_count": len(expected_files),
        "meta_version": meta_version,
        "rebuilt_zip_sha256": rebuilt_zip_sha,
        "target_zip_checked": target_checked,
        "receipt_recorded": receipt_recorded,
    }


def main(argv: list[str] | None = None) -> int:
    default_repo = SCRIPTS_DIR.parent
    parser = argparse.ArgumentParser(
        description="Verify mangaalpha.koplugin release zip whitelist, invariants, and zero-drift SHA-256."
    )
    parser.add_argument("--repo", default=str(default_repo), help="Path to repository root")
    parser.add_argument(
        "--zip-path",
        default=None,
        help="Target zip path to compare or rebuild (default: <repo>/dist/mangaalpha.koplugin.zip)",
    )
    parser.add_argument("--receipts-dir", default=None, help="Override gate receipts directory")
    parser.add_argument("--no-receipt", action="store_true", help="Do not issue a gate receipt")
    parser.add_argument(
        "--rebuild",
        action="store_true",
        help="Overwrite --zip-path with freshly verified package zip",
    )
    args = parser.parse_args(argv)

    repo = Path(args.repo).resolve()
    zip_path = Path(args.zip_path).resolve() if args.zip_path else (repo / "dist" / "mangaalpha.koplugin.zip")

    try:
        info = verify_dist_package(
            repo,
            zip_path,
            rebuild=args.rebuild,
            receipts_dir=args.receipts_dir,
            no_receipt=args.no_receipt,
        )
    except (DistPackageError, ga.GateAttestationError) as exc:
        print(f"[verify-dist-package FAILED] {exc}", file=sys.stderr)
        return 1

    print(
        f"verify-dist-package: OK (files={info['file_count']}, version={info['meta_version']}, "
        f"zip_sha256={str(info['rebuilt_zip_sha256'])[:12]}, receipt={info['receipt_recorded']})"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
