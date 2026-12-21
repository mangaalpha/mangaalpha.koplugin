#!/usr/bin/env python3
"""Public-repo privacy & secret scanner for mangaalpha.koplugin."""

from __future__ import annotations

import argparse
import os
from pathlib import Path
import re
import subprocess
import sys

EXEMPT_USERS = frozenset({
    "runner", "user", "ubuntu", "example", "alice", "bob", "test",
    "nobody", "vscode", "codespace", "demo", "username", "yourname",
})
DOC_IPS = frozenset({
    "192.168.0.1", "192.168.1.1", "192.168.1.10", "192.168.1.100",
    "10.0.0.1", "172.16.0.1", "172.17.0.1", "10.0.2.2",
})

HOST_PATH_RE = re.compile(r"(?:/home/|/Users/)([A-Za-z0-9._-]+)/")
LAN_IP_PORT_RE = re.compile(
    r"\b((?:192\.168\.\d{1,3}\.\d{1,3}|10\.\d{1,3}\.\d{1,3}\.\d{1,3}|172\.(?:1[6-9]|2\d|3[01])\.\d{1,3}\.\d{1,3}))(?::(\d{2,5}))\b"
)
LIVE_TOKEN_RE = re.compile(
    r"\b(?:ghp_[A-Za-z0-9]{20,}|gho_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|fk115_[A-Za-z0-9_-]{16,})\b"
)
PEM_KEY_RE = re.compile(r"-----BEGIN (?:RSA |EC |OPENSSH |DSA )?PRIVATE KEY-----")
ALLOW_FIXTURE_MARKER = "privacy-scan: allow-test-fixture"


def load_denylist() -> list[tuple[str, re.Pattern[str]]]:
    ko_env = os.environ.get("KO_PRIVACY_DENYLIST", "").strip()
    ma_env = os.environ.get("MA_PRIVACY_DENYLIST_FILE", "").strip()
    if ko_env:
        candidates = [Path(ko_env).expanduser()]
    elif ma_env:
        candidates = [Path(ma_env).expanduser()]
    else:
        candidates = [
            Path.home() / ".local" / "share" / "fake-komga-115" / "private" / "privacy-denylist.txt",
            Path.home() / ".local" / "share" / "mangaalpha" / "privacy-denylist.txt",
        ]
    rules: list[tuple[str, re.Pattern[str]]] = []
    seen: set[Path] = set()
    for path in candidates:
        if not path.is_file():
            continue
        resolved = path.resolve()
        if resolved in seen:
            continue
        seen.add(resolved)
        for raw in path.read_text(encoding="utf-8", errors="replace").splitlines():
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            if line.startswith("re:"):
                rules.append((f"denylist:{line}", re.compile(line[3:], re.IGNORECASE)))
            else:
                rules.append(("denylist:literal", re.compile(re.escape(line), re.IGNORECASE)))
    return rules


def scan_line(text: str, *, is_test_file: bool, denylist: list[tuple[str, re.Pattern[str]]]) -> list[str]:
    hits: list[str] = []
    allow_fixture = is_test_file and (ALLOW_FIXTURE_MARKER in text)
    for m in HOST_PATH_RE.finditer(text):
        if m.group(1).lower() not in EXEMPT_USERS:
            hits.append(f"non-generic host home path: /home|Users/{m.group(1)}/")
    for m in LAN_IP_PORT_RE.finditer(text):
        ip = m.group(1)
        if ip not in DOC_IPS and not allow_fixture:
            hits.append(f"private LAN endpoint: {ip}:{m.group(2)}")
    if not allow_fixture and LIVE_TOKEN_RE.search(text):
        hits.append("possible live API/VCS token")
    if not allow_fixture and PEM_KEY_RE.search(text):
        hits.append("PEM private key header")
    for label, pat in denylist:
        if pat.search(text):
            hits.append(f"matched {label}")
    return hits


def scan_tracked_tree(repo: Path, denylist: list[tuple[str, re.Pattern[str]]]) -> list[str]:
    findings: list[str] = []
    res = subprocess.run(["git", "-C", str(repo), "ls-files"], capture_output=True, text=True, check=True)
    for rel in res.stdout.splitlines():
        if not rel:
            continue
        p = repo / rel
        if not p.is_file():
            continue
        raw = p.read_bytes()
        if b"\x00" in raw[:8192]:
            continue
        is_test = rel.startswith("spec/") or rel.endswith("_spec.lua")
        for lineno, line in enumerate(raw.decode("utf-8", errors="replace").splitlines(), start=1):
            for hit in scan_line(line, is_test_file=is_test, denylist=denylist):
                findings.append(f"tree:{rel}:{lineno}: {hit}")
    return findings


def scan_git_history(repo: Path, denylist: list[tuple[str, re.Pattern[str]]]) -> list[str]:
    findings: list[str] = []
    check_head = subprocess.run(["git", "-C", str(repo), "rev-parse", "--verify", "HEAD"], capture_output=True)
    if check_head.returncode != 0:
        return findings
    proc = subprocess.run(
        ["git", "-C", str(repo), "log", "--all", "-p", "--no-color", "--format=COMMIT:%H %an <%ae> %s"],
        capture_output=True,
        text=True,
        errors="replace",
        check=True,
    )
    cur_commit = ""
    cur_file = ""
    for line in proc.stdout.splitlines():
        if line.startswith("COMMIT:"):
            cur_commit = line[7:].split(" ", 1)[0][:12]
            for hit in scan_line(line[7:], is_test_file=False, denylist=denylist):
                findings.append(f"commit:{cur_commit}:meta: {hit}")
            continue
        if line.startswith("+++ b/"):
            cur_file = line[6:]
            continue
        if line.startswith("+") and not line.startswith("+++"):
            is_test = cur_file.startswith("spec/") or cur_file.endswith("_spec.lua")
            for hit in scan_line(line[1:], is_test_file=is_test, denylist=denylist):
                findings.append(f"commit:{cur_commit}:{cur_file}: {hit}")
    return findings


def main() -> int:
    parser = argparse.ArgumentParser(description="Scan repo tree and history for privacy/secret leaks")
    parser.add_argument("--repo", default=".", help="Repository path")
    parser.add_argument("--tree-only", action="store_true", help="Scan tracked working tree only")
    args = parser.parse_args()

    repo = Path(args.repo).resolve()
    denylist = load_denylist()
    findings = scan_tracked_tree(repo, denylist)
    if not args.tree_only:
        findings.extend(scan_git_history(repo, denylist))
    if findings:
        print(f"[PRIVACY-SCAN FAILED] {len(findings)} finding(s):", file=sys.stderr)
        for item in findings[:50]:
            print(f"  - {item}", file=sys.stderr)
        return 1
    print("privacy-scan: OK (0 findings)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
