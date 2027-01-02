#!/usr/bin/env python3
"""Comprehensive contract unit tests for Schema v2 5-gate attestation,
blast-radius calculation, dist package integrity, privacy scan denylist,
and two-layer pre-push hook enforcement.
"""

from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
import zipfile

SCRIPTS_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPTS_DIR.parent
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

from lib import gate_attestation as ga  # noqa: E402


def _run(
    cmd: list[str],
    *,
    cwd: Path,
    env: dict[str, str] | None = None,
    stdin_text: str | None = None,
    check: bool = False,
) -> subprocess.CompletedProcess[str]:
    proc = subprocess.run(
        cmd,
        cwd=str(cwd),
        env=env,
        input=stdin_text,
        capture_output=True,
        text=True,
    )
    if check and proc.returncode != 0:
        raise AssertionError(
            f"Command failed (rc={proc.returncode}): {' '.join(cmd)}\n"
            f"STDOUT:\n{proc.stdout}\nSTDERR:\n{proc.stderr}"
        )
    return proc


def _git(repo: Path, *args: str) -> str:
    return _run(["git", "-C", str(repo), *args], cwd=repo, check=True).stdout.strip()


def _init_git_repo(repo: Path) -> None:
    _git(repo, "init", "-b", "main")
    _git(repo, "config", "user.name", "Test Bot")
    _git(repo, "config", "user.email", "test@example.com")
    _git(repo, "config", "commit.gpgsign", "false")


def _write(path: Path, content: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content, encoding="utf-8")


def _commit_all(repo: Path, message: str) -> str:
    _git(repo, "add", "-A")
    _git(repo, "commit", "-m", message)
    return _git(repo, "rev-parse", "HEAD")


def _populate_mini_plugin_repo(repo: Path, *, version: str = "0.1.0", include_kobo_shim: bool = True) -> None:
    """Create a valid self-contained mini mangaalpha.koplugin repository."""
    _init_git_repo(repo)
    _write(
        repo / ".gitignore",
        "*.zip\ndist/\n__pycache__/\n*.pyc\n",
    )
    _write(
        repo / ".luacheckrc",
        'std = "luajit"\n'
        'max_line_length = 140\n'
        'read_globals = { "_" }\n'
        'files["**/*_spec.lua"] = { std = "luajit+busted" }\n',
    )
    _write(
        repo / "LICENSE",
        "GNU AFFERO GENERAL PUBLIC LICENSE\nVersion 3, 19 November 2007\n",
    )
    _write(
        repo / "NOTICE",
        "KOReader (AGPL-3.0)\nopdsforcomic.koplugin by hugo1120 (AGPL-3.0)\n",
    )
    _write(repo / "README.md", "# MangaAlpha KOReader Plugin (Test Fixture)\n")
    _write(
        repo / "_meta.lua",
        'local _ = function(s) return s end\n'
        'return {\n'
        '    fullname = _("MangaAlpha"),\n'
        '    description = _("Test plugin metadata"),\n'
        f'    version = "{version}",\n'
        '}\n',
    )

    # Top-level Lua files matching package-zip.sh whitelist
    for mod in (
        "main.lua",
        "storage.lua",
        "usb_auth.lua",
        "launcher.lua",
        "http_worker.lua",
        "api_client.lua",
        "diag_logger.lua",
        "remote_control.lua",
    ):
        anchor = "-- INVARIANT(§1.1)\n" if mod == "main.lua" else ""
        _write(repo / mod, f"{anchor}local M = {{}}\nM.TEST_CONST = 42\nreturn M\n")

    _write(repo / "net" / "http_transport.lua", "local M = {}\nreturn M\n")
    _write(repo / "ui" / "theme.lua", "local M = {}\nreturn M\n")
    _write(repo / "reader" / "stream_reader.lua", "local M = {}\nreturn M\n")
    _write(repo / "offline" / "offline_store.lua", "local M = {}\nreturn M\n")
    _write(
        repo / "docs" / "DECISIONS.md",
        "# Decisions\n\n"
        "## UD-01 Sovereign\n- **UD-01**: Test sovereign decision.\n\n"
        "## AT-01 AI Trade-offs\n"
        "| ID | Binding | Reason |\n"
        "| :--- | :--- | :--- |\n"
        "| **AT-01** | `main.lua: TEST_CONST = 42` | Fixture constant |\n",
    )
    _write(
        repo / "docs" / "INVARIANTS.md",
        "# Invariants\n\n"
        "### 1.1 Explicit Resource Free\n"
        "- Always free native buffers on all code paths.\n",
    )
    _write(
        repo / "docs" / "INVARIANTS_RETIRED.md",
        "# Retired Invariants\n\n"
        "| 退役节号 | 原简短标题 | 退役日期/版本 | 退役原因与替代方案 |\n"
        "| :--- | :--- | :--- | :--- |\n"
        "| `§1.7` | Meta Discipline | 2026-12-23 | Moved to unnumbered meta section |\n",
    )
    _write(
        repo / "docs" / "release-notes" / f"v{version}.md",
        f"# Release v{version}\n\n- Fixture release notes.\n",
    )
    _write(
        repo / "spec" / "smoke_spec.lua",
        'describe("smoke", function()\n'
        '  it("passes", function()\n'
        '    assert.is_true(true)\n'
        '  end)\n'
        'end)\n',
    )
    if include_kobo_shim:
        _write(repo / "scripts" / "kobo-shim" / "fb_shim.c", "int kobo_shim_stub(void) { return 0; }\n")

    # Copy real scripts from this repository into the fixture repo
    for rel in (
        "scripts/package-zip.sh",
        "scripts/privacy-scan.py",
        "scripts/verify-decisions.py",
        "scripts/verify-invariants.py",
        "scripts/verify-dist-package.py",
        "scripts/compute-required-gates.py",
        "scripts/lib/gate_attestation.py",
        "scripts/git-hooks/pre-push",
    ):
        src = REPO_ROOT / rel
        dst = repo / rel
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(src, dst)


def _make_visual_manifest(directory: Path) -> tuple[Path, dict[str, str]]:
    shots = {
        "kobo_bookshelf.png": hashlib.sha256(b"shot-kobo-bookshelf").hexdigest(),
        "kindle_reader.png": hashlib.sha256(b"shot-kindle-reader").hexdigest(),
        "android_settings.png": hashlib.sha256(b"shot-android-settings").hexdigest(),
    }
    manifest = {
        "schema_version": 2,
        "screenshots": [{"path": name, "sha256": digest} for name, digest in shots.items()],
    }
    manifest_path = directory / "visual_manifest.json"
    manifest_path.write_text(json.dumps(manifest, indent=2), encoding="utf-8")
    return manifest_path, shots


def _build_valid_audit_report(shots: dict[str, str], *, use_prefix_for_first: bool = True) -> str:
    items = list(shots.items())
    shot_lines = []
    for idx, (name, sha) in enumerate(items):
        shown = sha[:12] if (use_prefix_for_first and idx == 0) else sha
        shot_lines.append(f"- [x] `{name}` sha256=`{shown}` (0 FAIL / 0 failed)")
    return "\n".join(
        [
            "# 3-Platform Visual Audit Report",
            "",
            "## Screenshot Hashes",
            *shot_lines,
            "",
            "## 7-Dimension Inspection",
            "- [x] D1 (维度 1): Layout & safe area — PASS (0 FAIL)",
            "- [x] D2 (维度 2): Contrast & grayscale dithering — PASS",
            "- [x] D3 (维度 3): Typography & CJK legibility — PASS",
            "- [x] D4 (维度 4): Cover aspect ratio & borders — PASS",
            "- [x] D5 (维度 5): Reader page fit & RTL parity — PASS",
            "- [x] D6 (维度 6): Modal/drawer z-order & focus — PASS",
            "- [x] D7 (维度 7): 0 failed assertions & zero clipping — PASS",
            "",
            "## Sign-Off",
            "- 一级审查（Neon）: PASS | Job ID: `account-1-20261221-120000-abcdef`",
            "- 二级复核（主控 / Coordinator）: 批准放行 (APPROVED)",
            "",
        ]
    )


class TestComputeRequiredGates(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory(prefix="ko-test-gates-")
        self.repo = Path(self.tmp.name) / "repo"
        self.repo.mkdir()
        _populate_mini_plugin_repo(self.repo, version="0.1.0", include_kobo_shim=True)
        self.c1 = _commit_all(self.repo, "initial plugin baseline")

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def _run_compute(self, *extra_args: str, check: bool = True) -> subprocess.CompletedProcess[str]:
        env = dict(os.environ)
        env["KO_AUTO_BASE_SKIP_GH"] = "1"
        return _run(
            [sys.executable, str(SCRIPTS_DIR / "compute-required-gates.py"), "--repo", str(self.repo), *extra_args],
            cwd=self.repo,
            env=env,
            check=check,
        )

    def test_empty_tree_first_release_triggers_all_five_gates(self) -> None:
        proc = self._run_compute("--auto-base", "--json")
        data = json.loads(proc.stdout)
        self.assertEqual(data["base_source"], "empty_tree")
        self.assertEqual(data["base_sha"], ga.EMPTY_TREE_SHA)
        self.assertEqual(data["required_gates"], list(ga.GATE_ORDER))
        self.assertEqual(data["required_gcp_stages"], list(ga.GCP_STAGE_ORDER))

    def test_docs_only_change_triggers_only_fast_ci(self) -> None:
        _write(self.repo / "docs" / "NOTES.md", "# Docs only\n")
        c2 = _commit_all(self.repo, "docs update")
        proc = self._run_compute("--base", self.c1, "--head", c2, "--json")
        data = json.loads(proc.stdout)
        self.assertEqual(data["required_gates"], ["fast_ci"])
        self.assertEqual(data["required_gcp_stages"], [])

    def test_spec_lua_change_does_not_falsely_match_root_lua_rule(self) -> None:
        _write(self.repo / "spec" / "extra_spec.lua", "describe('x', function() end)\n")
        c2 = _commit_all(self.repo, "test-only lua")
        proc = self._run_compute("--base", self.c1, "--head", c2, "--json")
        data = json.loads(proc.stdout)
        self.assertEqual(data["required_gates"], ["fast_ci"])
        self.assertEqual(data["required_gcp_stages"], [])

    def test_kobo_shim_change_triggers_visual_and_c_shim_asan_only(self) -> None:
        _write(self.repo / "scripts" / "kobo-shim" / "fb_shim.c", "int kobo_shim_stub(void) { return 1; }\n")
        c2 = _commit_all(self.repo, "update kobo shim")
        proc = self._run_compute("--base", self.c1, "--head", c2, "--json")
        data = json.loads(proc.stdout)
        self.assertEqual(
            data["required_gates"],
            ["fast_ci", "eink_3platform_real_visual", "gcp_arm64_heavy"],
        )
        self.assertEqual(data["required_gcp_stages"], ["c-shim-asan"])

    def test_fuzz_change_triggers_fuzz_soak_and_arm64_fuzz_lowram(self) -> None:
        _write(self.repo / "scripts" / "fuzz" / "seed.lua", "return {}\n")
        c2 = _commit_all(self.repo, "add fuzz seed")
        proc = self._run_compute("--base", self.c1, "--head", c2, "--json")
        data = json.loads(proc.stdout)
        self.assertEqual(
            data["required_gates"],
            ["fast_ci", "lua_ffi_fuzz_soak", "gcp_arm64_heavy"],
        )
        self.assertEqual(data["required_gcp_stages"], ["arm64-lua-fuzz", "arm64-lowram-soak"])

    def test_net_transport_change_triggers_all_five_gates_and_lua_android_gcp_stages(self) -> None:
        _write(
            self.repo / "net" / "http_transport.lua",
            "local M = {}\nM.TRANSPORT_REV = 2\nreturn M\n",
        )
        c2 = _commit_all(self.repo, "update net/http_transport.lua")
        proc = self._run_compute("--base", self.c1, "--head", c2, "--json")
        data = json.loads(proc.stdout)
        self.assertEqual(data["required_gates"], list(ga.GATE_ORDER))
        self.assertEqual(
            data["required_gcp_stages"],
            [
                "arm64-lua-fuzz",
                "arm64-lowram-soak",
                "arm64-eink-resource-matrix",
                "arm64-android14-apk",
            ],
        )
        self.assertNotIn("c-shim-asan", data["required_gcp_stages"])

    def test_heavy_verify_script_only_triggers_resource_matrix_stage(self) -> None:
        _write(self.repo / "scripts" / "heavy-verify" / "run-all.sh", "#!/usr/bin/env bash\necho ok\n")
        c2 = _commit_all(self.repo, "touch heavy-verify/run-all.sh")
        proc = self._run_compute("--base", self.c1, "--head", c2, "--json")
        data = json.loads(proc.stdout)
        self.assertEqual(data["required_gates"], ["fast_ci", "gcp_arm64_heavy"])
        self.assertEqual(data["required_gcp_stages"], ["arm64-eink-resource-matrix"])

    def test_ui_theme_change_does_not_trigger_arm64_lua_fuzz_or_soak(self) -> None:
        _write(self.repo / "ui" / "theme.lua", "local M = {}\nM.REV = 2\nreturn M\n")
        c2 = _commit_all(self.repo, "update ui/theme.lua")
        proc = self._run_compute("--base", self.c1, "--head", c2, "--json")
        data = json.loads(proc.stdout)
        self.assertEqual(
            data["required_gcp_stages"],
            ["arm64-eink-resource-matrix", "arm64-android14-apk"],
        )
        self.assertNotIn("arm64-lua-fuzz", data["required_gcp_stages"])
        self.assertNotIn("arm64-lowram-soak", data["required_gcp_stages"])
        self.assertNotIn("c-shim-asan", data["required_gcp_stages"])

    def test_verify_receipts_json_exposes_pending_gates_and_pending_gcp_stages(self) -> None:
        receipts = Path(self.tmp.name) / "cli_receipts"
        # Initially missing all 5 gates and all 5 GCP stages.
        proc0 = self._run_compute(
            "--auto-base", "--verify-receipts", "--receipts-dir", str(receipts), "--json", check=False
        )
        self.assertEqual(proc0.returncode, 1)
        d0 = json.loads(proc0.stdout)
        self.assertEqual(d0["pending_gates"], list(ga.GATE_ORDER))
        self.assertEqual(d0["pending_gcp_stages"], list(ga.GCP_STAGE_ORDER))
        self.assertEqual(d0["verification"]["missing_gcp_stages"], list(ga.GCP_STAGE_ORDER))

        # Record partial GCP stages (2 of 5) + fast_ci + dist_package_integrity + lua_ffi_fuzz_soak.
        ga.record_gate_receipt(self.repo, "fast_ci", runner="scripts/verify-fast-ci.sh", receipts_dir=receipts)
        ga.record_gate_receipt(
            self.repo, "dist_package_integrity", runner="scripts/verify-dist-package.py", receipts_dir=receipts
        )
        ga.record_gate_receipt(
            self.repo, "lua_ffi_fuzz_soak", runner="scripts/fuzz/run-fuzz-and-soak.sh", receipts_dir=receipts
        )
        ga.record_gate_receipt(
            self.repo,
            "gcp_arm64_heavy",
            runner="run-koplugin-heavy-verify",
            receipts_dir=receipts,
            cleanup_verified=True,
            stages=["c-shim-asan", "arm64-lua-fuzz"],
        )
        proc1 = self._run_compute(
            "--auto-base", "--verify-receipts", "--receipts-dir", str(receipts), "--json", check=False
        )
        self.assertEqual(proc1.returncode, 1)
        d1 = json.loads(proc1.stdout)
        self.assertEqual(d1["pending_gates"], ["eink_3platform_real_visual", "gcp_arm64_heavy"])
        self.assertEqual(
            d1["pending_gcp_stages"],
            ["arm64-lowram-soak", "arm64-eink-resource-matrix", "arm64-android14-apk"],
        )
        self.assertEqual(d1["verification"]["missing_gcp_stages"], d1["pending_gcp_stages"])

        # Complete remaining 3 GCP stages + promoted visual audit -> pending_gates == [] and pending_gcp_stages == []!
        ga.record_gate_receipt(
            self.repo,
            "gcp_arm64_heavy",
            runner="run-koplugin-heavy-verify",
            receipts_dir=receipts,
            cleanup_verified=True,
            stages=["arm64-lowram-soak", "arm64-eink-resource-matrix", "arm64-android14-apk"],
        )
        art_dir = Path(self.tmp.name) / "cli_art"
        art_dir.mkdir(exist_ok=True)
        mpath, shots = _make_visual_manifest(art_dir)
        ga.record_gate_receipt(
            self.repo,
            "eink_3platform_real_visual",
            status="PARTIAL",
            runner="verify-koplugin-real-e2e",
            receipts_dir=receipts,
            visual_manifest_path=mpath,
        )
        rpath = art_dir / "audit.md"
        rpath.write_text(_build_valid_audit_report(shots), encoding="utf-8")
        ga.promote_visual_audit_receipt(self.repo, rpath, receipts_dir=receipts)

        proc2 = self._run_compute(
            "--auto-base", "--verify-receipts", "--receipts-dir", str(receipts), "--json", check=False
        )
        self.assertEqual(proc2.returncode, 0, proc2.stdout + proc2.stderr)
        d2 = json.loads(proc2.stdout)
        self.assertEqual(d2["pending_gates"], [])
        self.assertEqual(d2["pending_gcp_stages"], [])
        self.assertEqual(d2["verification"]["missing_gcp_stages"], [])

    def test_include_release_gates_forces_all_gates_and_stages(self) -> None:
        _write(self.repo / "docs" / "NOTES.md", "# Docs only\n")
        c2 = _commit_all(self.repo, "docs update")
        proc = self._run_compute("--base", self.c1, "--head", c2, "--include-release-gates", "--json")
        data = json.loads(proc.stdout)
        self.assertEqual(data["required_gates"], list(ga.GATE_ORDER))
        self.assertEqual(data["required_gcp_stages"], list(ga.GCP_STAGE_ORDER))

    def test_no_manual_record_receipt_cli_backdoor(self) -> None:
        proc = self._run_compute("--record-receipt", "fast_ci", check=False)
        self.assertEqual(proc.returncode, 2)
        self.assertIn("unrecognized arguments", proc.stderr)


class TestGateAttestationHmacAndInheritance(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory(prefix="ko-test-attest-")
        self.root = Path(self.tmp.name)
        self.repo = self.root / "repo"
        self.receipts = self.root / "receipts"
        self.repo.mkdir()
        _populate_mini_plugin_repo(self.repo, version="0.1.0", include_kobo_shim=True)
        self.c1 = _commit_all(self.repo, "baseline c1")

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def test_permissions_dirty_guard_and_hmac_tamper_detection(self) -> None:
        # Dirty worktree must be rejected by default
        _write(self.repo / "docs" / "UNTRACKED.md", "dirty\n")
        with self.assertRaises(ga.DirtyWorktreeError):
            ga.record_gate_receipt(
                self.repo,
                "fast_ci",
                runner="scripts/verify-fast-ci.sh",
                receipts_dir=self.receipts,
            )
        (self.repo / "docs" / "UNTRACKED.md").unlink()

        # Clean issuance works and sets 0700/0600 permissions
        ga.record_gate_receipt(
            self.repo,
            "fast_ci",
            runner="scripts/verify-fast-ci.sh",
            receipts_dir=self.receipts,
        )
        dir_mode = stat.S_IMODE(self.receipts.stat().st_mode)
        key_mode = stat.S_IMODE((self.receipts / ".hmac_key").stat().st_mode)
        rcpt_path = self.receipts / f"{self.c1}.json"
        rcpt_mode = stat.S_IMODE(rcpt_path.stat().st_mode)
        self.assertEqual(dir_mode, 0o700)
        self.assertEqual(key_mode, 0o600)
        self.assertEqual(rcpt_mode, 0o600)

        # Valid receipt passes verification
        ver = ga.verify_receipts(self.repo, ["fast_ci"], [], receipts_dir=self.receipts)
        self.assertTrue(ver["ok"])

        # Tampering any field in receipt immediately fails verification
        raw = json.loads(rcpt_path.read_text(encoding="utf-8"))
        raw["gates"]["fast_ci"]["runner"] = "tampered-runner"
        rcpt_path.write_text(json.dumps(raw, indent=2), encoding="utf-8")
        ver_tampered = ga.verify_receipts(self.repo, ["fast_ci"], [], receipts_dir=self.receipts)
        self.assertFalse(ver_tampered["ok"])
        self.assertTrue(ver_tampered["errors"])

        # Re-issue cleanly in a fresh receipts dir and test tampering .hmac_key
        rdir2 = self.root / "receipts2"
        ga.record_gate_receipt(
            self.repo,
            "fast_ci",
            runner="scripts/verify-fast-ci.sh",
            receipts_dir=rdir2,
        )
        self.assertTrue(ga.verify_receipts(self.repo, ["fast_ci"], [], receipts_dir=rdir2)["ok"])
        (rdir2 / ".hmac_key").write_text("0" * 64 + "\n", encoding="utf-8")
        ver_bad_key = ga.verify_receipts(self.repo, ["fast_ci"], [], receipts_dir=rdir2)
        self.assertFalse(ver_bad_key["ok"])
        self.assertTrue(ver_bad_key["errors"])

    def test_exact_head_non_inheritance_and_anti_shadowing_inheritance(self) -> None:
        # Issue fast_ci, dist_package_integrity, and lua_ffi_fuzz_soak on c1
        ga.record_gate_receipt(self.repo, "fast_ci", runner="scripts/verify-fast-ci.sh", receipts_dir=self.receipts)
        ga.record_gate_receipt(
            self.repo, "dist_package_integrity", runner="scripts/verify-dist-package.py", receipts_dir=self.receipts
        )
        ga.record_gate_receipt(
            self.repo, "lua_ffi_fuzz_soak", runner="scripts/run-fuzz-and-soak.sh", receipts_dir=self.receipts
        )

        # c2 touches only docs/ -> fast_ci & dist_package_integrity MUST NOT inherit, lua_ffi_fuzz_soak MUST inherit
        _write(self.repo / "docs" / "CHANGELOG.md", "notes\n")
        c2 = _commit_all(self.repo, "docs only c2")

        ver_c2 = ga.verify_receipts(
            self.repo,
            ["fast_ci", "dist_package_integrity", "lua_ffi_fuzz_soak"],
            [],
            receipts_dir=self.receipts,
            head_ref=c2,
        )
        self.assertFalse(ver_c2["ok"])
        self.assertFalse(ver_c2["gates"]["fast_ci"]["covered"])
        self.assertFalse(ver_c2["gates"]["dist_package_integrity"]["covered"])
        self.assertTrue(ver_c2["gates"]["lua_ffi_fuzz_soak"]["covered"])
        self.assertEqual(ver_c2["gates"]["lua_ffi_fuzz_soak"]["source"], "ancestor")
        self.assertEqual(ver_c2["gates"]["lua_ffi_fuzz_soak"]["source_commit"], self.c1)

        # c3 touches controlled Lua file -> lua_ffi_fuzz_soak inheritance MUST immediately invalidate
        _write(self.repo / "main.lua", "local M = {}\nM.TEST_CONST = 42\nM.CHANGED = true\nreturn M\n")
        c3 = _commit_all(self.repo, "touch main.lua c3")
        ver_c3 = ga.verify_receipts(
            self.repo,
            ["lua_ffi_fuzz_soak"],
            [],
            receipts_dir=self.receipts,
            head_ref=c3,
        )
        self.assertFalse(ver_c3["ok"])
        self.assertFalse(ver_c3["gates"]["lua_ffi_fuzz_soak"]["covered"])

        # Anti-shadowing: c4 reverts main.lua back + edits docs; c1 MUST STILL NOT be inherited because c3 touched main.lua
        _write(self.repo / "main.lua", "local M = {}\nM.TEST_CONST = 42\nreturn M\n")
        _write(self.repo / "docs" / "CHANGELOG.md", "notes 2\n")
        c4 = _commit_all(self.repo, "revert main.lua in c4")
        ver_c4 = ga.verify_receipts(
            self.repo,
            ["lua_ffi_fuzz_soak"],
            [],
            receipts_dir=self.receipts,
            head_ref=c4,
        )
        self.assertFalse(ver_c4["ok"])
        self.assertFalse(ver_c4["gates"]["lua_ffi_fuzz_soak"]["covered"])


class TestVisualAuditAndGcpHeavy(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory(prefix="ko-test-vis-gcp-")
        self.root = Path(self.tmp.name)
        self.repo = self.root / "repo"
        self.receipts = self.root / "receipts"
        self.artifacts = self.root / "artifacts"
        self.repo.mkdir()
        self.artifacts.mkdir()
        _populate_mini_plugin_repo(self.repo, version="0.1.0", include_kobo_shim=True)
        self.c1 = _commit_all(self.repo, "baseline c1")

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def test_visual_audit_partial_to_pass_mechanical_checks(self) -> None:
        manifest_path, shots = _make_visual_manifest(self.artifacts)

        # Direct PASS issuance must be refused
        with self.assertRaises(ga.GateAttestationError):
            ga.record_gate_receipt(
                self.repo,
                "eink_3platform_real_visual",
                status="PASS",
                runner="scripts/verify-koplugin-real-e2e.sh",
                receipts_dir=self.receipts,
                visual_manifest_path=manifest_path,
            )

        # Record PARTIAL receipt bound to visual_manifest.json
        ga.record_gate_receipt(
            self.repo,
            "eink_3platform_real_visual",
            status="PARTIAL",
            runner="scripts/verify-koplugin-real-e2e.sh",
            receipts_dir=self.receipts,
            visual_manifest_path=manifest_path,
        )
        ver_partial = ga.verify_receipts(
            self.repo, ["eink_3platform_real_visual"], [], receipts_dir=self.receipts
        )
        self.assertFalse(ver_partial["ok"])
        self.assertEqual(ver_partial["gates"]["eink_3platform_real_visual"]["status"], "PARTIAL")

        valid_text = _build_valid_audit_report(shots, use_prefix_for_first=True)

        # 1. Missing 1 screenshot SHA-256 -> reject
        missing_shot_sha = shots["android_settings.png"]
        r_missing_shot = self.artifacts / "missing_shot.md"
        r_missing_shot.write_text(valid_text.replace(missing_shot_sha, "deadbeef" * 8), encoding="utf-8")
        with self.assertRaises(ga.VisualAuditError) as ctx:
            ga.promote_visual_audit_receipt(self.repo, r_missing_shot, receipts_dir=self.receipts)
        self.assertIn("android_settings.png", str(ctx.exception))

        # 2. Unchecked checkbox '- [ ]' -> reject
        r_unchecked = self.artifacts / "unchecked.md"
        r_unchecked.write_text(valid_text + "\n- [ ] pending item\n", encoding="utf-8")
        with self.assertRaises(ga.VisualAuditError) as ctx:
            ga.promote_visual_audit_receipt(self.repo, r_unchecked, receipts_dir=self.receipts)
        self.assertIn("unchecked checkbox", str(ctx.exception))

        # 3. Blocking words (TBD / 未通过) -> reject
        for bad_word in ("TBD", "未通过", "REJECTED", "尚未通过", "待审", "拒绝放行", "1 FAIL"):
            r_bad = self.artifacts / f"bad_{abs(hash(bad_word))}.md"
            r_bad.write_text(valid_text + f"\nNote: {bad_word}\n", encoding="utf-8")
            with self.assertRaises(ga.VisualAuditError):
                ga.promote_visual_audit_receipt(self.repo, r_bad, receipts_dir=self.receipts)

        # 4. Missing Tier-2 Coordinator sign-off -> reject
        r_no_t2 = self.artifacts / "no_t2.md"
        no_t2_lines = [ln for ln in valid_text.splitlines() if "二级复核" not in ln]
        r_no_t2.write_text("\n".join(no_t2_lines), encoding="utf-8")
        with self.assertRaises(ga.VisualAuditError) as ctx:
            ga.promote_visual_audit_receipt(self.repo, r_no_t2, receipts_dir=self.receipts)
        self.assertIn("Tier-2", str(ctx.exception))

        # 5. Missing Tier-1 Job ID -> reject
        r_no_t1 = self.artifacts / "no_t1.md"
        r_no_t1.write_text(valid_text.replace("Job ID: `account-1-20261221-120000-abcdef`", ""), encoding="utf-8")
        with self.assertRaises(ga.VisualAuditError) as ctx:
            ga.promote_visual_audit_receipt(self.repo, r_no_t1, receipts_dir=self.receipts)
        self.assertIn("Tier-1", str(ctx.exception))

        # 6. Missing dimension D7 -> reject
        r_no_d7 = self.artifacts / "no_d7.md"
        no_d7_lines = [ln for ln in valid_text.splitlines() if "D7" not in ln]
        r_no_d7.write_text("\n".join(no_d7_lines), encoding="utf-8")
        with self.assertRaises(ga.VisualAuditError) as ctx:
            ga.promote_visual_audit_receipt(self.repo, r_no_d7, receipts_dir=self.receipts)
        self.assertIn("D7", str(ctx.exception))

        # 7. Complete valid 7-dim report with benign "0 FAIL / 0 failed" + dual sign-off + 100% hashes -> PASS!
        r_valid = self.artifacts / "valid_audit.md"
        r_valid.write_text(valid_text, encoding="utf-8")
        promoted = ga.promote_visual_audit_receipt(self.repo, r_valid, receipts_dir=self.receipts)
        vis_entry = promoted["gates"]["eink_3platform_real_visual"]
        self.assertEqual(vis_entry["status"], "PASS")
        self.assertEqual(
            vis_entry["visual_audit_report_sha256"],
            hashlib.sha256(r_valid.read_bytes()).hexdigest(),
        )
        self.assertTrue(vis_entry["visual_audit_signed_at"])

        ver_pass = ga.verify_receipts(
            self.repo, ["eink_3platform_real_visual"], [], receipts_dir=self.receipts
        )
        self.assertTrue(ver_pass["ok"])

        # Subsequent docs-only commit can inherit promoted PASS receipt
        _write(self.repo / "docs" / "MORE.md", "docs\n")
        c2 = _commit_all(self.repo, "docs only c2")
        ver_inh = ga.verify_receipts(
            self.repo, ["eink_3platform_real_visual"], [], receipts_dir=self.receipts, head_ref=c2
        )
        self.assertTrue(ver_inh["ok"])
        self.assertEqual(ver_inh["gates"]["eink_3platform_real_visual"]["source"], "ancestor")

    def test_gcp_arm64_heavy_cleanup_and_stage_accumulation_and_inheritance(self) -> None:
        # cleanup_verified=False MUST be rejected
        with self.assertRaises(ga.GateAttestationError):
            ga.record_gate_receipt(
                self.repo,
                "gcp_arm64_heavy",
                runner="scripts/run-koplugin-heavy-verify.sh",
                receipts_dir=self.receipts,
                cleanup_verified=False,
                stages=["arm64-lua-fuzz"],
            )

        # Round 1: 2 stages -> PARTIAL
        doc1 = ga.record_gate_receipt(
            self.repo,
            "gcp_arm64_heavy",
            runner="scripts/run-koplugin-heavy-verify.sh",
            receipts_dir=self.receipts,
            cleanup_verified=True,
            stages=["arm64-lua-fuzz", "c-shim-asan"],
        )
        self.assertEqual(doc1["gates"]["gcp_arm64_heavy"]["status"], "PARTIAL")
        ver1 = ga.verify_receipts(
            self.repo, ["gcp_arm64_heavy"], list(ga.GCP_STAGE_ORDER), receipts_dir=self.receipts
        )
        self.assertFalse(ver1["ok"])
        self.assertEqual(
            ver1["gates"]["gcp_arm64_heavy"]["missing_stages"],
            ["arm64-lowram-soak", "arm64-eink-resource-matrix", "arm64-android14-apk"],
        )
        self.assertEqual(
            ver1["missing_gcp_stages"],
            ["arm64-lowram-soak", "arm64-eink-resource-matrix", "arm64-android14-apk"],
        )

        # Round 2: remaining 3 stages on same commit -> auto-merged to PASS!
        doc2 = ga.record_gate_receipt(
            self.repo,
            "gcp_arm64_heavy",
            runner="scripts/run-koplugin-heavy-verify.sh",
            receipts_dir=self.receipts,
            cleanup_verified=True,
            stages=["arm64-lowram-soak", "arm64-eink-resource-matrix", "arm64-android14-apk"],
        )
        self.assertEqual(doc2["gates"]["gcp_arm64_heavy"]["status"], "PASS")
        self.assertEqual(
            sorted(doc2["gates"]["gcp_arm64_heavy"]["stages"].keys()),
            sorted(ga.GCP_STAGE_ORDER),
        )
        ver2 = ga.verify_receipts(
            self.repo, ["gcp_arm64_heavy"], list(ga.GCP_STAGE_ORDER), receipts_dir=self.receipts
        )
        self.assertTrue(ver2["ok"])
        self.assertEqual(ver2["missing_gcp_stages"], [])

        # Child commit edits only kobo-shim -> c-shim-asan invalidates, other 4 inherit!
        _write(self.repo / "scripts" / "kobo-shim" / "fb_shim.c", "int kobo_shim_stub(void) { return 2; }\n")
        c2 = _commit_all(self.repo, "edit kobo-shim")
        ver_c2_before = ga.verify_receipts(
            self.repo, ["gcp_arm64_heavy"], list(ga.GCP_STAGE_ORDER), receipts_dir=self.receipts, head_ref=c2
        )
        self.assertFalse(ver_c2_before["ok"])
        self.assertEqual(ver_c2_before["gates"]["gcp_arm64_heavy"]["missing_stages"], ["c-shim-asan"])
        self.assertEqual(ver_c2_before["missing_gcp_stages"], ["c-shim-asan"])

        # Record ONLY c-shim-asan on c2 -> mixed (head + ancestor) passes all 5 stages!
        ga.record_gate_receipt(
            self.repo,
            "gcp_arm64_heavy",
            runner="scripts/run-koplugin-heavy-verify.sh",
            receipts_dir=self.receipts,
            cleanup_verified=True,
            stages=["c-shim-asan"],
        )
        ver_c2_after = ga.verify_receipts(
            self.repo, ["gcp_arm64_heavy"], list(ga.GCP_STAGE_ORDER), receipts_dir=self.receipts, head_ref=c2
        )
        self.assertTrue(ver_c2_after["ok"])
        self.assertEqual(ver_c2_after["gates"]["gcp_arm64_heavy"]["source"], "mixed")
        self.assertEqual(ver_c2_after["missing_gcp_stages"], [])


class TestDistPackageAndPrivacyScan(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory(prefix="ko-test-dist-priv-")
        self.root = Path(self.tmp.name)
        self.repo = self.root / "repo"
        self.repo.mkdir()
        _populate_mini_plugin_repo(self.repo, version="0.1.0", include_kobo_shim=False)
        self.c1 = _commit_all(self.repo, "baseline c1")

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def test_verify_dist_package_accepts_clean_zip_and_rejects_polluted_zips(self) -> None:
        clean_zip = self.root / "clean.zip"
        _run(["bash", str(self.repo / "scripts" / "package-zip.sh"), str(clean_zip)], cwd=self.repo, check=True)

        # Clean zip passes
        ok_proc = _run(
            [
                sys.executable,
                str(self.repo / "scripts" / "verify-dist-package.py"),
                "--repo",
                str(self.repo),
                "--zip-path",
                str(clean_zip),
                "--no-receipt",
            ],
            cwd=self.repo,
        )
        self.assertEqual(ok_proc.returncode, 0, ok_proc.stderr)

        # Helper to append a polluted entry to a copy of clean_zip
        def verify_with_extra(arcname: str, payload: bytes) -> subprocess.CompletedProcess[str]:
            bad_zip = self.root / f"bad_{abs(hash(arcname))}.zip"
            shutil.copyfile(clean_zip, bad_zip)
            with zipfile.ZipFile(bad_zip, "a") as zf:
                zf.writestr(arcname, payload)
            return _run(
                [
                    sys.executable,
                    str(self.repo / "scripts" / "verify-dist-package.py"),
                    "--repo",
                    str(self.repo),
                    "--zip-path",
                    str(bad_zip),
                    "--no-receipt",
                ],
                cwd=self.repo,
            )

        # Polluted with spec/ -> blocked
        res_spec = verify_with_extra("mangaalpha.koplugin/spec/leak_spec.lua", b"-- leaked\n")
        self.assertNotEqual(res_spec.returncode, 0)
        self.assertIn("spec", res_spec.stderr)

        # Polluted with .so binary -> blocked
        res_so = verify_with_extra("mangaalpha.koplugin/libnative.so", b"\x7fELF")
        self.assertNotEqual(res_so.returncode, 0)
        self.assertIn(".so", res_so.stderr)

        # Polluted with hidden file -> blocked
        res_hidden = verify_with_extra("mangaalpha.koplugin/.DS_Store", b"junk")
        self.assertNotEqual(res_hidden.returncode, 0)
        self.assertIn("hidden", res_hidden.stderr.lower())

        # Polluted with selftest_canary -> blocked
        res_canary = verify_with_extra("mangaalpha.koplugin/selftest_canary.lua", b"return 1\n")
        self.assertNotEqual(res_canary.returncode, 0)
        self.assertIn("selftest_canary", res_canary.stderr)

        # Existing zip with file content SHA-256 drift -> blocked
        drifted_zip = self.root / "drifted.zip"
        with zipfile.ZipFile(clean_zip, "r") as zin, zipfile.ZipFile(drifted_zip, "w") as zout:
            for zi in zin.infolist():
                data = zin.read(zi.filename)
                if zi.filename == "mangaalpha.koplugin/README.md":
                    data = b"# drifted content\n"
                zout.writestr(zi, data)
        res_drift = _run(
            [
                sys.executable,
                str(self.repo / "scripts" / "verify-dist-package.py"),
                "--repo",
                str(self.repo),
                "--zip-path",
                str(drifted_zip),
                "--no-receipt",
            ],
            cwd=self.repo,
        )
        self.assertNotEqual(res_drift.returncode, 0)
        self.assertIn("drift", res_drift.stderr.lower())

        # Deprecated `name` field in _meta.lua -> blocked
        _write(
            self.repo / "_meta.lua",
            'local _ = function(s) return s end\n'
            'return {\n'
            '    name = "mangaalpha",\n'
            '    fullname = _("MangaAlpha"),\n'
            '    description = _("Test"),\n'
            '    version = "0.1.0",\n'
            '}\n',
        )
        res_deprecated_name = _run(
            [
                sys.executable,
                str(self.repo / "scripts" / "verify-dist-package.py"),
                "--repo",
                str(self.repo),
                "--no-receipt",
            ],
            cwd=self.repo,
        )
        self.assertNotEqual(res_deprecated_name.returncode, 0)
        self.assertIn("deprecated 'name'", res_deprecated_name.stderr)

    def test_authoritative_runners_issue_verified_receipts_and_freeze_check(self) -> None:
        receipts_dir = self.root / "runner_receipts"
        shutil.copy2(REPO_ROOT / "scripts" / "verify-fast-ci.sh", self.repo / "scripts" / "verify-fast-ci.sh")
        _write(
            self.repo / "scripts" / "test_gates_and_privacy.py",
            "import unittest\nclass MiniOk(unittest.TestCase):\n    def test_ok(self): self.assertTrue(True)\n",
        )
        c2 = _commit_all(self.repo, "add verify-fast-ci and mini test")

        env = dict(os.environ)
        env["KO_PRIVACY_DENYLIST"] = str(self.root / "no-such-denylist.txt")
        env["KO_AUTO_BASE_SKIP_GH"] = "1"

        # 1. verify-fast-ci.sh issues fast_ci=PASS receipt on clean worktree
        p_fast = _run(
            [
                "bash",
                str(self.repo / "scripts" / "verify-fast-ci.sh"),
                "--repo",
                str(self.repo),
                "--receipts-dir",
                str(receipts_dir),
                "--freeze-check",
                self.c1,
            ],
            cwd=self.repo,
            env=env,
        )
        self.assertEqual(p_fast.returncode, 0, f"STDOUT:\n{p_fast.stdout}\nSTDERR:\n{p_fast.stderr}")

        # 2. verify-dist-package.py issues dist_package_integrity=PASS receipt and --rebuild writes zip
        out_zip = self.repo / "dist" / "mangaalpha.koplugin.zip"
        p_dist = _run(
            [
                sys.executable,
                str(self.repo / "scripts" / "verify-dist-package.py"),
                "--repo",
                str(self.repo),
                "--zip-path",
                str(out_zip),
                "--receipts-dir",
                str(receipts_dir),
                "--rebuild",
            ],
            cwd=self.repo,
            env=env,
        )
        self.assertEqual(p_dist.returncode, 0, p_dist.stderr)
        self.assertTrue(out_zip.is_file())

        ver = ga.verify_receipts(
            self.repo,
            ["fast_ci", "dist_package_integrity"],
            [],
            receipts_dir=receipts_dir,
            head_ref=c2,
        )
        self.assertTrue(ver["ok"], json.dumps(ver, indent=2))

        # 3. --freeze-check fails if a frozen Lua file is modified
        _write(self.repo / "main.lua", "local M = {}\nM.TEST_CONST = 42\nM.MUTATED = 1\nreturn M\n")
        p_freeze_fail = _run(
            [
                "bash",
                str(self.repo / "scripts" / "verify-fast-ci.sh"),
                "--repo",
                str(self.repo),
                "--no-receipt",
                "--freeze-check",
                self.c1,
            ],
            cwd=self.repo,
            env=env,
        )
        self.assertNotEqual(p_freeze_fail.returncode, 0)

    def test_privacy_scan_optional_denylist_and_ci_degradation(self) -> None:
        canary = "SYNTHETIC_DENY_" + "CANARY_98765"
        denylist = self.root / "denylist.txt"
        denylist.write_text(f"# test denylist\n{canary}\n", encoding="utf-8")

        # Clean repo passes with denylist
        env_with = dict(os.environ, KO_PRIVACY_DENYLIST=str(denylist))
        p_ok = _run(
            [sys.executable, str(self.repo / "scripts" / "privacy-scan.py"), "--repo", str(self.repo)],
            cwd=self.repo,
            env=env_with,
        )
        self.assertEqual(p_ok.returncode, 0, p_ok.stderr)

        # Committing the canary term is detected when denylist is loaded
        _write(self.repo / "docs" / "LEAK.md", f"oops {canary} leaked\n")
        _commit_all(self.repo, "add canary")
        p_fail = _run(
            [sys.executable, str(self.repo / "scripts" / "privacy-scan.py"), "--repo", str(self.repo)],
            cwd=self.repo,
            env=env_with,
        )
        self.assertNotEqual(p_fail.returncode, 0)
        self.assertIn("denylist:literal", p_fail.stderr)

        # Missing denylist file (CI environment) gracefully degrades to generic rules
        env_missing = dict(os.environ, KO_PRIVACY_DENYLIST=str(self.root / "nonexistent-denylist.txt"))
        p_ci = _run(
            [sys.executable, str(self.repo / "scripts" / "privacy-scan.py"), "--repo", str(self.repo)],
            cwd=self.repo,
            env=env_missing,
        )
        self.assertEqual(p_ci.returncode, 0, p_ci.stderr)


class TestPrePushHookEndToEnd(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory(prefix="ko-test-prepush-")
        self.root = Path(self.tmp.name)
        self.repo = self.root / "repo"
        self.receipts = self.root / "receipts"
        self.artifacts = self.root / "artifacts"
        self.repo.mkdir()
        self.artifacts.mkdir()
        _populate_mini_plugin_repo(self.repo, version="0.1.0", include_kobo_shim=True)
        self.c1 = _commit_all(self.repo, "release 0.1.0 candidate")
        _git(self.repo, "tag", "v0.1.0", self.c1)
        _git(self.repo, "tag", "v0.2.0", self.c1)

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def _run_pre_push(
        self,
        stdin_lines: str,
        *,
        remote_main_sha: str | None = None,
        skip_gh_ci: bool = True,
        extra_path: Path | None = None,
    ) -> subprocess.CompletedProcess[str]:
        env = dict(os.environ)
        env["KO_GATE_RECEIPTS_DIR"] = str(self.receipts)
        env["KO_PRIVACY_DENYLIST"] = str(self.root / "no-such-denylist.txt")
        env["KO_AUTO_BASE_SKIP_GH"] = "1"
        env["KO_PREPUSH_SKIP_GH_CI"] = "1" if skip_gh_ci else "0"
        env["KO_PREPUSH_REMOTE_MAIN_SHA"] = remote_main_sha if remote_main_sha is not None else self.c1
        if extra_path is not None:
            env["PATH"] = f"{extra_path}:{env.get('PATH', '')}"
        return _run(
            ["bash", str(self.repo / "scripts" / "git-hooks" / "pre-push"), "origin"],
            cwd=self.repo,
            env=env,
            stdin_text=stdin_lines,
        )

    def test_branch_push_only_passes_layer1(self) -> None:
        stdin = f"refs/heads/main {self.c1} refs/heads/main {'0' * 40}\n"
        res = self._run_pre_push(stdin)
        self.assertEqual(res.returncode, 0, f"STDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}")

    def test_mixed_branch_and_release_tag_push_blocked(self) -> None:
        stdin = (
            f"refs/heads/main {self.c1} refs/heads/main {'0' * 40}\n"
            f"refs/tags/v0.1.0 {self.c1} refs/tags/v0.1.0 {'0' * 40}\n"
        )
        res = self._run_pre_push(stdin)
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("Lock 1", res.stderr)

    def test_tag_not_matching_remote_main_blocked(self) -> None:
        stdin = f"refs/tags/v0.1.0 {self.c1} refs/tags/v0.1.0 {'0' * 40}\n"
        res = self._run_pre_push(stdin, remote_main_sha="a" * 40)
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("Lock 2", res.stderr)

    def test_meta_version_mismatch_blocked(self) -> None:
        stdin = f"refs/tags/v0.2.0 {self.c1} refs/tags/v0.2.0 {'0' * 40}\n"
        res = self._run_pre_push(stdin)
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("Lock 3", res.stderr)

    def test_missing_and_partial_receipts_blocked_then_all_five_pass_allowed(self) -> None:
        stdin = f"refs/tags/v0.1.0 {self.c1} refs/tags/v0.1.0 {'0' * 40}\n"

        # 1. Zero receipts -> blocked
        res_empty = self._run_pre_push(stdin)
        self.assertNotEqual(res_empty.returncode, 0)

        # 2. Record 4 PASS + 1 PARTIAL (visual audit not promoted) -> still blocked!
        ga.record_gate_receipt(self.repo, "fast_ci", runner="scripts/verify-fast-ci.sh", receipts_dir=self.receipts)
        ga.record_gate_receipt(
            self.repo, "dist_package_integrity", runner="scripts/verify-dist-package.py", receipts_dir=self.receipts
        )
        ga.record_gate_receipt(
            self.repo, "lua_ffi_fuzz_soak", runner="scripts/run-fuzz-and-soak.sh", receipts_dir=self.receipts
        )
        ga.record_gate_receipt(
            self.repo,
            "gcp_arm64_heavy",
            runner="scripts/run-koplugin-heavy-verify.sh",
            receipts_dir=self.receipts,
            cleanup_verified=True,
            stages=list(ga.GCP_STAGE_ORDER),
        )
        manifest_path, shots = _make_visual_manifest(self.artifacts)
        ga.record_gate_receipt(
            self.repo,
            "eink_3platform_real_visual",
            status="PARTIAL",
            runner="scripts/verify-koplugin-real-e2e.sh",
            receipts_dir=self.receipts,
            visual_manifest_path=manifest_path,
        )

        res_partial = self._run_pre_push(stdin)
        self.assertNotEqual(res_partial.returncode, 0)
        self.assertIn("PARTIAL", res_partial.stdout + res_partial.stderr)

        # 3. Promote visual audit with complete 7-dim dual-signed report -> all 5 gates PASS -> ALLOWED!
        report_path = self.artifacts / "audit_ok.md"
        report_path.write_text(_build_valid_audit_report(shots), encoding="utf-8")
        ga.promote_visual_audit_receipt(self.repo, report_path, receipts_dir=self.receipts)

        res_pass = self._run_pre_push(stdin)
        self.assertEqual(res_pass.returncode, 0, f"STDOUT:\n{res_pass.stdout}\nSTDERR:\n{res_pass.stderr}")
        self.assertIn("All Layer 1 & Layer 2 release guards passed", res_pass.stdout)

        # 4. Verify Lock 4 rejects run_attempt==2 rerun and accepts run_attempt==1 green (using mock gh)
        fake_bin = self.root / "fake_bin"
        fake_bin.mkdir()
        fake_gh = fake_bin / "gh"

        def write_mock_gh(attempt: int) -> None:
            payload = {
                "workflow_runs": [
                    {
                        "id": 99999,
                        "head_sha": self.c1,
                        "status": "completed",
                        "conclusion": "success",
                        "run_attempt": attempt,
                    }
                ]
            }
            fake_gh.write_text(
                f"#!/usr/bin/env bash\ncat <<'JSON'\n{json.dumps(payload)}\nJSON\n",
                encoding="utf-8",
            )
            os.chmod(fake_gh, 0o755)

        write_mock_gh(attempt=2)
        res_rerun = self._run_pre_push(stdin, skip_gh_ci=False, extra_path=fake_bin)
        self.assertNotEqual(res_rerun.returncode, 0)
        self.assertIn("Attempt-1", res_rerun.stderr)

        write_mock_gh(attempt=1)
        res_attempt1 = self._run_pre_push(stdin, skip_gh_ci=False, extra_path=fake_bin)
        self.assertEqual(res_attempt1.returncode, 0, f"STDOUT:\n{res_attempt1.stdout}\nSTDERR:\n{res_attempt1.stderr}")


class VisualGroundtruthAndCommandContractTests(unittest.TestCase):
    def test_authoritative_command_paths_exist_and_match_ops_wrappers(self) -> None:
        self.assertEqual(
            ga.GATE_AUTHORITATIVE_COMMANDS["lua_ffi_fuzz_soak"],
            "bash scripts/fuzz/run-fuzz-and-soak.sh --record-receipt",
        )
        self.assertEqual(
            ga.GATE_AUTHORITATIVE_COMMANDS["eink_3platform_real_visual"],
            "verify-koplugin-real-e2e",
        )
        self.assertEqual(
            ga.GATE_AUTHORITATIVE_COMMANDS["gcp_arm64_heavy"],
            "run-koplugin-heavy-verify --auto",
        )
        self.assertTrue((REPO_ROOT / "scripts/fuzz/run-fuzz-and-soak.sh").is_file())

    def test_visual_verifier_strict_requires_groundtruth_and_preserves_expected_texts(self) -> None:
        verifier = REPO_ROOT / "scripts/e2e/verify-visual-groundtruth.py"
        if not verifier.is_file():
            self.skipTest("verify-visual-groundtruth.py not present")

        import struct
        import zlib

        def make_png_rgb(w: int, h: int) -> bytes:
            raw = bytearray()
            for y in range(h):
                raw.append(0)  # filter None
                for x in range(w):
                    if 20 <= x < 120 and 20 <= y < 120:
                        raw.extend((0, 0, 0))
                    else:
                        raw.extend((255, 255, 255))

            def chunk(ctype: bytes, data: bytes) -> bytes:
                crc = zlib.crc32(ctype + data) & 0xFFFFFFFF
                return struct.pack(">I", len(data)) + ctype + data + struct.pack(">I", crc)

            ihdr = struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)
            return (
                b"\x89PNG\r\n\x1a\n"
                + chunk(b"IHDR", ihdr)
                + chunk(b"IDAT", zlib.compress(bytes(raw)))
                + chunk(b"IEND", b"")
            )

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            sub = root / "desktop_kobo-aura-one-78"
            sub.mkdir()
            (sub / "01_shot.png").write_bytes(make_png_rgb(360, 360))
            manifest_out = root / "visual_manifest.json"

            # Without journey_groundtruth.json, --strict MUST fail closed (P0-1).
            res_missing = subprocess.run(
                [
                    sys.executable,
                    str(verifier),
                    "--input-dir",
                    str(root),
                    "--manifest-out",
                    str(manifest_out),
                    "--strict",
                ],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(res_missing.returncode, 0)
            self.assertIn("missing required journey_groundtruth.json", res_missing.stdout + res_missing.stderr)

            # With journey_groundtruth.json, --strict passes AND preserves expected_texts in visual_manifest.json.
            gt = {
                "schema_version": 2,
                "mode": "full",
                "platform": "desktop",
                "profile": "kobo-aura-one-78",
                "crash_count": 0,
                "screenshots": [
                    {
                        "filename": "01_shot.png",
                        "step": "series_detail",
                        "platform": "desktop",
                        "profile": "kobo-aura-one-78",
                        "expected_texts": ["Sample Title", "Line 1 summary", "Line 2 summary"],
                    }
                ],
            }
            (sub / "journey_groundtruth.json").write_text(json.dumps(gt), encoding="utf-8")
            res_ok = subprocess.run(
                [
                    sys.executable,
                    str(verifier),
                    "--input-dir",
                    str(root),
                    "--manifest-out",
                    str(manifest_out),
                    "--strict",
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(res_ok.returncode, 0, msg=res_ok.stdout + res_ok.stderr)
            manifest = json.loads(manifest_out.read_text(encoding="utf-8"))
            self.assertEqual(len(manifest["screenshots"]), 1)
            self.assertEqual(
                manifest["screenshots"][0]["expected_texts"],
                ["Sample Title", "Line 1 summary", "Line 2 summary"],
            )

    def test_visual_verifier_9_hd_sheets_dual_manifest_and_end_to_end_signoff(self) -> None:
        verifier = REPO_ROOT / "scripts/e2e/verify-visual-groundtruth.py"
        import struct
        import zlib

        def make_png_rgb(w: int, h: int, *, rgbk: bool = False) -> bytes:
            raw = bytearray()
            for y in range(h):
                raw.append(0)
                if rgbk:
                    hw = w // 2
                    if y < h // 2:
                        raw.extend(b"\xff\x00\x00" * hw + b"\x00\xff\x00" * (w - hw))
                    else:
                        raw.extend(b"\x00\x00\xff" * hw + b"\x00\x00\x00" * (w - hw))
                else:
                    if 20 <= y < 120:
                        raw.extend(b"\xff\xff\xff" * 20 + b"\x10\x10\x10" * 100 + b"\xff\xff\xff" * (w - 120))
                    else:
                        raw.extend(b"\xff\xff\xff" * w)

            def chunk(ctype: bytes, data: bytes) -> bytes:
                crc = zlib.crc32(ctype + data) & 0xFFFFFFFF
                return struct.pack(">I", len(data)) + ctype + data + struct.pack(">I", crc)

            ihdr = struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)
            return (
                b"\x89PNG\r\n\x1a\n"
                + chunk(b"IHDR", ihdr)
                + chunk(b"IDAT", zlib.compress(bytes(raw), level=1))
                + chunk(b"IEND", b"")
            )

        png_bw = make_png_rgb(360, 480)
        png_land = make_png_rgb(480, 360)
        png_rgbk = make_png_rgb(360, 360, rgbk=True)

        with tempfile.TemporaryDirectory(prefix="ko-test-9sheets-") as td:
            root = Path(td)
            e2e_out = root / "e2e_out"
            e2e_out.mkdir()

            def add_group(
                dirname: str,
                platform: str,
                profile: str,
                shots: list[tuple[str, str, bytes, list[str], bool]],
                *,
                stack_id: str | None = None,
                cgroup: dict[str, object] | None = None,
            ) -> None:
                d = e2e_out / dirname
                d.mkdir(parents=True, exist_ok=True)
                gt_shots = []
                for fname, step, blob, texts, color_cal in shots:
                    (d / fname).write_bytes(blob)
                    gt_shots.append({
                        "filename": fname,
                        "step": step,
                        "platform": platform,
                        "profile": profile,
                        "stack_id": stack_id,
                        "expected_texts": texts,
                        "expect_color_calibration": color_cal,
                    })
                gt: dict[str, object] = {
                    "schema_version": 2,
                    "mode": "full",
                    "platform": platform,
                    "profile": profile,
                    "stack_id": stack_id,
                    "crash_count": 0,
                    "screenshots": gt_shots,
                }
                if cgroup:
                    gt["ram_tier"] = cgroup.get("ram_tier")
                    gt["expected_ram_tier"] = cgroup.get("expected_ram_tier")
                    gt["swipe_path"] = cgroup.get("swipe_path")
                    gt["expected_swipe_path"] = cgroup.get("expected_swipe_path")
                    (d / "cgroup_metrics.json").write_text(json.dumps(cgroup, indent=2), encoding="utf-8")
                (d / "journey_groundtruth.json").write_text(json.dumps(gt, indent=2), encoding="utf-8")

            # 5 Desktop profiles (with special geometry + EPUB + settings on color-eink-7 / kobo-aura-one-78)
            add_group("desktop_kindle-entry-6", "desktop", "kindle-entry-6", [
                ("01_bookshelf.png", "bookshelf", png_bw, ["Shelf A"], False),
                ("03_reader_page.png", "reader_page", png_bw, [], False),
            ])
            add_group("desktop_kobo-aura-one-78", "desktop", "kobo-aura-one-78", [
                ("01_bookshelf.png", "bookshelf", png_bw, ["Shelf B"], False),
                ("07_bookshelf_settings.png", "bookshelf_settings", png_bw, ["搜索漫画"], False),
                ("08_epub_reader.png", "epub_reader", png_bw, ["第一章 起点"], False),
                ("09_special_geom_p1_upscale.png", "special_geom_p1_upscale", png_bw, [], False),
                ("10_special_geom_p2_spread.png", "special_geom_p2_spread", png_land, [], False),
                ("11_special_geom_p3_tall_strip.png", "special_geom_p3_tall_strip", png_bw, [], False),
            ])
            add_group("desktop_kindle-scribe-10-portrait", "desktop", "kindle-scribe-10-portrait", [
                ("01_bookshelf.png", "bookshelf", png_bw, ["Shelf C"], False),
            ])
            add_group("desktop_kindle-scribe-10-landscape", "desktop", "kindle-scribe-10-landscape", [
                ("01_bookshelf.png", "bookshelf", png_land, ["Shelf D"], False),
            ])
            add_group("desktop_color-eink-7", "desktop", "color-eink-7", [
                ("01_bookshelf.png", "bookshelf", png_bw, ["Shelf E"], False),
                ("12_special_geom_p4_color_cal.png", "special_geom_p4_color_cal", png_rgbk, [], True),
            ])

            # 3 Closed Kobo stacks
            for sname, tier, cap_mb in (
                ("stack1_kobo_mxcfb", "low", 320),
                ("stack2_kobo_mtk_color", "high", 1024),
                ("stack3_kobo_sunxi_disp", "low", 320),
            ):
                add_group(
                    sname, "kobo", sname,
                    [
                        ("01_bookshelf.png", "bookshelf", png_bw, [sname], False),
                        ("03_reader_page.png", "reader_page", png_bw, [], False),
                    ],
                    stack_id=sname,
                    cgroup={
                        "oom_kill": 0,
                        "memory_peak_bytes": 64 * 1024 * 1024,
                        "memory_max_bytes": cap_mb * 1024 * 1024,
                        "driver_update_count": 4,
                        "base_us_violations": 0,
                        "ram_tier": tier,
                        "expected_ram_tier": tier,
                    },
                )

            # 2 Closed Kindle stacks (stack5 expects mtk_p2sw)
            add_group(
                "stack4_kindle_softfp_160m", "kindle", "stack4_kindle_softfp_160m",
                [
                    ("01_bookshelf.png", "bookshelf", png_bw, ["stack4"], False),
                    ("03_reader_page.png", "reader_page", png_bw, [], False),
                ],
                stack_id="stack4_kindle_softfp_160m",
                cgroup={
                    "oom_kill": 0,
                    "memory_peak_bytes": 90 * 1024 * 1024,
                    "memory_max_bytes": 160 * 1024 * 1024,
                    "driver_update_count": 3,
                    "base_us_violations": 0,
                    "ram_tier": "ultra_low",
                    "expected_ram_tier": "ultra_low",
                },
            )
            add_group(
                "stack5_kindle_armhf_mtk", "kindle", "stack5_kindle_armhf_mtk",
                [
                    ("01_bookshelf.png", "bookshelf", png_bw, ["stack5"], False),
                    ("03_reader_page.png", "reader_page", png_bw, [], False),
                ],
                stack_id="stack5_kindle_armhf_mtk",
                cgroup={
                    "oom_kill": 0,
                    "memory_peak_bytes": 120 * 1024 * 1024,
                    "memory_max_bytes": 320 * 1024 * 1024,
                    "driver_update_count": 5,
                    "base_us_violations": 0,
                    "ram_tier": "low",
                    "expected_ram_tier": "low",
                    "swipe_path": "mtk_p2sw",
                    "expected_swipe_path": "mtk_p2sw",
                },
            )

            # Android API 28 + API 30
            for slot in ("android_slot-api28", "android_slot-api30"):
                add_group(slot, "android", slot, [
                    ("01_android_bookshelf.png", "android_bookshelf", png_bw, [slot], False),
                    ("04_android_settings.png", "android_settings", png_bw, ["搜索漫画"], False),
                ])

            manifest_out = e2e_out / "visual_manifest.json"
            res = subprocess.run(
                [
                    sys.executable,
                    str(verifier),
                    "--input-dir",
                    str(e2e_out),
                    "--manifest-out",
                    str(manifest_out),
                    "--strict",
                    "--require-all-9-sheets",
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(res.returncode, 0, msg=res.stdout + res.stderr)
            manifest = json.loads(manifest_out.read_text(encoding="utf-8"))
            self.assertEqual(manifest["sheet_count"], 9)
            self.assertEqual(len(manifest["screenshots"]), 9)
            self.assertGreaterEqual(len(manifest["raw_screenshots"]), 24)
            for idx, sh_entry in enumerate(manifest["screenshots"], start=1):
                self.assertTrue(sh_entry["path"].startswith(f"sheets/0{idx}_"))
                self.assertTrue((e2e_out / sh_entry["path"]).is_file())
                self.assertGreaterEqual(sh_entry["tile_width"], 600)
                self.assertGreaterEqual(sh_entry["width"], 600)
                self.assertLessEqual(sh_entry["tile_count"], 9)
                self.assertTrue(sh_entry["tiles"])

            # End-to-end 9/9 sign-off promotion through gate_attestation!
            repo = root / "mini_repo"
            receipts = root / "receipts"
            repo.mkdir()
            _populate_mini_plugin_repo(repo, version="0.1.0", include_kobo_shim=True)
            _commit_all(repo, "baseline 9-sheet test")

            _msha, bound_shots = ga.parse_visual_manifest(manifest_out)
            self.assertEqual(len(bound_shots), 9)
            ga.record_gate_receipt(
                repo,
                "eink_3platform_real_visual",
                status="PARTIAL",
                runner="verify-koplugin-real-e2e",
                receipts_dir=receipts,
                visual_manifest_path=manifest_out,
            )
            audit_md = root / "audit_9sheets.md"
            audit_md.write_text(_build_valid_audit_report(bound_shots), encoding="utf-8")
            promoted = ga.promote_visual_audit_receipt(repo, audit_md, receipts_dir=receipts)
            self.assertEqual(promoted["gates"]["eink_3platform_real_visual"]["status"], "PASS")
            ver = ga.verify_receipts(repo, ["eink_3platform_real_visual"], [], receipts_dir=receipts)
            self.assertTrue(ver["ok"])

            # Removing android dir causes --require-all-9-sheets to fail closed!
            shutil.rmtree(e2e_out / "android_slot-api28")
            shutil.rmtree(e2e_out / "android_slot-api30")
            shutil.rmtree(e2e_out / "sheets")
            res_missing_sheet = subprocess.run(
                [
                    sys.executable,
                    str(verifier),
                    "--input-dir",
                    str(e2e_out),
                    "--manifest-out",
                    str(manifest_out),
                    "--strict",
                    "--require-all-9-sheets",
                ],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(res_missing_sheet.returncode, 0)
            self.assertIn("09_android_kvm_api28_api30.png", res_missing_sheet.stderr)

    def test_visual_verifier_cgroup_metrics_fail_closed_guards(self) -> None:
        verifier = REPO_ROOT / "scripts/e2e/verify-visual-groundtruth.py"
        import struct
        import zlib

        def make_png_rgb(w: int, h: int) -> bytes:
            raw = bytearray()
            for y in range(h):
                raw.append(0)
                if 20 <= y < 120:
                    raw.extend(b"\xff\xff\xff" * 20 + b"\x00\x00\x00" * 100 + b"\xff\xff\xff" * (w - 120))
                else:
                    raw.extend(b"\xff\xff\xff" * w)

            def chunk(ctype: bytes, data: bytes) -> bytes:
                crc = zlib.crc32(ctype + data) & 0xFFFFFFFF
                return struct.pack(">I", len(data)) + ctype + data + struct.pack(">I", crc)

            ihdr = struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)
            return (
                b"\x89PNG\r\n\x1a\n"
                + chunk(b"IHDR", ihdr)
                + chunk(b"IDAT", zlib.compress(bytes(raw), level=1))
                + chunk(b"IEND", b"")
            )

        base_cg = {
            "oom_kill": 0,
            "memory_peak_bytes": 100 * 1024 * 1024,
            "memory_max_bytes": 160 * 1024 * 1024,
            "driver_update_count": 3,
            "base_us_violations": 0,
            "ram_tier": "ultra_low",
            "expected_ram_tier": "ultra_low",
            "swipe_path": "mtk_p2sw",
            "expected_swipe_path": "mtk_p2sw",
        }
        bad_cases = [
            ("oom_kill", {"oom_kill": 1}, "oom_kill"),
            ("oom_event", {"oom": 1}, "oom must be 0"),
            ("peak_exceeds_max", {"memory_peak_bytes": 170 * 1024 * 1024}, "memory_peak_bytes"),
            ("peak_exceeds_batch_tolerance", {"memory_peak_bytes": 160 * 1024 * 1024 + 512 * 1024}, "memory_peak_bytes"),
            ("zero_updates", {"driver_update_count": 0}, "driver_update_count"),
            ("base_us_violation", {"base_us_violations": 2}, "base_us_violations"),
            ("ram_tier_mismatch", {"ram_tier": "high", "expected_ram_tier": "ultra_low"}, "ram_tier mismatch"),
            ("swipe_mismatch", {"swipe_path": "standard", "expected_swipe_path": "mtk_p2sw"}, "swipe_path mismatch"),
        ]

        png_blob = make_png_rgb(360, 360)
        for label, overrides, expect_err in bad_cases:
            with tempfile.TemporaryDirectory(prefix=f"ko-cg-{label}-") as td:
                root = Path(td)
                sub = root / "stack4_kindle_softfp_160m"
                sub.mkdir()
                (sub / "01_bookshelf.png").write_bytes(png_blob)
                cg = dict(base_cg)
                cg.update(overrides)
                gt = {
                    "schema_version": 2,
                    "mode": "full",
                    "platform": "kindle",
                    "profile": "stack4_kindle_softfp_160m",
                    "stack_id": "stack4_kindle_softfp_160m",
                    "crash_count": 0,
                    "ram_tier": cg["ram_tier"],
                    "expected_ram_tier": cg["expected_ram_tier"],
                    "swipe_path": cg["swipe_path"],
                    "expected_swipe_path": cg["expected_swipe_path"],
                    "screenshots": [{"filename": "01_bookshelf.png", "step": "bookshelf"}],
                }
                (sub / "journey_groundtruth.json").write_text(json.dumps(gt), encoding="utf-8")
                (sub / "cgroup_metrics.json").write_text(json.dumps(cg), encoding="utf-8")
                res = subprocess.run(
                    [sys.executable, str(verifier), "--input-dir", str(root), "--strict"],
                    capture_output=True,
                    text=True,
                )
                self.assertNotEqual(res.returncode, 0, f"expected fail-closed for {label}")
                self.assertIn(expect_err, res.stdout + res.stderr, f"missing error token for {label}")

        # Linux cgroup v2 per-CPU MEMCG_CHARGE_BATCH transient peak overshoot (+40 KiB <= 256 KiB)
        # with oom_kill=0 & oom=0 MUST PASS cleanly.
        with tempfile.TemporaryDirectory(prefix="ko-cg-batch-ok-") as td:
            root = Path(td)
            sub = root / "stack4_kindle_softfp_160m"
            sub.mkdir()
            (sub / "01_bookshelf.png").write_bytes(png_blob)
            cg_ok = dict(base_cg)
            cg_ok["oom"] = 0
            cg_ok["memory_peak_bytes"] = 160 * 1024 * 1024 + 40 * 1024
            gt_ok = {
                "schema_version": 2,
                "mode": "full",
                "platform": "kindle",
                "profile": "stack4_kindle_softfp_160m",
                "stack_id": "stack4_kindle_softfp_160m",
                "crash_count": 0,
                "ram_tier": cg_ok["ram_tier"],
                "expected_ram_tier": cg_ok["expected_ram_tier"],
                "swipe_path": cg_ok["swipe_path"],
                "expected_swipe_path": cg_ok["expected_swipe_path"],
                "screenshots": [{"filename": "01_bookshelf.png", "step": "bookshelf"}],
            }
            (sub / "journey_groundtruth.json").write_text(json.dumps(gt_ok), encoding="utf-8")
            (sub / "cgroup_metrics.json").write_text(json.dumps(cg_ok), encoding="utf-8")
            res_batch = subprocess.run(
                [sys.executable, str(verifier), "--input-dir", str(root), "--strict"],
                capture_output=True,
                text=True,
            )
            self.assertEqual(res_batch.returncode, 0, msg=res_batch.stdout + res_batch.stderr)

    def test_write_hd_sheet_png_exact_1to1_zero_lsb_copy_for_640x480(self) -> None:
        import importlib.util
        import struct
        import zlib

        verifier = REPO_ROOT / "scripts/e2e/verify-visual-groundtruth.py"
        spec = importlib.util.spec_from_file_location("vvg_1to1_test", verifier)
        assert spec is not None and spec.loader is not None
        vvg = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(vvg)

        def make_pattern_rgb_png(w: int, h: int) -> bytes:
            raw = bytearray()
            for y in range(h):
                raw.append(0)
                for x in range(w):
                    r = (x * 7 + y * 13) & 0xFF
                    g = 0 if ((x + y) & 1) == 0 else 255
                    b = ((x * 3) ^ (y * 5)) & 0xFF
                    raw.extend((r, g, b))

            def chunk(ctype: bytes, data: bytes) -> bytes:
                crc = zlib.crc32(ctype + data) & 0xFFFFFFFF
                return struct.pack(">I", len(data)) + ctype + data + struct.pack(">I", crc)

            ihdr = struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)
            return (
                b"\x89PNG\r\n\x1a\n"
                + chunk(b"IHDR", ihdr)
                + chunk(b"IDAT", zlib.compress(bytes(raw), level=1))
                + chunk(b"IEND", b"")
            )

        src_640 = vvg.decode_png_bytes(make_pattern_rgb_png(640, 480))
        tall_tile = vvg.decode_png_bytes(make_pattern_rgb_png(360, 480))

        with tempfile.TemporaryDirectory(prefix="ko-1to1-copy-") as td:
            out_mixed = Path(td) / "sheet10_mixed.png"
            _sw, _sh, png_bytes = vvg.write_hd_sheet_png(
                [("T1 P5 1:1 LOCAL", src_640), ("T2 NIGHT SHELF", tall_tile)],
                out_mixed,
                max_cols=3,
                tile_w=640,
            )
            decoded_sheet = vvg.decode_png_bytes(png_bytes)

            # Tile 0 is placed at col=0, row=0; tall_tile scales to round(640 * 480 / 360) = 853.
            cell_img_h = max(480, int(round(640 * (480 / 360.0))))
            off_x = vvg.HD_TILE_PAD + vvg.HD_TILE_BORDER
            off_y = vvg.HD_TILE_PAD + vvg.HD_TILE_BORDER + vvg.HD_HEADER_HEIGHT + (cell_img_h - 480) // 2

            # Verify 100% pixel-exact (0 LSB) equality across every single row & pixel of the 640x480 tile!
            for y in range(480):
                expected_row = src_640.rows[y]
                actual_row = decoded_sheet.rows[off_y + y][off_x * 3 : (off_x + 640) * 3]
                self.assertEqual(actual_row, expected_row, f"non-zero LSB drift at row y={y}")

    def test_visual_verifier_fixed_10_sheets_and_require_all_10_flag(self) -> None:
        import importlib.util
        import struct
        import zlib

        verifier = REPO_ROOT / "scripts/e2e/verify-visual-groundtruth.py"
        spec = importlib.util.spec_from_file_location("vvg_10sheets", verifier)
        assert spec is not None and spec.loader is not None
        vvg = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(vvg)

        self.assertEqual(
            vvg.FIXED_10_SHEET_NAMES,
            vvg.FIXED_9_SHEET_NAMES + ("sheets/10_1to1_typography_dither_and_night.png",),
        )

        srv_path = REPO_ROOT / "scripts/e2e/synthetic_ma_server.py"
        srv_spec = importlib.util.spec_from_file_location("synth_srv_10", srv_path)
        assert srv_spec is not None and srv_spec.loader is not None
        srv = importlib.util.module_from_spec(srv_spec)
        srv_spec.loader.exec_module(srv)

        def make_png_rgb(w: int, h: int, *, rgbk: bool = False) -> bytes:
            raw = bytearray()
            for y in range(h):
                raw.append(0)
                if rgbk:
                    hw = w // 2
                    if y < h // 2:
                        raw.extend(b"\xff\x00\x00" * hw + b"\x00\xff\x00" * (w - hw))
                    else:
                        raw.extend(b"\x00\x00\xff" * hw + b"\x00\x00\x00" * (w - hw))
                else:
                    if 20 <= y < 120:
                        raw.extend(b"\xff\xff\xff" * 20 + b"\x10\x10\x10" * 100 + b"\xff\xff\xff" * (w - 120))
                    else:
                        raw.extend(b"\xff\xff\xff" * w)

            def chunk(ctype: bytes, data: bytes) -> bytes:
                crc = zlib.crc32(ctype + data) & 0xFFFFFFFF
                return struct.pack(">I", len(data)) + ctype + data + struct.pack(">I", crc)

            ihdr = struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)
            return (
                b"\x89PNG\r\n\x1a\n"
                + chunk(b"IHDR", ihdr)
                + chunk(b"IDAT", zlib.compress(bytes(raw), level=1))
                + chunk(b"IEND", b"")
            )

        def crop_gray(png_bytes: bytes, cx: int, cy: int) -> bytes:
            img = vvg.decode_png_bytes(png_bytes)
            sx = max(0, min(img.width - 640, cx))
            sy = max(0, min(img.height - 480, cy))
            return srv.build_png_gray(640, 480, lambda y, _w, _h: img.rows[sy + y][sx : sx + 640], compress_level=1)

        cat = srv.SyntheticCatalog(api_key="test", offload_mode="enabled")
        p5_loc_b, _, _ = cat.build_offload_page_response(
            "book-manga-01", 7, 1360, 1814,
            {"eink_preset": ["balanced"], "w": ["1404"], "h": ["1872"], "crop": ["1"], "gray": ["1"], "fit": ["contain"], "dither": ["none"]},
        )
        p5_off_b, _, _ = cat.build_offload_page_response(
            "book-manga-01", 7, 1360, 1814,
            {"eink_preset": ["crisp_bw"], "w": ["1404"], "h": ["1872"], "crop": ["1"], "gray": ["1"], "fit": ["contain"]},
        )
        p6_off_b, _, _ = cat.build_offload_page_response(
            "book-manga-01", 8, 2880, 3840,
            {"eink_preset": ["crisp_bw"], "w": ["1404"], "h": ["1872"], "crop": ["1"], "gray": ["1"], "fit": ["contain"]},
        )
        i5_loc = vvg.decode_png_bytes(p5_loc_b)
        i5_off = vvg.decode_png_bytes(p5_off_b)
        i6_off = vvg.decode_png_bytes(p6_off_b)
        roi_09a = crop_gray(p5_loc_b, i5_loc.width // 2 - 320, i5_loc.height // 2 - 240)
        roi_09b = crop_gray(p5_off_b, i5_off.width // 2 - 320, i5_off.height // 2 - 240)
        roi_09c = crop_gray(p6_off_b, i6_off.width // 2 - 320, i6_off.height // 2 - 240)
        y_center_d = int(round(i5_off.height * ((674 + 466 + 60 + 233) / 1814.0)))
        roi_09d = crop_gray(p5_off_b, i5_off.width // 2 - 320, y_center_d - 240)

        png_bw = make_png_rgb(360, 480)
        png_land = make_png_rgb(480, 360)
        png_rgbk = make_png_rgb(360, 360, rgbk=True)

        with tempfile.TemporaryDirectory(prefix="ko-test-10sheets-") as td:
            e2e_out = Path(td) / "e2e_out"
            e2e_out.mkdir()

            def add_group(
                dirname: str,
                platform: str,
                profile: str,
                shots: list[tuple[str, str, bytes, list[str], bool]],
                *,
                stack_id: str | None = None,
                extra_gt: dict[str, object] | None = None,
            ) -> None:
                d = e2e_out / dirname
                d.mkdir(parents=True, exist_ok=True)
                gt_shots = []
                for fname, step, blob, texts, color_cal in shots:
                    (d / fname).write_bytes(blob)
                    gt_shots.append({
                        "filename": fname,
                        "step": step,
                        "platform": platform,
                        "profile": profile,
                        "stack_id": stack_id,
                        "expected_texts": texts,
                        "expect_color_calibration": color_cal,
                    })
                gt: dict[str, object] = {
                    "schema_version": 2,
                    "mode": "full",
                    "platform": platform,
                    "profile": profile,
                    "stack_id": stack_id,
                    "crash_count": 0,
                    "screenshots": gt_shots,
                }
                if extra_gt:
                    gt.update(extra_gt)
                (d / "journey_groundtruth.json").write_text(json.dumps(gt, indent=2), encoding="utf-8")

            add_group("desktop_kindle-entry-6", "desktop", "kindle-entry-6", [
                ("01_bookshelf.png", "bookshelf", png_bw, ["Shelf A"], False),
            ])
            add_group(
                "desktop_kobo-aura-one-78",
                "desktop",
                "kobo-aura-one-78",
                [
                    ("01_bookshelf.png", "bookshelf", png_bw, ["Shelf B"], False),
                    ("07_bookshelf_settings.png", "bookshelf_settings", png_bw, ["搜索漫画"], False),
                    ("07b_bookshelf_night.png", "bookshelf_night", png_bw, [], False),
                    ("07c_reader_night_drawer.png", "reader_night_drawer", png_bw, [], False),
                    ("08_epub_reader.png", "epub_reader", png_bw, ["第一章 起点"], False),
                    ("09_special_geom_p1_upscale.png", "special_geom_p1_upscale", png_bw, [], False),
                    ("09a_roi_1to1_p5_local.png", "roi_1to1_p5_local", roi_09a, [], False),
                    ("09b_roi_1to1_p5_offload.png", "roi_1to1_p5_offload", roi_09b, [], False),
                    ("09c_roi_1to1_p6_offload_downscale.png", "roi_1to1_p6_offload_downscale", roi_09c, [], False),
                    ("09d_roi_1to1_ramp_and_white.png", "roi_1to1_ramp_and_white", roi_09d, [], False),
                ],
                extra_gt={
                    "roi_1to1_meta": {
                        "dithered": True,
                        "offload_fallback": False,
                        "offload_preset": "crisp_bw",
                        "p5": {"applied_ops": {"dithered": True}, "offload_fallback": False, "offload_preset": "crisp_bw"},
                        "p6": {"applied_ops": {"dithered": True}, "offload_fallback": False, "offload_preset": "crisp_bw"},
                    }
                },
            )
            add_group("desktop_kindle-scribe-10-portrait", "desktop", "kindle-scribe-10-portrait", [
                ("01_bookshelf.png", "bookshelf", png_bw, ["Shelf C"], False),
            ])
            add_group("desktop_kindle-scribe-10-landscape", "desktop", "kindle-scribe-10-landscape", [
                ("01_bookshelf.png", "bookshelf", png_land, ["Shelf D"], False),
            ])
            add_group("desktop_color-eink-7", "desktop", "color-eink-7", [
                ("01_bookshelf.png", "bookshelf", png_bw, ["Shelf E"], False),
                ("12_special_geom_p4_color_cal.png", "special_geom_p4_color_cal", png_rgbk, [], True),
            ])
            add_group("stack1_kobo_mxcfb", "kobo", "stack1_kobo_mxcfb", [
                ("01_bookshelf.png", "bookshelf", png_bw, ["kobo"], False),
            ], stack_id="stack1_kobo_mxcfb")
            add_group("stack4_kindle_softfp_160m", "kindle", "stack4_kindle_softfp_160m", [
                ("01_bookshelf.png", "bookshelf", png_bw, ["kindle"], False),
            ], stack_id="stack4_kindle_softfp_160m")
            add_group("android_slot-api30", "android", "android_slot-api30", [
                ("01_android_bookshelf.png", "android_bookshelf", png_bw, ["android"], False),
            ])

            manifest_out = e2e_out / "visual_manifest.json"
            res = subprocess.run(
                [
                    sys.executable, str(verifier),
                    "--input-dir", str(e2e_out),
                    "--manifest-out", str(manifest_out),
                    "--strict",
                    "--require-all-10-sheets",
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(res.returncode, 0, msg=res.stdout + res.stderr)
            manifest = json.loads(manifest_out.read_text(encoding="utf-8"))
            self.assertEqual(manifest["sheet_count"], 10)
            self.assertEqual([s["path"] for s in manifest["screenshots"]], list(vvg.FIXED_10_SHEET_NAMES))
            self.assertTrue(manifest["roi_1to1_metrics"]["ok"])

            # Sheet 02 must skip 09a..09d and 07c_reader_night_drawer.png
            sheet02 = next(s for s in manifest["screenshots"] if s["path"] == "sheets/02_desktop_kobo_aura_one_78.png")
            sheet02_raws = [t["raw_path"] for t in sheet02["tiles"]]
            for excluded in (
                "09a_roi_1to1_p5_local.png",
                "09b_roi_1to1_p5_offload.png",
                "09c_roi_1to1_p6_offload_downscale.png",
                "09d_roi_1to1_ramp_and_white.png",
                "07c_reader_night_drawer.png",
            ):
                self.assertFalse(any(p.endswith(excluded) for p in sheet02_raws), f"{excluded} leaked into Sheet 02")

            # Sheet 10 must contain all 6 expected tiles
            sheet10 = manifest["screenshots"][9]
            self.assertEqual(sheet10["tile_count"], 6)
            self.assertEqual(
                [t["label"] for t in sheet10["tiles"]],
                [
                    "T1 P5 1:1 LOCAL",
                    "T2 P5 1:1 OFFLOAD",
                    "T3 P6 0.49X OFFLOAD",
                    "T4 RAMP DITHER+WHITE",
                    "T5 NIGHT BOOKSHELF",
                    "T6 NIGHT READER+DRAWER",
                ],
            )

            # Crippled Sheet 10 (only 07b + 07c, missing 09a..09d) MUST fail closed under --require-all-10-sheets
            # while STILL writing Sheet 10 + visual_manifest.json (Decision 2A)!
            kobo_dir = e2e_out / "desktop_kobo-aura-one-78"
            roi_only = {
                "09a_roi_1to1_p5_local.png",
                "09b_roi_1to1_p5_offload.png",
                "09c_roi_1to1_p6_offload_downscale.png",
                "09d_roi_1to1_ramp_and_white.png",
            }
            for fname in roi_only:
                (kobo_dir / fname).unlink()
            gt_k = json.loads((kobo_dir / "journey_groundtruth.json").read_text(encoding="utf-8"))
            gt_k["screenshots"] = [s for s in gt_k["screenshots"] if s["filename"] not in roi_only]
            gt_k.pop("roi_1to1_meta", None)
            (kobo_dir / "journey_groundtruth.json").write_text(json.dumps(gt_k), encoding="utf-8")
            shutil.rmtree(e2e_out / "sheets")

            res_crippled10 = subprocess.run(
                [sys.executable, str(verifier), "--input-dir", str(e2e_out), "--strict", "--require-all-10-sheets"],
                capture_output=True,
                text=True,
            )
            self.assertEqual(res_crippled10.returncode, 1)
            self.assertTrue((e2e_out / "sheets/10_1to1_typography_dither_and_night.png").is_file())
            self.assertIn("2/6 tiles", res_crippled10.stderr)
            self.assertIn("roi_1to1_metrics is missing", res_crippled10.stderr)

            # Removing remaining Sheet 10 night images also fails closed under --require-all-10-sheets (while --require-all-9-sheets passes)
            night_only = {"07b_bookshelf_night.png", "07c_reader_night_drawer.png"}
            for fname in night_only:
                (kobo_dir / fname).unlink()
            gt_k["screenshots"] = [s for s in gt_k["screenshots"] if s["filename"] not in night_only]
            (kobo_dir / "journey_groundtruth.json").write_text(json.dumps(gt_k), encoding="utf-8")
            shutil.rmtree(e2e_out / "sheets")

            res_miss10 = subprocess.run(
                [sys.executable, str(verifier), "--input-dir", str(e2e_out), "--strict", "--require-all-10-sheets"],
                capture_output=True,
                text=True,
            )
            self.assertEqual(res_miss10.returncode, 1)
            self.assertIn("10_1to1_typography_dither_and_night.png", res_miss10.stderr)

            shutil.rmtree(e2e_out / "sheets")
            res_ok9 = subprocess.run(
                [sys.executable, str(verifier), "--input-dir", str(e2e_out), "--strict", "--require-all-9-sheets"],
                capture_output=True,
                text=True,
            )
            self.assertEqual(res_ok9.returncode, 0, msg=res_ok9.stdout + res_ok9.stderr)

    def test_visual_verifier_roi_1to1_four_hard_metrics_pass_and_individual_fail_closed(self) -> None:
        import importlib.util

        verifier = REPO_ROOT / "scripts/e2e/verify-visual-groundtruth.py"
        srv_path = REPO_ROOT / "scripts/e2e/synthetic_ma_server.py"
        srv_spec = importlib.util.spec_from_file_location("synth_srv_roi", srv_path)
        assert srv_spec is not None and srv_spec.loader is not None
        srv = importlib.util.module_from_spec(srv_spec)
        srv_spec.loader.exec_module(srv)

        def build_roi_quad_grid(
            *,
            thin_stroke_luma: int = 0,
            blur_text: bool = False,
            dirty_white_xy: tuple[int, int, int] | None = None,
            dither: str = "floyd16",
        ) -> list[bytearray]:
            rows = [bytearray([255] * 640) for _ in range(480)]
            q1 = srv._build_roi_text_rows(320, 240, 1)
            for y in range(240):
                for x in range(320):
                    v = q1[y][x]
                    if v == 0 and y < 92:
                        v = thin_stroke_luma
                    rows[y][x] = v
            if blur_text:
                # 5x5 average filter inside ROI-Text crushes edge gradient p99 (< 0.90 of sharp local)
                # while preserving a dark 3px stroke core in the 1px band so ONLY Metric 2 fails!
                src_copy = [bytes(r) for r in rows]
                for y in range(20, 220):
                    for x in range(20, 300):
                        acc = 0
                        for dy in range(-2, 3):
                            ry = src_copy[y + dy]
                            for dx in range(-2, 3):
                                acc += ry[x + dx]
                        rows[y][x] = acc // 25
                # Paint a soft gradient spot down to luma=10 (30px wide) so min_stroke_luma <= 15 still passes
                for dy in range(-12, 13):
                    for dx in range(-12, 13):
                        dist = max(abs(dx), abs(dy))
                        v = min(255, 10 + dist * 20)
                        if v < rows[56 + dy][160 + dx]:
                            rows[56 + dy][160 + dx] = v
            # Q3 ramp
            q3_ramp = srv._build_ramp_band_rows(300, 224, dither=dither)
            for dy, r in enumerate(q3_ramp):
                rows[248 + dy][10:310] = r
            # Q4 halftone
            q4 = srv._build_roi_halftone_rows(320, 240, 1)
            for y in range(240):
                rows[240 + y][320:640] = q4[y]
            if dirty_white_xy is not None:
                dx, dy, val = dirty_white_xy
                rows[dy][dx] = val
            return rows

        def build_ramp_white_grid(*, mode: str = "floyd16") -> list[bytearray]:
            rows = [bytearray([255] * 640) for _ in range(480)]
            if mode == "bare4bit":
                denom = 619.0
                base = bytes(int(round(int(round((dx * 255.0) / denom)) / 17.0)) * 17 for dx in range(620))
                for dy in range(224):
                    rows[8 + dy][10:630] = base
            else:
                ramp_rows = srv._build_ramp_band_rows(620, 224, dither=mode)
                for dy, r in enumerate(ramp_rows):
                    rows[8 + dy][10:630] = r
            return rows

        def encode_grid(grid: list[bytearray]) -> bytes:
            return srv.build_png_gray(640, 480, lambda y, _w, _h: bytes(grid[y]), compress_level=1)

        sharp_local = encode_grid(build_roi_quad_grid(dither="none"))
        sharp_offload = encode_grid(build_roi_quad_grid(dither="floyd16"))
        ramp_floyd = encode_grid(build_ramp_white_grid(mode="floyd16"))
        dummy_night = srv.build_bw_manga_page_gray_png(360, 480, 1)

        def run_case(
            tag: str,
            img_09a: bytes | None,
            img_09b: bytes | None,
            img_09c: bytes | None,
            img_09d: bytes | None,
            *,
            dithered: bool = True,
            offload_fallback: bool = False,
            offload_preset: str | None = "crisp_bw",
        ) -> tuple[subprocess.CompletedProcess[str], dict[str, object], bool]:
            with tempfile.TemporaryDirectory(prefix=f"ko-roi-{tag}-") as td:
                root = Path(td)
                sub = root / "desktop_kobo-aura-one-78"
                sub.mkdir()
                shots: list[dict[str, str]] = []
                for fname, step, blob in (
                    ("09a_roi_1to1_p5_local.png", "roi_1to1_p5_local", img_09a),
                    ("09b_roi_1to1_p5_offload.png", "roi_1to1_p5_offload", img_09b),
                    ("09c_roi_1to1_p6_offload_downscale.png", "roi_1to1_p6_offload_downscale", img_09c),
                    ("09d_roi_1to1_ramp_and_white.png", "roi_1to1_ramp_and_white", img_09d),
                    ("07b_bookshelf_night.png", "bookshelf_night", dummy_night),
                    ("07c_reader_night_drawer.png", "reader_night_drawer", dummy_night),
                ):
                    if blob is not None:
                        (sub / fname).write_bytes(blob)
                        shots.append({"filename": fname, "step": step})
                gt = {
                    "schema_version": 2,
                    "mode": "full",
                    "platform": "desktop",
                    "profile": "kobo-aura-one-78",
                    "crash_count": 0,
                    "roi_1to1_meta": {
                        "dithered": dithered,
                        "offload_fallback": offload_fallback,
                        "offload_preset": offload_preset,
                        "p5": {
                            "applied_ops": {"dithered": dithered},
                            "offload_fallback": offload_fallback,
                            "offload_preset": offload_preset,
                        },
                        "p6": {
                            "applied_ops": {"dithered": dithered},
                            "offload_fallback": offload_fallback,
                            "offload_preset": offload_preset,
                        },
                    },
                    "screenshots": shots,
                }
                (sub / "journey_groundtruth.json").write_text(json.dumps(gt), encoding="utf-8")
                manifest_path = root / "visual_manifest.json"
                proc = subprocess.run(
                    [sys.executable, str(verifier), "--input-dir", str(root), "--manifest-out", str(manifest_path), "--strict"],
                    capture_output=True,
                    text=True,
                )
                manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
                sheet10_exists = (root / "sheets/10_1to1_typography_dither_and_night.png").is_file()
                return proc, manifest, sheet10_exists

        # Positive full-green case: crisp 1px black text, p99_grad_ratio >= 0.90, 0 dirty white, >= 24 Floyd buckets
        proc_ok, man_ok, s10_ok = run_case("pass", sharp_local, sharp_offload, sharp_offload, ramp_floyd)
        self.assertEqual(proc_ok.returncode, 0, msg=proc_ok.stdout + proc_ok.stderr)
        self.assertTrue(s10_ok)
        rm_ok = man_ok["roi_1to1_metrics"]
        self.assertTrue(rm_ok["ok"])
        self.assertLessEqual(rm_ok["p5_offload_min_stroke_luma"], 15)
        self.assertLessEqual(rm_ok["p6_offload_min_stroke_luma"], 15)
        self.assertGreaterEqual(rm_ok["p99_grad_ratio"], 0.90)
        self.assertEqual(rm_ok["max_dirty_white_ratio"], 0.0)
        self.assertGreaterEqual(rm_ok["ramp_effective_buckets"], 24)

        # Negative Case 1: 1px thin strokes washed out to luma=60 (while 2px/3px remain luma=0)
        washed_09b = encode_grid(build_roi_quad_grid(thin_stroke_luma=60, dither="floyd16"))
        p1, m1, s10_1 = run_case("fail-m1", sharp_local, washed_09b, sharp_offload, ramp_floyd)
        self.assertEqual(p1.returncode, 1)
        self.assertTrue(s10_1, "Decision 2A: Sheet 10 must still be generated when Metric 1 fails")
        self.assertFalse(m1["ok"])
        self.assertFalse(m1["roi_1to1_metrics"]["ok"])
        self.assertEqual(m1["roi_1to1_metrics"]["p5_offload_min_stroke_luma"], 60)
        self.assertEqual(m1["roi_1to1_metrics"]["p5_offload_full_roi_text_min_luma"], 0)
        self.assertIn("min_stroke_luma", p1.stderr)

        # Negative Case 2: blurred 09b drops p99_grad_ratio < 0.90 (while keeping min_stroke_luma <= 15)
        blurred_09b = encode_grid(build_roi_quad_grid(blur_text=True, dither="floyd16"))
        p2, m2, s10_2 = run_case("fail-m2", sharp_local, blurred_09b, sharp_offload, ramp_floyd)
        self.assertEqual(p2.returncode, 1)
        self.assertTrue(s10_2, "Decision 2A: Sheet 10 must still be generated when Metric 2 fails")
        self.assertFalse(m2["ok"])
        self.assertLessEqual(m2["roi_1to1_metrics"]["p5_offload_min_stroke_luma"], 15)
        self.assertLess(m2["roi_1to1_metrics"]["p99_grad_ratio"], 0.90)
        self.assertIn("p99_grad_ratio", p2.stderr)

        # Negative Case 3: single luma=128 dirty pixel injected into ROI-CleanWhite
        dirty_09b = encode_grid(build_roi_quad_grid(dirty_white_xy=(450, 100, 128), dither="floyd16"))
        p3, m3, s10_3 = run_case("fail-m3", sharp_local, dirty_09b, sharp_offload, ramp_floyd)
        self.assertEqual(p3.returncode, 1)
        self.assertTrue(s10_3, "Decision 2A: Sheet 10 must still be generated when Metric 3 fails")
        self.assertFalse(m3["ok"])
        self.assertEqual(m3["roi_1to1_metrics"]["clean_white"]["p5_offload_clean_white"]["dirty_pixels"], 1)
        self.assertGreater(m3["roi_1to1_metrics"]["max_dirty_white_ratio"], 0.0)
        self.assertIn("dirty_white_ratio", p3.stderr)

        # Negative Case 4: dithered=true but bare 4-bit truncated ramp has <= 16 buckets (< 24)
        bare4_09d = encode_grid(build_ramp_white_grid(mode="bare4bit"))
        p4, m4, s10_4 = run_case("fail-m4", sharp_local, sharp_offload, sharp_offload, bare4_09d, dithered=True)
        self.assertEqual(p4.returncode, 1)
        self.assertTrue(s10_4, "Decision 2A: Sheet 10 must still be generated when Metric 4 fails")
        self.assertFalse(m4["ok"])
        self.assertLessEqual(m4["roi_1to1_metrics"]["ramp_effective_buckets"], 16)
        self.assertGreaterEqual(m4["roi_1to1_metrics"]["ramp_effective_buckets"], 12)
        self.assertIn("ramp_effective_buckets", p4.stderr)

        # Negative Case 5 (Fail-Open Path A): missing 09b/09c/09d slices (e.g., offload_enabled=false) MUST fail closed
        p5, m5, s10_5 = run_case("fail-missing-slices", sharp_local, None, None, None, dithered=True)
        self.assertEqual(p5.returncode, 1)
        self.assertTrue(s10_5, "Decision 2A: partial Sheet 10 must still be written for inspection")
        self.assertFalse(m5["ok"])
        self.assertIn("missing required 640x480 slice(s): 09b, 09c, 09d", p5.stderr)

        # Negative Case 6 (Fail-Open Path B): X-MA-Offload-Fallback=1 with crisp local renders MUST fail closed
        p6, m6, s10_6 = run_case(
            "fail-fallback",
            sharp_local,
            sharp_local,
            sharp_local,
            ramp_floyd,
            dithered=False,
            offload_fallback=True,
            offload_preset=None,
        )
        self.assertEqual(p6.returncode, 1)
        self.assertTrue(s10_6, "Decision 2A: Sheet 10 must still be generated when fallback fails closed")
        self.assertFalse(m6["ok"])
        self.assertIn("offload_fallback=true", p6.stderr)
        self.assertIn("offload_preset", p6.stderr)
        self.assertIn("expected dithered=true", p6.stderr)

        # Negative Case 7 (Fail-Open Path B2): crisp_bw preset with dithered=false MUST fail closed instead of skipping Metric 4
        p7, m7, s10_7 = run_case(
            "fail-nodither",
            sharp_local,
            sharp_offload,
            sharp_offload,
            bare4_09d,
            dithered=False,
            offload_fallback=False,
            offload_preset="crisp_bw",
        )
        self.assertEqual(p7.returncode, 1)
        self.assertTrue(s10_7)
        self.assertFalse(m7["ok"])
        self.assertIn("expected dithered=true", p7.stderr)

    def test_synthetic_server_p5_p6_targets_and_offload_cache_key_isolation(self) -> None:
        import importlib.util

        srv_path = REPO_ROOT / "scripts/e2e/synthetic_ma_server.py"
        srv_spec = importlib.util.spec_from_file_location("synth_srv_cache", srv_path)
        assert srv_spec is not None and srv_spec.loader is not None
        srv = importlib.util.module_from_spec(srv_spec)
        srv_spec.loader.exec_module(srv)

        cat = srv.SyntheticCatalog(api_key="test", offload_mode="enabled")
        self.assertEqual(len(cat.manga_pages), 8)
        self.assertEqual(cat.manga_pages[1][4], "001_bw.png")
        self.assertEqual(cat.manga_pages[6][4], "006_baseline.jpg")
        self.assertEqual((cat.manga_pages[7][2], cat.manga_pages[7][3], cat.manga_pages[7][4]), (1360, 1814, "007_p5_1to1.png"))
        self.assertEqual((cat.manga_pages[8][2], cat.manga_pages[8][3], cat.manga_pages[8][4]), (2880, 3840, "008_p6_downscale.png"))

        b_none, _, h_none = cat.build_offload_page_response(
            "book-manga-01", 7, 1360, 1814,
            {"eink_preset": ["balanced"], "w": ["1404"], "h": ["1872"], "crop": ["1"], "gray": ["1"], "dither": ["none"]},
        )
        b_floyd, _, h_floyd = cat.build_offload_page_response(
            "book-manga-01", 7, 1360, 1814,
            {"eink_preset": ["crisp_bw"], "w": ["1404"], "h": ["1872"], "crop": ["1"], "gray": ["1"], "dither": ["floyd16"]},
        )
        self.assertNotEqual(b_none, b_floyd, "offload cache_key must isolate dither/preset combinations")
        self.assertNotIn("dithered", h_none["X-MA-Applied-Ops"])
        self.assertIn("dithered", h_floyd["X-MA-Applied-Ops"])
        self.assertEqual(h_floyd["X-MA-Offload-Preset"], "crisp_bw")


class TestVerifyInvariantsAndReleaseNotesLock(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory(prefix="ko-test-invariants-")
        self.root = Path(self.tmp.name)
        self.repo = self.root / "repo"
        self.repo.mkdir()
        _populate_mini_plugin_repo(self.repo, version="0.1.0", include_kobo_shim=False)
        self.c1 = _commit_all(self.repo, "baseline c1")

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def _run_verify_invariants(self, *extra: str) -> subprocess.CompletedProcess[str]:
        return _run(
            [sys.executable, str(SCRIPTS_DIR / "verify-invariants.py"), "--repo", str(self.repo), *extra],
            cwd=self.repo,
        )

    def test_clean_repo_passes_and_line_limits_are_enforced(self) -> None:
        res_ok = self._run_verify_invariants()
        self.assertEqual(res_ok.returncode, 0, res_ok.stderr)

        # Production file > 1,800 lines -> blocked
        _write(
            self.repo / "ui" / "huge_panel.lua",
            "-- INVARIANT(§1.1)\n" + "\n".join(f"-- L{i}" for i in range(1801)) + "\nreturn {}\n",
        )
        res_prod = self._run_verify_invariants()
        self.assertNotEqual(res_prod.returncode, 0)
        self.assertIn("[line-limit]", res_prod.stderr)
        self.assertIn("ui/huge_panel.lua", res_prod.stderr)
        (self.repo / "ui" / "huge_panel.lua").unlink()

        # Spec file > 2,000 lines -> blocked
        _write(
            self.repo / "spec" / "huge_spec.lua",
            "\n".join(f"-- S{i}" for i in range(2005)) + "\n",
        )
        res_spec = self._run_verify_invariants()
        self.assertNotEqual(res_spec.returncode, 0)
        self.assertIn("[line-limit]", res_spec.stderr)
        self.assertIn("spec/huge_spec.lua", res_spec.stderr)

    def test_bidirectional_ref_count_retired_unknown_bullet_and_heading_guards(self) -> None:
        # Unknown §9.9 anchor -> blocked
        _write(self.repo / "ui" / "theme.lua", "-- INVARIANT(§9.9)\nreturn {}\n")
        res_unk = self._run_verify_invariants()
        self.assertNotEqual(res_unk.returncode, 0)
        self.assertIn("[anchor-unknown]", res_unk.stderr)

        # Retired §1.7 anchor -> blocked
        _write(self.repo / "ui" / "theme.lua", "-- INVARIANT(§1.7)\nreturn {}\n")
        res_ret = self._run_verify_invariants()
        self.assertNotEqual(res_ret.returncode, 0)
        self.assertIn("[anchor-retired]", res_ret.stderr)
        _write(self.repo / "ui" / "theme.lua", "return {}\n")

        # Zombie ### 1.2 section with 0 refs -> blocked
        _write(
            self.repo / "docs" / "INVARIANTS.md",
            "# Invariants\n\n### 1.1 Active\n- Active rule.\n\n### 1.2 Zombie\n- Never referenced.\n",
        )
        res_zombie = self._run_verify_invariants()
        self.assertNotEqual(res_zombie.returncode, 0)
        self.assertIn("[zombie-invariant]", res_zombie.stderr)

        # Bullet > 1,350 UTF-8 bytes -> blocked
        long_bullet = "- " + ("超长红线条目必须被拦截" * 50)
        self.assertGreater(len(long_bullet.encode("utf-8")), 1350)
        _write(
            self.repo / "docs" / "INVARIANTS.md",
            f"# Invariants\n\n### 1.1 Active\n{long_bullet}\n",
        )
        res_bullet = self._run_verify_invariants()
        self.assertNotEqual(res_bullet.returncode, 0)
        self.assertIn("[bullet-size]", res_bullet.stderr)

        # Heading with version or wave codename -> blocked
        _write(
            self.repo / "docs" / "INVARIANTS.md",
            "# Invariants\n\n## Wave-2 Rules v0.1.0\n\n### 1.1 Active\n- Short rule.\n",
        )
        res_hdr = self._run_verify_invariants()
        self.assertNotEqual(res_hdr.returncode, 0)
        self.assertIn("[heading-discipline]", res_hdr.stderr)

    def test_blind_spot_300_line_guard_and_pass_seal_support(self) -> None:
        body = "\n".join(f"local x{i % 20} = {i}" for i in range(305)) + "\nreturn {}\n"
        _write(self.repo / "ui" / "blind.lua", body)
        res_blind = self._run_verify_invariants()
        self.assertNotEqual(res_blind.returncode, 0)
        self.assertIn("[blind-spot]", res_blind.stderr)
        self.assertIn("ui/blind.lua", res_blind.stderr)

        # Valid pass seal with matching sha256 clears the blind-spot check
        digest = hashlib.sha256((self.repo / "ui" / "blind.lua").read_bytes()).hexdigest()
        _write(
            self.repo / "docs" / "invariants" / "seals" / "ui_blind.json",
            json.dumps({"file": "ui/blind.lua", "status": "pass", "sha256": digest}),
        )
        res_sealed = self._run_verify_invariants()
        self.assertEqual(res_sealed.returncode, 0, res_sealed.stderr)

        # Stale seal sha256 fails closed
        _write(
            self.repo / "docs" / "invariants" / "seals" / "ui_blind.json",
            json.dumps({"file": "ui/blind.lua", "status": "pass", "sha256": "0" * 64}),
        )
        res_stale = self._run_verify_invariants()
        self.assertNotEqual(res_stale.returncode, 0)
        self.assertIn("[blind-spot]", res_stale.stderr)

    def test_test_anti_regression_discipline(self) -> None:
        # 1. Version-numbered spec filename -> blocked
        _write(self.repo / "spec" / "v010_regression_spec.lua", "describe('x', function() end)\n")
        res_vfile = self._run_verify_invariants()
        self.assertNotEqual(res_vfile.returncode, 0)
        self.assertIn("version-numbered", res_vfile.stderr)
        (self.repo / "spec" / "v010_regression_spec.lua").unlink()

        # 2. Hardcoded current _meta.lua version literal in spec -> blocked
        _write(
            self.repo / "spec" / "smoke_spec.lua",
            'describe("smoke", function()\n  it("checks", function()\n    assert.are.equal("v0.1.0", "v0.1.0")\n  end)\nend)\n',
        )
        res_ver = self._run_verify_invariants()
        self.assertNotEqual(res_ver.returncode, 0)
        self.assertIn("hardcodes current _meta.lua version", res_ver.stderr)

        # 3. >= 300-char multi-line source-regex assertion in spec -> blocked
        long_pat = "\n".join(["function%s+foo%s*%(.-%)%s*end"] * 15)
        self.assertGreaterEqual(len(long_pat), 300)
        _write(
            self.repo / "spec" / "smoke_spec.lua",
            f'describe("smoke", function()\n  it("regex", function()\n    local src = ""\n    assert.is_truthy(src:match([[\n{long_pat}\n]]))\n  end)\nend)\n',
        )
        res_rx = self._run_verify_invariants()
        self.assertNotEqual(res_rx.returncode, 0)
        self.assertIn("multi-line match() pattern", res_rx.stderr)

    def test_pre_push_lock3_blocks_missing_or_empty_release_notes(self) -> None:
        receipts = self.root / "receipts"

        def run_tag_push(tag: str, sha: str) -> subprocess.CompletedProcess[str]:
            env = dict(os.environ)
            env["KO_GATE_RECEIPTS_DIR"] = str(receipts)
            env["KO_PRIVACY_DENYLIST"] = str(self.root / "no-such-denylist.txt")
            env["KO_AUTO_BASE_SKIP_GH"] = "1"
            env["KO_PREPUSH_SKIP_GH_CI"] = "1"
            env["KO_PREPUSH_REMOTE_MAIN_SHA"] = sha
            return _run(
                ["bash", str(self.repo / "scripts" / "git-hooks" / "pre-push"), "origin"],
                cwd=self.repo,
                env=env,
                stdin_text=f"refs/tags/{tag} {sha} refs/tags/{tag} {'0' * 40}\n",
            )

        # Missing release-notes file -> blocked by Lock 3
        (self.repo / "docs" / "release-notes" / "v0.1.0.md").unlink()
        c_missing = _commit_all(self.repo, "remove release notes")
        _git(self.repo, "tag", "-f", "v0.1.0", c_missing)
        res_miss = run_tag_push("v0.1.0", c_missing)
        self.assertNotEqual(res_miss.returncode, 0)
        self.assertIn("Lock 3", res_miss.stderr)
        self.assertIn("docs/release-notes/v0.1.0.md", res_miss.stderr)

        # Whitespace-only release-notes file -> blocked by Lock 3
        _write(self.repo / "docs" / "release-notes" / "v0.1.0.md", "   \n\t\n")
        c_empty = _commit_all(self.repo, "empty release notes")
        _git(self.repo, "tag", "-f", "v0.1.0", c_empty)
        res_empty = run_tag_push("v0.1.0", c_empty)
        self.assertNotEqual(res_empty.returncode, 0)
        self.assertIn("Lock 3", res_empty.stderr)
        self.assertIn("empty", res_empty.stderr)

    def test_capacity_90pct_soft_warnings_and_hard_blocks(self) -> None:
        # 1. 1,650-line production .lua -> non-blocking [capacity-90pct] warning, rc == 0, ok == True
        prod_warn_file = self.repo / "ui" / "near_cap_panel.lua"
        _write(
            prod_warn_file,
            "-- INVARIANT(§1.1)\n" + "\n".join(f"-- P{i}" for i in range(1648)) + "\nreturn {}\n",
        )
        res_pw_cli = self._run_verify_invariants()
        self.assertEqual(res_pw_cli.returncode, 0, res_pw_cli.stderr)
        self.assertIn("WARN: [capacity-90pct]", res_pw_cli.stderr)
        self.assertIn("ui/near_cap_panel.lua", res_pw_cli.stderr)
        self.assertIn("warnings=1", res_pw_cli.stdout)

        res_pw_json = self._run_verify_invariants("--json")
        self.assertEqual(res_pw_json.returncode, 0, res_pw_json.stderr)
        data_pw = json.loads(res_pw_json.stdout)
        self.assertTrue(data_pw["ok"])
        self.assertEqual(data_pw["errors"], [])
        self.assertEqual(len(data_pw["warnings"]), 1)
        self.assertIn("[capacity-90pct]", data_pw["warnings"][0])
        prod_warn_file.unlink()

        # 2. 1,801-line production .lua -> hard [line-limit] block, rc == 1
        prod_hard_file = self.repo / "ui" / "over_cap_panel.lua"
        _write(
            prod_hard_file,
            "-- INVARIANT(§1.1)\n" + "\n".join(f"-- P{i}" for i in range(1799)) + "\nreturn {}\n",
        )
        res_ph = self._run_verify_invariants()
        self.assertEqual(res_ph.returncode, 1)
        self.assertIn("[line-limit]", res_ph.stderr)
        self.assertIn("ui/over_cap_panel.lua", res_ph.stderr)
        prod_hard_file.unlink()

        # 3. 1,850-line spec .lua -> non-blocking [capacity-90pct] warning, rc == 0
        spec_warn_file = self.repo / "spec" / "near_cap_spec.lua"
        _write(
            spec_warn_file,
            "\n".join(f"-- S{i}" for i in range(1850)) + "\n",
        )
        res_sw = self._run_verify_invariants("--json")
        self.assertEqual(res_sw.returncode, 0, res_sw.stderr)
        data_sw = json.loads(res_sw.stdout)
        self.assertTrue(data_sw["ok"])
        self.assertEqual(len(data_sw["warnings"]), 1)
        self.assertIn("[capacity-90pct]", data_sw["warnings"][0])
        self.assertIn("spec/near_cap_spec.lua", data_sw["warnings"][0])
        spec_warn_file.unlink()

    def test_invariants_doc_size_single_and_sharded_limits_and_90pct_warnings(self) -> None:
        # Helper producing clean non-bullet filler lines to avoid triggering [bullet-size] or [section-size]
        def pad_lines(target_bytes: int) -> str:
            line = "Filler prose line for document byte budget verification 0123456789.\n"
            repeats = (target_bytes // len(line)) + 1
            return (line * repeats)[:target_bytes] + "\n"

        # 1. Single-file mode: > 7,200 B (90% of 8,000 B) -> soft warning, rc == 0; > 8,000 B -> [doc-size], rc == 1
        _write(
            self.repo / "docs" / "INVARIANTS.md",
            "# Invariants\n\n" + pad_lines(7300) + "\n### 1.1 Explicit Resource Free\n- Always free buffers.\n",
        )
        res_single_warn = self._run_verify_invariants("--json")
        self.assertEqual(res_single_warn.returncode, 0, res_single_warn.stderr)
        d_sw = json.loads(res_single_warn.stdout)
        self.assertTrue(d_sw["ok"])
        self.assertTrue(any("[capacity-90pct]" in w and "docs/INVARIANTS.md" in w for w in d_sw["warnings"]))

        _write(
            self.repo / "docs" / "INVARIANTS.md",
            "# Invariants\n\n" + pad_lines(8100) + "\n### 1.1 Explicit Resource Free\n- Always free buffers.\n",
        )
        res_single_over = self._run_verify_invariants()
        self.assertEqual(res_single_over.returncode, 1)
        self.assertIn("[doc-size]", res_single_over.stderr)
        self.assertIn("docs/INVARIANTS.md", res_single_over.stderr)

        # 2. Sharded mode: master <= 24,000 B, shard <= 40,960 B; test > 90% warnings & > 100% hard blocks
        shard_path = self.repo / "docs" / "invariants" / "01-runtime.md"
        _write(self.repo / "docs" / "INVARIANTS.md", "# Invariants Routing\n\n- Route to shard.\n")
        _write(shard_path, "# Runtime Shard\n\n### 1.1 Explicit Resource Free\n- Always free buffers.\n")
        res_sharded_ok = self._run_verify_invariants("--json")
        self.assertEqual(res_sharded_ok.returncode, 0, res_sharded_ok.stderr)
        self.assertEqual(json.loads(res_sharded_ok.stdout)["warnings"], [])

        # Sharded master > 21,600 B (90% of 24,000 B) -> soft warning, rc == 0
        _write(self.repo / "docs" / "INVARIANTS.md", "# Invariants Routing\n\n" + pad_lines(22000))
        res_mw = self._run_verify_invariants("--json")
        self.assertEqual(res_mw.returncode, 0, res_mw.stderr)
        d_mw = json.loads(res_mw.stdout)
        self.assertTrue(d_mw["ok"])
        self.assertTrue(any("[capacity-90pct]" in w and "docs/INVARIANTS.md" in w for w in d_mw["warnings"]))

        # Sharded master > 24,000 B -> hard block [doc-size], rc == 1
        _write(self.repo / "docs" / "INVARIANTS.md", "# Invariants Routing\n\n" + pad_lines(24200))
        res_mo = self._run_verify_invariants()
        self.assertEqual(res_mo.returncode, 1)
        self.assertIn("[doc-size]", res_mo.stderr)
        self.assertIn("docs/INVARIANTS.md", res_mo.stderr)

        # Reset master; test shard > 36,864 B (90% of 40,960 B) -> soft warning, rc == 0
        _write(self.repo / "docs" / "INVARIANTS.md", "# Invariants Routing\n\n- Route to shard.\n")
        _write(
            shard_path,
            "# Runtime Shard\n\n" + pad_lines(37200) + "\n### 1.1 Explicit Resource Free\n- Always free buffers.\n",
        )
        res_shw = self._run_verify_invariants("--json")
        self.assertEqual(res_shw.returncode, 0, res_shw.stderr)
        d_shw = json.loads(res_shw.stdout)
        self.assertTrue(d_shw["ok"])
        self.assertTrue(any("[capacity-90pct]" in w and "01-runtime.md" in w for w in d_shw["warnings"]))

        # Shard > 40,960 B -> hard block [doc-size], rc == 1
        _write(
            shard_path,
            "# Runtime Shard\n\n" + pad_lines(41100) + "\n### 1.1 Explicit Resource Free\n- Always free buffers.\n",
        )
        res_sho = self._run_verify_invariants()
        self.assertEqual(res_sho.returncode, 1)
        self.assertIn("[doc-size]", res_sho.stderr)
        self.assertIn("01-runtime.md", res_sho.stderr)

        # Section > 7,650 B (90% of 8,500 B) -> soft warning, rc == 0
        _write(
            shard_path,
            "# Runtime Shard\n\n### 1.1 Explicit Resource Free\n- Always free buffers.\n\n" + pad_lines(7800),
        )
        res_secw = self._run_verify_invariants("--json")
        self.assertEqual(res_secw.returncode, 0, res_secw.stderr)
        d_secw = json.loads(res_secw.stdout)
        self.assertTrue(d_secw["ok"])
        self.assertTrue(any("[capacity-90pct]" in w and "### 1.1" in w for w in d_secw["warnings"]))


if __name__ == "__main__":
    unittest.main()
