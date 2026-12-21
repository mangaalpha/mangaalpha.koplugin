#!/usr/bin/env python3
"""Standalone verifier ensuring docs/DECISIONS.md AT-* constant bindings match Lua source."""

from __future__ import annotations

import ast
from pathlib import Path
import re
import sys

H2_LINE_RE = re.compile(r"^##\s+([^\n]+)$", re.MULTILINE)
AT_HDR_RE = re.compile(r"(?:AI\s*工程折中|AT-|折中透明|Trade-?offs?)", re.IGNORECASE)
UD_HDR_RE = re.compile(r"(?:用户主权|UD-|Sovereign|产品决策)", re.IGNORECASE)
AT_ID_RE = re.compile(r"\bAT-\d+\b")
UD_ID_RE = re.compile(r"\bUD-\d+\b")
NO_CONST_RE = re.compile(r"(?:无代码常量|no[-_\s]?code[-_\s]?const)", re.IGNORECASE)
BINDING_RE = re.compile(
    r"`(?P<file>[A-Za-z0-9_./-]+\.lua)\s*:\s*(?P<name>[A-Za-z_][A-Za-z0-9_]*)\s*=\s*(?P<val>[^`\n]+?)`"
)


def safe_eval_num(expr: str) -> int | float | None:
    try:
        node = ast.parse(expr.strip().replace("_", ""), mode="eval").body
    except SyntaxError:
        return None

    def _eval(n: ast.AST) -> int | float:
        if isinstance(n, ast.Constant) and isinstance(n.value, (int, float)) and not isinstance(n.value, bool):
            return n.value
        if isinstance(n, ast.UnaryOp) and isinstance(n.op, (ast.UAdd, ast.USub)):
            v = _eval(n.operand)
            return +v if isinstance(n.op, ast.UAdd) else -v
        if isinstance(n, ast.BinOp) and isinstance(n.op, (ast.Add, ast.Sub, ast.Mult, ast.Div, ast.FloorDiv)):
            a, b = _eval(n.left), _eval(n.right)
            if isinstance(n.op, ast.Add):
                return a + b
            if isinstance(n.op, ast.Sub):
                return a - b
            if isinstance(n.op, ast.Mult):
                return a * b
            if isinstance(n.op, ast.Div):
                return a / b
            return a // b
        raise ValueError("unsupported")

    try:
        val = _eval(node)
        return int(val) if isinstance(val, float) and val.is_integer() else val
    except Exception:
        return None


def norm_scalar(raw: str) -> tuple[str, object]:
    s = raw.strip()
    if len(s) >= 2 and ((s[0] == '"' and s[-1] == '"') or (s[0] == "'" and s[-1] == "'")):
        return "str", s[1:-1]
    if s.lower() in ("true", "false"):
        return "bool", s.lower() == "true"
    n = safe_eval_num(s)
    if n is not None:
        return "num", n
    return "raw", re.sub(r"\s+", " ", s)


def strip_lua_trailing_comment(raw: str) -> str:
    in_q: str | None = None
    esc = False
    for idx, ch in enumerate(raw):
        if in_q:
            if esc:
                esc = False
            elif ch == "\\":
                esc = True
            elif ch == in_q:
                in_q = None
            continue
        if ch in ('"', "'"):
            in_q = ch
            continue
        if ch == "-" and idx + 1 < len(raw) and raw[idx + 1] == "-":
            return raw[:idx].strip().rstrip(",;")
        if ch in (",", ";", "}"):
            return raw[:idx].strip()
    return raw.strip().rstrip(",;")


def main() -> int:
    repo = Path(__file__).resolve().parent.parent
    doc = repo / "docs" / "DECISIONS.md"
    if not doc.is_file():
        print("ERROR: docs/DECISIONS.md not found", file=sys.stderr)
        return 1
    text = doc.read_text(encoding="utf-8")

    ud_match = at_match = None
    for m in H2_LINE_RE.finditer(text):
        title = m.group(1)
        is_ud = bool(UD_HDR_RE.search(title))
        is_at = bool(AT_HDR_RE.search(title))
        if is_ud and is_at:
            continue
        if is_ud and ud_match is None:
            ud_match = m
        elif is_at and at_match is None:
            at_match = m

    if not ud_match or not at_match:
        print("ERROR: docs/DECISIONS.md must have dedicated UD-* and AT-* H2 sections", file=sys.stderr)
        return 1

    def slice_sec(m: re.Match[str]) -> str:
        nxt = H2_LINE_RE.search(text, m.end())
        return text[m.start(): nxt.start() if nxt else len(text)]

    ud_ids = sorted(set(UD_ID_RE.findall(slice_sec(ud_match))))
    at_sec = slice_sec(at_match)
    at_ids = sorted(set(AT_ID_RE.findall(at_sec)))

    errors: list[str] = []
    bindings: list[tuple[str, str, str, str]] = []
    bound_ids: set[str] = set()
    exempt_ids: set[str] = set()
    cur_at = ""
    for line in at_sec.splitlines():
        m_id = AT_ID_RE.search(line)
        if m_id:
            cur_at = m_id.group(0)
        if cur_at and NO_CONST_RE.search(line):
            exempt_ids.add(cur_at)
        for bm in BINDING_RE.finditer(line):
            if cur_at:
                bound_ids.add(cur_at)
            bindings.append((cur_at, bm.group("file"), bm.group("name"), bm.group("val").strip()))

    unbound = sorted(i for i in at_ids if i not in bound_ids and i not in exempt_ids)
    if unbound:
        errors.append(f"AT-* entries missing code bindings: {', '.join(unbound)}")

    checked = 0
    for at_id, rel_file, const_name, expected in bindings:
        checked += 1
        src = (repo / rel_file).resolve()
        try:
            src.relative_to(repo.resolve())
        except ValueError:
            errors.append(f"[{at_id}] path escapes repo: {rel_file}")
            continue
        if not src.is_file():
            errors.append(f"[{at_id}] source file missing: {rel_file}")
            continue
        content = src.read_text(encoding="utf-8")
        pat = re.compile(
            rf"^[ \t]*(?:local[ \t]+)?(?:[A-Za-z_][A-Za-z0-9_]*\.)?{re.escape(const_name)}[ \t]*=[ \t]*(.+?)[ \t]*$",
            re.MULTILINE,
        )
        found = [strip_lua_trailing_comment(m.group(1)) for m in pat.finditer(content)]
        found = [v for v in found if v]
        if not found:
            errors.append(f"[{at_id}] constant not found: {rel_file}:{const_name}")
            continue
        exp_norm = norm_scalar(expected)
        if not any(norm_scalar(v) == exp_norm for v in found):
            errors.append(f"[{at_id}] value mismatch in {rel_file}:{const_name} (expected={expected!r}, found={found!r})")

    if errors:
        for e in errors:
            print(f"ERROR: {e}", file=sys.stderr)
        return 1

    print(f"verify-decisions: OK (ud={len(ud_ids)}, at={len(at_ids)}, bindings={checked})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
