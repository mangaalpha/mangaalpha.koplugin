#!/usr/bin/env python3
"""Blast-radius gate calculator and Schema v2 HMAC receipt verifier.

Read-only gate oracle: intentionally exposes NO manual receipt-recording CLI
flags. Receipts can only be issued by authoritative verification runners via
scripts/lib/gate_attestation.py.
"""

from __future__ import annotations

import argparse
import json
from pathlib import Path
import sys
from typing import Any

SCRIPTS_DIR = Path(__file__).resolve().parent
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

from lib import gate_attestation as ga  # noqa: E402


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description=(
            "Compute required verification gates from git blast radius and "
            "optionally verify Schema v2 HMAC attestation receipts."
        )
    )
    parser.add_argument("--repo", default=".", help="Path to git repository (default: .)")
    parser.add_argument(
        "--receipts-dir",
        default=None,
        help="Override gate receipts directory (default: $KO_GATE_RECEIPTS_DIR or ~/.local/share/mangaalpha-koplugin/gate-receipts)",
    )
    base_group = parser.add_mutually_exclusive_group()
    base_group.add_argument("--base", default=None, help="Explicit base commit/tag/ref or empty tree SHA")
    base_group.add_argument(
        "--auto-base",
        action="store_true",
        help="Automatically resolve last published non-draft GitHub Release tag (falls back to empty tree)",
    )
    parser.add_argument("--head", default="HEAD", help="Target head commit/ref (default: HEAD)")
    parser.add_argument("--tag", default=None, help="Optional release tag (e.g. v0.1.0)")
    parser.add_argument(
        "--verify-receipts",
        action="store_true",
        help="Verify Schema v2 HMAC receipts for all required gates (exit 1 if missing/invalid)",
    )
    parser.add_argument("--json", action="store_true", dest="as_json", help="Emit machine-readable JSON output")
    parser.add_argument(
        "--include-release-gates",
        action="store_true",
        help="Force all 5 release gates and all 5 GCP stages regardless of path diff",
    )
    return parser


def compute_report(args: argparse.Namespace) -> tuple[dict[str, Any], int]:
    repo = Path(args.repo).resolve()
    head_sha = ga.git_commit_sha(repo, args.head)
    tree_oid = ga.git_tree_oid(repo, head_sha)

    if args.base is not None:
        base_ref = args.base.strip()
        if base_ref.lower() == ga.EMPTY_TREE_SHA:
            base_sha = ga.EMPTY_TREE_SHA
        else:
            base_sha = ga.git_commit_sha(repo, base_ref)
        base_source = "explicit"
    else:
        base_ref, base_sha, base_source = ga.resolve_auto_base(
            repo,
            head_sha,
            current_tag=args.tag,
        )

    changed_files = ga.git_changed_files(repo, base_sha, head_sha)
    plan = ga.compute_required_gates_for_files(
        changed_files,
        include_release_gates=args.include_release_gates,
        tag=args.tag,
    )

    result: dict[str, Any] = {
        "schema_version": ga.SCHEMA_VERSION,
        "repo": str(repo),
        "base_ref": base_ref,
        "base_sha": base_sha,
        "base_source": base_source,
        "head_ref": args.head,
        "head_sha": head_sha,
        "tree_oid": tree_oid,
        "tag": args.tag,
        "include_release_gates": bool(args.include_release_gates),
        "changed_files_count": len(plan["changed_files"]),
        "changed_files": plan["changed_files"],
        "required_gates": plan["required_gates"],
        "required_gcp_stages": plan["required_gcp_stages"],
        "gate_triggers": plan["gate_triggers"],
        "gcp_stage_triggers": plan["gcp_stage_triggers"],
        "commands": plan["commands"],
    }

    exit_code = 0
    if args.verify_receipts:
        verification = ga.verify_receipts(
            repo,
            plan["required_gates"],
            plan["required_gcp_stages"],
            receipts_dir=args.receipts_dir,
            head_ref=head_sha,
        )
        pending_gates = [
            g for g in ga.GATE_ORDER
            if g in set(verification.get("missing_gates") or [])
        ]
        pending_gcp_stages = [
            s for s in ga.GCP_STAGE_ORDER
            if s in set(verification.get("missing_gcp_stages") or [])
        ]
        result["pending_gates"] = pending_gates
        result["pending_gcp_stages"] = pending_gcp_stages
        result["verification"] = verification
        if not verification["ok"]:
            exit_code = 1

    return result, exit_code


def format_human(report: dict[str, Any]) -> str:
    lines: list[str] = [
        f"Gate Plan (Schema v{report['schema_version']})",
        f"  head : {report['head_sha']} (tree={report['tree_oid'][:12]})",
        f"  base : {report['base_ref']} [{report['base_source']}] ({report['base_sha'][:12]})",
        f"  files: {report['changed_files_count']} changed",
    ]
    if report.get("tag"):
        lines.append(f"  tag  : {report['tag']}")

    verification = report.get("verification")
    ver_gates = verification["gates"] if isinstance(verification, dict) else {}

    lines.append("")
    lines.append("Required Gates:")
    for gate in report["required_gates"]:
        triggers = report["gate_triggers"].get(gate, [])
        sample = ", ".join(triggers[:5])
        if len(triggers) > 5:
            sample += f", ... (+{len(triggers) - 5} more)"
        status_str = ""
        if verification is not None:
            ginfo = ver_gates.get(gate, {})
            if ginfo.get("covered"):
                src = ginfo.get("source", "head")
                sc = (ginfo.get("source_commit") or "")[:12]
                status_str = f" [COVERED:{src}@{sc}]"
            else:
                status_str = f" [{ginfo.get('status', 'MISSING')}] ({ginfo.get('reason', '')})"
        lines.append(f"  - {gate}{status_str}")
        lines.append(f"      triggers: {sample}")
        lines.append(f"      command : {report['commands'][gate]}")
        if gate == "gcp_arm64_heavy" and report["required_gcp_stages"]:
            ginfo = ver_gates.get(gate, {}) if verification is not None else {}
            st_map = ginfo.get("stages", {}) if isinstance(ginfo, dict) else {}
            lines.append("      required_gcp_stages:")
            for st in report["required_gcp_stages"]:
                st_triggers = report["gcp_stage_triggers"].get(st, [])
                st_sample = ", ".join(st_triggers[:3])
                if len(st_triggers) > 3:
                    st_sample += f", ... (+{len(st_triggers) - 3} more)"
                st_badge = ""
                if verification is not None and st in st_map:
                    sinfo = st_map[st]
                    if sinfo.get("covered"):
                        st_badge = f" [COVERED:{sinfo.get('source')}@{(sinfo.get('source_commit') or '')[:12]}]"
                    else:
                        st_badge = f" [MISSING] ({sinfo.get('reason', '')})"
                lines.append(f"        * {st}{st_badge}: {st_sample}")

    if verification is not None:
        lines.append("")
        if verification["ok"]:
            lines.append("Receipt Verification: PASS (all required gates covered)")
        else:
            lines.append("Receipt Verification: FAILED")
            for err in verification.get("errors", []):
                lines.append(f"  error: {err}")
            missing = verification.get("missing_gates", [])
            if missing:
                lines.append("  missing gates & authoritative commands:")
                for gate in missing:
                    lines.append(f"    - {gate}: {report['commands'][gate]}")
            missing_gcp = verification.get("missing_gcp_stages", [])
            if missing_gcp:
                lines.append("  missing GCP stages: " + ", ".join(missing_gcp))
    return "\n".join(lines)


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        report, exit_code = compute_report(args)
    except ga.GateAttestationError as exc:
        if args.as_json:
            print(json.dumps({"error": str(exc)}, ensure_ascii=False))
        else:
            print(f"[compute-required-gates ERROR] {exc}", file=sys.stderr)
        return 2

    if args.as_json:
        print(json.dumps(report, indent=2, sort_keys=True, ensure_ascii=False))
    else:
        print(format_human(report))
    return exit_code


if __name__ == "__main__":
    raise SystemExit(main())
