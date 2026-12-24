#!/usr/bin/env python3
"""Deterministic SHA-256 contract parity verifier for eink_offload golden fixtures.

Pure Python 3.10+ stdlib. Verifies:
  1. Local closed-loop integrity (mandatory, non-exemptible):
     - <repo>/spec/fixtures/contracts/eink_offload/schema_manifest.json exists and is valid JSON.
     - Every golden file declared in `files` exists, is valid JSON, and matches its SHA-256.
     - No undeclared `*.golden.json` files exist in the contract directory.
  2. Cross-repo parity (when `--peer-repo <dir>` is specified):
     - <peer>/tests/contracts/eink_offload/schema_manifest.json exists and passes internal SHA-256 checks.
     - Byte-for-byte SHA-256 parity for `schema_manifest.json` and every `*.golden.json` file.
     - Cross-repo skew fails closed (exit 1) unless `--allow-peer-skew` is explicitly passed
       (which downgrades cross-repo differences to WARN and returns 0, while keeping local
       and peer internal integrity checks strictly non-exemptible).
"""

from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
import re
import sys
from typing import Any

LOCAL_CONTRACT_REL = Path("spec") / "fixtures" / "contracts" / "eink_offload"
PEER_CONTRACT_REL = Path("tests") / "contracts" / "eink_offload"
MANIFEST_FILENAME = "schema_manifest.json"
GOLDEN_SUFFIX = ".golden.json"
_SHA256_HEX_RE = re.compile(r"^[0-9a-f]{64}$")


def _sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def _verify_contract_dir(contract_dir: Path, label: str) -> dict[str, Any]:
    errors: list[str] = []
    manifest_path = contract_dir / MANIFEST_FILENAME
    manifest_sha256: str | None = None
    actual_files: dict[str, str] = {}

    if not contract_dir.is_dir():
        errors.append(f"[{label}] missing contract directory: {contract_dir}")
        return {
            "ok": False,
            "manifest_path": str(manifest_path),
            "manifest_sha256": None,
            "files": actual_files,
            "errors": errors,
        }

    if not manifest_path.is_file():
        errors.append(f"[{label}] missing manifest file: {manifest_path}")
        return {
            "ok": False,
            "manifest_path": str(manifest_path),
            "manifest_sha256": None,
            "files": actual_files,
            "errors": errors,
        }

    try:
        manifest_raw = manifest_path.read_bytes()
    except OSError as exc:
        errors.append(f"[{label}] failed to read {manifest_path}: {exc}")
        return {
            "ok": False,
            "manifest_path": str(manifest_path),
            "manifest_sha256": None,
            "files": actual_files,
            "errors": errors,
        }

    manifest_sha256 = _sha256_bytes(manifest_raw)
    try:
        manifest_data = json.loads(manifest_raw.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        errors.append(f"[{label}] invalid JSON in {manifest_path}: {exc}")
        return {
            "ok": False,
            "manifest_path": str(manifest_path),
            "manifest_sha256": manifest_sha256,
            "files": actual_files,
            "errors": errors,
        }

    if not isinstance(manifest_data, dict):
        errors.append(f"[{label}] {MANIFEST_FILENAME} top-level value must be a JSON object")
        return {
            "ok": False,
            "manifest_path": str(manifest_path),
            "manifest_sha256": manifest_sha256,
            "files": actual_files,
            "errors": errors,
        }

    declared = manifest_data.get("files")
    if not isinstance(declared, dict) or not declared:
        errors.append(f"[{label}] {MANIFEST_FILENAME} must contain a non-empty 'files' mapping")
        return {
            "ok": False,
            "manifest_path": str(manifest_path),
            "manifest_sha256": manifest_sha256,
            "files": actual_files,
            "errors": errors,
        }

    discovered_goldens = sorted(
        entry.name
        for entry in contract_dir.iterdir()
        if entry.is_file() and entry.name.endswith(GOLDEN_SUFFIX)
    )

    for fname, expected_sha in sorted(declared.items()):
        if (
            not isinstance(fname, str)
            or not fname
            or "/" in fname
            or "\\" in fname
            or Path(fname).name != fname
            or not fname.endswith(GOLDEN_SUFFIX)
        ):
            errors.append(f"[{label}] invalid golden filename in {MANIFEST_FILENAME}: {fname!r}")
            continue

        if not isinstance(expected_sha, str) or _SHA256_HEX_RE.fullmatch(expected_sha) is None:
            errors.append(
                f"[{label}] invalid SHA-256 hex digest for {fname} in {MANIFEST_FILENAME}: {expected_sha!r}"
            )
            continue

        golden_path = contract_dir / fname
        if not golden_path.is_file():
            errors.append(f"[{label}] declared golden file is missing: {fname}")
            continue

        try:
            golden_raw = golden_path.read_bytes()
        except OSError as exc:
            errors.append(f"[{label}] failed to read golden file {fname}: {exc}")
            continue

        real_sha = _sha256_bytes(golden_raw)
        actual_files[fname] = real_sha

        try:
            json.loads(golden_raw.decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError) as exc:
            errors.append(f"[{label}] invalid JSON in golden file {fname}: {exc}")

        if real_sha != expected_sha:
            errors.append(
                f"[{label}] SHA-256 drift for {fname}: manifest={expected_sha} actual={real_sha}"
            )

    declared_names = {k for k in declared.keys() if isinstance(k, str)}
    for undeclared in sorted(set(discovered_goldens) - declared_names):
        errors.append(
            f"[{label}] undeclared golden file not listed in {MANIFEST_FILENAME}: {undeclared}"
        )

    return {
        "ok": len(errors) == 0,
        "manifest_path": str(manifest_path),
        "manifest_sha256": manifest_sha256,
        "files": actual_files,
        "errors": errors,
    }


def verify_contract_parity(
    repo: Path,
    peer_repo: Path | None = None,
    *,
    allow_peer_skew: bool = False,
) -> dict[str, Any]:
    repo_root = repo.resolve()
    local_dir = repo_root / LOCAL_CONTRACT_REL
    local_res = _verify_contract_dir(local_dir, "local")

    errors: list[str] = list(local_res["errors"])
    warnings: list[str] = []

    peer_root_str: str | None = None
    peer_dir_str: str | None = None
    peer_manifest_sha: str | None = None
    peer_files: dict[str, str] | None = None

    if peer_repo is not None:
        peer_root = peer_repo.resolve()
        peer_root_str = str(peer_root)
        peer_dir = peer_root / PEER_CONTRACT_REL
        peer_dir_str = str(peer_dir)
        peer_res = _verify_contract_dir(peer_dir, "peer")
        peer_manifest_sha = peer_res["manifest_sha256"]
        peer_files = peer_res["files"]
        errors.extend(peer_res["errors"])

        if local_res["manifest_sha256"] is not None and peer_res["manifest_sha256"] is not None:
            peer_diffs: list[str] = []
            if local_res["manifest_sha256"] != peer_res["manifest_sha256"]:
                peer_diffs.append(
                    f"[peer-skew] {MANIFEST_FILENAME} SHA-256 differs: "
                    f"local={local_res['manifest_sha256']} peer={peer_res['manifest_sha256']}"
                )

            local_map: dict[str, str] = local_res["files"]
            peer_map: dict[str, str] = peer_res["files"]
            all_names = sorted(set(local_map.keys()) | set(peer_map.keys()))
            for name in all_names:
                l_sha = local_map.get(name)
                p_sha = peer_map.get(name)
                if l_sha is None:
                    peer_diffs.append(f"[peer-skew] golden file present only in peer: {name}")
                elif p_sha is None:
                    peer_diffs.append(f"[peer-skew] golden file present only in local: {name}")
                elif l_sha != p_sha:
                    peer_diffs.append(
                        f"[peer-skew] {name} SHA-256 differs: local={l_sha} peer={p_sha}"
                    )

            if allow_peer_skew:
                warnings.extend(peer_diffs)
            else:
                errors.extend(peer_diffs)

    return {
        "ok": len(errors) == 0,
        "repo": str(repo_root),
        "local_contract_dir": LOCAL_CONTRACT_REL.as_posix(),
        "local_manifest_sha256": local_res["manifest_sha256"],
        "local_files": local_res["files"],
        "peer_repo": peer_root_str,
        "peer_contract_dir": PEER_CONTRACT_REL.as_posix() if peer_dir_str is not None else None,
        "peer_manifest_sha256": peer_manifest_sha,
        "peer_files": peer_files,
        "allow_peer_skew": allow_peer_skew,
        "errors": errors,
        "warnings": warnings,
    }


def main(argv: list[str] | None = None) -> int:
    default_repo = Path(__file__).resolve().parent.parent
    parser = argparse.ArgumentParser(
        description="Verify eink_offload golden contract SHA-256 integrity and optional cross-repo parity."
    )
    parser.add_argument(
        "--repo",
        default=str(default_repo),
        help="Plugin repository root path (default: parent of scripts/)",
    )
    parser.add_argument(
        "--peer-repo",
        default=None,
        help="Optional peer server repository root containing tests/contracts/eink_offload/schema_manifest.json",
    )
    parser.add_argument(
        "--allow-peer-skew",
        action="store_true",
        help="Downgrade cross-repo contract differences vs --peer-repo to WARN (local drift always fails)",
    )
    parser.add_argument(
        "--json",
        action="store_true",
        help="Emit structured JSON report to stdout",
    )
    args = parser.parse_args(argv)

    result = verify_contract_parity(
        Path(args.repo),
        Path(args.peer_repo) if args.peer_repo else None,
        allow_peer_skew=args.allow_peer_skew,
    )

    if args.json:
        print(json.dumps(result, ensure_ascii=False, indent=2))
        for warn in result["warnings"]:
            print(f"WARN: [contract-parity] {warn}", file=sys.stderr)
    else:
        for warn in result["warnings"]:
            print(f"WARN: [contract-parity] {warn}", file=sys.stderr)
        if result["ok"]:
            m_short = (result["local_manifest_sha256"] or "")[:12]
            if result["peer_repo"] is None:
                print(
                    f"verify-contract-parity: OK (local={len(result['local_files'])} files, "
                    f"manifest={m_short})"
                )
            elif result["warnings"]:
                print(
                    f"verify-contract-parity: OK WITH WARNINGS (peer skew allowed, "
                    f"local={len(result['local_files'])}, warnings={len(result['warnings'])})"
                )
            else:
                print(
                    f"verify-contract-parity: OK (local={len(result['local_files'])} files, "
                    f"peer={len(result['peer_files'] or {})} files, parity=exact, manifest={m_short})"
                )
        else:
            for err in result["errors"]:
                print(f"ERROR: [contract-parity] {err}", file=sys.stderr)
            print(
                f"verify-contract-parity: FAILED ({len(result['errors'])} error(s))",
                file=sys.stderr,
            )

    return 0 if result["ok"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
