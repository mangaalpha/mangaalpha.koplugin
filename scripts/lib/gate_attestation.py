#!/usr/bin/env python3
"""Schema v2 5-gate HMAC attestation, blast-radius, and visual-audit library.

Strictly designed for mangaalpha.koplugin:
- Receipts live outside the repo by default:
    ${KO_GATE_RECEIPTS_DIR:-$HOME/.local/share/mangaalpha-koplugin/gate-receipts}
- Directory mode 0700, .hmac_key and <40-hex-sha>.json mode 0600.
- Exclusive fcntl.flock + atomic .tmp -> fsync -> os.replace -> dir fsync.
- No manual CLI issuance backdoor: receipts are issued only by authoritative
  verification runners importing this module.
"""

from __future__ import annotations

import contextlib
from datetime import datetime, timezone
import fcntl
import hashlib
import hmac
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import subprocess
from typing import Any, Iterable

SCHEMA_VERSION = 2
EMPTY_TREE_SHA = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
MAX_ANCESTOR_DEPTH = 30
RECEIPTS_ENV_VAR = "KO_GATE_RECEIPTS_DIR"
DEFAULT_RECEIPTS_REL = Path(".local") / "share" / "mangaalpha-koplugin" / "gate-receipts"

GATE_ORDER: tuple[str, ...] = (
    "fast_ci",
    "dist_package_integrity",
    "lua_ffi_fuzz_soak",
    "eink_3platform_real_visual",
    "gcp_arm64_heavy",
)

NON_INHERITABLE_GATES: frozenset[str] = frozenset({
    "fast_ci",
    "dist_package_integrity",
})

INHERITABLE_GATES: frozenset[str] = frozenset({
    "lua_ffi_fuzz_soak",
    "eink_3platform_real_visual",
    "gcp_arm64_heavy",
})

GCP_STAGE_ORDER: tuple[str, ...] = (
    "c-shim-asan",
    "arm64-lua-fuzz",
    "arm64-lowram-soak",
    "arm64-eink-resource-matrix",
    "arm64-android14-apk",
)

GATE_PATH_RULES: dict[str, tuple[str, ...]] = {
    "fast_ci": ("**",),
    "dist_package_integrity": (
        "_meta.lua",
        "*.lua",
        "net/**",
        "ui/**",
        "reader/**",
        "offline/**",
        "LICENSE",
        "NOTICE",
        "README.md",
        "scripts/package-zip.sh",
    ),
    "lua_ffi_fuzz_soak": (
        "*.lua",
        "net/**",
        "ui/**",
        "reader/**",
        "offline/**",
        "scripts/fuzz/**",
    ),
    "eink_3platform_real_visual": (
        "*.lua",
        "net/**",
        "ui/**",
        "reader/**",
        "offline/**",
        "scripts/kobo-shim/**",
        "scripts/e2e/**",
    ),
    "gcp_arm64_heavy": (
        "*.lua",
        "net/**",
        "ui/**",
        "reader/**",
        "offline/**",
        "scripts/fuzz/**",
        "scripts/kobo-shim/**",
        "scripts/e2e/**",
        "scripts/heavy-verify/**",
    ),
}

KO_GCP_STAGE_PATH_RULES: dict[str, tuple[str, ...]] = {
    "c-shim-asan": (
        "scripts/kobo-shim/**",
    ),
    "arm64-lua-fuzz": (
        "main.lua",
        "http_worker.lua",
        "api_client.lua",
        "storage.lua",
        "usb_auth.lua",
        "launcher.lua",
        "diag_logger.lua",
        "remote_control.lua",
        "net/**",
        "reader/**",
        "offline/**",
        "scripts/fuzz/**",
    ),
    "arm64-lowram-soak": (
        "main.lua",
        "http_worker.lua",
        "api_client.lua",
        "storage.lua",
        "usb_auth.lua",
        "launcher.lua",
        "diag_logger.lua",
        "remote_control.lua",
        "net/**",
        "reader/**",
        "offline/**",
        "scripts/fuzz/**",
    ),
    "arm64-eink-resource-matrix": (
        "*.lua",
        "net/**",
        "ui/**",
        "reader/**",
        "offline/**",
        "scripts/heavy-verify/**",
    ),
    "arm64-android14-apk": (
        "*.lua",
        "net/**",
        "ui/**",
        "reader/**",
        "offline/**",
        "scripts/e2e/**",
    ),
}

GATE_AUTHORITATIVE_COMMANDS: dict[str, str] = {
    "fast_ci": "bash scripts/verify-fast-ci.sh",
    "dist_package_integrity": "python3 scripts/verify-dist-package.py",
    "lua_ffi_fuzz_soak": "bash scripts/fuzz/run-fuzz-and-soak.sh --record-receipt",
    "eink_3platform_real_visual": "verify-koplugin-real-e2e",
    "gcp_arm64_heavy": "run-koplugin-heavy-verify --auto",
}

RELEASE_TAG_RE = re.compile(r"^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$")
SHA40_RE = re.compile(r"^[0-9a-f]{40}$")
SHA64_RE = re.compile(r"^[0-9a-f]{64}$")
GITHUB_REMOTE_RE = re.compile(
    r"(?:^https?://github\.com/|^git@github\.com:|^ssh://git@github\.com/)"
    r"(?P<owner>[A-Za-z0-9_.-]+)/(?P<repo>[A-Za-z0-9_.-]+?)(?:\.git)?/?$"
)

# Visual audit report validation patterns
HEX_TOKEN_RE = re.compile(r"(?<![0-9a-fA-F])[0-9a-fA-F]{12,64}(?![0-9a-fA-F])")
UNCHECKED_BOX_RE = re.compile(r"(?:^\s*[-*+]\s*\[\s\]|-\s*\[\s\])")
BENIGN_ZERO_FAIL_RE = re.compile(r"\b0\s+fail(?:ed|s|ures?)?\b", re.IGNORECASE)
BLOCKING_EN_RE = re.compile(
    r"\b(?:FAIL|FAILED|REJECTED|BLOCKED|TBD|TODO|PENDING)\b",
    re.IGNORECASE,
)
BLOCKING_ZH_RE = re.compile(r"(?:尚未通过|未通过|待审|拒绝放行)")

TIER1_ROLE_RE = re.compile(r"(?:\bNeon\b|\bVerify\b|一级审查)", re.IGNORECASE)
TIER1_JOB_ID_RE = re.compile(
    r"(?:job[\s_-]*id\s*[:：=#]?\s*[`\"']?[A-Za-z0-9._-]{3,}|"
    r"\bjob\s*[:：=#]\s*[`\"']?[A-Za-z0-9._-]{3,}|"
    r"\baccount-\d+-\d{8}-\d{6}-[0-9a-f]{4,}\b|"
    r"\bjob[-_][A-Za-z0-9._-]{3,}\b)",
    re.IGNORECASE,
)
TIER2_ROLE_RE = re.compile(r"(?:主控|\bCoordinator\b|二级复核)", re.IGNORECASE)
TIER2_APPROVAL_RE = re.compile(
    r"(?:批准|同意放行|准予放行|复核通过|审核通过|通过|"
    r"\bAPPROVED\b|\bAPPROVE\b|\bLGTM\b|\bSIGNED[\s_-]*OFF\b|\bPASS\b)",
    re.IGNORECASE,
)
CHINESE_NUMERALS = ("一", "二", "三", "四", "五", "六", "七")


class GateAttestationError(RuntimeError):
    """Base exception for gate attestation errors."""


class DirtyWorktreeError(GateAttestationError):
    """Raised when attempting to issue a receipt from a dirty git worktree."""


class ReceiptIntegrityError(GateAttestationError):
    """Raised when a receipt file fails schema or HMAC verification."""


class VisualAuditError(GateAttestationError):
    """Raised when a visual audit report fails mechanical 7-dim sign-off checks."""


def utc_now_iso() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def resolve_receipts_dir(receipts_dir: str | Path | None = None) -> Path:
    if receipts_dir is not None and str(receipts_dir).strip():
        return Path(receipts_dir).expanduser().resolve()
    env_val = os.environ.get(RECEIPTS_ENV_VAR, "").strip()
    if env_val:
        return Path(env_val).expanduser().resolve()
    return (Path.home() / DEFAULT_RECEIPTS_REL).resolve()


def _ensure_receipts_dir(rdir: Path) -> Path:
    rdir.mkdir(parents=True, exist_ok=True)
    os.chmod(rdir, 0o700)
    return rdir


def _fsync_dir(dir_path: Path) -> None:
    flags = os.O_RDONLY
    if hasattr(os, "O_DIRECTORY"):
        flags |= os.O_DIRECTORY
    fd = os.open(str(dir_path), flags)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def _atomic_write_bytes(target: Path, data: bytes, mode: int = 0o600) -> None:
    tmp_name = f".{target.name}.{os.getpid()}.{secrets.token_hex(6)}.tmp"
    tmp_path = target.parent / tmp_name
    fd = os.open(str(tmp_path), os.O_WRONLY | os.O_CREAT | os.O_EXCL, mode)
    try:
        os.fchmod(fd, mode)
        view = memoryview(data)
        written = 0
        while written < len(view):
            written += os.write(fd, view[written:])
        os.fsync(fd)
    except Exception:
        os.close(fd)
        with contextlib.suppress(OSError):
            tmp_path.unlink()
        raise
    else:
        os.close(fd)
    try:
        os.replace(tmp_path, target)
        os.chmod(target, mode)
        _fsync_dir(target.parent)
    except Exception:
        with contextlib.suppress(OSError):
            tmp_path.unlink()
        raise


@contextlib.contextmanager
def _receipts_lock(rdir: Path):
    _ensure_receipts_dir(rdir)
    lock_path = rdir / ".receipts.lock"
    fd = os.open(str(lock_path), os.O_CREAT | os.O_RDWR, 0o600)
    try:
        os.fchmod(fd, 0o600)
        fcntl.flock(fd, fcntl.LOCK_EX)
        yield
    finally:
        with contextlib.suppress(OSError):
            fcntl.flock(fd, fcntl.LOCK_UN)
        os.close(fd)


def _hmac_key_path(rdir: Path) -> Path:
    return rdir / ".hmac_key"


def _load_or_create_hmac_key(rdir: Path, *, create: bool) -> bytes | None:
    key_path = _hmac_key_path(rdir)
    if key_path.is_file():
        raw = key_path.read_bytes().strip()
        if not raw:
            raise ReceiptIntegrityError(f"Empty HMAC key file: {key_path}")
        return raw
    if not create:
        return None
    key_hex = secrets.token_hex(32).encode("ascii")
    _atomic_write_bytes(key_path, key_hex + b"\n", mode=0o600)
    return key_hex


def _canonical_json_bytes(obj: Any) -> bytes:
    return json.dumps(obj, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")


def _compute_hmac(key: bytes, payload: dict[str, Any], *, sig_field: str) -> str:
    body = {k: v for k, v in payload.items() if k != sig_field}
    return hmac.new(key, _canonical_json_bytes(body), hashlib.sha256).hexdigest()


def _verify_hmac(key: bytes, payload: dict[str, Any], *, sig_field: str) -> bool:
    sig = payload.get(sig_field)
    if not isinstance(sig, str) or not SHA64_RE.match(sig):
        return False
    expected = _compute_hmac(key, payload, sig_field=sig_field)
    return hmac.compare_digest(sig, expected)


def _glob_to_regex(pattern: str) -> re.Pattern[str]:
    if pattern == "**":
        return re.compile(r"^.*$")
    if pattern.endswith("/**"):
        prefix = re.escape(pattern[:-3])
        return re.compile(rf"^{prefix}(?:/.*)?$")
    parts: list[str] = ["^"]
    i = 0
    n = len(pattern)
    while i < n:
        if pattern[i : i + 2] == "**":
            parts.append(".*")
            i += 2
        elif pattern[i] == "*":
            parts.append("[^/]*")
            i += 1
        elif pattern[i] == "?":
            parts.append("[^/]")
            i += 1
        else:
            parts.append(re.escape(pattern[i]))
            i += 1
    parts.append("$")
    return re.compile("".join(parts))


_GLOB_CACHE: dict[str, re.Pattern[str]] = {}


def match_path_pattern(rel_path: str, pattern: str) -> bool:
    norm = rel_path.replace("\\", "/").lstrip("./")
    rx = _GLOB_CACHE.get(pattern)
    if rx is None:
        rx = _glob_to_regex(pattern)
        _GLOB_CACHE[pattern] = rx
    return bool(rx.match(norm))


def match_any_pattern(rel_path: str, patterns: Iterable[str]) -> bool:
    return any(match_path_pattern(rel_path, p) for p in patterns)


def _run_git(repo: Path, args: list[str], *, check: bool = True) -> subprocess.CompletedProcess[str]:
    proc = subprocess.run(
        ["git", "-c", "core.quotepath=false", "-C", str(repo), *args],
        capture_output=True,
        text=True,
        errors="replace",
    )
    if check and proc.returncode != 0:
        raise GateAttestationError(
            f"git {' '.join(args)} failed (rc={proc.returncode}): {proc.stderr.strip()}"
        )
    return proc


def git_commit_sha(repo: str | Path, ref: str = "HEAD") -> str:
    sha = _run_git(Path(repo), ["rev-parse", "--verify", f"{ref}^{{commit}}"]).stdout.strip().lower()
    if not SHA40_RE.match(sha):
        raise GateAttestationError(f"Invalid commit SHA resolved for {ref!r}: {sha!r}")
    return sha


def git_tree_oid(repo: str | Path, ref: str = "HEAD") -> str:
    oid = _run_git(Path(repo), ["rev-parse", "--verify", f"{ref}^{{tree}}"]).stdout.strip().lower()
    if not SHA40_RE.match(oid):
        raise GateAttestationError(f"Invalid tree OID resolved for {ref!r}: {oid!r}")
    return oid


def git_is_clean(repo: str | Path) -> bool:
    out = _run_git(Path(repo), ["status", "--porcelain"]).stdout
    return out.strip() == ""


def git_changed_files(repo: str | Path, base_sha: str, head_sha: str) -> list[str]:
    proc = subprocess.run(
        ["git", "-c", "core.quotepath=false", "-C", str(repo), "diff", "--name-only", "-z", base_sha, head_sha],
        capture_output=True,
    )
    if proc.returncode != 0:
        err = proc.stderr.decode("utf-8", errors="replace").strip()
        raise GateAttestationError(f"git diff failed ({base_sha}..{head_sha}): {err}")
    items = [
        chunk.decode("utf-8", errors="replace").strip()
        for chunk in proc.stdout.split(b"\x00")
        if chunk
    ]
    return sorted(set(items))


def git_changed_files_range_strict(repo: str | Path, ancestor_sha: str, head_sha: str) -> set[str]:
    """Union of net diff and per-commit touched paths between ancestor and head (anti-shadowing)."""
    changed: set[str] = set(git_changed_files(repo, ancestor_sha, head_sha))
    log_out = _run_git(
        Path(repo),
        ["log", "--name-only", "--pretty=format:", f"{ancestor_sha}..{head_sha}"],
    ).stdout
    for raw in log_out.splitlines():
        line = raw.strip()
        if line:
            changed.add(line)
    return changed


def git_ancestors(repo: str | Path, head_sha: str, max_depth: int = MAX_ANCESTOR_DEPTH) -> list[str]:
    out = _run_git(Path(repo), ["rev-list", f"--max-count={max_depth + 1}", head_sha]).stdout
    shas = [line.strip().lower() for line in out.splitlines() if line.strip()]
    if shas and shas[0] == head_sha.lower():
        shas = shas[1:]
    return shas[:max_depth]


def _parse_github_remote(repo: Path) -> tuple[str, str] | None:
    proc = _run_git(repo, ["remote", "get-url", "origin"], check=False)
    if proc.returncode != 0:
        return None
    url = proc.stdout.strip()
    m = GITHUB_REMOTE_RE.match(url)
    if not m:
        return None
    return m.group("owner"), m.group("repo")


def resolve_auto_base(
    repo: str | Path,
    head_sha: str,
    *,
    current_tag: str | None = None,
) -> tuple[str, str, str]:
    """Resolve base ref automatically: last published non-draft GitHub Release tag, else empty tree."""
    repo_path = Path(repo).resolve()
    gh_remote = _parse_github_remote(repo_path)
    skip_gh = (
        os.environ.get("KO_AUTO_BASE_SKIP_GH", "").strip() == "1"
        or os.environ.get("KO_PREPUSH_SKIP_GH_CI", "").strip() == "1"
    )

    if gh_remote is not None and not skip_gh:
        owner, repo_name = gh_remote
        if not shutil.which("gh"):
            return EMPTY_TREE_SHA, EMPTY_TREE_SHA, "empty_tree"
        try:
            proc = subprocess.run(
                ["gh", "api", f"repos/{owner}/{repo_name}/releases?per_page=30"],
                capture_output=True,
                text=True,
                timeout=15,
            )
        except (OSError, subprocess.SubprocessError):
            return EMPTY_TREE_SHA, EMPTY_TREE_SHA, "empty_tree"
        if proc.returncode != 0:
            # Fail-closed on network/API errors: compare against empty tree.
            return EMPTY_TREE_SHA, EMPTY_TREE_SHA, "empty_tree"
        try:
            releases = json.loads(proc.stdout)
        except json.JSONDecodeError:
            return EMPTY_TREE_SHA, EMPTY_TREE_SHA, "empty_tree"
        if isinstance(releases, list):
            for rel in releases:
                if not isinstance(rel, dict):
                    continue
                if rel.get("draft") or rel.get("prerelease"):
                    continue
                tag_name = str(rel.get("tag_name") or "").strip()
                if not tag_name or (current_tag and tag_name == current_tag):
                    continue
                chk = _run_git(repo_path, ["rev-parse", "--verify", f"{tag_name}^{{commit}}"], check=False)
                if chk.returncode == 0:
                    tag_sha = chk.stdout.strip().lower()
                    if SHA40_RE.match(tag_sha) and tag_sha != head_sha.lower():
                        return tag_name, tag_sha, "github_release"
        return EMPTY_TREE_SHA, EMPTY_TREE_SHA, "empty_tree"

    # Non-GitHub or offline local repo fallback: check strictly-earlier ancestor vX.Y.Z tags.
    tag_proc = _run_git(
        repo_path,
        ["tag", "--merged", head_sha, "--sort=-version:refname"],
        check=False,
    )
    if tag_proc.returncode == 0:
        for raw_tag in tag_proc.stdout.splitlines():
            tag_name = raw_tag.strip()
            if not tag_name or not RELEASE_TAG_RE.match(tag_name):
                continue
            if current_tag and tag_name == current_tag:
                continue
            chk = _run_git(repo_path, ["rev-parse", "--verify", f"{tag_name}^{{commit}}"], check=False)
            if chk.returncode != 0:
                continue
            tag_sha = chk.stdout.strip().lower()
            if SHA40_RE.match(tag_sha) and tag_sha != head_sha.lower():
                return tag_name, tag_sha, "local_tag"

    return EMPTY_TREE_SHA, EMPTY_TREE_SHA, "empty_tree"


def compute_required_gates_for_files(
    changed_files: Iterable[str],
    *,
    include_release_gates: bool = False,
    tag: str | None = None,
) -> dict[str, Any]:
    """Compute required gates, GCP stages, and trigger lists from changed file paths."""
    files = sorted({f.replace("\\", "/").lstrip("./") for f in changed_files if f})

    gate_triggers: dict[str, list[str]] = {
        "fast_ci": ["always_required"] + ([f for f in files] if files else []),
    }
    required_gates_set: set[str] = {"fast_ci"}

    for gate in ("dist_package_integrity", "lua_ffi_fuzz_soak", "eink_3platform_real_visual"):
        patterns = GATE_PATH_RULES[gate]
        matched = [f for f in files if match_any_pattern(f, patterns)]
        if matched:
            required_gates_set.add(gate)
            gate_triggers[gate] = matched

    gcp_stage_triggers: dict[str, list[str]] = {}
    required_gcp_stages: list[str] = []
    for stage in GCP_STAGE_ORDER:
        patterns = KO_GCP_STAGE_PATH_RULES[stage]
        matched = [f for f in files if match_any_pattern(f, patterns)]
        if matched:
            required_gcp_stages.append(stage)
            gcp_stage_triggers[stage] = matched

    if required_gcp_stages:
        required_gates_set.add("gcp_arm64_heavy")
        union_files = sorted({f for stage_files in gcp_stage_triggers.values() for f in stage_files})
        gate_triggers["gcp_arm64_heavy"] = union_files

    if tag:
        if "dist_package_integrity" not in required_gates_set:
            required_gates_set.add("dist_package_integrity")
            gate_triggers["dist_package_integrity"] = [f"release_tag:{tag}"]

    if include_release_gates:
        for gate in GATE_ORDER:
            if gate not in required_gates_set:
                required_gates_set.add(gate)
                gate_triggers[gate] = ["--include-release-gates"]
        for stage in GCP_STAGE_ORDER:
            if stage not in gcp_stage_triggers:
                required_gcp_stages.append(stage)
                gcp_stage_triggers[stage] = ["--include-release-gates"]

    required_gates = [g for g in GATE_ORDER if g in required_gates_set]
    ordered_gcp_stages = [s for s in GCP_STAGE_ORDER if s in set(required_gcp_stages)]

    return {
        "changed_files": files,
        "required_gates": required_gates,
        "required_gcp_stages": ordered_gcp_stages,
        "gate_triggers": gate_triggers,
        "gcp_stage_triggers": gcp_stage_triggers,
        "commands": {g: GATE_AUTHORITATIVE_COMMANDS[g] for g in required_gates},
    }


def parse_visual_manifest(manifest_path: str | Path) -> tuple[str, dict[str, str]]:
    """Parse visual_manifest.json and return (manifest_sha256, {screenshot_name: sha256})."""
    path = Path(manifest_path)
    if not path.is_file():
        raise VisualAuditError(f"Visual manifest not found: {path}")
    raw = path.read_bytes()
    manifest_sha = hashlib.sha256(raw).hexdigest()
    try:
        data = json.loads(raw.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise VisualAuditError(f"Invalid JSON in visual manifest {path}: {exc}") from exc

    shots: dict[str, str] = {}
    container: Any = None
    if isinstance(data, list):
        container = data
    elif isinstance(data, dict):
        for key in ("screenshots", "files", "artifacts"):
            if key in data:
                container = data[key]
                break
        if container is None:
            raise VisualAuditError("Visual manifest missing 'screenshots'/'files'/'artifacts' key")
    else:
        raise VisualAuditError("Visual manifest must be a JSON object or list")

    if isinstance(container, dict):
        for name, digest in container.items():
            if not isinstance(name, str) or not name.strip():
                raise VisualAuditError("Invalid screenshot name in visual manifest")
            if not isinstance(digest, str) or not SHA64_RE.match(digest.strip().lower()):
                raise VisualAuditError(f"Invalid SHA-256 for screenshot {name!r} in visual manifest")
            shots[name.strip()] = digest.strip().lower()
    elif isinstance(container, list):
        for idx, item in enumerate(container):
            if not isinstance(item, dict):
                raise VisualAuditError(f"Screenshot entry #{idx} must be an object")
            name = str(item.get("path") or item.get("name") or item.get("file") or item.get("id") or "").strip()
            digest = str(item.get("sha256") or "").strip().lower()
            if not name:
                raise VisualAuditError(f"Screenshot entry #{idx} missing name/path")
            if not SHA64_RE.match(digest):
                raise VisualAuditError(f"Screenshot {name!r} has invalid SHA-256: {digest!r}")
            shots[name] = digest
    else:
        raise VisualAuditError("Visual manifest screenshots collection must be a dict or list")

    if not shots:
        raise VisualAuditError("Visual manifest contains 0 screenshots")
    return manifest_sha, shots


def validate_visual_audit_report(
    audit_report_path: str | Path,
    required_screenshots: dict[str, str],
) -> str:
    """Mechanically validate a two-tier 7-dim visual audit report; returns report SHA-256."""
    if not required_screenshots:
        raise VisualAuditError("No required screenshots bound to visual manifest")
    report_path = Path(audit_report_path)
    if not report_path.is_file():
        raise VisualAuditError(f"Audit report not found: {report_path}")

    raw_bytes = report_path.read_bytes()
    report_sha = hashlib.sha256(raw_bytes).hexdigest()
    text = raw_bytes.decode("utf-8", errors="replace")
    lines = text.splitlines()

    errors: list[str] = []

    # 1. Line-by-line check for unchecked checkboxes, blocking words, and sign-offs.
    tier1_ok = False
    tier2_ok = False
    for idx, line in enumerate(lines):
        lineno = idx + 1
        if UNCHECKED_BOX_RE.search(line):
            errors.append(f"line {lineno}: contains unchecked checkbox '- [ ]'")

        cleaned = BENIGN_ZERO_FAIL_RE.sub("", line)
        m_en = BLOCKING_EN_RE.search(cleaned)
        if m_en:
            errors.append(f"line {lineno}: contains blocking keyword {m_en.group(0)!r}")
        m_zh = BLOCKING_ZH_RE.search(cleaned)
        if m_zh:
            errors.append(f"line {lineno}: contains blocking keyword {m_zh.group(0)!r}")

        block_lines = [line]
        for nxt in lines[idx + 1 : idx + 4]:
            stripped = nxt.strip()
            if not stripped or stripped.startswith("#"):
                break
            block_lines.append(nxt)
        window = "\n".join(block_lines)
        if TIER1_ROLE_RE.search(line) and TIER1_JOB_ID_RE.search(window):
            tier1_ok = True
        if TIER2_ROLE_RE.search(line) and TIER2_APPROVAL_RE.search(window):
            tier2_ok = True

    # 2. 100% screenshot SHA-256 coverage (full 64-hex or >=12-hex exact prefix).
    hex_tokens = {m.group(0).lower() for m in HEX_TOKEN_RE.finditer(text)}
    missing_shots: list[str] = []
    for shot_name, full_sha in sorted(required_screenshots.items()):
        target = full_sha.lower()
        matched = any(len(tok) >= 12 and target.startswith(tok) for tok in hex_tokens)
        if not matched:
            missing_shots.append(f"{shot_name} ({target[:12]})")
    if missing_shots:
        errors.append("missing required screenshot SHA-256(s): " + ", ".join(missing_shots))

    # 3. Two-tier sign-off presence.
    if not tier1_ok:
        errors.append("missing Tier-1 visual review sign-off (Neon/Verify/一级审查 + Job ID)")
    if not tier2_ok:
        errors.append("missing Tier-2 coordinator sign-off (主控/Coordinator/二级复核 + approval word)")

    # 4. All 7 visual dimensions (维度 1~7 / D1~D7 / Dimension 1~7).
    missing_dims: list[str] = []
    for idx in range(1, 8):
        cn = CHINESE_NUMERALS[idx - 1]
        dim_re = re.compile(
            rf"(?:维度\s*{idx}(?!\d)|维度\s*{cn}|\bD{idx}\b|Dimension\s*{idx}(?!\d))",
            re.IGNORECASE,
        )
        if not dim_re.search(text):
            missing_dims.append(f"D{idx}/维度{idx}")
    if missing_dims:
        errors.append("missing 7-dimension audit marker(s): " + ", ".join(missing_dims))

    if errors:
        raise VisualAuditError("Visual audit report rejected:\n  - " + "\n  - ".join(errors))
    return report_sha


def _receipt_path(rdir: Path, commit_sha: str) -> Path:
    if not SHA40_RE.match(commit_sha.lower()):
        raise GateAttestationError(f"Invalid 40-char commit SHA: {commit_sha!r}")
    return rdir / f"{commit_sha.lower()}.json"


def _load_and_verify_receipt(
    rdir: Path,
    key: bytes,
    expected_commit: str,
    expected_tree: str,
) -> tuple[dict[str, Any] | None, str | None]:
    """Load and cryptographically verify <commit>.json. Returns (doc, error_msg)."""
    path = _receipt_path(rdir, expected_commit)
    if not path.is_file():
        return None, None
    try:
        doc = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        return None, f"corrupted receipt JSON ({path.name}): {exc}"

    if not isinstance(doc, dict):
        return None, f"receipt root must be JSON object ({path.name})"
    if doc.get("schema_version") != SCHEMA_VERSION:
        return None, f"unsupported receipt schema_version={doc.get('schema_version')!r} ({path.name})"
    if doc.get("commit_sha") != expected_commit.lower():
        return None, f"commit_sha mismatch in {path.name}"
    if doc.get("tree_oid") != expected_tree.lower():
        return None, f"tree_oid mismatch in {path.name}"
    if not _verify_hmac(key, doc, sig_field="envelope_hmac_sha256"):
        return None, f"envelope HMAC verification failed for {path.name}"

    gates = doc.get("gates")
    if not isinstance(gates, dict):
        return None, f"receipt 'gates' field must be dict ({path.name})"
    for gate_name, entry in gates.items():
        if not isinstance(entry, dict):
            return None, f"gate entry {gate_name!r} must be dict ({path.name})"
        if entry.get("schema_version") != SCHEMA_VERSION:
            return None, f"gate {gate_name!r} schema_version mismatch ({path.name})"
        if entry.get("gate") != gate_name:
            return None, f"gate name mismatch for {gate_name!r} ({path.name})"
        if entry.get("commit_sha") != expected_commit.lower():
            return None, f"gate {gate_name!r} commit_sha mismatch ({path.name})"
        if entry.get("tree_oid") != expected_tree.lower():
            return None, f"gate {gate_name!r} tree_oid mismatch ({path.name})"
        if not _verify_hmac(key, entry, sig_field="hmac_sha256"):
            return None, f"gate {gate_name!r} HMAC verification failed ({path.name})"
    return doc, None


def _sign_gate_entry(key: bytes, entry: dict[str, Any]) -> dict[str, Any]:
    signed = {k: v for k, v in entry.items() if k != "hmac_sha256"}
    signed["hmac_sha256"] = _compute_hmac(key, signed, sig_field="hmac_sha256")
    return signed


def _sign_receipt_envelope(key: bytes, doc: dict[str, Any]) -> dict[str, Any]:
    signed = {k: v for k, v in doc.items() if k != "envelope_hmac_sha256"}
    signed["envelope_hmac_sha256"] = _compute_hmac(key, signed, sig_field="envelope_hmac_sha256")
    return signed


def record_gate_receipt(
    repo: str | Path,
    gate: str,
    *,
    status: str = "PASS",
    runner: str,
    receipts_dir: str | Path | None = None,
    head_ref: str = "HEAD",
    details: dict[str, Any] | None = None,
    cleanup_verified: bool | None = None,
    stages: list[str] | tuple[str, ...] | dict[str, dict[str, Any]] | None = None,
    visual_manifest_path: str | Path | None = None,
    allow_dirty: bool = False,
) -> dict[str, Any]:
    """Issue/update a Schema v2 HMAC-signed gate receipt for the target commit."""
    if gate not in GATE_ORDER:
        raise GateAttestationError(f"Unknown gate: {gate!r}; expected one of {GATE_ORDER}")
    if not runner or not isinstance(runner, str):
        raise GateAttestationError("Authoritative runner identifier is required")

    repo_path = Path(repo).resolve()
    if not allow_dirty and not git_is_clean(repo_path):
        raise DirtyWorktreeError(
            "Working tree has uncommitted changes; refusing to sign gate receipt."
        )

    commit_sha = git_commit_sha(repo_path, head_ref)
    tree_oid = git_tree_oid(repo_path, commit_sha)
    rdir = resolve_receipts_dir(receipts_dir)
    now = utc_now_iso()
    entry_details = dict(details or {})

    # Gate-specific preconditions
    if gate == "eink_3platform_real_visual":
        if status != "PARTIAL":
            raise GateAttestationError(
                "eink_3platform_real_visual must be recorded as PARTIAL first and promoted "
                "via promote_visual_audit_receipt() after 7-dim dual sign-off."
            )
        manifest_src = visual_manifest_path or entry_details.get("visual_manifest_path")
        if manifest_src is not None:
            manifest_sha, shots = parse_visual_manifest(manifest_src)
            entry_details["visual_manifest_path"] = str(Path(manifest_src).resolve())
            entry_details["visual_manifest_sha256"] = manifest_sha
            entry_details["required_screenshots"] = shots
        else:
            shots = entry_details.get("required_screenshots")
            manifest_sha = entry_details.get("visual_manifest_sha256")
            if (
                not isinstance(shots, dict)
                or not shots
                or not isinstance(manifest_sha, str)
                or not SHA64_RE.match(manifest_sha.lower())
            ):
                raise VisualAuditError(
                    "eink_3platform_real_visual requires visual_manifest_path or bound "
                    "visual_manifest_sha256 + required_screenshots"
                )
    elif gate == "gcp_arm64_heavy":
        if cleanup_verified is not True:
            raise GateAttestationError(
                "gcp_arm64_heavy requires cleanup_verified=True (refusing receipt without verified cleanup)."
            )
        if stages is None:
            raise GateAttestationError("gcp_arm64_heavy requires non-empty stages")
        normalized_stages: dict[str, dict[str, Any]] = {}
        if isinstance(stages, dict):
            for st_name, st_meta in stages.items():
                if st_name not in GCP_STAGE_ORDER:
                    raise GateAttestationError(f"Unknown GCP stage: {st_name!r}")
                st_dict = dict(st_meta) if isinstance(st_meta, dict) else {}
                st_status = str(st_dict.get("status", "PASS"))
                if st_status != "PASS":
                    raise GateAttestationError(
                        f"GCP stage {st_name!r} must have status='PASS' to record (got {st_status!r})"
                    )
                normalized_stages[st_name] = {
                    "status": "PASS",
                    "cleanup_verified": True,
                    "recorded_at": now,
                    "details": dict(st_dict.get("details") or {}),
                }
        else:
            for st_name in stages:
                if st_name not in GCP_STAGE_ORDER:
                    raise GateAttestationError(f"Unknown GCP stage: {st_name!r}")
                normalized_stages[st_name] = {
                    "status": "PASS",
                    "cleanup_verified": True,
                    "recorded_at": now,
                    "details": {},
                }
        if not normalized_stages:
            raise GateAttestationError("gcp_arm64_heavy requires at least one completed stage")
    else:
        if status != "PASS":
            raise GateAttestationError(f"Gate {gate!r} only accepts status='PASS' (got {status!r})")

    with _receipts_lock(rdir):
        key = _load_or_create_hmac_key(rdir, create=True)
        assert key is not None

        existing_doc, err = _load_and_verify_receipt(rdir, key, commit_sha, tree_oid)
        if err is not None:
            raise ReceiptIntegrityError(err)

        if existing_doc is None:
            doc: dict[str, Any] = {
                "schema_version": SCHEMA_VERSION,
                "repo": "mangaalpha.koplugin",
                "commit_sha": commit_sha,
                "tree_oid": tree_oid,
                "updated_at": now,
                "gates": {},
            }
        else:
            doc = existing_doc

        if gate == "gcp_arm64_heavy":
            merged_stages: dict[str, dict[str, Any]] = {}
            prev_entry = doc["gates"].get("gcp_arm64_heavy")
            if isinstance(prev_entry, dict) and prev_entry.get("cleanup_verified") is True:
                prev_stages = prev_entry.get("stages")
                if isinstance(prev_stages, dict):
                    for k, v in prev_stages.items():
                        if (
                            k in GCP_STAGE_ORDER
                            and isinstance(v, dict)
                            and v.get("status") == "PASS"
                            and v.get("cleanup_verified") is True
                        ):
                            merged_stages[k] = dict(v)
            merged_stages.update(normalized_stages)
            all_done = all(
                s in merged_stages and merged_stages[s].get("status") == "PASS"
                for s in GCP_STAGE_ORDER
            )
            effective_status = "PASS" if all_done else "PARTIAL"
            entry: dict[str, Any] = {
                "schema_version": SCHEMA_VERSION,
                "gate": gate,
                "status": effective_status,
                "runner": runner,
                "commit_sha": commit_sha,
                "tree_oid": tree_oid,
                "recorded_at": now,
                "cleanup_verified": True,
                "stages": {s: merged_stages[s] for s in GCP_STAGE_ORDER if s in merged_stages},
                "details": entry_details,
            }
        else:
            entry = {
                "schema_version": SCHEMA_VERSION,
                "gate": gate,
                "status": status,
                "runner": runner,
                "commit_sha": commit_sha,
                "tree_oid": tree_oid,
                "recorded_at": now,
                "details": entry_details,
            }

        doc["gates"][gate] = _sign_gate_entry(key, entry)
        doc["updated_at"] = now
        signed_doc = _sign_receipt_envelope(key, doc)

        target = _receipt_path(rdir, commit_sha)
        _atomic_write_bytes(
            target,
            (json.dumps(signed_doc, indent=2, sort_keys=True, ensure_ascii=False) + "\n").encode("utf-8"),
            mode=0o600,
        )
        return signed_doc


def promote_visual_audit_receipt(
    repo: str | Path,
    audit_report_path: str | Path,
    *,
    receipts_dir: str | Path | None = None,
    head_ref: str = "HEAD",
    visual_manifest_path: str | Path | None = None,
) -> dict[str, Any]:
    """Verify two-tier 7-dim visual audit report and atomically promote PARTIAL -> PASS."""
    repo_path = Path(repo).resolve()
    commit_sha = git_commit_sha(repo_path, head_ref)
    tree_oid = git_tree_oid(repo_path, commit_sha)
    rdir = resolve_receipts_dir(receipts_dir)

    with _receipts_lock(rdir):
        key = _load_or_create_hmac_key(rdir, create=False)
        if key is None:
            raise ReceiptIntegrityError(f"HMAC key not found in {rdir}")

        doc, err = _load_and_verify_receipt(rdir, key, commit_sha, tree_oid)
        if err is not None:
            raise ReceiptIntegrityError(err)
        if doc is None:
            raise ReceiptIntegrityError(
                f"No receipt found for commit {commit_sha}; run verify-koplugin-real-e2e.sh first"
            )

        entry = doc["gates"].get("eink_3platform_real_visual")
        if not isinstance(entry, dict):
            raise ReceiptIntegrityError(
                f"No eink_3platform_real_visual receipt entry found for commit {commit_sha}"
            )
        if entry.get("status") not in ("PARTIAL", "PASS"):
            raise ReceiptIntegrityError(
                f"Unexpected eink_3platform_real_visual status: {entry.get('status')!r}"
            )

        details = entry.get("details")
        if not isinstance(details, dict):
            raise VisualAuditError("Receipt entry missing details/visual manifest binding")
        expected_manifest_sha = details.get("visual_manifest_sha256")
        required_shots = details.get("required_screenshots")
        if (
            not isinstance(expected_manifest_sha, str)
            or not SHA64_RE.match(expected_manifest_sha.lower())
            or not isinstance(required_shots, dict)
            or not required_shots
        ):
            raise VisualAuditError("Receipt is not bound to a valid visual_manifest.json")

        check_manifest = visual_manifest_path or details.get("visual_manifest_path")
        if check_manifest is not None:
            mp = Path(check_manifest)
            if visual_manifest_path is not None or mp.is_file():
                actual_sha, actual_shots = parse_visual_manifest(mp)
                if not hmac.compare_digest(actual_sha, expected_manifest_sha.lower()):
                    raise VisualAuditError(
                        "visual_manifest.json SHA-256 differs from the manifest bound in the PARTIAL receipt"
                    )
                if actual_shots != required_shots:
                    raise VisualAuditError(
                        "visual_manifest.json screenshot map differs from the bound PARTIAL receipt"
                    )

        report_sha = validate_visual_audit_report(audit_report_path, required_shots)
        now = utc_now_iso()

        updated_entry = dict(entry)
        updated_entry["status"] = "PASS"
        updated_entry["visual_audit_report_sha256"] = report_sha
        updated_entry["visual_audit_signed_at"] = now
        updated_entry["visual_audit_report_name"] = Path(audit_report_path).name

        doc["gates"]["eink_3platform_real_visual"] = _sign_gate_entry(key, updated_entry)
        doc["updated_at"] = now
        signed_doc = _sign_receipt_envelope(key, doc)

        target = _receipt_path(rdir, commit_sha)
        _atomic_write_bytes(
            target,
            (json.dumps(signed_doc, indent=2, sort_keys=True, ensure_ascii=False) + "\n").encode("utf-8"),
            mode=0o600,
        )
        return signed_doc


def _is_standard_gate_passed(gate: str, entry: dict[str, Any] | None) -> tuple[bool, str]:
    if not isinstance(entry, dict):
        return False, "no receipt entry"
    st = entry.get("status")
    if gate == "eink_3platform_real_visual":
        if st == "PARTIAL":
            return False, "PARTIAL receipt not yet promoted via two-tier 7-dim visual audit"
        if st != "PASS":
            return False, f"status={st!r} (expected PASS)"
        rsha = entry.get("visual_audit_report_sha256")
        signed_at = entry.get("visual_audit_signed_at")
        if not isinstance(rsha, str) or not SHA64_RE.match(rsha) or not signed_at:
            return False, "PASS entry missing visual_audit_report_sha256 / visual_audit_signed_at"
        return True, "PASS (visual audit promoted)"
    if st == "PASS":
        return True, "PASS"
    return False, f"status={st!r} (expected PASS)"


def _is_gcp_stage_passed(entry: dict[str, Any] | None, stage: str) -> tuple[bool, str]:
    if not isinstance(entry, dict):
        return False, "no gcp_arm64_heavy entry"
    if entry.get("cleanup_verified") is not True:
        return False, "cleanup_verified is not true"
    stages = entry.get("stages")
    if not isinstance(stages, dict) or stage not in stages:
        return False, f"stage {stage!r} not recorded"
    st = stages[stage]
    if not isinstance(st, dict):
        return False, f"stage {stage!r} malformed"
    if st.get("status") != "PASS":
        return False, f"stage {stage!r} status={st.get('status')!r}"
    if st.get("cleanup_verified") is not True:
        return False, f"stage {stage!r} cleanup_verified is not true"
    return True, "PASS"


def verify_receipts(
    repo: str | Path,
    required_gates: list[str],
    required_gcp_stages: list[str],
    *,
    receipts_dir: str | Path | None = None,
    head_ref: str = "HEAD",
    max_ancestor_depth: int = MAX_ANCESTOR_DEPTH,
) -> dict[str, Any]:
    """Verify Schema v2 HMAC receipts with exact-HEAD lock & anti-shadowing ancestor inheritance."""
    repo_path = Path(repo).resolve()
    head_sha = git_commit_sha(repo_path, head_ref)
    head_tree = git_tree_oid(repo_path, head_sha)
    rdir = resolve_receipts_dir(receipts_dir)

    errors: list[str] = []
    gate_results: dict[str, dict[str, Any]] = {}

    try:
        key = _load_or_create_hmac_key(rdir, create=False) if rdir.is_dir() else None
    except ReceiptIntegrityError as exc:
        key = None
        errors.append(str(exc))

    if key is None:
        if not errors:
            errors.append(f"No HMAC key / receipts found in {rdir}")
        missing_gcp_no_key: list[str] = []
        for gate in required_gates:
            if gate == "gcp_arm64_heavy":
                eff_stages = [
                    s for s in GCP_STAGE_ORDER
                    if s in set(required_gcp_stages)
                ] if required_gcp_stages else list(GCP_STAGE_ORDER)
                missing_gcp_no_key = list(eff_stages)
                gate_results[gate] = {
                    "covered": False,
                    "source": "missing",
                    "source_commit": None,
                    "status": "MISSING",
                    "stages": {
                        s: {"covered": False, "source": "missing", "source_commit": None, "reason": errors[0]}
                        for s in eff_stages
                    },
                    "missing_stages": eff_stages,
                    "reason": errors[0],
                }
            else:
                gate_results[gate] = {
                    "covered": False,
                    "source": "missing",
                    "source_commit": None,
                    "status": "MISSING",
                    "reason": errors[0],
                }
        return {
            "ok": False,
            "receipts_dir": str(rdir),
            "head_sha": head_sha,
            "tree_oid": head_tree,
            "gates": gate_results,
            "missing_gates": [g for g in GATE_ORDER if g in set(required_gates)],
            "missing_gcp_stages": missing_gcp_no_key,
            "errors": errors,
        }

    head_doc, head_err = _load_and_verify_receipt(rdir, key, head_sha, head_tree)
    if head_err is not None:
        errors.append(f"HEAD receipt integrity error: {head_err}")

    ancestors_cache: list[str] | None = None
    anc_delta_cache: dict[str, set[str]] = {}
    anc_doc_cache: dict[str, tuple[dict[str, Any] | None, str | None]] = {}

    def get_ancestors() -> list[str]:
        nonlocal ancestors_cache
        if ancestors_cache is None:
            ancestors_cache = git_ancestors(repo_path, head_sha, max_depth=max_ancestor_depth)
        return ancestors_cache

    def get_anc_delta(anc_sha: str) -> set[str]:
        if anc_sha not in anc_delta_cache:
            anc_delta_cache[anc_sha] = git_changed_files_range_strict(repo_path, anc_sha, head_sha)
        return anc_delta_cache[anc_sha]

    def get_anc_doc(anc_sha: str) -> tuple[dict[str, Any] | None, str | None]:
        if anc_sha not in anc_doc_cache:
            anc_tree = git_tree_oid(repo_path, anc_sha)
            anc_doc_cache[anc_sha] = _load_and_verify_receipt(rdir, key, anc_sha, anc_tree)
        return anc_doc_cache[anc_sha]

    missing_gates: list[str] = []

    for gate in required_gates:
        if head_err is not None:
            entry_res: dict[str, Any] = {
                "covered": False,
                "source": "invalid",
                "source_commit": head_sha,
                "status": "INVALID",
                "reason": head_err,
            }
            if gate == "gcp_arm64_heavy":
                eff_stages = list(required_gcp_stages) if required_gcp_stages else list(GCP_STAGE_ORDER)
                entry_res["stages"] = {
                    s: {"covered": False, "source": "invalid", "source_commit": head_sha, "status": "INVALID", "reason": head_err}
                    for s in eff_stages
                }
                entry_res["missing_stages"] = eff_stages
            gate_results[gate] = entry_res
            missing_gates.append(gate)
            continue

        head_entry = head_doc["gates"].get(gate) if head_doc is not None else None

        if gate in NON_INHERITABLE_GATES:
            passed, reason = _is_standard_gate_passed(gate, head_entry)
            if passed:
                gate_results[gate] = {
                    "covered": True,
                    "source": "head",
                    "source_commit": head_sha,
                    "status": "PASS",
                    "reason": "exact HEAD receipt verified",
                }
            else:
                gate_results[gate] = {
                    "covered": False,
                    "source": "missing",
                    "source_commit": None,
                    "status": "MISSING",
                    "reason": f"exact HEAD receipt required (never inherited): {reason}",
                }
                missing_gates.append(gate)
            continue

        if gate in ("lua_ffi_fuzz_soak", "eink_3platform_real_visual"):
            passed, head_reason = _is_standard_gate_passed(gate, head_entry)
            if passed:
                gate_results[gate] = {
                    "covered": True,
                    "source": "head",
                    "source_commit": head_sha,
                    "status": "PASS",
                    "reason": f"HEAD receipt verified ({head_reason})",
                }
                continue

            # Attempt anti-shadowing ancestor inheritance (up to MAX_ANCESTOR_DEPTH commits).
            inherited_from: str | None = None
            shadow_note: str | None = None
            patterns = GATE_PATH_RULES[gate]
            for anc_sha in get_ancestors():
                delta = get_anc_delta(anc_sha)
                touched = sorted(f for f in delta if match_any_pattern(f, patterns))
                if touched:
                    shadow_note = (
                        f"controlled path(s) modified since ancestor {anc_sha[:12]}: "
                        + ", ".join(touched[:5])
                    )
                    continue
                anc_doc, anc_err = get_anc_doc(anc_sha)
                if anc_err is not None or anc_doc is None:
                    continue
                anc_entry = anc_doc["gates"].get(gate)
                anc_ok, _ = _is_standard_gate_passed(gate, anc_entry)
                if anc_ok:
                    inherited_from = anc_sha
                    break

            if inherited_from is not None:
                gate_results[gate] = {
                    "covered": True,
                    "source": "ancestor",
                    "source_commit": inherited_from,
                    "status": "PASS",
                    "reason": f"inherited from ancestor {inherited_from[:12]} (0 controlled path changes)",
                }
            else:
                st_label = "PARTIAL" if isinstance(head_entry, dict) and head_entry.get("status") == "PARTIAL" else "MISSING"
                detail_msg = head_reason
                if shadow_note:
                    detail_msg = f"{head_reason}; {shadow_note}"
                gate_results[gate] = {
                    "covered": False,
                    "source": "head" if st_label == "PARTIAL" else "missing",
                    "source_commit": head_sha if st_label == "PARTIAL" else None,
                    "status": st_label,
                    "reason": detail_msg,
                }
                missing_gates.append(gate)
            continue

        if gate == "gcp_arm64_heavy":
            eff_stages = list(required_gcp_stages) if required_gcp_stages else list(GCP_STAGE_ORDER)
            stage_results: dict[str, dict[str, Any]] = {}
            missing_stages: list[str] = []
            sources_used: set[str] = set()

            for stage in eff_stages:
                st_ok, st_reason = _is_gcp_stage_passed(head_entry, stage)
                if st_ok:
                    stage_results[stage] = {
                        "covered": True,
                        "source": "head",
                        "source_commit": head_sha,
                        "status": "PASS",
                        "reason": "HEAD stage verified (cleanup_verified=true)",
                    }
                    sources_used.add("head")
                    continue

                inherited_anc: str | None = None
                st_shadow_note: str | None = None
                st_patterns = KO_GCP_STAGE_PATH_RULES[stage]
                for anc_sha in get_ancestors():
                    delta = get_anc_delta(anc_sha)
                    touched = sorted(f for f in delta if match_any_pattern(f, st_patterns))
                    if touched:
                        st_shadow_note = (
                            f"controlled path(s) modified since ancestor {anc_sha[:12]}: "
                            + ", ".join(touched[:5])
                        )
                        continue
                    anc_doc, anc_err = get_anc_doc(anc_sha)
                    if anc_err is not None or anc_doc is None:
                        continue
                    anc_entry = anc_doc["gates"].get("gcp_arm64_heavy")
                    anc_st_ok, _ = _is_gcp_stage_passed(anc_entry, stage)
                    if anc_st_ok:
                        inherited_anc = anc_sha
                        break

                if inherited_anc is not None:
                    stage_results[stage] = {
                        "covered": True,
                        "source": "ancestor",
                        "source_commit": inherited_anc,
                        "status": "PASS",
                        "reason": f"inherited from ancestor {inherited_anc[:12]} (0 controlled path changes)",
                    }
                    sources_used.add("ancestor")
                else:
                    msg = st_reason if not st_shadow_note else f"{st_reason}; {st_shadow_note}"
                    stage_results[stage] = {
                        "covered": False,
                        "source": "missing",
                        "source_commit": None,
                        "status": "MISSING",
                        "reason": msg,
                    }
                    missing_stages.append(stage)

            if not missing_stages:
                if sources_used == {"head"}:
                    src_summary = "head"
                    src_commit: str | None = head_sha
                elif sources_used == {"ancestor"}:
                    src_summary = "ancestor"
                    src_commit = next(iter(stage_results.values()))["source_commit"]
                else:
                    src_summary = "mixed"
                    src_commit = head_sha
                gate_results[gate] = {
                    "covered": True,
                    "source": src_summary,
                    "source_commit": src_commit,
                    "status": "PASS",
                    "stages": stage_results,
                    "missing_stages": [],
                    "reason": f"all {len(eff_stages)} required GCP stage(s) verified",
                }
            else:
                any_covered = len(missing_stages) < len(eff_stages)
                gate_results[gate] = {
                    "covered": False,
                    "source": "partial" if any_covered else "missing",
                    "source_commit": head_sha if any_covered else None,
                    "status": "PARTIAL" if any_covered else "MISSING",
                    "stages": stage_results,
                    "missing_stages": missing_stages,
                    "reason": "missing GCP stage(s): " + ", ".join(missing_stages),
                }
                missing_gates.append(gate)

    ordered_missing_gates = [g for g in GATE_ORDER if g in set(missing_gates)]
    gcp_entry = gate_results.get("gcp_arm64_heavy")
    raw_missing_gcp = gcp_entry.get("missing_stages", []) if isinstance(gcp_entry, dict) else []
    ordered_missing_gcp = [s for s in GCP_STAGE_ORDER if s in set(raw_missing_gcp)]
    ok = (len(ordered_missing_gates) == 0) and (len(errors) == 0)
    return {
        "ok": ok,
        "receipts_dir": str(rdir),
        "head_sha": head_sha,
        "tree_oid": head_tree,
        "gates": gate_results,
        "missing_gates": ordered_missing_gates,
        "missing_gcp_stages": ordered_missing_gcp,
        "errors": errors,
    }
