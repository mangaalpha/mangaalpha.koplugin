#!/usr/bin/env python3
"""Zero-mock Android real KOReader APK automated E2E driver (stdlib only).

Drives an Android emulator/device over ADB:
  * sets up `adb reverse tcp:<port> tcp:<port>` to the local synthetic MangaAlpha server
  * starts a real-time `adb logcat` crash/ANR/SIGSEGV/Lua-error watchdog thread
  * installs the official KOReader APK and grants storage permissions (API 23..34)
  * deploys either selftest_canary.koplugin (--harness-selftest) or unpacked --plugin-zip
  * launches org.koreader.launcher/.MainActivity, sends real input tap/key events,
    captures real screencap PNGs, and fails closed on any crash/fatal logcat event.
"""

from __future__ import annotations

import argparse
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import threading
import time
from typing import Any
import zipfile
import zlib


KOREADER_PKG = "org.koreader.launcher"
KOREADER_ACTIVITY = "org.koreader.launcher/.MainActivity"
REMOTE_PLUGINS_DIR = "/sdcard/koreader/plugins"

FATAL_PATTERNS: list[tuple[str, re.Pattern[str]]] = [
    ("FATAL_EXCEPTION", re.compile(r"FATAL EXCEPTION", re.IGNORECASE)),
    ("ANR", re.compile(r"ANR in org\.koreader", re.IGNORECASE)),
    ("SIGSEGV", re.compile(r"signal 11 \(SIGSEGV\)|Fatal signal 11|Fatal signal 6", re.IGNORECASE)),
    ("INJECTED_CRASH", re.compile(r"MA_SELFTEST_INJECTED_CRASH")),
    ("LUA_HANDLER_ERROR", re.compile(r"An error occurred while executing|stack traceback:|LUA_ERR")),
    ("KOREADER_LUA_ERROR", re.compile(r"\bERROR\b.*\b(?:koreader|koplugin|main\.lua|\.lua:\d+)", re.IGNORECASE)),
]


class LogcatWatchdog:
    """Background adb logcat reader capturing crash/ANR/Lua-error signatures."""

    def __init__(self, adb_bin: str, serial: str, log_out_path: Path) -> None:
        self._adb_bin = adb_bin
        self._serial = serial
        self._log_out_path = log_out_path
        self._proc: subprocess.Popen[str] | None = None
        self._thread: threading.Thread | None = None
        self._stop = threading.Event()
        self._lock = threading.Lock()
        self.crash_events: list[dict[str, str]] = []
        self.line_count = 0

    def start(self) -> None:
        cmd = [self._adb_bin, "-s", self._serial, "logcat", "-v", "time"]
        self._proc = subprocess.Popen(
            cmd,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            encoding="utf-8",
            errors="replace",
            bufsize=1,
        )
        self._thread = threading.Thread(target=self._run, daemon=True)
        self._thread.start()

    def _run(self) -> None:
        assert self._proc is not None and self._proc.stdout is not None
        self._log_out_path.parent.mkdir(parents=True, exist_ok=True)
        with self._log_out_path.open("w", encoding="utf-8", errors="replace") as lf:
            for line in self._proc.stdout:
                if self._stop.is_set():
                    break
                lf.write(line)
                with self._lock:
                    self.line_count += 1
                    for label, pat in FATAL_PATTERNS:
                        if pat.search(line):
                            self.crash_events.append({
                                "kind": label,
                                "line": line.strip()[:400],
                            })
                            break

    def has_crash(self) -> bool:
        with self._lock:
            return len(self.crash_events) > 0

    def snapshot(self) -> tuple[int, list[dict[str, str]]]:
        with self._lock:
            return self.line_count, list(self.crash_events)

    def stop(self) -> None:
        self._stop.set()
        if self._proc is not None:
            try:
                self._proc.terminate()
                self._proc.wait(timeout=3)
            except Exception:
                try:
                    self._proc.kill()
                except Exception:
                    pass
        if self._thread is not None:
            self._thread.join(timeout=3)


def run_adb(
    adb_bin: str,
    serial: str,
    args: list[str],
    *,
    timeout: int = 30,
    check: bool = True,
    capture_bytes: bool = False,
) -> subprocess.CompletedProcess[Any]:
    cmd = [adb_bin, "-s", serial] + args
    if capture_bytes:
        return subprocess.run(cmd, capture_output=True, timeout=timeout, check=check)
    return subprocess.run(
        cmd,
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
        timeout=timeout,
        check=check,
    )


def detect_api_level(adb_bin: str, serial: str) -> int:
    res = run_adb(adb_bin, serial, ["shell", "getprop", "ro.build.version.sdk"], check=False)
    try:
        return int(res.stdout.strip())
    except ValueError:
        return 0


def detect_screen_size(adb_bin: str, serial: str) -> tuple[int, int]:
    res = run_adb(adb_bin, serial, ["shell", "wm", "size"], check=False)
    m = re.search(r"(\d+)x(\d+)", res.stdout)
    if m:
        return int(m.group(1)), int(m.group(2))
    return 1080, 1920


def verify_device_health_tunnel(adb_bin: str, serial: str, port: int) -> dict[str, Any]:
    url = f"http://127.0.0.1:{port}/health"
    rev = run_adb(adb_bin, serial, ["reverse", "--list"], check=False)
    tunnel_listed = f"tcp:{port}" in (rev.stdout or "")
    # Attempt direct in-device HTTP check using whichever shell utility exists on the image.
    probe_cmd = (
        f"if command -v curl >/dev/null 2>&1; then curl -fsS -m 5 {url}; "
        f"elif command -v wget >/dev/null 2>&1; then wget -qO- -T 5 {url}; "
        f"elif command -v toybox >/dev/null 2>&1 && toybox nc -h >/dev/null 2>&1; then "
        f"printf 'GET /health HTTP/1.0\\r\\nHost: 127.0.0.1\\r\\n\\r\\n' | toybox nc 127.0.0.1 {port}; "
        f"else echo NO_DEVICE_HTTP_TOOL; fi"
    )
    probe = run_adb(adb_bin, serial, ["shell", probe_cmd], timeout=15, check=False)
    out = (probe.stdout or "").strip()
    http_verified = '"ok"' in out
    return {
        "url": url,
        "reverse_listed": tunnel_listed,
        "http_verified": http_verified,
        "raw_output": out[:200],
    }


def capture_screencap(adb_bin: str, serial: str, dest: Path) -> bool:
    dest.parent.mkdir(parents=True, exist_ok=True)
    res = run_adb(adb_bin, serial, ["exec-out", "screencap", "-p"], timeout=25, check=False, capture_bytes=True)
    if res.returncode != 0 or not res.stdout.startswith(b"\x89PNG\r\n\x1a\n"):
        return False
    dest.write_bytes(res.stdout)
    return True


def is_koreader_foreground(adb_bin: str, serial: str) -> bool:
    res = run_adb(adb_bin, serial, ["shell", "dumpsys", "window", "windows"], timeout=15, check=False)
    txt = res.stdout or ""
    if KOREADER_PKG in txt and ("mCurrentFocus" in txt or "mFocusedApp" in txt):
        for line in txt.splitlines():
            if ("mCurrentFocus" in line or "mFocusedApp" in line) and KOREADER_PKG in line:
                return True
    res2 = run_adb(adb_bin, serial, ["shell", "pidof", KOREADER_PKG], timeout=10, check=False)
    return bool((res2.stdout or "").strip())


def wait_for_koreader_ready(
    adb_bin: str,
    serial: str,
    watchdog: LogcatWatchdog,
    timeout_sec: int,
    *,
    selftest: bool = False,
) -> bool:
    deadline = time.monotonic() + max(10, timeout_sec)
    fg_seen_at: float | None = None
    while time.monotonic() < deadline:
        if watchdog.has_crash():
            return False
        if selftest:
            st = run_adb(
                adb_bin,
                serial,
                ["shell", "cat", "/sdcard/koreader/selftest_canary_state.txt"],
                timeout=10,
                check=False,
            )
            if st.returncode == 0 and "taps=" in (st.stdout or ""):
                # Allow KOReader's first-run 3s "Book info cache database updated." toast to auto-dismiss.
                time.sleep(4.2)
                return not watchdog.has_crash()
        if is_koreader_foreground(adb_bin, serial):
            if fg_seen_at is None:
                fg_seen_at = time.monotonic()
            # In full mode (no canary state marker), wait 10s after foreground for initial asset extraction.
            if not selftest and (time.monotonic() - fg_seen_at) >= 10.0:
                return not watchdog.has_crash()
        time.sleep(1.0)
    return (fg_seen_at is not None) and (not watchdog.has_crash())


def install_apk_and_grant(adb_bin: str, serial: str, apk_path: Path, api_level: int) -> None:
    if not apk_path.is_file():
        raise FileNotFoundError(f"APK not found: {apk_path}")
    # Try -r -g first (works on API 23+); fallback to -r if needed.
    res = run_adb(adb_bin, serial, ["install", "-r", "-g", str(apk_path)], timeout=180, check=False)
    if res.returncode != 0:
        res2 = run_adb(adb_bin, serial, ["install", "-r", str(apk_path)], timeout=180, check=False)
        if res2.returncode != 0:
            raise RuntimeError(f"adb install failed: {res2.stderr or res2.stdout}")

    # Explicitly grant storage permissions on API 23..34.
    for perm in (
        "android.permission.READ_EXTERNAL_STORAGE",
        "android.permission.WRITE_EXTERNAL_STORAGE",
    ):
        run_adb(adb_bin, serial, ["shell", "pm", "grant", KOREADER_PKG, perm], check=False)
    if api_level >= 30:
        run_adb(
            adb_bin,
            serial,
            ["shell", "appops", "set", KOREADER_PKG, "MANAGE_EXTERNAL_STORAGE", "allow"],
            check=False,
        )
    # Suppress Android's first-run "Viewing full screen / GOT IT" immersive mode cling.
    run_adb(
        adb_bin,
        serial,
        ["shell", "settings", "put", "secure", "immersive_mode_confirmations", "confirmed"],
        check=False,
    )


def deploy_plugin_and_config(
    adb_bin: str,
    serial: str,
    *,
    selftest: bool,
    plugin_zip: Path | None,
    server_port: int,
    api_key: str,
    inject_crash: bool,
    inject_missing_char: bool,
) -> None:
    run_adb(adb_bin, serial, ["shell", "mkdir", "-p", REMOTE_PLUGINS_DIR], check=True)
    run_adb(
        adb_bin,
        serial,
        [
            "shell",
            "rm",
            "-rf",
            f"{REMOTE_PLUGINS_DIR}/selftest_canary.koplugin",
            f"{REMOTE_PLUGINS_DIR}/mangaalpha.koplugin",
            "/sdcard/koreader/mangaalpha_selftest.cfg",
            "/sdcard/koreader/selftest_canary_state.txt",
            "/sdcard/mangaalpha_selftest.cfg",
            "/sdcard/mangaalpha.txt",
        ],
        check=False,
    )

    tmp_stage = Path(tempfile.mkdtemp(prefix="ma_android_stage_"))
    try:
        # Pre-seed KOReader settings so first-run "Documents will be rendered in color" InfoMessage
        # does not cover the viewport or swallow the first tap event.
        ko_settings = tmp_stage / "settings.reader.lua"
        ko_settings.write_text(
            "return {\n"
            "    [\"color_rendering\"] = true,\n"
            "    [\"quickstart_shown_version\"] = 20990101,\n"
            "    [\"start_with\"] = \"filemanager\",\n"
            "    [\"last_migration_date\"] = 20260623,\n"
            "}\n",
            encoding="utf-8",
        )
        run_adb(adb_bin, serial, ["push", str(ko_settings), "/sdcard/koreader/settings.reader.lua"], check=True)

        # Push mangaalpha.txt with sandbox server URL & API key
        auth_txt = tmp_stage / "mangaalpha.txt"
        auth_txt.write_text(f"http://127.0.0.1:{server_port}\n{api_key}\n", encoding="utf-8")
        run_adb(adb_bin, serial, ["push", str(auth_txt), "/sdcard/mangaalpha.txt"], check=True)

        if selftest:
            canary_src = Path(__file__).resolve().parent / "fixtures" / "selftest_canary.koplugin"
            if not canary_src.is_dir():
                raise FileNotFoundError(f"selftest_canary.koplugin missing at {canary_src}")
            canary_stage = tmp_stage / "selftest_canary.koplugin"
            shutil.copytree(canary_src, canary_stage)
            cfg_text = (
                f"server_url=http://127.0.0.1:{server_port}\n"
                f"autoshow=1\n"
                f"inject_crash={'1' if inject_crash else '0'}\n"
                f"inject_missing_char={'1' if inject_missing_char else '0'}\n"
            )
            (canary_stage / "selftest.cfg").write_text(cfg_text, encoding="utf-8")
            cfg_file = tmp_stage / "mangaalpha_selftest.cfg"
            cfg_file.write_text(cfg_text, encoding="utf-8")
            run_adb(
                adb_bin,
                serial,
                ["push", str(canary_stage), f"{REMOTE_PLUGINS_DIR}/selftest_canary.koplugin"],
                timeout=60,
                check=True,
            )
            run_adb(adb_bin, serial, ["push", str(cfg_file), "/sdcard/koreader/mangaalpha_selftest.cfg"], check=True)
            run_adb(adb_bin, serial, ["push", str(cfg_file), "/sdcard/mangaalpha_selftest.cfg"], check=True)
        else:
            if plugin_zip is None or not plugin_zip.is_file():
                raise FileNotFoundError(f"--plugin-zip is required and must exist: {plugin_zip}")
            unpack_dir = tmp_stage / "unpacked"
            unpack_dir.mkdir(parents=True, exist_ok=True)
            with zipfile.ZipFile(plugin_zip, "r") as zf:
                zf.extractall(unpack_dir)
            plugin_dir = unpack_dir / "mangaalpha.koplugin"
            if not (plugin_dir / "main.lua").is_file():
                raise RuntimeError("unpacked zip does not contain mangaalpha.koplugin/main.lua")
            run_adb(
                adb_bin,
                serial,
                ["push", str(plugin_dir), f"{REMOTE_PLUGINS_DIR}/mangaalpha.koplugin"],
                timeout=120,
                check=True,
            )
            # P0-3: Place fresh one-shot settings/mangaalpha.autolaunch marker (Launcher.AUTOLAUNCH_MAX_AGE_SEC=120)
            # so official KOReader APK launches straight into MangaAlpha bookshelf instead of stopping at FileManager.
            run_adb(adb_bin, serial, ["shell", "mkdir", "-p", "/sdcard/koreader/settings"], check=True)
            autolaunch_file = tmp_stage / "mangaalpha.autolaunch"
            autolaunch_file.write_text(f"{int(time.time())}\n", encoding="utf-8")
            run_adb(
                adb_bin,
                serial,
                ["push", str(autolaunch_file), "/sdcard/koreader/settings/mangaalpha.autolaunch"],
                check=True,
            )
            # Touch on-device so mtime matches emulator clock (avoiding host-vs-AVD clock skew).
            run_adb(
                adb_bin,
                serial,
                ["shell", "touch", "/sdcard/koreader/settings/mangaalpha.autolaunch"],
                check=False,
            )
    finally:
        shutil.rmtree(tmp_stage, ignore_errors=True)


def fetch_dynamic_series_expected_texts(port: int, api_key: str) -> tuple[list[str], list[str]]:
    """Query local tunnel using the plugin's default Bookshelf recent-added endpoint first."""
    import urllib.request

    shelf_texts: list[str] = []
    detail_texts: list[str] = []
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    items: list[dict[str, Any]] = []
    for path in (
        "/admin/api/bookshelf/series?sort=createdDate,desc&page=0&size=5",
        "/api/v1/series?size=5",
    ):
        try:
            req = urllib.request.Request(
                f"http://127.0.0.1:{port}{path}",
                headers={"X-API-Key": api_key, "Accept": "application/json"},
            )
            with opener.open(req, timeout=10) as resp:
                if resp.status != 200:
                    continue
                data = json.loads(resp.read().decode("utf-8"))
            cand = data.get("content") if isinstance(data, dict) else (data if isinstance(data, list) else [])
            if isinstance(cand, list) and cand:
                items = [x for x in cand if isinstance(x, dict)]
                break
        except Exception:
            continue

    first_sid = ""
    for idx, item in enumerate(items[:5]):
        meta = item.get("metadata") if isinstance(item.get("metadata"), dict) else {}
        title = (meta.get("title") or item.get("title") or item.get("name") or "").strip()
        if title and title not in shelf_texts:
            shelf_texts.append(title)
        if idx == 0:
            first_sid = str(item.get("id") or item.get("seriesId") or "").strip()
            if title:
                detail_texts.append(title)
            summary = (meta.get("summary") or item.get("summary") or "").strip()
            if summary:
                detail_texts.append(summary)
                for line in summary.splitlines():
                    ln = line.strip()
                    if ln and ln not in detail_texts:
                        detail_texts.append(ln)

    # Enrich first series summary from /api/v1/series/{id} when bookshelf summary is compact.
    if first_sid and len(detail_texts) <= 1:
        try:
            req_d = urllib.request.Request(
                f"http://127.0.0.1:{port}/api/v1/series/{first_sid}",
                headers={"X-API-Key": api_key, "Accept": "application/json"},
            )
            with opener.open(req_d, timeout=10) as resp_d:
                if resp_d.status == 200:
                    sd = json.loads(resp_d.read().decode("utf-8"))
                    smeta = sd.get("metadata") if isinstance(sd.get("metadata"), dict) else {}
                    summary = (smeta.get("summary") or sd.get("summary") or "").strip()
                    if summary and summary not in detail_texts:
                        detail_texts.append(summary)
                        for line in summary.splitlines():
                            ln = line.strip()
                            if ln and ln not in detail_texts:
                                detail_texts.append(ln)
        except Exception:
            pass
    return shelf_texts, detail_texts


def _unfilter_png_row(ftype: int, raw: bytes, prev: bytes, bpp: int) -> bytes:
    if ftype == 0:
        return raw
    out = bytearray(raw)
    n = len(out)
    if ftype == 1:
        for i in range(bpp, n):
            out[i] = (out[i] + out[i - bpp]) & 0xFF
    elif ftype == 2:
        for i in range(n):
            out[i] = (out[i] + prev[i]) & 0xFF
    elif ftype == 3:
        for i in range(bpp):
            out[i] = (out[i] + (prev[i] >> 1)) & 0xFF
        for i in range(bpp, n):
            out[i] = (out[i] + ((out[i - bpp] + prev[i]) >> 1)) & 0xFF
    elif ftype == 4:
        for i in range(bpp):
            out[i] = (out[i] + prev[i]) & 0xFF
        for i in range(bpp, n):
            a = out[i - bpp]
            b = prev[i]
            c = prev[i - bpp]
            p = a + b - c
            pa = abs(p - a)
            pb = abs(p - b)
            pc = abs(p - c)
            pr = a if (pa <= pb and pa <= pc) else (b if pb <= pc else c)
            out[i] = (out[i] + pr) & 0xFF
    return bytes(out)


def check_center_canvas_non_blank(png_path: Path) -> tuple[bool, float]:
    """Pure-stdlib check that middle reader canvas [18%..82%] Y band is not blank white."""
    data = png_path.read_bytes()
    if len(data) < 33 or data[:8] != b"\x89PNG\r\n\x1a\n":
        return False, 0.0
    pos = 8
    w = h = bit_depth = color_type = interlace = 0
    idat_parts: list[bytes] = []
    while pos + 12 <= len(data):
        clen = struct.unpack(">I", data[pos : pos + 4])[0]
        ctype = data[pos + 4 : pos + 8]
        cdata = data[pos + 8 : pos + 8 + clen]
        pos += 12 + clen
        if ctype == b"IHDR" and clen == 13:
            w, h, bit_depth, color_type, _comp, _flt, interlace = struct.unpack(">IIBBBBB", cdata)
        elif ctype == b"IDAT":
            idat_parts.append(cdata)
        elif ctype == b"IEND":
            break
    if w <= 0 or h <= 0 or not idat_parts:
        return False, 0.0
    if interlace != 0 or bit_depth != 8 or color_type not in (0, 2, 4, 6):
        return png_path.stat().st_size > 12000, 1.0
    ch_map = {0: 1, 2: 3, 4: 2, 6: 4}
    ch = ch_map[color_type]
    row_bytes = w * ch
    stride = 1 + row_bytes
    try:
        raw = zlib.decompress(b"".join(idat_parts))
    except zlib.error:
        return False, 0.0
    if len(raw) != stride * h:
        return False, 0.0

    y0 = int(h * 0.18)
    y1 = max(y0 + 1, int(h * 0.82))
    x0 = int(w * 0.05)
    x1 = max(x0 + 1, int(w * 0.95))
    prev = bytes(row_bytes)
    non_white = 0
    total = 0
    for y in range(y1):
        ftype = raw[y * stride]
        row = _unfilter_png_row(ftype, raw[y * stride + 1 : (y + 1) * stride], prev, ch)
        prev = row
        if y < y0:
            continue
        if ch == 1:
            sl = row[x0:x1]
            total += len(sl)
            non_white += sum(1 for v in sl if v < 245)
        elif ch == 2:
            sl = row[x0 * 2 : x1 * 2 : 2]
            total += len(sl)
            non_white += sum(1 for v in sl if v < 245)
        else:
            for x in range(x0, x1, 2):
                idx = x * ch
                luma = (77 * row[idx] + 150 * row[idx + 1] + 29 * row[idx + 2]) >> 8
                total += 1
                if luma < 245:
                    non_white += 1
    if total <= 0:
        return False, 0.0
    ratio = non_white / total
    return ratio >= 0.003, ratio


def get_synthetic_server_request_count(port: int) -> int:
    import urllib.request

    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    try:
        with opener.open(f"http://127.0.0.1:{port}/_test/state", timeout=8) as resp:
            if resp.status != 200:
                return 0
            state = json.loads(resp.read().decode("utf-8"))
        return int(state.get("request_count", 0))
    except Exception:
        return 0


def verify_synthetic_server_saw_series_request(port: int, min_delta_from: int = 0) -> bool:
    import urllib.request

    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    try:
        with opener.open(f"http://127.0.0.1:{port}/_test/state", timeout=8) as resp:
            if resp.status != 200:
                return False
            state = json.loads(resp.read().decode("utf-8"))
        total = int(state.get("request_count", 0))
        if total <= min_delta_from:
            return False
        reqs = state.get("requests") or state.get("request_log") or []
        if isinstance(reqs, list):
            for r in reqs:
                path = r.get("path", "") if isinstance(r, dict) else str(r)
                if "/series" in path or "/bookshelf/series" in path or "/libraries" in path:
                    return True
        return total > min_delta_from
    except Exception:
        return False


def send_real_tap(adb_bin: str, serial: str, x: int, y: int) -> None:
    run_adb(
        adb_bin,
        serial,
        ["shell", "input", "swipe", str(int(x)), str(int(y)), str(int(x)), str(int(y)), "80"],
        timeout=15,
        check=True,
    )


def write_json_atomic(path: Path, payload: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(path.suffix + ".tmp")
    tmp.write_text(json.dumps(payload, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    os.replace(tmp, path)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Zero-mock Android KOReader APK E2E driver")
    parser.add_argument("--adb", default="adb", help="Path to adb binary")
    parser.add_argument("--serial", required=True, help="ADB device/emulator serial (e.g. emulator-5554)")
    parser.add_argument("--apk", default="", help="Path to official KOReader APK to install")
    parser.add_argument("--plugin-zip", default="", help="Path to mangaalpha.koplugin.zip (full mode)")
    parser.add_argument("--harness-selftest", action="store_true", help="Run Stage-A selftest_canary mode")
    parser.add_argument("--server-port", type=int, required=True, help="Local synthetic server TCP port")
    parser.add_argument("--api-key", default="fk115_synth_01", help="API key written to /sdcard/mangaalpha.txt")
    parser.add_argument("--out-dir", required=True, help="Output directory for screenshots and groundtruth JSON")
    parser.add_argument("--slot-name", default="api30", help="Emulator slot name (e.g. api23, api30, api34)")
    parser.add_argument("--inject-crash", action="store_true", help="Fault injection: trigger canary crash")
    parser.add_argument("--inject-missing-char", action="store_true", help="Fault injection: blank/corrupted canary render")
    parser.add_argument("--is-synthetic", action="store_true", help="Target server is synthetic_ma_server.py (enables /_test/state checks)")
    parser.add_argument("--timeout", type=int, default=90, help="Overall readiness timeout in seconds")
    args = parser.parse_args(argv)

    out_dir = Path(args.out_dir).resolve()
    out_dir.mkdir(parents=True, exist_ok=True)

    adb_bin = args.adb
    serial = args.serial
    mode = "selftest" if args.harness_selftest else "full"

    groundtruth: dict[str, Any] = {
        "schema_version": 2,
        "generated_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "platform": "android",
        "profile": args.slot_name,
        "slot_name": args.slot_name,
        "serial": serial,
        "mode": mode,
        "api_level": 0,
        "screen_w": 0,
        "screen_h": 0,
        "expect_color_calibration": False,
        "expected_texts": (
            ["MANGAALPHA HARNESS SELFTEST CANARY OK", "TAPS: 1"] if args.harness_selftest else []
        ),
        "rendered_text_mismatch": bool(args.inject_missing_char),
        "fault_injected": (
            "crash" if args.inject_crash else ("missing_char" if args.inject_missing_char else None)
        ),
        "screenshots": [],
        "tunnel": {},
        "logcat_summary": {"lines": 0, "crash_events": []},
        "crash_count": 0,
        "crash_error": None,
        "reverse_cleaned": False,
    }

    watchdog = LogcatWatchdog(adb_bin, serial, out_dir / "logcat.txt")
    reverse_active = False

    try:
        run_adb(adb_bin, serial, ["wait-for-device"], timeout=min(60, args.timeout), check=True)
        api_level = detect_api_level(adb_bin, serial)
        sw, sh = detect_screen_size(adb_bin, serial)
        groundtruth["api_level"] = api_level
        groundtruth["screen_w"] = sw
        groundtruth["screen_h"] = sh

        # 1. Establish adb reverse tunnel & verify device-side reachability
        run_adb(
            adb_bin,
            serial,
            ["reverse", f"tcp:{args.server_port}", f"tcp:{args.server_port}"],
            timeout=20,
            check=True,
        )
        reverse_active = True
        groundtruth["tunnel"] = verify_device_health_tunnel(adb_bin, serial, args.server_port)

        # 2. Clear old logcat and launch real-time watchdog
        run_adb(adb_bin, serial, ["logcat", "-c"], check=False)
        watchdog.start()

        # 3. Install official KOReader APK (when provided) & grant storage permissions
        run_adb(adb_bin, serial, ["shell", "am", "force-stop", KOREADER_PKG], check=False)
        if args.apk:
            install_apk_and_grant(adb_bin, serial, Path(args.apk), api_level)

        # 4. Deploy plugin + sandbox auth/trigger config to /sdcard
        deploy_plugin_and_config(
            adb_bin,
            serial,
            selftest=args.harness_selftest,
            plugin_zip=Path(args.plugin_zip) if args.plugin_zip else None,
            server_port=args.server_port,
            api_key=args.api_key,
            inject_crash=args.inject_crash,
            inject_missing_char=args.inject_missing_char,
        )

        # 5. Launch real KOReader APK (snapshot synthetic server request count first to prove Android's own traffic)
        req_count_before_launch = (
            get_synthetic_server_request_count(args.server_port) if (not args.harness_selftest and args.is_synthetic) else 0
        )
        run_adb(adb_bin, serial, ["shell", "am", "start", "-W", "-n", KOREADER_ACTIVITY], timeout=45, check=True)

        ready = wait_for_koreader_ready(
            adb_bin, serial, watchdog, timeout_sec=args.timeout, selftest=args.harness_selftest
        )
        if not ready:
            if watchdog.has_crash():
                raise RuntimeError("KOReader crashed during startup (detected by logcat watchdog)")
            raise TimeoutError(f"KOReader did not reach foreground within {args.timeout}s")

        # 6. Capture screenshots and drive real touch/key interactions
        if args.harness_selftest:
            boot_png = out_dir / "01_android_boot.png"
            if not capture_screencap(adb_bin, serial, boot_png):
                raise RuntimeError("adb exec-out screencap failed on 01_android_boot.png")
            groundtruth["screenshots"].append({
                "filename": boot_png.name,
                "step": "android_boot",
                "platform": "android",
                "profile": args.slot_name,
                "expected_texts": ["MANGAALPHA HARNESS SELFTEST CANARY OK", "TAPS: 0"],
                "rendered_text_mismatch": bool(args.inject_missing_char),
            })

            # Send real center tap (80ms touch press/release so eventTime > downTime across Android APIs)
            cx, cy = sw // 2, sh // 2
            send_real_tap(adb_bin, serial, cx, cy)
            tap_confirmed = False
            tap_deadline = time.monotonic() + 12.0
            while time.monotonic() < tap_deadline:
                if watchdog.has_crash():
                    break
                st = run_adb(
                    adb_bin,
                    serial,
                    ["shell", "cat", "/sdcard/koreader/selftest_canary_state.txt"],
                    timeout=10,
                    check=False,
                )
                if st.returncode == 0 and "taps=1" in (st.stdout or ""):
                    groundtruth["canary_state_after_tap"] = (st.stdout or "").strip()
                    tap_confirmed = True
                    time.sleep(0.8)
                    break
                time.sleep(0.5)
            if not tap_confirmed and not args.inject_crash:
                raise RuntimeError("selftest_canary did not register taps=1 after real Android touch tap")

            if watchdog.has_crash():
                raise RuntimeError("KOReader crashed after center tap (detected by logcat watchdog)")

            tap_png = out_dir / "02_android_after_tap.png"
            if not capture_screencap(adb_bin, serial, tap_png):
                raise RuntimeError("adb exec-out screencap failed on 02_android_after_tap.png")
            groundtruth["screenshots"].append({
                "filename": tap_png.name,
                "step": "android_after_tap",
                "platform": "android",
                "profile": args.slot_name,
                "expected_texts": ["MANGAALPHA HARNESS SELFTEST CANARY OK", "TAPS: 1"],
                "rendered_text_mismatch": bool(args.inject_missing_char),
            })
        else:
            # P0-3 Full-mode real plugin journey driven via settings/mangaalpha.autolaunch
            shelf_expected, detail_expected = fetch_dynamic_series_expected_texts(args.server_port, args.api_key)
            # Wait up to 15s for MangaAlpha plugin to consume /sdcard/mangaalpha.txt & autolaunch bookshelf
            burned = False
            burn_deadline = time.monotonic() + 15.0
            while time.monotonic() < burn_deadline:
                if watchdog.has_crash():
                    raise RuntimeError("KOReader crashed during MangaAlpha autolaunch")
                chk = run_adb(adb_bin, serial, ["shell", "test -f /sdcard/mangaalpha.txt && echo EXISTS || echo BURNED"], check=False)
                if "BURNED" in (chk.stdout or ""):
                    burned = True
                    break
                time.sleep(1.0)
            groundtruth["auth_txt_burned"] = burned
            if not burned:
                raise RuntimeError("full mode: /sdcard/mangaalpha.txt was NOT burned by MangaAlpha plugin on autolaunch")
            time.sleep(4.5)

            if args.is_synthetic:
                saw_series = verify_synthetic_server_saw_series_request(
                    args.server_port, min_delta_from=req_count_before_launch
                )
                groundtruth["synthetic_server_saw_plugin_series_req"] = saw_series
                if not saw_series:
                    raise RuntimeError("full mode: synthetic server received no series/library request from Android plugin")

            # Shot 1: Bookshelf grid
            shelf_png = out_dir / "01_android_bookshelf.png"
            if not capture_screencap(adb_bin, serial, shelf_png):
                raise RuntimeError("adb exec-out screencap failed on 01_android_bookshelf.png")
            groundtruth["screenshots"].append({
                "filename": shelf_png.name,
                "step": "android_bookshelf",
                "platform": "android",
                "profile": args.slot_name,
                "expected_texts": shelf_expected,
            })

            # Shot 2: Tap first shelf card (x=17%, y=25% on 3-col 1404x1872 layout) -> Series Detail view
            send_real_tap(adb_bin, serial, int(sw * 0.17), int(sh * 0.25))
            time.sleep(4.5)
            if watchdog.has_crash():
                raise RuntimeError("KOReader crashed entering Series Detail view")
            detail_png = out_dir / "02_android_detail.png"
            if not capture_screencap(adb_bin, serial, detail_png):
                raise RuntimeError("adb exec-out screencap failed on 02_android_detail.png")
            groundtruth["screenshots"].append({
                "filename": detail_png.name,
                "step": "android_detail",
                "platform": "android",
                "profile": args.slot_name,
                "expected_texts": detail_expected,
            })

            # Shot 3: Tap first volume card (x=17%, y=42%) -> Manga Reader + center tap for chrome
            send_real_tap(adb_bin, serial, int(sw * 0.17), int(sh * 0.42))
            time.sleep(5.0)
            send_real_tap(adb_bin, serial, sw // 2, sh // 2)
            time.sleep(1.5)
            if watchdog.has_crash():
                raise RuntimeError("KOReader crashed in Manga Reader view")
            reader_png = out_dir / "03_android_reader.png"
            if not capture_screencap(adb_bin, serial, reader_png):
                raise RuntimeError("adb exec-out screencap failed on 03_android_reader.png")
            canvas_ok, canvas_ratio = check_center_canvas_non_blank(reader_png)
            groundtruth["reader_canvas_non_white_ratio"] = round(canvas_ratio, 6)
            if not canvas_ok:
                raise RuntimeError(
                    f"03_android_reader.png center page canvas is blank white "
                    f"(non_white_ratio={canvas_ratio:.6f} < 0.003); manga page decode/render failed!"
                )
            groundtruth["screenshots"].append({
                "filename": reader_png.name,
                "step": "android_reader",
                "platform": "android",
                "profile": args.slot_name,
                "expected_texts": [],
            })

            # Shot 4: Back (dismiss chrome) -> Back (close reader) -> Back (close detail) -> tap 6th bottom Tab [设置] (x=91.7%, y=97.5%)
            for _ in range(3):
                run_adb(adb_bin, serial, ["shell", "input", "keyevent", "4"], timeout=15, check=False)
                time.sleep(1.2)
            send_real_tap(adb_bin, serial, int(sw * 0.917), int(sh * 0.975))
            time.sleep(2.5)
            if watchdog.has_crash():
                raise RuntimeError("KOReader crashed opening Bookshelf Settings view")
            settings_png = out_dir / "04_android_settings.png"
            if not capture_screencap(adb_bin, serial, settings_png):
                raise RuntimeError("adb exec-out screencap failed on 04_android_settings.png")
            settings_texts = ["搜索漫画", "退出 MangaAlpha", "账户", "显示", "插件"]
            groundtruth["screenshots"].append({
                "filename": settings_png.name,
                "step": "android_settings",
                "platform": "android",
                "profile": args.slot_name,
                "expected_texts": settings_texts,
            })
            merged_expected: list[str] = []
            for t in (*shelf_expected, *detail_expected, *settings_texts):
                if t and t not in merged_expected:
                    merged_expected.append(t)
            groundtruth["expected_texts"] = merged_expected

        if watchdog.has_crash():
            raise RuntimeError("Fatal error detected in logcat watchdog")

    except Exception as exc:
        groundtruth["crash_error"] = str(exc)
        groundtruth["crash_count"] = max(1, groundtruth["crash_count"])
    finally:
        watchdog.stop()
        lines, events = watchdog.snapshot()
        groundtruth["logcat_summary"] = {
            "lines": lines,
            "crash_events": events[:50],
        }
        if events:
            groundtruth["crash_count"] = max(groundtruth["crash_count"], len(events))
        if reverse_active:
            res_rm = run_adb(
                adb_bin,
                serial,
                ["reverse", "--remove", f"tcp:{args.server_port}"],
                timeout=15,
                check=False,
            )
            groundtruth["reverse_cleaned"] = res_rm.returncode == 0
        write_json_atomic(out_dir / "android_groundtruth.json", groundtruth)
        write_json_atomic(out_dir / "journey_groundtruth.json", groundtruth)

    if groundtruth["crash_count"] > 0 or groundtruth["crash_error"]:
        sys.stderr.write(
            f"ANDROID_E2E_FAILED slot={args.slot_name} crash_count={groundtruth['crash_count']} "
            f"error={groundtruth['crash_error']}\n"
        )
        return 1

    print(
        f"ANDROID_E2E_OK slot={args.slot_name} mode={mode} api={groundtruth['api_level']} "
        f"screen={groundtruth['screen_w']}x{groundtruth['screen_h']} "
        f"screenshots={len(groundtruth['screenshots'])}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
