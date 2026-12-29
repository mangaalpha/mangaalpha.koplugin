#!/usr/bin/env python3
"""Deterministic unit tests for scripts/git-hooks/pre-push Lock 0 split-state
pre-public unpublished tag retraction (WF-01).

Covers both `delete` and `overwrite` paths for:
  1. Default no-arg hard block (no audit log created).
  2. HTTP 404 (absent) & HTTP 200 {"draft": true} (draft) allow + 0700/0600 JSONL audit log.
  3. HTTP 200 {"draft": false} (published release) strict hard block.
  4. Fail-closed hard blocks: HTTP 500/403, malformed JSON, non-dict/non-bool draft,
     empty/whitespace reason, invalid tag name, missing `gh`, and `gh` network failure.
  5. Live `gh api -i` HTTP header/body parsing (404 rc=1, 200 draft=true, 200 draft=false, error).
  6. Downstream lock enforcement after Lock 0 unpublished overwrite approval.
  7. Existing human break-glass (KO_ALLOW_TAG_REWRITE_APPROVED_BY_USER=1) Priority-1 compatibility.
"""

from __future__ import annotations

import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import unittest

SCRIPTS_DIR = Path(__file__).resolve().parent
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

from test_ci_and_lock4 import (  # noqa: E402
    ZERO_SHA,
    _commit_all,
    _git,
    _populate_mini_repo_for_lock4,
    _record_all_five_gate_receipts,
    _run,
    _write,
)


class TestPrePushLock0UnpublishedRetract(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory(prefix="ko-test-lock0-retract-")
        self.root = Path(self.tmp.name)
        self.repo = self.root / "repo"
        self.bare = self.root / "origin.git"
        self.receipts = self.root / "receipts"
        self.artifacts = self.root / "artifacts"
        self.fake_bin = self.root / "fake_bin"
        self.repo.mkdir()
        self.artifacts.mkdir()
        self.fake_bin.mkdir()

        self.c1 = _populate_mini_repo_for_lock4(self.repo, version="0.1.0")
        _run(["git", "init", "--bare", str(self.bare)], cwd=self.root, check=True)
        _git(self.repo, "remote", "add", "origin", str(self.bare))
        _git(self.repo, "push", "origin", "refs/heads/main:refs/heads/main")
        _git(self.repo, "push", "origin", "refs/tags/v0.1.0:refs/tags/v0.1.0")

        _write(self.repo / "docs" / "NOTE.md", "pre-public fixup commit\n")
        self.c2 = _commit_all(self.repo, "pre-public fixup before publishing release")
        _git(self.repo, "push", "origin", "refs/heads/main:refs/heads/main")
        _git(self.repo, "tag", "-f", "v0.1.0", self.c2)
        _record_all_five_gate_receipts(self.repo, self.receipts, self.artifacts)

        self.stdin_delete = f"(delete) {ZERO_SHA} refs/tags/v0.1.0 {self.c1}\n"
        self.stdin_overwrite = f"refs/tags/v0.1.0 {self.c2} refs/tags/v0.1.0 {self.c1}\n"
        self.audit_path = self.receipts / "tag-retract-audit.jsonl"

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def _run_pre_push(
        self,
        stdin_text: str,
        *,
        extra_env: dict[str, str] | None = None,
        path_override: str | None = None,
    ) -> subprocess.CompletedProcess[str]:
        env = dict(os.environ)
        env["KO_GATE_RECEIPTS_DIR"] = str(self.receipts)
        env["KO_PRIVACY_DENYLIST"] = str(self.root / "no-such-denylist.txt")
        env["KO_AUTO_BASE_SKIP_GH"] = "1"
        env["KO_PREPUSH_SKIP_GH_CI"] = "1"
        for key in (
            "KO_PREPUSH_REMOTE_MAIN_SHA",
            "KO_PREPUSH_REPO_SLUG",
            "KO_ALLOW_TAG_REWRITE_APPROVED_BY_USER",
            "KO_ALLOW_TAG_REWRITE_REASON",
            "KO_ALLOW_UNPUBLISHED_TAG_RETRACT",
            "KO_UNPUBLISHED_TAG_RETRACT_REASON",
            "KO_PREPUSH_GH_RELEASE_HTTP_CODE",
            "KO_PREPUSH_GH_RELEASE_JSON",
            "KO_PREPUSH_GH_RELEASE_STATUS",
        ):
            env.pop(key, None)
        if path_override is not None:
            env["PATH"] = path_override
        if extra_env:
            env.update(extra_env)
        return _run(
            ["bash", str(self.repo / "scripts" / "git-hooks" / "pre-push"), "origin"],
            cwd=self.repo,
            env=env,
            stdin_text=stdin_text,
        )

    def _read_audit_entries(self) -> list[dict[str, object]]:
        self.assertTrue(self.audit_path.is_file(), "tag-retract-audit.jsonl must exist")
        dir_mode = stat.S_IMODE(self.receipts.stat().st_mode)
        file_mode = stat.S_IMODE(self.audit_path.stat().st_mode)
        self.assertEqual(dir_mode, 0o700, f"expected 0700 receipts dir, got {oct(dir_mode)}")
        self.assertEqual(file_mode, 0o600, f"expected 0600 audit file, got {oct(file_mode)}")
        lines = [ln for ln in self.audit_path.read_text(encoding="utf-8").splitlines() if ln.strip()]
        return [json.loads(ln) for ln in lines]

    def test_default_no_arg_blocks_delete_and_overwrite_without_audit_file(self) -> None:
        for label, stdin_text in (("delete", self.stdin_delete), ("overwrite", self.stdin_overwrite)):
            with self.subTest(action=label):
                res = self._run_pre_push(stdin_text)
                self.assertNotEqual(res.returncode, 0)
                self.assertIn("Lock 0", res.stderr)
                self.assertIn("deleting or force-moving release tags is forbidden", res.stderr)
                self.assertFalse(self.audit_path.exists())

    def test_http_404_absent_allows_delete_and_overwrite_with_0600_audit(self) -> None:
        env = {
            "KO_ALLOW_UNPUBLISHED_TAG_RETRACT": "1",
            "KO_UNPUBLISHED_TAG_RETRACT_REASON": "retag unpublished release before draft creation",
            "KO_PREPUSH_GH_RELEASE_HTTP_CODE": "404",
        }
        res_del = self._run_pre_push(self.stdin_delete, extra_env=env)
        self.assertEqual(res_del.returncode, 0, f"STDOUT:\n{res_del.stdout}\nSTDERR:\n{res_del.stderr}")
        self.assertIn("[pre-push AUDIT] [Lock 0] Pre-public tag retract approved", res_del.stderr)

        res_ovr = self._run_pre_push(self.stdin_overwrite, extra_env=env)
        self.assertEqual(res_ovr.returncode, 0, f"STDOUT:\n{res_ovr.stdout}\nSTDERR:\n{res_ovr.stderr}")
        self.assertIn("[pre-push AUDIT] [Lock 0] Pre-public tag retract approved", res_ovr.stderr)
        self.assertIn("All Layer 1 & Layer 2 release guards passed", res_ovr.stdout)

        entries = self._read_audit_entries()
        self.assertEqual(len(entries), 2)
        for rec, exp_action, exp_new in (
            (entries[0], "delete", ZERO_SHA),
            (entries[1], "overwrite", self.c2),
        ):
            self.assertRegex(str(rec["timestamp"]), r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$")
            self.assertEqual(rec["tag"], "v0.1.0")
            self.assertEqual(rec["action"], exp_action)
            self.assertEqual(rec["release_state"], "absent")
            self.assertEqual(rec["reason"], "retag unpublished release before draft creation")
            self.assertEqual(rec["old_sha"], self.c1)
            self.assertEqual(rec["new_sha"], exp_new)

    def test_http_200_draft_true_allows_delete_and_overwrite_with_0600_audit(self) -> None:
        env = {
            "KO_ALLOW_UNPUBLISHED_TAG_RETRACT": "1",
            "KO_UNPUBLISHED_TAG_RETRACT_REASON": "fix draft release candidate",
            "KO_PREPUSH_GH_RELEASE_HTTP_CODE": "200",
            "KO_PREPUSH_GH_RELEASE_JSON": json.dumps({"id": 77, "tag_name": "v0.1.0", "draft": True}),
        }
        for action, stdin_text in (("delete", self.stdin_delete), ("overwrite", self.stdin_overwrite)):
            with self.subTest(action=action):
                res = self._run_pre_push(stdin_text, extra_env=env)
                self.assertEqual(res.returncode, 0, f"STDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}")
                self.assertIn("[pre-push AUDIT] [Lock 0] Pre-public tag retract approved", res.stderr)

        entries = self._read_audit_entries()
        self.assertEqual(len(entries), 2)
        self.assertEqual([e["action"] for e in entries], ["delete", "overwrite"])
        self.assertTrue(all(e["release_state"] == "draft" for e in entries))
        self.assertTrue(all(e["tag"] == "v0.1.0" for e in entries))

    def test_http_200_draft_false_published_release_strictly_blocked(self) -> None:
        env = {
            "KO_ALLOW_UNPUBLISHED_TAG_RETRACT": "1",
            "KO_UNPUBLISHED_TAG_RETRACT_REASON": "should never retract published release",
            "KO_PREPUSH_GH_RELEASE_HTTP_CODE": "200",
            "KO_PREPUSH_GH_RELEASE_JSON": json.dumps({"id": 88, "tag_name": "v0.1.0", "draft": False}),
        }
        for action, stdin_text in (("delete", self.stdin_delete), ("overwrite", self.stdin_overwrite)):
            with self.subTest(action=action):
                res = self._run_pre_push(stdin_text, extra_env=env)
                self.assertNotEqual(res.returncode, 0)
                self.assertIn("Lock 0", res.stderr)
                self.assertIn("PUBLISHED", res.stderr)
                self.assertIn("draft=false", res.stderr)
                self.assertFalse(self.audit_path.exists())

    def test_fail_closed_on_http_error_bad_json_missing_draft_and_empty_reason(self) -> None:
        cases: list[tuple[str, dict[str, str]]] = [
            (
                "http_500",
                {
                    "KO_ALLOW_UNPUBLISHED_TAG_RETRACT": "1",
                    "KO_UNPUBLISHED_TAG_RETRACT_REASON": "valid reason",
                    "KO_PREPUSH_GH_RELEASE_HTTP_CODE": "500",
                    "KO_PREPUSH_GH_RELEASE_JSON": '{"message":"Internal Server Error"}',
                },
            ),
            (
                "http_403",
                {
                    "KO_ALLOW_UNPUBLISHED_TAG_RETRACT": "1",
                    "KO_UNPUBLISHED_TAG_RETRACT_REASON": "valid reason",
                    "KO_PREPUSH_GH_RELEASE_HTTP_CODE": "403",
                },
            ),
            (
                "bad_json",
                {
                    "KO_ALLOW_UNPUBLISHED_TAG_RETRACT": "1",
                    "KO_UNPUBLISHED_TAG_RETRACT_REASON": "valid reason",
                    "KO_PREPUSH_GH_RELEASE_HTTP_CODE": "200",
                    "KO_PREPUSH_GH_RELEASE_JSON": "{not-valid-json",
                },
            ),
            (
                "non_dict_json",
                {
                    "KO_ALLOW_UNPUBLISHED_TAG_RETRACT": "1",
                    "KO_UNPUBLISHED_TAG_RETRACT_REASON": "valid reason",
                    "KO_PREPUSH_GH_RELEASE_HTTP_CODE": "200",
                    "KO_PREPUSH_GH_RELEASE_JSON": "[]",
                },
            ),
            (
                "missing_draft_key",
                {
                    "KO_ALLOW_UNPUBLISHED_TAG_RETRACT": "1",
                    "KO_UNPUBLISHED_TAG_RETRACT_REASON": "valid reason",
                    "KO_PREPUSH_GH_RELEASE_HTTP_CODE": "200",
                    "KO_PREPUSH_GH_RELEASE_JSON": '{"id": 1}',
                },
            ),
            (
                "string_true_not_bool_draft",
                {
                    "KO_ALLOW_UNPUBLISHED_TAG_RETRACT": "1",
                    "KO_UNPUBLISHED_TAG_RETRACT_REASON": "valid reason",
                    "KO_PREPUSH_GH_RELEASE_HTTP_CODE": "200",
                    "KO_PREPUSH_GH_RELEASE_JSON": '{"draft": "true"}',
                },
            ),
            (
                "int_one_not_bool_draft",
                {
                    "KO_ALLOW_UNPUBLISHED_TAG_RETRACT": "1",
                    "KO_UNPUBLISHED_TAG_RETRACT_REASON": "valid reason",
                    "KO_PREPUSH_GH_RELEASE_HTTP_CODE": "200",
                    "KO_PREPUSH_GH_RELEASE_JSON": '{"draft": 1}',
                },
            ),
            (
                "empty_reason",
                {
                    "KO_ALLOW_UNPUBLISHED_TAG_RETRACT": "1",
                    "KO_UNPUBLISHED_TAG_RETRACT_REASON": "",
                    "KO_PREPUSH_GH_RELEASE_HTTP_CODE": "404",
                },
            ),
            (
                "whitespace_reason",
                {
                    "KO_ALLOW_UNPUBLISHED_TAG_RETRACT": "1",
                    "KO_UNPUBLISHED_TAG_RETRACT_REASON": "   \t\n ",
                    "KO_PREPUSH_GH_RELEASE_HTTP_CODE": "404",
                },
            ),
            (
                "flag_not_1",
                {
                    "KO_ALLOW_UNPUBLISHED_TAG_RETRACT": "0",
                    "KO_UNPUBLISHED_TAG_RETRACT_REASON": "valid reason",
                    "KO_PREPUSH_GH_RELEASE_HTTP_CODE": "404",
                },
            ),
        ]
        for name, env in cases:
            for action, stdin_text in (("delete", self.stdin_delete), ("overwrite", self.stdin_overwrite)):
                with self.subTest(case=name, action=action):
                    res = self._run_pre_push(stdin_text, extra_env=env)
                    self.assertNotEqual(res.returncode, 0, f"expected block for {name}/{action}")
                    self.assertIn("Lock 0", res.stderr)
                    self.assertFalse(self.audit_path.exists())

    def test_invalid_tag_name_fails_closed(self) -> None:
        env = {
            "KO_ALLOW_UNPUBLISHED_TAG_RETRACT": "1",
            "KO_UNPUBLISHED_TAG_RETRACT_REASON": "malicious tag path",
            "KO_PREPUSH_GH_RELEASE_HTTP_CODE": "404",
        }
        bad_stdin = f"(delete) {ZERO_SHA} refs/tags/v0.1.0/../evil {self.c1}\n"
        res = self._run_pre_push(bad_stdin, extra_env=env)
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("Lock 0", res.stderr)
        self.assertIn("Invalid release tag name", res.stderr)
        self.assertFalse(self.audit_path.exists())

    def test_live_gh_api_path_parses_404_draft_published_and_errors(self) -> None:
        args_log = self.root / "gh_args.txt"
        fake_gh = self.fake_bin / "gh"
        fake_home = self.root / "fake_home"
        fake_home.mkdir(exist_ok=True)
        real_local_bin = str(Path.home() / ".local" / "bin")
        base_path = f"{os.environ.get('PATH', '')}:{real_local_bin}"
        base_env = {
            "HOME": str(fake_home),
            "KO_ALLOW_UNPUBLISHED_TAG_RETRACT": "1",
            "KO_UNPUBLISHED_TAG_RETRACT_REASON": "live gh check",
        }
        path_with_fake = f"{self.fake_bin}:{base_path}"

        # 1) gh api -i returns HTTP 404 on tag + HTTP 200 empty releases list -> logged as "absent"
        _write(
            fake_gh,
            "#!/usr/bin/env bash\n"
            f'printf "%s\\n" "$*" >> "{args_log}"\n'
            'if [[ "$*" == *"releases/tags/"* ]]; then\n'
            '  printf "HTTP/2.0 404 Not Found\\r\\nContent-Type: application/json\\r\\n\\r\\n{\\"message\\":\\"Not Found\\"}\\n"\n'
            '  echo "gh: Not Found (HTTP 404)" >&2\n'
            '  exit 1\n'
            'fi\n'
            'printf "HTTP/2.0 200 OK\\r\\nContent-Type: application/json\\r\\n\\r\\n[]\\n"\n'
            "exit 0\n",
        )
        os.chmod(fake_gh, 0o755)
        res_404 = self._run_pre_push(self.stdin_delete, extra_env=base_env, path_override=path_with_fake)
        self.assertEqual(res_404.returncode, 0, f"STDOUT:\n{res_404.stdout}\nSTDERR:\n{res_404.stderr}")
        self.assertEqual(
            args_log.read_text(encoding="utf-8").splitlines(),
            [
                "api -i repos/mangaalpha/mangaalpha.koplugin/releases/tags/v0.1.0",
                "api -i repos/mangaalpha/mangaalpha.koplugin/releases?per_page=100",
            ],
        )
        self.assertEqual(self._read_audit_entries()[-1]["release_state"], "absent")
        self.assertEqual(self._read_audit_entries()[-1]["release_state_source"], "gh_api")

        # 1a) Real GitHub behavior for draft release: /releases/tags/v0.1.0 returns 404, /releases?per_page=100 has draft=true -> logged as "draft"!
        _write(
            fake_gh,
            "#!/usr/bin/env bash\n"
            'if [[ "$*" == *"releases/tags/"* ]]; then\n'
            '  printf "HTTP/2.0 404 Not Found\\r\\n\\r\\n{\\"message\\":\\"Not Found\\"}\\n"\n'
            '  exit 1\n'
            'fi\n'
            'printf "HTTP/2.0 200 OK\\r\\n\\r\\n[{\\"tag_name\\":\\"v0.1.0\\",\\"draft\\":true}]\\n"\n'
            "exit 0\n",
        )
        os.chmod(fake_gh, 0o755)
        res_404_draft = self._run_pre_push(self.stdin_delete, extra_env=base_env, path_override=path_with_fake)
        self.assertEqual(res_404_draft.returncode, 0, f"STDOUT:\n{res_404_draft.stdout}\nSTDERR:\n{res_404_draft.stderr}")
        self.assertEqual(self._read_audit_entries()[-1]["release_state"], "draft")

        # 1b) gh api -i returns HTTP 404 on BOTH tag AND releases list (inaccessible/typo repo) -> fail-closed!
        _write(
            fake_gh,
            "#!/usr/bin/env bash\n"
            'printf "HTTP/2.0 404 Not Found\\r\\nContent-Type: application/json\\r\\n\\r\\n{\\"message\\":\\"Not Found\\"}\\n"\n'
            "exit 1\n",
        )
        os.chmod(fake_gh, 0o755)
        res_repo_404 = self._run_pre_push(self.stdin_delete, extra_env=base_env, path_override=path_with_fake)
        self.assertNotEqual(res_repo_404.returncode, 0)
        self.assertIn("inaccessible repository", res_repo_404.stderr)

        # 1c) gh api -i returns HTTP 404 with abnormal exit code >= 2 -> fail-closed!
        _write(
            fake_gh,
            "#!/usr/bin/env bash\n"
            'printf "HTTP/2.0 404 Not Found\\r\\n\\r\\n{}\\n"\n'
            "exit 2\n",
        )
        os.chmod(fake_gh, 0o755)
        res_404_rc2 = self._run_pre_push(self.stdin_delete, extra_env=base_env, path_override=path_with_fake)
        self.assertNotEqual(res_404_rc2.returncode, 0)
        self.assertIn("exited abnormally", res_404_rc2.stderr)

        # 2) gh api -i returns HTTP 200 draft=true -> allowed
        _write(
            fake_gh,
            "#!/usr/bin/env bash\n"
            'printf "HTTP/2.0 200 OK\\r\\nContent-Type: application/json\\r\\n\\r\\n{\\"draft\\":true}\\n"\n'
            "exit 0\n",
        )
        os.chmod(fake_gh, 0o755)
        res_draft = self._run_pre_push(self.stdin_overwrite, extra_env=base_env, path_override=path_with_fake)
        self.assertEqual(res_draft.returncode, 0, f"STDOUT:\n{res_draft.stdout}\nSTDERR:\n{res_draft.stderr}")
        self.assertEqual(self._read_audit_entries()[-1]["release_state"], "draft")

        # 3) gh api -i returns HTTP 200 draft=false -> hard blocked
        _write(
            fake_gh,
            "#!/usr/bin/env bash\n"
            'printf "HTTP/2.0 200 OK\\r\\nContent-Type: application/json\\r\\n\\r\\n{\\"draft\\":false}\\n"\n'
            "exit 0\n",
        )
        os.chmod(fake_gh, 0o755)
        res_pub = self._run_pre_push(self.stdin_delete, extra_env=base_env, path_override=path_with_fake)
        self.assertNotEqual(res_pub.returncode, 0)
        self.assertIn("PUBLISHED", res_pub.stderr)

        # 4) gh returns HTTP 200 alongside non-zero exit code -> fail-closed
        _write(
            fake_gh,
            "#!/usr/bin/env bash\n"
            'printf "HTTP/2.0 200 OK\\r\\n\\r\\n{\\"draft\\":true}\\n"\n'
            "exit 1\n",
        )
        os.chmod(fake_gh, 0o755)
        res_rc = self._run_pre_push(self.stdin_delete, extra_env=base_env, path_override=path_with_fake)
        self.assertNotEqual(res_rc.returncode, 0)
        self.assertIn("fail-closed", res_rc.stderr)

        # 5) gh network failure (empty stdout, rc=1) -> fail-closed
        _write(
            fake_gh,
            "#!/usr/bin/env bash\n"
            'echo "error connecting to api.github.com" >&2\n'
            "exit 1\n",
        )
        os.chmod(fake_gh, 0o755)
        res_net = self._run_pre_push(self.stdin_delete, extra_env=base_env, path_override=path_with_fake)
        self.assertNotEqual(res_net.returncode, 0)
        self.assertIn("fail-closed", res_net.stderr)

        # 6) missing gh binary in PATH -> fail-closed (safe even when host has gh, merged /bin->/usr/bin, or broken symlinks)
        fake_gh.unlink()
        broken_dir = self.root / "dir_with_broken_symlink_and_gh"
        broken_dir.mkdir(exist_ok=True)
        os.symlink(self.root / "nonexistent_target", broken_dir / "dangling-tool")
        _write(broken_dir / "gh", "#!/bin/sh\nexit 0\n")
        os.chmod(broken_dir / "gh", 0o755)

        no_gh_bin = self.root / "no_gh_bin"
        no_gh_bin.mkdir(exist_ok=True)
        kept_dirs: list[str] = []
        gh_dirs: list[Path] = []
        seen_resolved: set[Path] = set()
        for entry in f"{broken_dir}:{base_path}".split(":"):
            if not entry:
                continue
            p = Path(entry)
            if not p.is_dir():
                continue
            resolved_p = p.resolve()
            if resolved_p in seen_resolved:
                continue
            seen_resolved.add(resolved_p)
            if os.path.lexists(p / "gh"):
                gh_dirs.append(p)
            else:
                kept_dirs.append(str(p))
        resolved_local_bin = Path(real_local_bin).resolve() if Path(real_local_bin).exists() else None
        for p in gh_dirs:
            is_local_bin = resolved_local_bin is not None and p.resolve() == resolved_local_bin
            for child in p.iterdir():
                dest = no_gh_bin / child.name
                if child.name == "gh" or os.path.lexists(dest) or not child.exists():
                    continue
                if is_local_bin and child.is_file():
                    _write(dest, f'#!/bin/sh\nexec "{child}" "$@"\n')
                    os.chmod(dest, 0o755)
                else:
                    os.symlink(child, dest)
        if gh_dirs:
            kept_dirs.insert(0, str(no_gh_bin))
        res_no_gh = self._run_pre_push(self.stdin_delete, extra_env=base_env, path_override=":".join(kept_dirs))
        self.assertNotEqual(res_no_gh.returncode, 0)
        self.assertIn("GitHub CLI 'gh' is required", res_no_gh.stderr)

    def test_overwrite_after_unpublished_retract_still_enforces_downstream_locks(self) -> None:
        env = {
            "KO_ALLOW_UNPUBLISHED_TAG_RETRACT": "1",
            "KO_UNPUBLISHED_TAG_RETRACT_REASON": "retag check downstream",
            "KO_PREPUSH_GH_RELEASE_STATUS": "404",
        }
        # 1) Lock 1: mixed branch + tag overwrite push must block AND must NOT write phantom audit entry.
        mixed_stdin = f"refs/heads/main {self.c2} refs/heads/main {self.c1}\n{self.stdin_overwrite}"
        res_l1 = self._run_pre_push(mixed_stdin, extra_env=env)
        self.assertNotEqual(res_l1.returncode, 0)
        self.assertIn("[Lock 1]", res_l1.stderr)
        self.assertFalse(self.audit_path.exists())

        # 2) Lock 2: remote main SHA mismatch must block AND must NOT write phantom audit entry.
        res_l2 = self._run_pre_push(
            self.stdin_overwrite,
            extra_env=dict(env, KO_PREPUSH_REMOTE_MAIN_SHA=self.c1),
        )
        self.assertNotEqual(res_l2.returncode, 0)
        self.assertIn("[Lock 2]", res_l2.stderr)
        self.assertFalse(self.audit_path.exists())

        # 3) Schema v2 receipts: removing c2 receipts must fail inside compute-required-gates.py with 0 phantom audit entry.
        (self.receipts / f"{self.c2}.json").unlink()
        res = self._run_pre_push(self.stdin_overwrite, extra_env=env)
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("[pre-push AUDIT] [Lock 0] Pre-public tag retract approved", res.stderr)
        combined = f"{res.stdout}\n{res.stderr}"
        self.assertIn("fast_ci", combined)
        self.assertNotIn("All Layer 1 & Layer 2 release guards passed", res.stdout)
        self.assertFalse(self.audit_path.exists())

    def test_github_remote_blocks_test_injection_and_audit_guards_in_repo_or_symlink(self) -> None:
        # 1) Real github.com remote URL must strictly reject any KO_PREPUSH_GH_RELEASE_* test injection!
        for gh_url in (
            "https://github.com/mangaalpha/mangaalpha.koplugin.git",
            "git@github.com:mangaalpha/mangaalpha.koplugin.git",
        ):
            res_inj = _run(
                ["bash", str(self.repo / "scripts" / "git-hooks" / "pre-push"), "origin", gh_url],
                cwd=self.repo,
                env={
                    **os.environ,
                    "KO_GATE_RECEIPTS_DIR": str(self.receipts),
                    "KO_PRIVACY_DENYLIST": str(self.root / "no-such-denylist.txt"),
                    "KO_ALLOW_UNPUBLISHED_TAG_RETRACT": "1",
                    "KO_UNPUBLISHED_TAG_RETRACT_REASON": "spoof attempt",
                    "KO_PREPUSH_GH_RELEASE_HTTP_CODE": "404",
                },
                stdin_text=self.stdin_delete,
            )
            self.assertNotEqual(res_inj.returncode, 0)
            self.assertIn("strictly forbidden when pushing to a real GitHub remote", res_inj.stderr)
            self.assertFalse(self.audit_path.exists())

        # 2) KO_GATE_RECEIPTS_DIR inside repository root must fail-close.
        res_in_repo = self._run_pre_push(
            self.stdin_delete,
            extra_env={
                "KO_GATE_RECEIPTS_DIR": str(self.repo / ".in-repo-receipts"),
                "KO_ALLOW_UNPUBLISHED_TAG_RETRACT": "1",
                "KO_UNPUBLISHED_TAG_RETRACT_REASON": "in-repo audit attempt",
                "KO_PREPUSH_GH_RELEASE_STATUS": "404",
            },
        )
        self.assertNotEqual(res_in_repo.returncode, 0)
        self.assertIn("outside repository root", res_in_repo.stderr)

        # 3) Symlinked audit file must fail-close.
        self.receipts.mkdir(parents=True, exist_ok=True)
        elsewhere = self.root / "elsewhere.jsonl"
        elsewhere.write_text("", encoding="utf-8")
        os.symlink(elsewhere, self.audit_path)
        res_sym = self._run_pre_push(
            self.stdin_delete,
            extra_env={
                "KO_ALLOW_UNPUBLISHED_TAG_RETRACT": "1",
                "KO_UNPUBLISHED_TAG_RETRACT_REASON": "symlink audit attempt",
                "KO_PREPUSH_GH_RELEASE_STATUS": "draft",
            },
        )
        self.assertNotEqual(res_sym.returncode, 0)
        self.assertIn("must not be a symlink", res_sym.stderr)
        self.audit_path.unlink()

        # 4) Invalid repo_slug must fail-close.
        for bad_slug in ("a/../b", "a/b/c", "bad;slug/repo"):
            res_slug = self._run_pre_push(
                self.stdin_delete,
                extra_env={
                    "KO_PREPUSH_REPO_SLUG": bad_slug,
                    "KO_ALLOW_UNPUBLISHED_TAG_RETRACT": "1",
                    "KO_UNPUBLISHED_TAG_RETRACT_REASON": "bad slug test",
                    "KO_PREPUSH_GH_RELEASE_STATUS": "404",
                },
            )
            self.assertNotEqual(res_slug.returncode, 0)
            self.assertIn("Invalid repository slug", res_slug.stderr)

    def test_human_break_glass_remains_priority_one_for_delete_and_overwrite(self) -> None:
        env = {
            "KO_ALLOW_TAG_REWRITE_APPROVED_BY_USER": "1",
            "KO_ALLOW_TAG_REWRITE_REASON": "Maintainer explicit break-glass override",
            "KO_PREPUSH_GH_RELEASE_HTTP_CODE": "200",
            "KO_PREPUSH_GH_RELEASE_JSON": '{"draft": false}',
        }
        for action, stdin_text in (("delete", self.stdin_delete), ("overwrite", self.stdin_overwrite)):
            with self.subTest(action=action):
                res = self._run_pre_push(stdin_text, extra_env=env)
                self.assertEqual(res.returncode, 0, f"STDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}")
                self.assertIn("[pre-push AUDIT] [Lock 0] Break-glass approved by user", res.stderr)
                self.assertFalse(self.audit_path.exists())


if __name__ == "__main__":
    unittest.main()
