#!/usr/bin/env python3
"""Deterministic contract unit tests for CI, supply-chain pinning, contract parity & pre-push locks:
  1. scripts/ci/sanitize-ubuntu-apt.sh (third-party cleanup, Ubuntu/Canonical keep,
     Ubuntu 24.04 mirror+file: expansion, MA_APT_KEEP_REGEX, --dry-run, apt_retry backoff)
  2. scripts/ci/install-ci-deps.sh, .github/workflows/ci.yml & release.yml
     (single-source installer, zero inline apt-get/luarocks, 40-hex Action SHA pinning,
      read-only top-level permissions, zero schedule/cron, Lua external require coverage)
  3. scripts/verify-contract-parity.py & scripts/verify-fast-ci.sh wiring
     (local non-exemptible SHA-256 integrity, cross-repo parity, --allow-peer-skew)
  4. scripts/git-hooks/pre-push Lock 0 (remote v* tag immutability + break-glass)
     and Lock 4 hardening (main-branch only, all-runs Attempt-1 green)
"""

from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest

SCRIPTS_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPTS_DIR.parent
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

from lib import gate_attestation as ga  # noqa: E402

SANITIZE_SCRIPT = REPO_ROOT / "scripts" / "ci" / "sanitize-ubuntu-apt.sh"
INSTALL_CI_DEPS_SCRIPT = REPO_ROOT / "scripts" / "ci" / "install-ci-deps.sh"
CONTRACT_PARITY_SCRIPT = REPO_ROOT / "scripts" / "verify-contract-parity.py"
VERIFY_FAST_CI_SCRIPT = REPO_ROOT / "scripts" / "verify-fast-ci.sh"
CI_WORKFLOW = REPO_ROOT / ".github" / "workflows" / "ci.yml"
RELEASE_WORKFLOW = REPO_ROOT / ".github" / "workflows" / "release.yml"
ZERO_SHA = "0" * 40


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


def _write(path: Path, content: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content, encoding="utf-8")


def _git(repo: Path, *args: str) -> str:
    return _run(["git", "-C", str(repo), *args], cwd=repo, check=True).stdout.strip()


def _commit_all(repo: Path, message: str) -> str:
    _git(repo, "add", "-A")
    _git(repo, "commit", "-m", message)
    return _git(repo, "rev-parse", "HEAD")


def _populate_mini_repo_for_lock4(repo: Path, *, version: str = "0.1.0") -> str:
    _git(repo, "init", "-b", "main")
    _git(repo, "config", "user.name", "Test Bot")
    _git(repo, "config", "user.email", "test@example.com")
    _git(repo, "config", "commit.gpgsign", "false")

    _write(repo / ".gitignore", "*.zip\ndist/\n__pycache__/\n")
    _write(
        repo / ".luacheckrc",
        'std = "luajit"\nmax_line_length = 140\nread_globals = { "_" }\n'
        'files["**/*_spec.lua"] = { std = "luajit+busted" }\n',
    )
    _write(repo / "LICENSE", "GNU AFFERO GENERAL PUBLIC LICENSE\nVersion 3, 19 November 2007\n")
    _write(repo / "NOTICE", "KOReader (AGPL-3.0)\nopdsforcomic.koplugin by hugo1120 (AGPL-3.0)\n")
    _write(repo / "README.md", "# MangaAlpha KOReader Plugin Fixture\n")
    _write(
        repo / "_meta.lua",
        'local _ = function(s) return s end\nreturn {\n'
        '    fullname = _("MangaAlpha"),\n'
        '    description = _("Fixture metadata"),\n'
        f'    version = "{version}",\n}}\n',
    )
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
    _write(repo / "net" / "http_transport.lua", "return {}\n")
    _write(repo / "ui" / "theme.lua", "return {}\n")
    _write(repo / "reader" / "stream_reader.lua", "return {}\n")
    _write(repo / "offline" / "offline_store.lua", "return {}\n")
    _write(
        repo / "docs" / "DECISIONS.md",
        "# Decisions\n\n## UD-01 Sovereign\n- **UD-01**: Fixture.\n\n"
        "## AT-01 AI Trade-offs\n| ID | Binding | Reason |\n| :--- | :--- | :--- |\n"
        "| **AT-01** | `main.lua: TEST_CONST = 42` | Fixture |\n",
    )
    _write(repo / "docs" / "INVARIANTS.md", "# Invariants\n\n### 1.1 Explicit Free\n- Free buffers.\n")
    _write(repo / "docs" / "INVARIANTS_RETIRED.md", "# Retired\n")
    _write(repo / "docs" / "release-notes" / f"v{version}.md", f"# Release v{version}\n\n- Notes.\n")
    _write(
        repo / "spec" / "smoke_spec.lua",
        'describe("smoke", function()\n  it("passes", function()\n    assert.is_true(true)\n  end)\nend)\n',
    )
    _write(repo / "scripts" / "kobo-shim" / "fb_shim.c", "int stub(void) { return 0; }\n")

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

    sha = _commit_all(repo, "baseline release candidate")
    _git(repo, "tag", f"v{version}", sha)
    return sha


def _record_all_five_gate_receipts(repo: Path, receipts_dir: Path, artifacts_dir: Path) -> None:
    ga.record_gate_receipt(repo, "fast_ci", runner="scripts/verify-fast-ci.sh", receipts_dir=receipts_dir)
    ga.record_gate_receipt(
        repo, "dist_package_integrity", runner="scripts/verify-dist-package.py", receipts_dir=receipts_dir
    )
    ga.record_gate_receipt(
        repo, "lua_ffi_fuzz_soak", runner="scripts/run-fuzz-and-soak.sh", receipts_dir=receipts_dir
    )
    ga.record_gate_receipt(
        repo,
        "gcp_arm64_heavy",
        runner="scripts/run-koplugin-heavy-verify.sh",
        receipts_dir=receipts_dir,
        cleanup_verified=True,
        stages=list(ga.GCP_STAGE_ORDER),
    )
    shots = {
        "kobo_bookshelf.png": hashlib.sha256(b"kobo").hexdigest(),
        "kindle_reader.png": hashlib.sha256(b"kindle").hexdigest(),
        "android_settings.png": hashlib.sha256(b"android").hexdigest(),
    }
    manifest_path = artifacts_dir / "visual_manifest.json"
    _write(
        manifest_path,
        json.dumps(
            {
                "schema_version": 2,
                "screenshots": [{"path": name, "sha256": digest} for name, digest in shots.items()],
            },
            indent=2,
        ),
    )
    ga.record_gate_receipt(
        repo,
        "eink_3platform_real_visual",
        status="PARTIAL",
        runner="scripts/verify-koplugin-real-e2e.sh",
        receipts_dir=receipts_dir,
        visual_manifest_path=manifest_path,
    )
    report_path = artifacts_dir / "audit_ok.md"
    shot_lines = [f"- [x] `{k}` sha256=`{v}` (0 FAIL / 0 failed)" for k, v in shots.items()]
    _write(
        report_path,
        "\n".join(
            [
                "# Visual Audit",
                *shot_lines,
                "- [x] D1 (维度 1): PASS (0 FAIL)",
                "- [x] D2 (维度 2): PASS",
                "- [x] D3 (维度 3): PASS",
                "- [x] D4 (维度 4): PASS",
                "- [x] D5 (维度 5): PASS",
                "- [x] D6 (维度 6): PASS",
                "- [x] D7 (维度 7): 0 failed assertions — PASS",
                "- 一级审查（Neon）: PASS | Job ID: `account-1-20261221-120000-abcdef`",
                "- 二级复核（主控 / Coordinator）: 批准放行 (APPROVED)",
                "",
            ]
        ),
    )
    ga.promote_visual_audit_receipt(repo, report_path, receipts_dir=receipts_dir)


class TestSanitizeUbuntuApt(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory(prefix="ko-test-apt-")
        self.root = Path(self.tmp.name)
        self.sources_dir = self.root / "etc" / "apt" / "sources.list.d"
        self.sources_dir.mkdir(parents=True)

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def test_script_is_executable_and_has_valid_bash_syntax(self) -> None:
        self.assertTrue(SANITIZE_SCRIPT.is_file())
        mode = SANITIZE_SCRIPT.stat().st_mode
        self.assertTrue(bool(mode & stat.S_IXUSR), "sanitize-ubuntu-apt.sh must be executable")
        text = SANITIZE_SCRIPT.read_text(encoding="utf-8")
        self.assertNotIn("INVARIANT(§6.13)", text)
        res = _run(["bash", "-n", str(SANITIZE_SCRIPT)], cwd=REPO_ROOT)
        self.assertEqual(res.returncode, 0, res.stderr)

    def test_removes_third_party_sources_and_keeps_official_ubuntu_and_canonical(self) -> None:
        keep_list = self.sources_dir / "ubuntu-security.list"
        keep_canonical = self.sources_dir / "canonical-partner.list"
        keep_sources = self.sources_dir / "ubuntu.sources"
        rm_ms = self.sources_dir / "microsoft-prod.list"
        rm_gh = self.sources_dir / "github-cli.sources"
        rm_mixed = self.sources_dir / "mixed.sources"

        _write(keep_list, "deb http://security.ubuntu.com/ubuntu noble-security main universe\n")
        _write(keep_canonical, "deb [arch=amd64] https://archive.canonical.com/ubuntu noble partner\n")
        _write(
            keep_sources,
            "Types: deb\n"
            "URIs: http://azure.archive.ubuntu.com/ubuntu/\n"
            "  http://ports.ubuntu.com/ubuntu-ports/\n"
            "Suites: noble noble-updates\n"
            "Components: main universe\n",
        )
        _write(
            rm_ms,
            "deb [arch=amd64 signed-by=/usr/share/keyrings/ms.gpg] https://packages.microsoft.com/ubuntu/24.04/prod noble main\n",
        )
        _write(
            rm_gh,
            "Types: deb\nURIs: https://cli.github.com/packages\nSuites: stable\nComponents: main\n",
        )
        _write(
            rm_mixed,
            "Types: deb\n"
            "URIs: http://archive.ubuntu.com/ubuntu/ https://evil.example.invalid/repo\n"
            "Suites: noble\nComponents: main\n",
        )

        # --dry-run must NOT delete files
        dry = _run(
            ["bash", str(SANITIZE_SCRIPT), "--sources-dir", str(self.sources_dir), "--dry-run"],
            cwd=REPO_ROOT,
            check=True,
        )
        self.assertIn("would remove", dry.stdout)
        self.assertTrue(rm_ms.exists())
        self.assertTrue(rm_gh.exists())

        # Real execution removes third-party & mixed sources while preserving official sources
        res = _run(
            ["bash", str(SANITIZE_SCRIPT), "--sources-dir", str(self.sources_dir)],
            cwd=REPO_ROOT,
            check=True,
        )
        self.assertIn("kept=3 removed=3", res.stdout)
        self.assertTrue(keep_list.exists())
        self.assertTrue(keep_canonical.exists())
        self.assertTrue(keep_sources.exists())
        self.assertFalse(rm_ms.exists())
        self.assertFalse(rm_gh.exists())
        self.assertFalse(rm_mixed.exists())

    def test_parses_ubuntu24_mirror_file_and_keep_regex(self) -> None:
        good_mirror = self.root / "etc" / "apt" / "mirrors" / "ubuntu.list"
        bad_mirror = self.root / "etc" / "apt" / "mirrors" / "thirdparty.list"
        _write(
            good_mirror,
            "# Official Ubuntu mirrors\n"
            "http://azure.archive.ubuntu.com/ubuntu/ priority:1\n"
            "http://archive.ubuntu.com/ubuntu/ priority:2\n",
        )
        _write(
            bad_mirror,
            "http://archive.ubuntu.com/ubuntu/ priority:1\n"
            "https://packages.thirdparty.example/ubuntu/ priority:2\n",
        )

        src_good = self.sources_dir / "ubuntu-mirror.sources"
        src_bad = self.sources_dir / "thirdparty-mirror.sources"
        src_missing = self.sources_dir / "missing-mirror.sources"
        src_kept_regex = self.sources_dir / "custom-allowed.list"

        _write(src_good, "Types: deb\nURIs: mirror+file:///etc/apt/mirrors/ubuntu.list\nSuites: noble\n")
        _write(src_bad, "Types: deb\nURIs: mirror+file:///etc/apt/mirrors/thirdparty.list\nSuites: noble\n")
        _write(src_missing, "Types: deb\nURIs: mirror+file:///etc/apt/mirrors/does-not-exist.list\nSuites: noble\n")
        _write(src_kept_regex, "deb https://ppa.custom.example/repo noble main\n")

        env = dict(os.environ, MA_APT_KEEP_REGEX="custom-allowed\\.list")
        _run(
            [
                "bash",
                str(SANITIZE_SCRIPT),
                "--sources-dir",
                str(self.sources_dir),
                "--mirror-root",
                str(self.root),
            ],
            cwd=REPO_ROOT,
            env=env,
            check=True,
        )
        self.assertTrue(src_good.exists())
        self.assertTrue(src_kept_regex.exists())
        self.assertFalse(src_bad.exists())
        self.assertFalse(src_missing.exists())

    def test_apt_retry_exponential_backoff_and_exhaustion(self) -> None:
        counter_file = self.root / "attempts.txt"
        sleep_log = self.root / "sleeps.txt"
        fake_sleep = self.root / "fake_sleep.sh"
        _write(fake_sleep, f'#!/usr/bin/env bash\necho "$1" >> "{sleep_log}"\n')
        os.chmod(fake_sleep, 0o755)

        flaky_cmd = self.root / "flaky.sh"
        _write(
            flaky_cmd,
            "#!/usr/bin/env bash\n"
            f'n=0; [[ -f "{counter_file}" ]] && n="$(cat "{counter_file}")"\n'
            'n=$((n + 1))\n'
            f'echo "$n" > "{counter_file}"\n'
            'if [[ "$n" -lt 3 ]]; then exit 100; fi\n'
            'echo "ok-on-$n"\n',
        )
        os.chmod(flaky_cmd, 0o755)

        env = dict(
            os.environ,
            MA_APT_MAX_ATTEMPTS="4",
            MA_APT_BASE_DELAY_SEC="2",
            MA_APT_MAX_DELAY_SEC="5",
            MA_APT_SLEEP_CMD=str(fake_sleep),
        )
        ok_res = _run(
            ["bash", "-c", f'source "{SANITIZE_SCRIPT}" && apt_retry "{flaky_cmd}"'],
            cwd=REPO_ROOT,
            env=env,
            check=True,
        )
        self.assertIn("ok-on-3", ok_res.stdout)
        self.assertEqual(sleep_log.read_text(encoding="utf-8").splitlines(), ["2", "4"])

        # Exhausting all attempts returns non-zero and caps backoff at MA_APT_MAX_DELAY_SEC
        sleep_log.unlink()
        fail_res = _run(
            ["bash", "-c", f'source "{SANITIZE_SCRIPT}" && apt_retry false'],
            cwd=REPO_ROOT,
            env=env,
        )
        self.assertNotEqual(fail_res.returncode, 0)
        self.assertEqual(sleep_log.read_text(encoding="utf-8").splitlines(), ["2", "4", "5"])


def _extract_top_level_permissions_block(yaml_text: str) -> str:
    """Return the top-level (column-0) `permissions:` YAML block."""
    lines = yaml_text.splitlines()
    block: list[str] = []
    in_block = False
    for line in lines:
        if not in_block:
            if re.match(r"^permissions\s*:", line):
                in_block = True
                block.append(line)
            continue
        if line.strip() == "" or line.startswith((" ", "\t", "#")):
            block.append(line)
        else:
            break
    return "\n".join(block)


class TestWorkflowContracts(unittest.TestCase):
    def test_install_ci_deps_script_is_single_source_and_covers_lua_requires(self) -> None:
        self.assertTrue(INSTALL_CI_DEPS_SCRIPT.is_file())
        mode = INSTALL_CI_DEPS_SCRIPT.stat().st_mode
        self.assertTrue(bool(mode & stat.S_IXUSR), "install-ci-deps.sh must be executable")
        res = _run(["bash", "-n", str(INSTALL_CI_DEPS_SCRIPT)], cwd=REPO_ROOT)
        self.assertEqual(res.returncode, 0, res.stderr)

        script_text = INSTALL_CI_DEPS_SCRIPT.read_text(encoding="utf-8")
        self.assertIn("sanitize-ubuntu-apt.sh", script_text)
        self.assertIn("apt_retry sudo apt-get update", script_text)
        self.assertIn("apt_retry sudo apt-get install", script_text)
        self.assertRegex(script_text, r"luarocks\s+--lua-version=5\.1\s+install\s+luacheck\s+1\.2\.0\b")
        self.assertRegex(script_text, r"luarocks\s+--lua-version=5\.1\s+install\s+busted\s+2\.3\.0\b")

        # Scan all tracked/repo .lua files for external socket*/ssl*/ltn12 requires and verify APT mapping.
        req_re = re.compile(r"""\brequire\s*(?:\(\s*)?["']([^"']+)["']""")
        found_modules: set[str] = set()
        for lua_path in REPO_ROOT.rglob("*.lua"):
            if ".git" in lua_path.parts:
                continue
            raw = lua_path.read_text(encoding="utf-8", errors="replace")
            for match in req_re.finditer(raw):
                found_modules.add(match.group(1))

        external_pkg_map: list[tuple[re.Pattern[str], str]] = [
            (re.compile(r"^(?:socket(?:\..+)?|ltn12)$"), "lua-socket"),
            (re.compile(r"^ssl(?:\..+)?$"), "lua-sec"),
        ]
        matched_external_pkgs: set[str] = set()
        for mod in found_modules:
            for pattern, apt_pkg in external_pkg_map:
                if pattern.fullmatch(mod):
                    matched_external_pkgs.add(apt_pkg)

        # Ensure the scan actually observed LuaSocket usage in the repository.
        self.assertIn("lua-socket", matched_external_pkgs)
        for apt_pkg in sorted(matched_external_pkgs):
            self.assertRegex(
                script_text,
                rf"(?<![A-Za-z0-9_-]){re.escape(apt_pkg)}(?![A-Za-z0-9_-])",
                f"scripts/ci/install-ci-deps.sh missing explicit package mapping for {apt_pkg}",
            )

    def test_ci_and_release_workflows_are_deterministic_pinned_and_unified(self) -> None:
        ci_text = CI_WORKFLOW.read_text(encoding="utf-8")
        rel_text = RELEASE_WORKFLOW.read_text(encoding="utf-8")

        for name, text in (("ci.yml", ci_text), ("release.yml", rel_text)):
            # Strictly zero schedule/cron in either workflow
            self.assertIsNone(
                re.search(r"(?m)^\s*schedule\s*:", text),
                f"{name} must not define a schedule trigger",
            )
            self.assertIsNone(
                re.search(r"(?m)^\s*-?\s*cron\s*:", text),
                f"{name} must not define a cron trigger",
            )

            # Both workflows share the single installer and authoritative fast gate + dist + ASan shim
            self.assertIn("bash scripts/ci/install-ci-deps.sh", text, f"{name} must call install-ci-deps.sh")
            self.assertIn(
                "bash scripts/verify-fast-ci.sh --no-receipt",
                text,
                f"{name} must call verify-fast-ci.sh --no-receipt",
            )
            self.assertIn(
                "python3 scripts/verify-dist-package.py --no-receipt",
                text,
                f"{name} must verify dist package integrity",
            )
            self.assertIn(
                "bash scripts/kobo-shim/build-shim.sh --asan",
                text,
                f"{name} must verify Kobo C shim with ASan",
            )

            # No inline apt-get or luarocks commands may remain in workflow YAML
            self.assertIsNone(
                re.search(r"\b(?:apt-get|luarocks)\b", text),
                f"{name} must not inline apt-get or luarocks commands (use scripts/ci/install-ci-deps.sh)",
            )

            # Top-level permissions must exist and strictly forbid any `: write`
            top_perms = _extract_top_level_permissions_block(text)
            self.assertTrue(top_perms, f"{name} must declare top-level permissions:")
            self.assertIn("contents: read", top_perms, f"{name} top-level permissions must be read-only")
            self.assertIsNone(
                re.search(r":\s*write\b", top_perms),
                f"{name} top-level permissions must not contain ': write':\n{top_perms}",
            )

            # Every external GitHub Action `uses:` must be pinned to a 40-char commit SHA
            uses_refs = re.findall(r"(?m)^\s*(?:-\s*)?uses\s*:\s*([^\s#]+)", text)
            external_refs = [ref for ref in uses_refs if not ref.startswith("./")]
            self.assertTrue(external_refs, f"{name} expected at least one external uses: reference")
            for ref in external_refs:
                self.assertRegex(
                    ref,
                    r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_./-]+@[0-9a-f]{40}$",
                    f"{name} external action is not pinned to a 40-hex commit SHA: {ref}",
                )

        # ci.yml covers both main branch and v*.*.* tags and syntax-checks new scripts
        self.assertIn("- main", ci_text)
        self.assertRegex(ci_text, r'tags:\s*\n\s*-\s*"v\*\.\*\.\*"')
        self.assertIn("scripts/test_ci_and_lock4.py", ci_text)
        self.assertIn("scripts/verify-contract-parity.py", ci_text)
        self.assertIn("scripts/ci/install-ci-deps.sh", ci_text)

        # release.yml preserves Attempt-1 main-branch verification guards
        self.assertIn("head_branch", rel_text)
        self.assertIn("workflow_dispatch", rel_text)
        self.assertIn("head_repository", rel_text)

    def test_verify_fast_ci_wires_contract_parity_and_records_receipt_check(self) -> None:
        fast_text = VERIFY_FAST_CI_SCRIPT.read_text(encoding="utf-8")
        self.assertIn("scripts/verify-contract-parity.py", fast_text)
        self.assertIn("scripts/ci/install-ci-deps.sh", fast_text)
        self.assertIn('"verify-contract-parity"', fast_text)

        with tempfile.TemporaryDirectory(prefix="ko-test-fastci-parity-") as td:
            root = Path(td)
            repo = root / "repo"
            receipts = root / "receipts"
            repo.mkdir()
            _populate_mini_repo_for_lock4(repo, version="0.1.0")
            shutil.copy2(VERIFY_FAST_CI_SCRIPT, repo / "scripts" / "verify-fast-ci.sh")
            shutil.copy2(CONTRACT_PARITY_SCRIPT, repo / "scripts" / "verify-contract-parity.py")
            (repo / "scripts" / "ci").mkdir(parents=True, exist_ok=True)
            shutil.copy2(INSTALL_CI_DEPS_SCRIPT, repo / "scripts" / "ci" / "install-ci-deps.sh")
            contract_dst = repo / "spec" / "fixtures" / "contracts" / "eink_offload"
            shutil.copytree(
                REPO_ROOT / "spec" / "fixtures" / "contracts" / "eink_offload",
                contract_dst,
            )
            contract_dst.chmod(contract_dst.stat().st_mode | stat.S_IWUSR | stat.S_IXUSR)
            for p in contract_dst.rglob("*"):
                if p.is_dir():
                    p.chmod(p.stat().st_mode | stat.S_IWUSR | stat.S_IXUSR)
                else:
                    p.chmod(p.stat().st_mode | stat.S_IWUSR)
            _write(
                repo / "scripts" / "test_gates_and_privacy.py",
                "import unittest\nclass Ok(unittest.TestCase):\n    def test_ok(self): self.assertTrue(True)\n",
            )
            c2 = _commit_all(repo, "wire contract parity into mini repo")

            env = dict(os.environ)
            env["KO_PRIVACY_DENYLIST"] = str(root / "no-such-denylist.txt")
            proc = _run(
                [
                    "bash",
                    str(repo / "scripts" / "verify-fast-ci.sh"),
                    "--repo",
                    str(repo),
                    "--receipts-dir",
                    str(receipts),
                ],
                cwd=repo,
                env=env,
            )
            self.assertEqual(proc.returncode, 0, f"STDOUT:\n{proc.stdout}\nSTDERR:\n{proc.stderr}")
            receipt_data = json.loads((receipts / f"{c2}.json").read_text(encoding="utf-8"))
            checks = receipt_data["gates"]["fast_ci"]["details"]["checks"]
            self.assertIn("verify-contract-parity", checks)


class TestPrePushLock0Immutability(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory(prefix="ko-test-lock0-")
        self.root = Path(self.tmp.name)
        self.repo = self.root / "repo"
        self.bare = self.root / "origin.git"
        self.receipts = self.root / "receipts"
        self.artifacts = self.root / "artifacts"
        self.repo.mkdir()
        self.artifacts.mkdir()

        self.c1 = _populate_mini_repo_for_lock4(self.repo, version="0.1.0")
        _run(["git", "init", "--bare", str(self.bare)], cwd=self.root, check=True)
        _git(self.repo, "remote", "add", "origin", str(self.bare))
        _git(self.repo, "push", "origin", "refs/heads/main:refs/heads/main")
        _record_all_five_gate_receipts(self.repo, self.receipts, self.artifacts)

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def _run_pre_push(
        self,
        stdin_text: str,
        *,
        extra_env: dict[str, str] | None = None,
    ) -> subprocess.CompletedProcess[str]:
        env = dict(os.environ)
        env["KO_GATE_RECEIPTS_DIR"] = str(self.receipts)
        env["KO_PRIVACY_DENYLIST"] = str(self.root / "no-such-denylist.txt")
        env["KO_AUTO_BASE_SKIP_GH"] = "1"
        env["KO_PREPUSH_SKIP_GH_CI"] = "1"
        env.pop("KO_PREPUSH_REMOTE_MAIN_SHA", None)
        env.pop("KO_ALLOW_TAG_REWRITE_APPROVED_BY_USER", None)
        env.pop("KO_ALLOW_TAG_REWRITE_REASON", None)
        if extra_env:
            env.update(extra_env)
        return _run(
            ["bash", str(self.repo / "scripts" / "git-hooks" / "pre-push"), "origin"],
            cwd=self.repo,
            env=env,
            stdin_text=stdin_text,
        )

    def test_first_push_of_new_release_tag_allowed(self) -> None:
        stdin = f"refs/tags/v0.1.0 {self.c1} refs/tags/v0.1.0 {ZERO_SHA}\n"
        res = self._run_pre_push(stdin)
        self.assertEqual(res.returncode, 0, f"STDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}")
        self.assertIn("All Layer 1 & Layer 2 release guards passed", res.stdout)

    def test_overwrite_existing_remote_release_tag_blocked_by_lock0(self) -> None:
        # Publish v0.1.0 at c1 on the real bare remote, then advance main & move local tag to c2.
        _git(self.repo, "push", "origin", "refs/tags/v0.1.0:refs/tags/v0.1.0")
        _write(self.repo / "docs" / "NOTE.md", "second commit\n")
        c2 = _commit_all(self.repo, "advance main after v0.1.0")
        _git(self.repo, "push", "origin", "refs/heads/main:refs/heads/main")
        _git(self.repo, "tag", "-f", "v0.1.0", c2)
        _record_all_five_gate_receipts(self.repo, self.receipts, self.artifacts)

        # 1. Stdin carries remote_sha == c1 (standard git push --force payload) -> BLOCKED by Lock 0
        stdin_force = f"refs/tags/v0.1.0 {c2} refs/tags/v0.1.0 {self.c1}\n"
        res_force = self._run_pre_push(stdin_force)
        self.assertNotEqual(res_force.returncode, 0)
        self.assertIn("Lock 0", res_force.stderr)
        self.assertIn("deleting or force-moving release tags is forbidden", res_force.stderr)

        # 2. Even if stdin passes ZERO_SHA, real `git ls-remote --tags` against bare origin blocks it
        stdin_zero = f"refs/tags/v0.1.0 {c2} refs/tags/v0.1.0 {ZERO_SHA}\n"
        res_ls = self._run_pre_push(stdin_zero)
        self.assertNotEqual(res_ls.returncode, 0)
        self.assertIn("Lock 0", res_ls.stderr)
        self.assertIn("deleting or force-moving release tags is forbidden", res_ls.stderr)

    def test_delete_existing_remote_release_tag_blocked_by_lock0(self) -> None:
        _git(self.repo, "push", "origin", "refs/tags/v0.1.0:refs/tags/v0.1.0")
        stdin_del = f"(delete) {ZERO_SHA} refs/tags/v0.1.0 {self.c1}\n"
        res = self._run_pre_push(stdin_del)
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("Lock 0", res.stderr)
        self.assertIn("deleting or force-moving release tags is forbidden", res.stderr)

    def test_break_glass_requires_approval_and_non_empty_reason(self) -> None:
        _git(self.repo, "push", "origin", "refs/tags/v0.1.0:refs/tags/v0.1.0")
        _write(self.repo / "docs" / "NOTE.md", "retag commit\n")
        c2 = _commit_all(self.repo, "retag candidate")
        _git(self.repo, "push", "origin", "refs/heads/main:refs/heads/main")
        _git(self.repo, "tag", "-f", "v0.1.0", c2)
        _record_all_five_gate_receipts(self.repo, self.receipts, self.artifacts)

        stdin_del = f"(delete) {ZERO_SHA} refs/tags/v0.1.0 {self.c1}\n"
        stdin_force = f"refs/tags/v0.1.0 {c2} refs/tags/v0.1.0 {self.c1}\n"

        # Empty or whitespace-only reason MUST still be blocked
        for bad_env in (
            {"KO_ALLOW_TAG_REWRITE_APPROVED_BY_USER": "1", "KO_ALLOW_TAG_REWRITE_REASON": ""},
            {"KO_ALLOW_TAG_REWRITE_APPROVED_BY_USER": "1", "KO_ALLOW_TAG_REWRITE_REASON": "   \t  "},
            {"KO_ALLOW_TAG_REWRITE_APPROVED_BY_USER": "0", "KO_ALLOW_TAG_REWRITE_REASON": "valid reason"},
        ):
            r_del = self._run_pre_push(stdin_del, extra_env=bad_env)
            self.assertNotEqual(r_del.returncode, 0, f"expected delete block for {bad_env}")
            self.assertIn("Lock 0", r_del.stderr)
            r_force = self._run_pre_push(stdin_force, extra_env=bad_env)
            self.assertNotEqual(r_force.returncode, 0, f"expected overwrite block for {bad_env}")
            self.assertIn("Lock 0", r_force.stderr)

        # Explicit user approval + non-empty reason allows Lock 0 with audit trail
        ok_env = {
            "KO_ALLOW_TAG_REWRITE_APPROVED_BY_USER": "1",
            "KO_ALLOW_TAG_REWRITE_REASON": "Maintainer explicitly approved retag for release fix",
        }
        r_del_ok = self._run_pre_push(stdin_del, extra_env=ok_env)
        self.assertEqual(r_del_ok.returncode, 0, f"STDOUT:\n{r_del_ok.stdout}\nSTDERR:\n{r_del_ok.stderr}")
        self.assertIn("[pre-push AUDIT] [Lock 0]", r_del_ok.stderr)

        r_force_ok = self._run_pre_push(stdin_force, extra_env=ok_env)
        self.assertEqual(r_force_ok.returncode, 0, f"STDOUT:\n{r_force_ok.stdout}\nSTDERR:\n{r_force_ok.stderr}")
        self.assertIn("[pre-push AUDIT] [Lock 0]", r_force_ok.stderr)
        self.assertIn("All Layer 1 & Layer 2 release guards passed", r_force_ok.stdout)


class TestVerifyContractParity(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory(prefix="ko-test-contract-parity-")
        self.root = Path(self.tmp.name)
        self.src_contracts = REPO_ROOT / "spec" / "fixtures" / "contracts" / "eink_offload"

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def _make_pair(self) -> tuple[Path, Path]:
        local_repo = self.root / "local_repo"
        peer_repo = self.root / "peer_repo"
        local_dst = local_repo / "spec" / "fixtures" / "contracts" / "eink_offload"
        peer_dst = peer_repo / "tests" / "contracts" / "eink_offload"
        shutil.copytree(self.src_contracts, local_dst)
        shutil.copytree(self.src_contracts, peer_dst)
        for base in (local_dst, peer_dst):
            base.chmod(base.stat().st_mode | stat.S_IWUSR | stat.S_IXUSR)
            for p in base.rglob("*"):
                if p.is_dir():
                    p.chmod(p.stat().st_mode | stat.S_IWUSR | stat.S_IXUSR)
                else:
                    p.chmod(p.stat().st_mode | stat.S_IWUSR)
        return local_repo, peer_repo

    def test_real_repo_contracts_pass_self_check(self) -> None:
        self.assertTrue(CONTRACT_PARITY_SCRIPT.is_file())
        mode = CONTRACT_PARITY_SCRIPT.stat().st_mode
        self.assertTrue(bool(mode & stat.S_IXUSR), "verify-contract-parity.py must be executable")

        proc = _run(
            [sys.executable, str(CONTRACT_PARITY_SCRIPT), "--repo", str(REPO_ROOT), "--json"],
            cwd=REPO_ROOT,
        )
        self.assertEqual(proc.returncode, 0, f"STDOUT:\n{proc.stdout}\nSTDERR:\n{proc.stderr}")
        data = json.loads(proc.stdout)
        self.assertTrue(data["ok"])
        self.assertEqual(len(data["local_files"]), 3)
        self.assertEqual(data["errors"], [])
        self.assertEqual(data["warnings"], [])

    def test_local_golden_tamper_and_undeclared_file_always_fail(self) -> None:
        local_repo, _peer_repo = self._make_pair()
        contract_dir = local_repo / "spec" / "fixtures" / "contracts" / "eink_offload"
        target = contract_dir / "auth_status_capabilities.golden.json"
        orig_bytes = target.read_bytes()

        # Tamper 1 byte -> fails with rc == 1, even if --allow-peer-skew is passed
        target.write_bytes(orig_bytes + b"\n")
        for extra in ([], ["--allow-peer-skew"]):
            proc = _run(
                [sys.executable, str(CONTRACT_PARITY_SCRIPT), "--repo", str(local_repo), *extra],
                cwd=REPO_ROOT,
            )
            self.assertEqual(proc.returncode, 1)
            self.assertIn("SHA-256 drift", proc.stderr)

        # Restore and drop an undeclared *.golden.json -> fails with rc == 1
        target.write_bytes(orig_bytes)
        _write(contract_dir / "undeclared_extra.golden.json", '{"extra": true}\n')
        proc_extra = _run(
            [sys.executable, str(CONTRACT_PARITY_SCRIPT), "--repo", str(local_repo)],
            cwd=REPO_ROOT,
        )
        self.assertEqual(proc_extra.returncode, 1)
        self.assertIn("undeclared golden file", proc_extra.stderr)

    def test_peer_repo_exact_parity_passes(self) -> None:
        local_repo, peer_repo = self._make_pair()
        proc = _run(
            [
                sys.executable,
                str(CONTRACT_PARITY_SCRIPT),
                "--repo",
                str(local_repo),
                "--peer-repo",
                str(peer_repo),
                "--json",
            ],
            cwd=REPO_ROOT,
        )
        self.assertEqual(proc.returncode, 0, f"STDOUT:\n{proc.stdout}\nSTDERR:\n{proc.stderr}")
        data = json.loads(proc.stdout)
        self.assertTrue(data["ok"])
        self.assertEqual(data["local_manifest_sha256"], data["peer_manifest_sha256"])
        self.assertEqual(data["local_files"], data["peer_files"])
        self.assertEqual(data["warnings"], [])

    def test_peer_repo_skew_fails_by_default_and_warns_with_allow_peer_skew(self) -> None:
        local_repo, peer_repo = self._make_pair()
        peer_dir = peer_repo / "tests" / "contracts" / "eink_offload"
        peer_golden = peer_dir / "offload_fallback_headers.golden.json"
        peer_manifest_path = peer_dir / "schema_manifest.json"

        # Simulate a valid peer contract bump (golden file + peer manifest SHA updated together)
        mutated = peer_golden.read_bytes() + b"\n"
        peer_golden.write_bytes(mutated)
        manifest = json.loads(peer_manifest_path.read_text(encoding="utf-8"))
        manifest["files"][peer_golden.name] = hashlib.sha256(mutated).hexdigest()
        peer_manifest_path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")

        # Default strict mode -> rc == 1
        res_strict = _run(
            [
                sys.executable,
                str(CONTRACT_PARITY_SCRIPT),
                "--repo",
                str(local_repo),
                "--peer-repo",
                str(peer_repo),
            ],
            cwd=REPO_ROOT,
        )
        self.assertEqual(res_strict.returncode, 1)
        self.assertIn("[peer-skew]", res_strict.stderr)

        # With --allow-peer-skew -> rc == 0 and emits WARN
        res_warn = _run(
            [
                sys.executable,
                str(CONTRACT_PARITY_SCRIPT),
                "--repo",
                str(local_repo),
                "--peer-repo",
                str(peer_repo),
                "--allow-peer-skew",
            ],
            cwd=REPO_ROOT,
        )
        self.assertEqual(res_warn.returncode, 0, f"STDOUT:\n{res_warn.stdout}\nSTDERR:\n{res_warn.stderr}")
        self.assertIn("WARN:", res_warn.stderr)
        self.assertIn("[peer-skew]", res_warn.stderr)

        res_warn_json = _run(
            [
                sys.executable,
                str(CONTRACT_PARITY_SCRIPT),
                "--repo",
                str(local_repo),
                "--peer-repo",
                str(peer_repo),
                "--allow-peer-skew",
                "--json",
            ],
            cwd=REPO_ROOT,
        )
        self.assertEqual(res_warn_json.returncode, 0, res_warn_json.stderr)
        data = json.loads(res_warn_json.stdout)
        self.assertTrue(data["ok"])
        self.assertTrue(data["allow_peer_skew"])
        self.assertGreaterEqual(len(data["warnings"]), 2)

        # Peer internal SHA corruption (without updating peer manifest) still fails closed even with --allow-peer-skew
        peer_golden.write_bytes(mutated + b" ")
        res_peer_corrupt = _run(
            [
                sys.executable,
                str(CONTRACT_PARITY_SCRIPT),
                "--repo",
                str(local_repo),
                "--peer-repo",
                str(peer_repo),
                "--allow-peer-skew",
            ],
            cwd=REPO_ROOT,
        )
        self.assertEqual(res_peer_corrupt.returncode, 1)
        self.assertIn("SHA-256 drift", res_peer_corrupt.stderr)


class TestPrePushLock4Hardening(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory(prefix="ko-test-lock4-")
        self.root = Path(self.tmp.name)
        self.repo = self.root / "repo"
        self.receipts = self.root / "receipts"
        self.artifacts = self.root / "artifacts"
        self.fake_bin = self.root / "fake_bin"
        self.repo.mkdir()
        self.artifacts.mkdir()
        self.fake_bin.mkdir()

        self.c1 = _populate_mini_repo_for_lock4(self.repo, version="0.1.0")
        _record_all_five_gate_receipts(self.repo, self.receipts, self.artifacts)
        self.stdin_tag = f"refs/tags/v0.1.0 {self.c1} refs/tags/v0.1.0 {'0' * 40}\n"

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def _run_with_gh_payload(self, runs: list[dict[str, object]]) -> subprocess.CompletedProcess[str]:
        fake_gh = self.fake_bin / "gh"
        payload = {"workflow_runs": runs}
        _write(fake_gh, f"#!/usr/bin/env bash\ncat <<'JSON'\n{json.dumps(payload)}\nJSON\n")
        os.chmod(fake_gh, 0o755)

        env = dict(os.environ)
        env["KO_GATE_RECEIPTS_DIR"] = str(self.receipts)
        env["KO_PRIVACY_DENYLIST"] = str(self.root / "no-such-denylist.txt")
        env["KO_AUTO_BASE_SKIP_GH"] = "1"
        env["KO_PREPUSH_SKIP_GH_CI"] = "0"
        env["KO_PREPUSH_REMOTE_MAIN_SHA"] = self.c1
        env["PATH"] = f"{self.fake_bin}:{env.get('PATH', '')}"
        return _run(
            ["bash", str(self.repo / "scripts" / "git-hooks" / "pre-push"), "origin"],
            cwd=self.repo,
            env=env,
            stdin_text=self.stdin_tag,
        )

    def test_blocks_when_only_non_main_branch_is_green(self) -> None:
        res = self._run_with_gh_payload(
            [
                {
                    "id": 101,
                    "head_sha": self.c1,
                    "head_branch": "feat/sneaky-branch",
                    "status": "completed",
                    "conclusion": "success",
                    "run_attempt": 1,
                }
            ]
        )
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("Lock 4", res.stderr)
        self.assertIn("main", res.stderr)

        # Also block head_branch=None (detached/tag run only)
        res_null = self._run_with_gh_payload(
            [
                {
                    "id": 102,
                    "head_sha": self.c1,
                    "head_branch": None,
                    "status": "completed",
                    "conclusion": "success",
                    "run_attempt": 1,
                }
            ]
        )
        self.assertNotEqual(res_null.returncode, 0)
        self.assertIn("Lock 4", res_null.stderr)

    def test_blocks_when_main_has_green_plus_failed_or_in_progress_or_rerun(self) -> None:
        green_main = {
            "id": 201,
            "head_sha": self.c1,
            "head_branch": "main",
            "status": "completed",
            "conclusion": "success",
            "run_attempt": 1,
        }
        # 1) Green + failed on main -> BLOCKED
        res_fail = self._run_with_gh_payload(
            [
                green_main,
                {
                    "id": 202,
                    "head_sha": self.c1,
                    "head_branch": "main",
                    "status": "completed",
                    "conclusion": "failure",
                    "run_attempt": 1,
                },
            ]
        )
        self.assertNotEqual(res_fail.returncode, 0)
        self.assertIn("Lock 4", res_fail.stderr)

        # 2) Green + in_progress on main -> BLOCKED
        res_prog = self._run_with_gh_payload(
            [
                green_main,
                {
                    "id": 203,
                    "head_sha": self.c1,
                    "head_branch": "main",
                    "status": "in_progress",
                    "conclusion": None,
                    "run_attempt": 1,
                },
            ]
        )
        self.assertNotEqual(res_prog.returncode, 0)
        self.assertIn("Lock 4", res_prog.stderr)

        # 3) Green + rerun (run_attempt==2) on main -> BLOCKED
        res_mix_rerun = self._run_with_gh_payload(
            [
                green_main,
                {
                    "id": 204,
                    "head_sha": self.c1,
                    "head_branch": "main",
                    "status": "completed",
                    "conclusion": "success",
                    "run_attempt": 2,
                },
            ]
        )
        self.assertNotEqual(res_mix_rerun.returncode, 0)
        self.assertIn("Attempt-1", res_mix_rerun.stderr)

    def test_blocks_when_main_only_passed_on_run_attempt_2(self) -> None:
        res = self._run_with_gh_payload(
            [
                {
                    "id": 301,
                    "head_sha": self.c1,
                    "head_branch": "main",
                    "status": "completed",
                    "conclusion": "success",
                    "run_attempt": 2,
                }
            ]
        )
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("Lock 4", res.stderr)
        self.assertIn("Attempt-1", res.stderr)

    def test_allows_when_all_main_runs_are_completed_success_attempt_1(self) -> None:
        res = self._run_with_gh_payload(
            [
                {
                    "id": 401,
                    "head_sha": self.c1,
                    "head_branch": "main",
                    "status": "completed",
                    "conclusion": "success",
                    "run_attempt": 1,
                },
                {
                    "id": 402,
                    "head_sha": self.c1,
                    "head_branch": "main",
                    "status": "completed",
                    "conclusion": "success",
                    "run_attempt": 1,
                },
                # Non-main branch run on same SHA is ignored when filtering main runs
                {
                    "id": 403,
                    "head_sha": self.c1,
                    "head_branch": "v0.1.0",
                    "status": "in_progress",
                    "conclusion": None,
                    "run_attempt": 1,
                },
            ]
        )
        self.assertEqual(res.returncode, 0, f"STDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}")
        self.assertIn("All Layer 1 & Layer 2 release guards passed", res.stdout)

    def test_ignores_fork_pull_request_on_same_named_main_branch(self) -> None:
        # 1) Real green main push + failed/in-progress/rerun Fork PR targeting main with head_branch="main" -> ALLOWED
        res_ok = self._run_with_gh_payload(
            [
                {
                    "id": 501,
                    "head_sha": self.c1,
                    "head_branch": "main",
                    "event": "push",
                    "head_repository": {"full_name": "MangaAlpha/MangaAlpha.koplugin"},
                    "status": "completed",
                    "conclusion": "success",
                    "run_attempt": 1,
                },
                {
                    "id": 502,
                    "head_sha": self.c1,
                    "head_branch": "main",
                    "event": "pull_request",
                    "head_repository": {"full_name": "fork-contributor/mangaalpha.koplugin"},
                    "status": "completed",
                    "conclusion": "failure",
                    "run_attempt": 2,
                },
                {
                    "id": 503,
                    "head_sha": self.c1,
                    "head_branch": "main",
                    "event": "pull_request",
                    "head_repository": {"full_name": "fork-contributor/mangaalpha.koplugin"},
                    "status": "in_progress",
                    "conclusion": None,
                    "run_attempt": 1,
                },
            ]
        )
        self.assertEqual(res_ok.returncode, 0, f"STDOUT:\n{res_ok.stdout}\nSTDERR:\n{res_ok.stderr}")
        self.assertIn("All Layer 1 & Layer 2 release guards passed", res_ok.stdout)

        # 2) ONLY a green Fork PR (event="pull_request", head_branch="main") -> BLOCKED
        res_pr_only = self._run_with_gh_payload(
            [
                {
                    "id": 504,
                    "head_sha": self.c1,
                    "head_branch": "main",
                    "event": "pull_request",
                    "head_repository": {"full_name": "fork-contributor/mangaalpha.koplugin"},
                    "status": "completed",
                    "conclusion": "success",
                    "run_attempt": 1,
                }
            ]
        )
        self.assertNotEqual(res_pr_only.returncode, 0)
        self.assertIn("Lock 4", res_pr_only.stderr)

        # 3) ONLY a green run from a foreign head_repository slug -> BLOCKED
        res_foreign_repo = self._run_with_gh_payload(
            [
                {
                    "id": 505,
                    "head_sha": self.c1,
                    "head_branch": "main",
                    "event": "push",
                    "head_repository": {"full_name": "evil-fork/mangaalpha.koplugin"},
                    "status": "completed",
                    "conclusion": "success",
                    "run_attempt": 1,
                }
            ]
        )
        self.assertNotEqual(res_foreign_repo.returncode, 0)
        self.assertIn("Lock 4", res_foreign_repo.stderr)

        # 4) Green workflow_dispatch on main with matching head_repository -> ALLOWED
        res_dispatch = self._run_with_gh_payload(
            [
                {
                    "id": 506,
                    "head_sha": self.c1,
                    "head_branch": "main",
                    "event": "workflow_dispatch",
                    "head_repository": {"full_name": "mangaalpha/mangaalpha.koplugin"},
                    "status": "completed",
                    "conclusion": "success",
                    "run_attempt": 1,
                }
            ]
        )
        self.assertEqual(res_dispatch.returncode, 0, f"STDOUT:\n{res_dispatch.stdout}\nSTDERR:\n{res_dispatch.stderr}")


if __name__ == "__main__":
    unittest.main()
