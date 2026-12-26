#!/usr/bin/env python3
"""Comprehensive unit tests for dual-suite (eink_offload + koplugin_api) contract parity verifier."""

from __future__ import annotations

import hashlib
import importlib.util
import json
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest

SCRIPTS_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPTS_DIR.parent
CONTRACT_PARITY_SCRIPT = SCRIPTS_DIR / "verify-contract-parity.py"
EINK_FIXTURES = REPO_ROOT / "spec" / "fixtures" / "contracts" / "eink_offload"
KOPLUGIN_API_FIXTURES = REPO_ROOT / "spec" / "fixtures" / "contracts" / "koplugin_api"
SYNTHETIC_SERVER_SCRIPT = SCRIPTS_DIR / "e2e" / "synthetic_ma_server.py"

EXPECTED_BOOKSHELF_SHA256 = "e04c97f749aa8c75c4d626c870c5cd211686b325efd27b4bde3f8b0622d3fcac"
EXPECTED_PROGRESS_SHA256 = "22097997d598583ed93722847ea0eb599de85b9028ca035083a8dae0f52d9878"


def _run(cmd: list[str], *, cwd: Path = REPO_ROOT) -> subprocess.CompletedProcess[str]:
    return subprocess.run(cmd, cwd=str(cwd), capture_output=True, text=True)


def _write(path: Path, content: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content, encoding="utf-8")


class TestDualContractParityVerifier(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory(prefix="ko-test-dual-parity-")
        self.root = Path(self.tmp.name)

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def _make_dual_pair(self) -> tuple[Path, Path]:
        local_repo = self.root / "local_repo"
        peer_repo = self.root / "peer_repo"
        for suite, src in (("eink_offload", EINK_FIXTURES), ("koplugin_api", KOPLUGIN_API_FIXTURES)):
            local_dst = local_repo / "spec" / "fixtures" / "contracts" / suite
            peer_dst = peer_repo / "tests" / "contracts" / suite
            shutil.copytree(src, local_dst)
            shutil.copytree(src, peer_dst)
            for base in (local_dst, peer_dst):
                base.chmod(base.stat().st_mode | stat.S_IWUSR | stat.S_IXUSR)
                for p in base.rglob("*"):
                    if p.is_dir():
                        p.chmod(p.stat().st_mode | stat.S_IWUSR | stat.S_IXUSR)
                    else:
                        p.chmod(p.stat().st_mode | stat.S_IWUSR)
        return local_repo, peer_repo

    def test_real_repo_passes_both_eink_offload_and_koplugin_api(self) -> None:
        self.assertTrue(CONTRACT_PARITY_SCRIPT.is_file())
        mode = CONTRACT_PARITY_SCRIPT.stat().st_mode
        self.assertTrue(bool(mode & stat.S_IXUSR), "verify-contract-parity.py must remain executable")

        proc = _run([sys.executable, str(CONTRACT_PARITY_SCRIPT), "--repo", str(REPO_ROOT), "--json"])
        self.assertEqual(proc.returncode, 0, f"STDOUT:\n{proc.stdout}\nSTDERR:\n{proc.stderr}")
        data = json.loads(proc.stdout)

        self.assertTrue(data["ok"])
        self.assertEqual(data["contract"], "all")
        self.assertEqual(data["errors"], [])
        self.assertEqual(data["warnings"], [])

        # Backward-compatible top-level keys remain pinned to eink_offload.
        self.assertEqual(data["local_contract_dir"], "spec/fixtures/contracts/eink_offload")
        self.assertEqual(len(data["local_files"]), 3)
        self.assertIsNotNone(data["local_manifest_sha256"])
        self.assertIsNone(data["peer_repo"])

        # Per-contract summary covers both suites with exact golden SHA-256 digests.
        self.assertEqual(sorted(data["contracts"].keys()), ["eink_offload", "koplugin_api"])
        eink = data["contracts"]["eink_offload"]
        koapi = data["contracts"]["koplugin_api"]
        self.assertTrue(eink["ok"])
        self.assertEqual(len(eink["local_files"]), 3)
        self.assertTrue(koapi["ok"])
        self.assertEqual(koapi["local_contract_dir"], "spec/fixtures/contracts/koplugin_api")
        self.assertEqual(
            koapi["local_files"],
            {
                "bookshelf_dto.golden.json": EXPECTED_BOOKSHELF_SHA256,
                "read_progress_sync.golden.json": EXPECTED_PROGRESS_SHA256,
            },
        )

    def test_contract_selector_filters_individual_suites(self) -> None:
        p_eink = _run(
            [sys.executable, str(CONTRACT_PARITY_SCRIPT), "--repo", str(REPO_ROOT), "--contract", "eink_offload", "--json"]
        )
        self.assertEqual(p_eink.returncode, 0, p_eink.stderr)
        d_eink = json.loads(p_eink.stdout)
        self.assertEqual(list(d_eink["contracts"].keys()), ["eink_offload"])
        self.assertEqual(d_eink["local_contract_dir"], "spec/fixtures/contracts/eink_offload")

        p_ko = _run(
            [sys.executable, str(CONTRACT_PARITY_SCRIPT), "--repo", str(REPO_ROOT), "--contract", "koplugin_api", "--json"]
        )
        self.assertEqual(p_ko.returncode, 0, p_ko.stderr)
        d_ko = json.loads(p_ko.stdout)
        self.assertEqual(list(d_ko["contracts"].keys()), ["koplugin_api"])
        self.assertEqual(d_ko["local_contract_dir"], "spec/fixtures/contracts/koplugin_api")
        self.assertEqual(len(d_ko["local_files"]), 2)
        self.assertEqual(d_ko["local_files"]["bookshelf_dto.golden.json"], EXPECTED_BOOKSHELF_SHA256)

    def test_koplugin_api_tamper_fails_closed_even_with_allow_peer_skew(self) -> None:
        local_repo, _peer_repo = self._make_dual_pair()
        ko_dir = local_repo / "spec" / "fixtures" / "contracts" / "koplugin_api"

        for fname in ("bookshelf_dto.golden.json", "read_progress_sync.golden.json"):
            target = ko_dir / fname
            orig = target.read_bytes()
            target.write_bytes(orig + b" ")
            for extra in ([], ["--allow-peer-skew"], ["--contract", "koplugin_api"]):
                proc = _run([sys.executable, str(CONTRACT_PARITY_SCRIPT), "--repo", str(local_repo), *extra])
                self.assertEqual(proc.returncode, 1, f"tamper on {fname} with {extra} must fail closed")
                self.assertIn("SHA-256 drift", proc.stderr)
                self.assertIn("koplugin_api", proc.stderr)
            target.write_bytes(orig)

    def test_koplugin_api_undeclared_golden_and_missing_required_field_blocked(self) -> None:
        local_repo, _peer_repo = self._make_dual_pair()
        ko_dir = local_repo / "spec" / "fixtures" / "contracts" / "koplugin_api"

        # 1. Undeclared golden file is rejected.
        rogue = ko_dir / "undeclared_bookshelf_v2.golden.json"
        _write(rogue, '{"extra": true}\n')
        proc_rogue = _run([sys.executable, str(CONTRACT_PARITY_SCRIPT), "--repo", str(local_repo)])
        self.assertEqual(proc_rogue.returncode, 1)
        self.assertIn("undeclared golden file", proc_rogue.stderr)
        rogue.unlink()

        # 2. Removing a required field (even when manifest SHA is updated) is rejected.
        dto_path = ko_dir / "bookshelf_dto.golden.json"
        manifest_path = ko_dir / "schema_manifest.json"
        dto_obj = json.loads(dto_path.read_text(encoding="utf-8"))
        dto_obj.pop("continueReading")
        new_raw = (json.dumps(dto_obj, indent=2) + "\n").encode("utf-8")
        dto_path.write_bytes(new_raw)
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        manifest["files"]["bookshelf_dto.golden.json"] = hashlib.sha256(new_raw).hexdigest()
        manifest_path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")

        proc_req = _run([sys.executable, str(CONTRACT_PARITY_SCRIPT), "--repo", str(local_repo)])
        self.assertEqual(proc_req.returncode, 1)
        self.assertIn("missing required field", proc_req.stderr)
        self.assertIn("continueReading.endpoint", proc_req.stderr)

    def test_dual_peer_repo_exact_parity_passes(self) -> None:
        local_repo, peer_repo = self._make_dual_pair()
        proc = _run(
            [
                sys.executable,
                str(CONTRACT_PARITY_SCRIPT),
                "--repo",
                str(local_repo),
                "--peer-repo",
                str(peer_repo),
                "--json",
            ]
        )
        self.assertEqual(proc.returncode, 0, f"STDOUT:\n{proc.stdout}\nSTDERR:\n{proc.stderr}")
        data = json.loads(proc.stdout)
        self.assertTrue(data["ok"])
        self.assertEqual(data["errors"], [])
        self.assertEqual(data["warnings"], [])
        for suite in ("eink_offload", "koplugin_api"):
            entry = data["contracts"][suite]
            self.assertTrue(entry["ok"])
            self.assertEqual(entry["local_manifest_sha256"], entry["peer_manifest_sha256"])
            self.assertEqual(entry["local_files"], entry["peer_files"])
            self.assertEqual(entry["warnings"], [])

    def test_koplugin_api_peer_skew_fails_by_default_and_warns_with_allow_peer_skew(self) -> None:
        local_repo, peer_repo = self._make_dual_pair()
        peer_ko_dir = peer_repo / "tests" / "contracts" / "koplugin_api"
        peer_golden = peer_ko_dir / "read_progress_sync.golden.json"
        peer_manifest_path = peer_ko_dir / "schema_manifest.json"

        # Valid peer contract bump: golden + manifest SHA updated together.
        mutated = peer_golden.read_bytes() + b"\n"
        peer_golden.write_bytes(mutated)
        manifest = json.loads(peer_manifest_path.read_text(encoding="utf-8"))
        manifest["files"][peer_golden.name] = hashlib.sha256(mutated).hexdigest()
        peer_manifest_path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")

        # Strict default fails closed with exit 1.
        res_strict = _run(
            [
                sys.executable,
                str(CONTRACT_PARITY_SCRIPT),
                "--repo",
                str(local_repo),
                "--peer-repo",
                str(peer_repo),
            ]
        )
        self.assertEqual(res_strict.returncode, 1)
        self.assertIn("[peer-skew]", res_strict.stderr)
        self.assertIn("koplugin_api", res_strict.stderr)

        # --allow-peer-skew downgrades cross-repo skew to WARN and exits 0.
        res_warn = _run(
            [
                sys.executable,
                str(CONTRACT_PARITY_SCRIPT),
                "--repo",
                str(local_repo),
                "--peer-repo",
                str(peer_repo),
                "--allow-peer-skew",
                "--json",
            ]
        )
        self.assertEqual(res_warn.returncode, 0, f"STDOUT:\n{res_warn.stdout}\nSTDERR:\n{res_warn.stderr}")
        self.assertIn("WARN:", res_warn.stderr)
        self.assertIn("[peer-skew]", res_warn.stderr)
        data = json.loads(res_warn.stdout)
        self.assertTrue(data["ok"])
        self.assertTrue(data["allow_peer_skew"])
        self.assertEqual(data["contracts"]["eink_offload"]["warnings"], [])
        self.assertGreaterEqual(len(data["contracts"]["koplugin_api"]["warnings"]), 2)

        # Corrupting peer golden without updating peer manifest still fails closed even with --allow-peer-skew.
        peer_golden.write_bytes(mutated + b" ")
        res_corrupt = _run(
            [
                sys.executable,
                str(CONTRACT_PARITY_SCRIPT),
                "--repo",
                str(local_repo),
                "--peer-repo",
                str(peer_repo),
                "--allow-peer-skew",
            ]
        )
        self.assertEqual(res_corrupt.returncode, 1)
        self.assertIn("SHA-256 drift", res_corrupt.stderr)

    def test_missing_koplugin_api_in_peer_or_explicit_flag_or_compat_repo_fails_closed(self) -> None:
        local_repo, peer_repo = self._make_dual_pair()

        # 1. Local has koplugin_api, peer is missing koplugin_api -> FAIL CLOSED.
        shutil.rmtree(peer_repo / "tests" / "contracts" / "koplugin_api")
        res_missing_peer = _run(
            [
                sys.executable,
                str(CONTRACT_PARITY_SCRIPT),
                "--repo",
                str(local_repo),
                "--peer-repo",
                str(peer_repo),
            ]
        )
        self.assertEqual(res_missing_peer.returncode, 1)
        self.assertIn("peer:koplugin_api", res_missing_peer.stderr)
        self.assertIn("missing contract directory", res_missing_peer.stderr)

        # 2. Legacy single-contract synthetic repo (only eink_offload) passes default `--contract all`
        #    but fails closed under explicit `--contract koplugin_api`.
        shutil.rmtree(local_repo / "spec" / "fixtures" / "contracts" / "koplugin_api")
        res_legacy_ok = _run(
            [
                sys.executable,
                str(CONTRACT_PARITY_SCRIPT),
                "--repo",
                str(local_repo),
                "--peer-repo",
                str(peer_repo),
                "--json",
            ]
        )
        self.assertEqual(res_legacy_ok.returncode, 0, res_legacy_ok.stderr)
        self.assertEqual(list(json.loads(res_legacy_ok.stdout)["contracts"].keys()), ["eink_offload"])

        res_explicit_fail = _run(
            [
                sys.executable,
                str(CONTRACT_PARITY_SCRIPT),
                "--repo",
                str(local_repo),
                "--contract",
                "koplugin_api",
            ]
        )
        self.assertEqual(res_explicit_fail.returncode, 1)
        self.assertIn("local:koplugin_api", res_explicit_fail.stderr)

        # 3. Repo carrying spec/compat_n_minus_1_spec.lua cannot silently drop koplugin_api even under default all.
        _write(local_repo / "spec" / "compat_n_minus_1_spec.lua", "-- compat spec marker\n")
        res_compat_fail = _run([sys.executable, str(CONTRACT_PARITY_SCRIPT), "--repo", str(local_repo)])
        self.assertEqual(res_compat_fail.returncode, 1)
        self.assertIn("local:koplugin_api", res_compat_fail.stderr)

    def test_synthetic_ma_server_dto_fields_align_with_koplugin_api_golden(self) -> None:
        spec = importlib.util.spec_from_file_location("synth_srv_koplugin_api", SYNTHETIC_SERVER_SCRIPT)
        assert spec is not None and spec.loader is not None
        srv = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(srv)

        bookshelf = json.loads((KOPLUGIN_API_FIXTURES / "bookshelf_dto.golden.json").read_text(encoding="utf-8"))
        progress = json.loads((KOPLUGIN_API_FIXTURES / "read_progress_sync.golden.json").read_text(encoding="utf-8"))

        cat = srv.SyntheticCatalog(api_key="test-key-synth", offload_mode="enabled")

        # Library DTO fields align with golden sample.
        lib_sample_keys = set(bookshelf["libraries"]["itemSample"].keys())
        self.assertTrue(cat.libraries)
        self.assertTrue(set(cat.libraries[0].keys()).issubset(lib_sample_keys))

        # Page envelope fields align with golden pageEnvelopeSample.
        page_env = srv._paginate(list(cat.series.values()), {})
        env_keys = set(bookshelf["seriesPage"]["pageEnvelopeSample"].keys())
        self.assertTrue(set(page_env.keys()).issubset(env_keys))

        # Series, book, collection, and readlist core DTO keys align with golden samples.
        series_sample = bookshelf["seriesPage"]["contentSample"]
        book_sample = bookshelf["booksPage"]["contentSample"]
        col_sample = bookshelf["collectionsPage"]["contentSample"]
        rl_sample = bookshelf["readlistsPage"]["contentSample"]

        s0 = cat.series["series-manga-01"]
        for key in ("id", "libraryId", "name", "booksCount", "booksReadCount", "booksUnreadCount", "lastModified"):
            self.assertIn(key, s0)
            self.assertIn(key, series_sample)
        for mkey in ("title", "summary", "status", "publisher", "language", "tags"):
            self.assertIn(mkey, s0["metadata"])
            self.assertIn(mkey, series_sample["metadata"])

        b0 = cat.books["book-manga-01"]
        for key in ("id", "seriesId", "seriesTitle", "libraryId", "name", "number", "sizeBytes", "media", "metadata"):
            self.assertIn(key, b0)
            self.assertIn(key, book_sample)
        for mk in ("status", "mediaType", "mediaProfile", "pagesCount"):
            self.assertIn(mk, b0["media"])
            self.assertIn(mk, book_sample["media"])
        self.assertIn("readProgress", bookshelf["booksPage"]["nullableFields"])
        for pkey in ("page", "completed", "readDate"):
            self.assertIn(pkey, b0["readProgress"])
            self.assertIn(pkey, progress["progressDtoSample"])

        for key in ("id", "name", "ordered", "seriesIds"):
            self.assertIn(key, cat.collections[0])
            self.assertIn(key, col_sample)
        for key in ("id", "name", "ordered", "bookIds"):
            self.assertIn(key, cat.readlists[0])
            self.assertIn(key, rl_sample)

        # Auth header & forbidden headers align with koplugin_api contract.
        self.assertEqual(bookshelf["authHeader"], "X-API-Key")
        self.assertEqual(srv.FORBIDDEN_HEADERS, frozenset({"origin", "referer", "sec-fetch-site"}))


if __name__ == "__main__":
    unittest.main()
