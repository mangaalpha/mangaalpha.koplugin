#!/usr/bin/env python3
"""Deterministic contract, file-size, anchor-GC, blind-spot, and test-discipline gate.

Pure Python 3.10+ stdlib. Runs in scripts/verify-fast-ci.sh, scripts/git-hooks/pre-push,
and .github/workflows/ci.yml.

Enforces four deterministic checks:
  1. Single-file line caps:
     - Production .lua files (root *.lua, net/**, ui/**, reader/**, etc.): <= 1,800 lines
       (non-blocking [capacity-90pct] soft warning above 90% = 1,620 lines).
     - Test spec/**/*.lua files: <= 2,000 lines
       (non-blocking [capacity-90pct] soft warning above 90% = 1,800 lines).
  2. INVARIANTS bidirectional ref-count GC & anti-bloat:
     - Every `-- INVARIANT(§X.Y)` in production .lua must resolve to an active `### X.Y`
       in docs/INVARIANTS.md (or docs/invariants/*.md) and never to docs/INVARIANTS_RETIRED.md.
     - Every active `### X.Y` must have ref_count >= 1 across production .lua (zero zombies).
     - Active/retired IDs must be disjoint; no duplicate `### X.Y`.
     - Single-file mode docs/INVARIANTS.md <= 8,000 B; sharded mode docs/INVARIANTS.md <= 24,000 B
       and each docs/invariants/*.md <= 40,960 B ([doc-size]); non-blocking [capacity-90pct] above 90%.
     - Per-section UTF-8 <= 8,500 B (soft warning > 90%); per-bullet (`^\\s*-\\s+`) UTF-8 <= 1,350 B.
     - No version numbers (v0.1.0) or temporary wave/review codenames (Wave-*, Rev*, Pro-*, WP*)
       in `##` / `###` headings.
  3. >= 300-line production .lua zero blind-spot:
     - Every production .lua file with >= 300 lines must have >= 1 valid `-- INVARIANT(§X.Y)`
       anchor OR a valid `"pass"` seal JSON under docs/invariants/seals/*.json.
  4. Test anti-regression discipline:
     - Forbid version-numbered test filenames under spec/ or scripts/ (e.g. v010_*, v020-*).
     - Forbid hardcoding current `_meta.lua` version literal in spec/**/*.lua.
     - Forbid >= 300-char multi-line source-regex assertions in spec/**/*.lua.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import sys
from typing import Any

DEFAULT_MAX_PROD_LINES = 1800
DEFAULT_MAX_SPEC_LINES = 2000
DEFAULT_BLIND_SPOT_MIN_LINES = 300
DEFAULT_BULLET_MAX_BYTES = 1350
DEFAULT_SECTION_MAX_BYTES = 8500
DEFAULT_SINGLE_INVARIANTS_MAX_BYTES = 8000
DEFAULT_MASTER_INVARIANTS_MAX_BYTES = 24000
DEFAULT_SHARD_MAX_BYTES = 40960
DEFAULT_CAPACITY_WARN_RATIO = 0.9
DEFAULT_LONG_REGEX_MIN_CHARS = 300

_SKIP_DIRS = frozenset({
    ".git",
    ".github",
    ".agents",
    "dist",
    "vendor",
    "node_modules",
    "__pycache__",
    ".venv",
    "venv",
    "build",
    "target",
})

_NON_PROD_TOP_DIRS = frozenset({
    "spec",
    "scripts",
    "docs",
    "fixtures",
})

_LUA_TEST_EXACT_NAMES = frozenset({"spec.lua", "test.lua"})
_LUA_TEST_SUFFIXES = (
    "_spec.lua",
    ".spec.lua",
    "-spec.lua",
    "_test.lua",
    ".test.lua",
    "-test.lua",
)

_FENCE_OPEN_RE = re.compile(r"^[ \t]*(`{3,}|~{3,})")
_BULLET_START_RE = re.compile(r"^[ \t]*-\s+")
_BLOCK_BREAK_RE = re.compile(r"^[ \t]*(?:\d+[.)]\s+|\||>\s?|[-*_]{3,}[ \t]*$)")
_HEADING_RE = re.compile(r"^(#{2,3})\s+(.+?)\s*$")
_SEC_ID_RE = re.compile(r"^(\d+\.\d+)\b")
_HEADING_FORBIDDEN_VER_RE = re.compile(r"\bv\d+\.\d+(?:\.\d+)?\b", re.IGNORECASE)
_HEADING_FORBIDDEN_CODE_RE = re.compile(r"\b(?:Wave|Rev|Pro|WP)[-_ ]?[A-Za-z0-9]+\b", re.IGNORECASE)
_RETIRED_ROW_RE = re.compile(r"^\|\s*`?§?(\d+\.\d+)`?\s*\|")

_INVARIANT_CALL_RE = re.compile(r"\bINVARIANT\s*\(([^)]*)\)")
_SEC_TOKEN_RE = re.compile(r"§(\d+\.\d+)")

_META_VERSION_RE = re.compile(r"""(?<![A-Za-z0-9_])version\s*=\s*["']([^"']+)["']""")
_VERSION_TEST_FILE_RE = re.compile(r"^v\d+(?:[._-]?\d+)*[_.-].*(?:spec|test)", re.IGNORECASE)
_VERSION_SPEC_FILE_RE = re.compile(r"^v\d+(?:[._-]?\d+)*[_.-]", re.IGNORECASE)
_PATTERN_CALL_RE = re.compile(r"(?P<prefix>:|\bstring\.)(?P<fn>match|find|gmatch)\s*\(")
_LOCAL_STR_ASSIGN_RE = re.compile(r"\blocal\s+([A-Za-z_][A-Za-z0-9_]*)\s*=\s*")


def _is_lua_test_basename(name: str) -> bool:
    low = name.lower()
    return low in _LUA_TEST_EXACT_NAMES or low.endswith(_LUA_TEST_SUFFIXES)


def _sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def _match_lua_long_bracket(text: str, idx: int) -> tuple[int, int] | None:
    n = len(text)
    if idx >= n or text[idx] != "[":
        return None
    j = idx + 1
    while j < n and text[j] == "=":
        j += 1
    if j < n and text[j] == "[":
        return (j - idx - 1), j + 1
    return None


def _lex_lua_split_comments_and_code(text: str) -> tuple[list[tuple[int, str]], str]:
    """Return (list of (start_line, comment_text), code_without_comments_preserving_newlines)."""
    n = len(text)
    i = 0
    line = 1
    comments: list[tuple[int, str]] = []
    code_chars: list[str] = []

    while i < n:
        ch = text[i]
        # Short string literal
        if ch in ('"', "'"):
            quote = ch
            code_chars.append(ch)
            i += 1
            while i < n:
                c = text[i]
                code_chars.append(c)
                if c == "\n":
                    line += 1
                i += 1
                if c == "\\" and i < n:
                    nxt = text[i]
                    code_chars.append(nxt)
                    if nxt == "\n":
                        line += 1
                    i += 1
                elif c == quote:
                    break
            continue

        # Long bracket string literal
        if ch == "[":
            lb = _match_lua_long_bracket(text, i)
            if lb is not None:
                eq_cnt, content_start = lb
                close_tok = "]" + ("=" * eq_cnt) + "]"
                end_pos = text.find(close_tok, content_start)
                end_after = n if end_pos < 0 else end_pos + len(close_tok)
                seg = text[i:end_after]
                code_chars.append(seg)
                line += seg.count("\n")
                i = end_after
                continue

        # Comment (`--` or `--[=[...]=]`)
        if ch == "-" and i + 1 < n and text[i + 1] == "-":
            start_line = line
            lb = _match_lua_long_bracket(text, i + 2)
            if lb is not None:
                eq_cnt, content_start = lb
                close_tok = "]" + ("=" * eq_cnt) + "]"
                end_pos = text.find(close_tok, content_start)
                end_after = n if end_pos < 0 else end_pos + len(close_tok)
                seg = text[i:end_after]
                comments.append((start_line, seg))
                nl_cnt = seg.count("\n")
                line += nl_cnt
                code_chars.append("\n" * nl_cnt if nl_cnt else " ")
                i = end_after
                continue
            nl = text.find("\n", i + 2)
            end_pos = n if nl < 0 else nl
            seg = text[i:end_pos]
            comments.append((start_line, seg))
            code_chars.append(" ")
            i = end_pos
            continue

        code_chars.append(ch)
        if ch == "\n":
            line += 1
        i += 1

    return comments, "".join(code_chars)


def _collect_lua_files(repo: Path) -> tuple[list[Path], list[Path]]:
    prod: list[Path] = []
    specs: list[Path] = []

    for root, dirnames, filenames in os.walk(repo):
        root_path = Path(root)
        rel_root = root_path.relative_to(repo)
        is_top = rel_root == Path(".")
        kept: list[str] = []
        for d in sorted(dirnames):
            if d in _SKIP_DIRS or d.startswith("."):
                continue
            if is_top and d in _NON_PROD_TOP_DIRS:
                continue
            kept.append(d)
        dirnames[:] = kept

        for fname in sorted(filenames):
            if not fname.lower().endswith(".lua"):
                continue
            fpath = root_path / fname
            if fpath.is_symlink() or not fpath.is_file():
                continue
            if _is_lua_test_basename(fname):
                continue
            prod.append(fpath)

    spec_dir = repo / "spec"
    if spec_dir.is_dir():
        for root, dirnames, filenames in os.walk(spec_dir):
            dirnames[:] = [d for d in sorted(dirnames) if d not in _SKIP_DIRS and not d.startswith(".")]
            for fname in sorted(filenames):
                if not fname.lower().endswith(".lua"):
                    continue
                fpath = Path(root) / fname
                if not fpath.is_symlink() and fpath.is_file():
                    specs.append(fpath)

    prod.sort(key=lambda p: p.relative_to(repo).as_posix())
    specs.sort(key=lambda p: p.relative_to(repo).as_posix())
    return prod, specs


def _parse_invariants_docs(
    repo: Path,
    *,
    bullet_max_bytes: int,
    section_max_bytes: int,
    single_invariants_max_bytes: int = DEFAULT_SINGLE_INVARIANTS_MAX_BYTES,
    master_invariants_max_bytes: int = DEFAULT_MASTER_INVARIANTS_MAX_BYTES,
    shard_max_bytes: int = DEFAULT_SHARD_MAX_BYTES,
    capacity_warn_ratio: float = DEFAULT_CAPACITY_WARN_RATIO,
) -> tuple[dict[str, dict[str, Any]], set[str], list[str], list[str]]:
    errors: list[str] = []
    warnings: list[str] = []
    active_sections: dict[str, dict[str, Any]] = {}
    retired_ids: set[str] = set()

    doc_paths: list[Path] = []
    master = repo / "docs" / "INVARIANTS.md"
    if not master.is_file():
        errors.append("missing docs/INVARIANTS.md")
    else:
        doc_paths.append(master)

    shards_dir = repo / "docs" / "invariants"
    shard_paths: list[Path] = []
    if shards_dir.is_dir():
        for p in sorted(shards_dir.glob("*.md")):
            if p.is_file() and (not master.is_file() or p.resolve() != master.resolve()):
                shard_paths.append(p)
                doc_paths.append(p)
    is_sharded = len(shard_paths) > 0

    for md_path in doc_paths:
        rel = md_path.relative_to(repo).as_posix()
        raw_text = md_path.read_text(encoding="utf-8", errors="replace")
        doc_bytes = len(raw_text.encode("utf-8"))
        if md_path == master:
            doc_limit = master_invariants_max_bytes if is_sharded else single_invariants_max_bytes
        else:
            doc_limit = shard_max_bytes
        if doc_limit > 0:
            doc_warn_bytes = int(doc_limit * capacity_warn_ratio)
            if doc_bytes > doc_limit:
                errors.append(
                    f"[doc-size] {rel} is {doc_bytes} B > {doc_limit} B"
                )
            elif doc_bytes > doc_warn_bytes:
                warnings.append(
                    f"[capacity-90pct] {rel} is {doc_bytes} B > {doc_warn_bytes} B (90% of {doc_limit} B)"
                )

        lines = raw_text.splitlines()
        in_fence = False
        fence_char = ""
        fence_len = 0

        # Track bullets and sections simultaneously
        cur_bullet_start: int | None = None
        cur_bullet_lines: list[str] = []
        cur_sec_id: str | None = None
        cur_sec_start = 0
        cur_sec_lines: list[str] = []

        def _flush_bullet() -> None:
            nonlocal cur_bullet_start, cur_bullet_lines
            if cur_bullet_start is None:
                return
            byte_len = len("\n".join(cur_bullet_lines).encode("utf-8"))
            if byte_len > bullet_max_bytes:
                errors.append(
                    f"[bullet-size] {rel}:L{cur_bullet_start} bullet is {byte_len} B > {bullet_max_bytes} B"
                )
            cur_bullet_start = None
            cur_bullet_lines = []

        def _flush_section() -> None:
            nonlocal cur_sec_id, cur_sec_lines
            if cur_sec_id is None:
                return
            sec_bytes = len("\n".join(cur_sec_lines).encode("utf-8"))
            active_sections[cur_sec_id]["bytes"] = sec_bytes
            if section_max_bytes > 0:
                sec_warn_bytes = int(section_max_bytes * capacity_warn_ratio)
                if sec_bytes > section_max_bytes:
                    errors.append(
                        f"[section-size] {rel}:L{cur_sec_start} ### {cur_sec_id} is {sec_bytes} B > {section_max_bytes} B"
                    )
                elif sec_bytes > sec_warn_bytes:
                    warnings.append(
                        f"[capacity-90pct] {rel}:L{cur_sec_start} ### {cur_sec_id} "
                        f"is {sec_bytes} B > {sec_warn_bytes} B (90% of {section_max_bytes} B)"
                    )
            cur_sec_id = None
            cur_sec_lines = []

        for idx, line in enumerate(lines, start=1):
            if cur_sec_id is not None:
                # Section ends right before next ## or ### heading (outside fence)
                pass

            if in_fence:
                if cur_sec_id is not None:
                    cur_sec_lines.append(line)
                stripped = line.lstrip(" \t")
                if stripped.startswith(fence_char * fence_len) and stripped.strip(fence_char + " \t") == "":
                    in_fence = False
                    fence_char = ""
                    fence_len = 0
                continue

            m_fence = _FENCE_OPEN_RE.match(line)
            if m_fence is not None:
                _flush_bullet()
                if cur_sec_id is not None:
                    cur_sec_lines.append(line)
                in_fence = True
                fence_char = m_fence.group(1)[0]
                fence_len = len(m_fence.group(1))
                continue

            m_hdr = _HEADING_RE.match(line)
            if m_hdr is not None:
                _flush_bullet()
                _flush_section()
                hashes, title = m_hdr.group(1), m_hdr.group(2)
                if _HEADING_FORBIDDEN_VER_RE.search(title):
                    errors.append(
                        f"[heading-discipline] {rel}:L{idx} heading contains version number: {line.strip()!r}"
                    )
                if _HEADING_FORBIDDEN_CODE_RE.search(title):
                    errors.append(
                        f"[heading-discipline] {rel}:L{idx} heading contains wave/review codename: {line.strip()!r}"
                    )
                if hashes == "###":
                    m_sec = _SEC_ID_RE.match(title)
                    if m_sec is not None:
                        sec_id = m_sec.group(1)
                        if sec_id in active_sections:
                            prev = active_sections[sec_id]
                            errors.append(
                                f"[duplicate-section] ### {sec_id} duplicated in {rel}:L{idx} (first at {prev['file']}:L{prev['line']})"
                            )
                        else:
                            active_sections[sec_id] = {
                                "file": rel,
                                "line": idx,
                                "title": title,
                                "bytes": 0,
                                "refs": 0,
                            }
                            cur_sec_id = sec_id
                            cur_sec_start = idx
                            cur_sec_lines = [line]
                continue

            if cur_sec_id is not None:
                cur_sec_lines.append(line)

            if line.strip() == "" or line.startswith("#") or _BLOCK_BREAK_RE.match(line) is not None:
                _flush_bullet()
                continue

            if _BULLET_START_RE.match(line) is not None:
                _flush_bullet()
                cur_bullet_start = idx
                cur_bullet_lines = [line]
                continue

            if cur_bullet_start is not None:
                cur_bullet_lines.append(line)

        _flush_bullet()
        _flush_section()

    retired_doc = repo / "docs" / "INVARIANTS_RETIRED.md"
    if retired_doc.is_file():
        for idx, line in enumerate(retired_doc.read_text(encoding="utf-8", errors="replace").splitlines(), start=1):
            m_ret = _RETIRED_ROW_RE.match(line.strip())
            if m_ret is not None:
                sec_id = m_ret.group(1)
                retired_ids.add(sec_id)
                if sec_id in active_sections:
                    errors.append(
                        f"[retired-overlap] §{sec_id} appears in both docs/INVARIANTS_RETIRED.md:L{idx} and active {active_sections[sec_id]['file']}:L{active_sections[sec_id]['line']}"
                    )

    return active_sections, retired_ids, errors, warnings


def _load_valid_seals(repo: Path) -> set[str]:
    seals_dir = repo / "docs" / "invariants" / "seals"
    valid: set[str] = set()
    if not seals_dir.is_dir():
        return valid
    for p in sorted(seals_dir.glob("*.json")):
        if not p.is_file():
            continue
        try:
            data = json.loads(p.read_text(encoding="utf-8"))
        except (OSError, ValueError, json.JSONDecodeError):
            continue
        if not isinstance(data, dict):
            continue
        if str(data.get("status", "")).strip().lower() != "pass":
            continue
        rel_raw = str(data.get("file") or data.get("path") or "").strip().replace("\\", "/").lstrip("/")
        if not rel_raw:
            continue
        target = (repo / rel_raw).resolve()
        try:
            target.relative_to(repo.resolve())
        except ValueError:
            continue
        if not target.is_file():
            continue
        exp_sha = str(data.get("sha256") or "").strip().lower()
        if exp_sha and _sha256_file(target).lower() != exp_sha:
            continue
        valid.add(rel_raw)
    return valid


def _read_meta_version(repo: Path) -> str | None:
    meta_path = repo / "_meta.lua"
    if not meta_path.is_file():
        return None
    _, code = _lex_lua_split_comments_and_code(meta_path.read_text(encoding="utf-8", errors="replace"))
    m = _META_VERSION_RE.search(code)
    return m.group(1).strip() if m else None


def _parse_lua_string_at(code: str, idx: int) -> tuple[str, int, bool] | None:
    """Parse a Lua string literal starting at `idx`. Returns `(decoded, next_idx, is_multiline)`."""
    n = len(code)
    if idx >= n:
        return None
    ch = code[idx]
    if ch in ('"', "'"):
        quote = ch
        i = idx + 1
        out: list[str] = []
        while i < n:
            c = code[i]
            if c == "\\" and i + 1 < n:
                nxt = code[i + 1]
                if nxt == "n":
                    out.append("\n")
                elif nxt == "r":
                    out.append("\r")
                elif nxt == "t":
                    out.append("\t")
                else:
                    out.append(nxt)
                i += 2
                continue
            if c == quote:
                val = "".join(out)
                return val, i + 1, ("\n" in val)
            out.append(c)
            i += 1
        return None
    if ch == "[":
        lb = _match_lua_long_bracket(code, idx)
        if lb is None:
            return None
        eq_cnt, content_start = lb
        close_tok = "]" + ("=" * eq_cnt) + "]"
        end_pos = code.find(close_tok, content_start)
        if end_pos < 0:
            return None
        val = code[content_start:end_pos]
        return val, end_pos + len(close_tok), ("\n" in val)
    return None


def _eval_lua_string_expr(expr: str, bindings: dict[str, tuple[str, bool]]) -> tuple[str, bool] | None:
    """Evaluate a simple Lua string expression (literals, vars, and `..` concatenation)."""
    s = expr.strip()
    n = len(s)
    i = 0
    parts: list[str] = []
    multiline = "\n" in s

    while i < n:
        while i < n and s[i].isspace():
            i += 1
        if i >= n:
            break
        lit = _parse_lua_string_at(s, i)
        if lit is not None:
            val, i, is_ml = lit
            parts.append(val)
            multiline = multiline or is_ml
        else:
            m_id = re.match(r"[A-Za-z_][A-Za-z0-9_]*", s[i:])
            if m_id is None:
                return None
            name = m_id.group(0)
            i += len(name)
            if name not in bindings:
                return None
            val, is_ml = bindings[name]
            parts.append(val)
            multiline = multiline or is_ml

        while i < n and s[i].isspace():
            i += 1
        if i >= n:
            break
        if s[i : i + 2] == "..":
            i += 2
            continue
        return None

    return ("".join(parts), multiline) if parts else None


def _extract_call_args(code: str, open_paren_idx: int) -> tuple[list[str], int] | None:
    """Split top-level arguments of a Lua call starting right after `(`."""
    n = len(code)
    i = open_paren_idx
    depth = 1
    args: list[str] = []
    cur_start = i

    while i < n:
        ch = code[i]
        if ch in ('"', "'"):
            parsed = _parse_lua_string_at(code, i)
            if parsed is None:
                return None
            _, i, _ = parsed
            continue
        if ch == "[":
            lb = _match_lua_long_bracket(code, i)
            if lb is not None:
                parsed = _parse_lua_string_at(code, i)
                if parsed is None:
                    return None
                _, i, _ = parsed
                continue
        if ch in ("(", "{", "["):
            depth += 1
        elif ch in (")", "}", "]"):
            depth -= 1
            if depth == 0:
                args.append(code[cur_start:i])
                return args, i + 1
        elif ch == "," and depth == 1:
            args.append(code[cur_start:i])
            cur_start = i + 1
        i += 1
    return None


def _scan_spec_long_multiline_regex(rel: str, code: str, min_chars: int) -> list[str]:
    errors: list[str] = []
    # Collect simple local string bindings first
    bindings: dict[str, tuple[str, bool]] = {}
    for m in _LOCAL_STR_ASSIGN_RE.finditer(code):
        var_name = m.group(1)
        pos = m.end()
        lit = _parse_lua_string_at(code, pos)
        if lit is not None:
            val, next_i, is_ml = lit
            # Also collect chained `..` literals on same statement
            rest_end = code.find("\n", next_i)
            tail = code[pos : len(code) if rest_end < 0 else rest_end]
            if ".." in tail:
                ev = _eval_lua_string_expr(tail, bindings)
                if ev is not None:
                    bindings[var_name] = ev
                    continue
            bindings[var_name] = (val, is_ml)

    for m in _PATTERN_CALL_RE.finditer(code):
        parsed = _extract_call_args(code, m.end())
        if parsed is None:
            continue
        args, _ = parsed
        pat_idx = 0 if m.group("prefix") == ":" else 1
        if pat_idx >= len(args):
            continue
        pat_expr = args[pat_idx].strip()
        if not pat_expr:
            continue
        ev = _eval_lua_string_expr(pat_expr, bindings)
        if ev is None:
            continue
        pat_val, is_ml = ev
        if is_ml and len(pat_val) >= min_chars:
            line_no = code[: m.start()].count("\n") + 1
            errors.append(
                f"[test-discipline] {rel}:L{line_no} multi-line {m.group('fn')}() pattern length "
                f"{len(pat_val)} >= {min_chars} chars (use runtime behavioral assertions instead)"
            )
    return errors


def verify_repo(
    repo: Path,
    *,
    max_prod_lines: int = DEFAULT_MAX_PROD_LINES,
    max_spec_lines: int = DEFAULT_MAX_SPEC_LINES,
    blind_spot_min_lines: int = DEFAULT_BLIND_SPOT_MIN_LINES,
    bullet_max_bytes: int = DEFAULT_BULLET_MAX_BYTES,
    section_max_bytes: int = DEFAULT_SECTION_MAX_BYTES,
    single_invariants_max_bytes: int = DEFAULT_SINGLE_INVARIANTS_MAX_BYTES,
    master_invariants_max_bytes: int = DEFAULT_MASTER_INVARIANTS_MAX_BYTES,
    shard_max_bytes: int = DEFAULT_SHARD_MAX_BYTES,
    capacity_warn_ratio: float = DEFAULT_CAPACITY_WARN_RATIO,
    long_regex_min_chars: int = DEFAULT_LONG_REGEX_MIN_CHARS,
) -> dict[str, Any]:
    repo = repo.resolve()
    errors: list[str] = []
    warnings: list[str] = []

    prod_files, spec_files = _collect_lua_files(repo)

    # Check 1: Single-file line limits (+ non-blocking 90% capacity soft warnings)
    prod_line_counts: dict[str, int] = {}
    prod_warn_lines = int(max_prod_lines * capacity_warn_ratio) if max_prod_lines > 0 else 0
    for fpath in prod_files:
        rel = fpath.relative_to(repo).as_posix()
        text = fpath.read_text(encoding="utf-8", errors="replace")
        lc = len(text.splitlines())
        prod_line_counts[rel] = lc
        if max_prod_lines > 0:
            if lc > max_prod_lines:
                errors.append(f"[line-limit] production file {rel} has {lc} lines > {max_prod_lines}")
            elif lc > prod_warn_lines:
                warnings.append(
                    f"[capacity-90pct] production file {rel} has {lc} lines > {prod_warn_lines} (90% of {max_prod_lines})"
                )

    spec_warn_lines = int(max_spec_lines * capacity_warn_ratio) if max_spec_lines > 0 else 0
    for fpath in spec_files:
        rel = fpath.relative_to(repo).as_posix()
        text = fpath.read_text(encoding="utf-8", errors="replace")
        lc = len(text.splitlines())
        if max_spec_lines > 0:
            if lc > max_spec_lines:
                errors.append(f"[line-limit] spec file {rel} has {lc} lines > {max_spec_lines}")
            elif lc > spec_warn_lines:
                warnings.append(
                    f"[capacity-90pct] spec file {rel} has {lc} lines > {spec_warn_lines} (90% of {max_spec_lines})"
                )

    # Check 2: INVARIANTS docs + bidirectional ref-count GC
    active_sections, retired_ids, doc_errors, doc_warnings = _parse_invariants_docs(
        repo,
        bullet_max_bytes=bullet_max_bytes,
        section_max_bytes=section_max_bytes,
        single_invariants_max_bytes=single_invariants_max_bytes,
        master_invariants_max_bytes=master_invariants_max_bytes,
        shard_max_bytes=shard_max_bytes,
        capacity_warn_ratio=capacity_warn_ratio,
    )
    errors.extend(doc_errors)
    warnings.extend(doc_warnings)

    file_anchors: dict[str, set[str]] = {p.relative_to(repo).as_posix(): set() for p in prod_files}
    total_anchor_refs = 0

    for fpath in prod_files:
        rel = fpath.relative_to(repo).as_posix()
        text = fpath.read_text(encoding="utf-8", errors="replace")
        comments, _ = _lex_lua_split_comments_and_code(text)
        for start_line, comment_text in comments:
            for m_call in _INVARIANT_CALL_RE.finditer(comment_text):
                inner = m_call.group(1)
                call_line = start_line + comment_text[: m_call.start()].count("\n")
                sec_ids = _SEC_TOKEN_RE.findall(inner)
                if not sec_ids:
                    errors.append(
                        f"[anchor-syntax] {rel}:L{call_line} INVARIANT({inner.strip()}) missing §X.Y section token"
                    )
                    continue
                for sec_id in sec_ids:
                    total_anchor_refs += 1
                    if sec_id in retired_ids:
                        errors.append(
                            f"[anchor-retired] {rel}:L{call_line} references retired invariant §{sec_id}"
                        )
                    elif sec_id not in active_sections:
                        errors.append(
                            f"[anchor-unknown] {rel}:L{call_line} references unknown invariant §{sec_id}"
                        )
                    else:
                        active_sections[sec_id]["refs"] += 1
                        file_anchors[rel].add(sec_id)

    for sec_id, meta in sorted(active_sections.items()):
        if meta["refs"] < 1:
            errors.append(
                f"[zombie-invariant] {meta['file']}:L{meta['line']} ### {sec_id} has 0 references in production .lua files"
            )

    # Check 3: >= 300-line production file zero blind-spot
    valid_seals = _load_valid_seals(repo)
    for rel, lc in sorted(prod_line_counts.items()):
        if lc >= blind_spot_min_lines:
            if not file_anchors.get(rel) and rel not in valid_seals:
                errors.append(
                    f"[blind-spot] {rel} ({lc} lines >= {blind_spot_min_lines}) has no -- INVARIANT(§X.Y) anchor or valid pass seal"
                )

    # Check 4: Test anti-regression discipline
    for folder_name in ("spec", "scripts"):
        folder = repo / folder_name
        if not folder.is_dir():
            continue
        for root, dirnames, filenames in os.walk(folder):
            dirnames[:] = [d for d in sorted(dirnames) if d not in _SKIP_DIRS and not d.startswith(".")]
            for fname in sorted(filenames):
                rel = (Path(root) / fname).relative_to(repo).as_posix()
                if folder_name == "spec":
                    if _VERSION_SPEC_FILE_RE.match(fname):
                        errors.append(
                            f"[test-discipline] version-numbered spec filename is forbidden: {rel}"
                        )
                else:
                    if _VERSION_TEST_FILE_RE.match(fname):
                        errors.append(
                            f"[test-discipline] version-numbered test filename is forbidden: {rel}"
                        )

    meta_ver = _read_meta_version(repo)
    meta_ver_re = (
        re.compile(rf"(?<![0-9A-Za-z._-])v?{re.escape(meta_ver)}(?![0-9A-Za-z._-])")
        if meta_ver
        else None
    )

    for fpath in spec_files:
        rel = fpath.relative_to(repo).as_posix()
        text = fpath.read_text(encoding="utf-8", errors="replace")
        _, code = _lex_lua_split_comments_and_code(text)
        if meta_ver_re is not None:
            for m_ver in meta_ver_re.finditer(code):
                line_no = code[: m_ver.start()].count("\n") + 1
                errors.append(
                    f"[test-discipline] {rel}:L{line_no} hardcodes current _meta.lua version literal {meta_ver!r} "
                    f"(read _meta.lua dynamically or use a neutral test fixture)"
                )
        errors.extend(_scan_spec_long_multiline_regex(rel, code, long_regex_min_chars))

    return {
        "ok": len(errors) == 0,
        "repo": str(repo),
        "prod_files": len(prod_files),
        "spec_files": len(spec_files),
        "active_sections": {k: v["refs"] for k, v in sorted(active_sections.items())},
        "retired_sections": sorted(retired_ids),
        "anchor_refs": total_anchor_refs,
        "meta_version": meta_ver,
        "warnings": warnings,
        "errors": errors,
    }


def main(argv: list[str] | None = None) -> int:
    default_repo = Path(__file__).resolve().parent.parent
    parser = argparse.ArgumentParser(
        description="Verify INVARIANTS ref-count GC, single-file line caps, blind-spots, and test discipline."
    )
    parser.add_argument("--repo", default=str(default_repo), help="Repository root path")
    parser.add_argument("--max-prod-lines", type=int, default=DEFAULT_MAX_PROD_LINES)
    parser.add_argument("--max-spec-lines", type=int, default=DEFAULT_MAX_SPEC_LINES)
    parser.add_argument("--single-invariants-max-bytes", type=int, default=DEFAULT_SINGLE_INVARIANTS_MAX_BYTES)
    parser.add_argument("--master-invariants-max-bytes", type=int, default=DEFAULT_MASTER_INVARIANTS_MAX_BYTES)
    parser.add_argument("--shard-max-bytes", type=int, default=DEFAULT_SHARD_MAX_BYTES)
    parser.add_argument("--json", action="store_true", help="Emit JSON report")
    args = parser.parse_args(argv)

    res = verify_repo(
        Path(args.repo),
        max_prod_lines=args.max_prod_lines,
        max_spec_lines=args.max_spec_lines,
        single_invariants_max_bytes=args.single_invariants_max_bytes,
        master_invariants_max_bytes=args.master_invariants_max_bytes,
        shard_max_bytes=args.shard_max_bytes,
    )
    if args.json:
        print(json.dumps(res, ensure_ascii=False, indent=2))
    else:
        for warn in res["warnings"]:
            print(f"WARN: {warn}", file=sys.stderr)
        if res["ok"]:
            print(
                f"verify-invariants: OK (prod={res['prod_files']} <= {args.max_prod_lines}L, "
                f"spec={res['spec_files']} <= {args.max_spec_lines}L, "
                f"sections={len(res['active_sections'])}, refs={res['anchor_refs']}, "
                f"warnings={len(res['warnings'])})"
            )
        else:
            for err in res["errors"]:
                print(f"ERROR: {err}", file=sys.stderr)
            print(
                f"verify-invariants: FAILED ({len(res['errors'])} violation(s))",
                file=sys.stderr,
            )
    return 0 if res["ok"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
