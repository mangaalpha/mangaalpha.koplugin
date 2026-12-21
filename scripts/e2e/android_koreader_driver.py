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
import subprocess
import sys
import tempfile
import threading
import time
from typing import Any
import zipfile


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
    finally:
        shutil.rmtree(tmp_stage, ignore_errors=True)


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

        # 5. Launch real KOReader APK
        run_adb(adb_bin, serial, ["shell", "am", "start", "-W", "-n", KOREADER_ACTIVITY], timeout=45, check=True)

        ready = wait_for_koreader_ready(
            adb_bin, serial, watchdog, timeout_sec=args.timeout, selftest=args.harness_selftest
        )
        if not ready:
            if watchdog.has_crash():
                raise RuntimeError("KOReader crashed during startup (detected by logcat watchdog)")
            raise TimeoutError(f"KOReader did not reach foreground within {args.timeout}s")

        # 6. Capture boot screenshot and drive real touch/key interactions
        boot_png = out_dir / "01_android_boot.png"
        if not capture_screencap(adb_bin, serial, boot_png):
            raise RuntimeError("adb exec-out screencap failed on 01_android_boot.png")
        groundtruth["screenshots"].append({
            "filename": boot_png.name,
            "step": "android_boot",
            "platform": "android",
            "profile": args.slot_name,
            "expected_texts": (
                ["MANGAALPHA HARNESS SELFTEST CANARY OK", "TAPS: 0"] if args.harness_selftest else []
            ),
            "rendered_text_mismatch": bool(args.inject_missing_char),
        })

        # Send real center tap (80ms touch press/release so eventTime > downTime across Android APIs)
        cx, cy = sw // 2, sh // 2
        run_adb(
            adb_bin,
            serial,
            ["shell", "input", "swipe", str(cx), str(cy), str(cx), str(cy), "80"],
            timeout=15,
            check=True,
        )
        if args.harness_selftest:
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
        else:
            time.sleep(2.5)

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
            "expected_texts": (
                ["MANGAALPHA HARNESS SELFTEST CANARY OK", "TAPS: 1"] if args.harness_selftest else []
            ),
            "rendered_text_mismatch": bool(args.inject_missing_char),
        })

        if not args.harness_selftest:
            # In full mode, send menu tap (top bar) and capture navigation view for audit
            run_adb(adb_bin, serial, ["shell", "input", "tap", str(sw // 2), str(max(24, sh // 20))], timeout=15, check=False)
            time.sleep(2.0)
            menu_png = out_dir / "03_android_menu.png"
            if capture_screencap(adb_bin, serial, menu_png):
                groundtruth["screenshots"].append({
                    "filename": menu_png.name,
                    "step": "android_menu",
                    "platform": "android",
                    "profile": args.slot_name,
                    "expected_texts": [],
                })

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
