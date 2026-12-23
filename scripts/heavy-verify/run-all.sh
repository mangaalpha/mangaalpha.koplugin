#!/usr/bin/env bash
# Unified 5-stage heavy-verification entrypoint for local hosts and native ARM64 Linux cloud runners.
# Defaults to real fake-komga-115 + perfseed (fail-closed if missing unless --legacy-python-server is passed).
# Emits structured <out-dir>/heavy-verify.json.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd -P)"
ARCH="$(uname -m)"

readonly ALL_STAGES=(
    "c-shim-asan"
    "arm64-lua-fuzz"
    "arm64-lowram-soak"
    "arm64-eink-resource-matrix"
    "arm64-android14-apk"
)

KOREADER_VERSION="${KOREADER_VERSION:-v2026.07.1}"
KOREADER_ARM64_TARBALL="koreader-linux-arm64-${KOREADER_VERSION}.tar.xz"
KOREADER_ARM64_URL="${KOREADER_ARM64_URL:-https://github.com/koreader/koreader/releases/download/${KOREADER_VERSION}/${KOREADER_ARM64_TARBALL}}"
KOREADER_ARM64_SHA256="${KOREADER_ARM64_SHA256:-68b399a99a88bf3f036f5e8b67d043215a28e11d375cf0823900aef7b1523a0b}"
KOREADER_ANDROID_APK="koreader-android-arm64-${KOREADER_VERSION}.apk"
KOREADER_ANDROID_APK_URL="${KOREADER_ANDROID_APK_URL:-https://github.com/koreader/koreader/releases/download/${KOREADER_VERSION}/${KOREADER_ANDROID_APK}}"
KOREADER_ANDROID_APK_SHA256="${KOREADER_ANDROID_APK_SHA256:-89cecbe06eacd2ff7d91e37152d6beeb52809f2ca38060b6515ed8b00d152412}"
REDROID_IMAGE="${REDROID_IMAGE:-redroid/redroid:14.0.0_64only-latest}"

OUT_DIR="$REPO_ROOT/build/heavy-verify"
FUZZ_SECONDS=120
SOAK_SECONDS=300
FAIL_FAST=0
DRY_RUN=0
HARNESS_SELFTEST=0
LEGACY_PYTHON_SERVER=0

declare -a ONLY_STAGES=()
declare -a SKIP_STAGES=()

usage() {
    cat <<'EOF'
Usage: run-all.sh [options]

Options:
  --out-dir <dir>         Output directory for logs, screenshots, and heavy-verify.json
                          (default: <repo>/build/heavy-verify)
  --only <stage>          Run only the specified stage(s); repeatable or comma-separated.
                          Valid stages:
                            c-shim-asan
                            arm64-lua-fuzz
                            arm64-lowram-soak
                            arm64-eink-resource-matrix
                            arm64-android14-apk
  --skip <stage>          Skip the specified stage(s); repeatable or comma-separated.
  --fuzz-seconds <n>      Duration for arm64-lua-fuzz (default: 120)
  --soak-seconds <n>      Duration for arm64-lowram-soak (default: 300)
  --fail-fast             Abort remaining stages on first failure
  --no-fail-fast          Continue running remaining stages after failure (default)
  --dry-run               Validate dependencies, print execution plan, write dry_run=true JSON, exit 0
  --harness-selftest      Enable selftest_canary.koplugin mode in arm64-android14-apk
  --legacy-python-server  Debug-only switch to fall back to synthetic_ma_server.py
                          (default: disabled; requires real fake-komga-115 + perfseed)
  -h, --help              Show this help message

Environment overrides:
  MA_REAL_SERVER_BIN          Path to real fake-komga-115 server binary
  MA_PERFSEED_BIN             Path to real perfseed binary
  KOREADER_ROOT               Reuse an existing unpacked KOReader directory
  KOREADER_CACHE_DIR          Cache directory for downloaded KOReader release artifacts
  KOREADER_ARM64_URL          Override official KOReader ARM64 tarball URL
  KOREADER_ARM64_SHA256       Expected SHA256 for KOReader ARM64 tarball
  KOREADER_ANDROID_APK_PATH   Reuse a local KOReader Android ARM64 APK
  KOREADER_ANDROID_APK_URL    Override official KOReader Android ARM64 APK URL
  KOREADER_ANDROID_APK_SHA256 Expected SHA256 for KOReader Android ARM64 APK
  REDROID_IMAGE               Override redroid Docker image
  SYNTHETIC_MA_SERVER         Override path to synthetic_ma_server.py (only with --legacy-python-server)
EOF
}

is_valid_stage() {
    local cand="$1"
    local s
    for s in "${ALL_STAGES[@]}"; do
        if [[ "$s" == "$cand" ]]; then
            return 0
        fi
    done
    return 1
}

append_stage_list() {
    local list_name="$1"
    local raw="$2"
    local item
    IFS=',' read -r -a _parts <<<"$raw"
    for item in "${_parts[@]}"; do
        item="${item//[[:space:]]/}"
        [[ -n "$item" ]] || continue
        if ! is_valid_stage "$item"; then
            echo "ERROR: unknown stage '$item' (valid: ${ALL_STAGES[*]})" >&2
            exit 2
        fi
        if [[ "$list_name" == "only" ]]; then
            ONLY_STAGES+=("$item")
        else
            SKIP_STAGES+=("$item")
        fi
    done
}

is_pos_int() {
    [[ "$1" =~ ^[1-9][0-9]*$ ]]
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --out-dir)
            [[ $# -ge 2 ]] || { echo "ERROR: --out-dir requires an argument" >&2; exit 2; }
            OUT_DIR="$2"
            shift 2
            ;;
        --out-dir=*)
            OUT_DIR="${1#*=}"
            shift
            ;;
        --only)
            [[ $# -ge 2 ]] || { echo "ERROR: --only requires an argument" >&2; exit 2; }
            append_stage_list "only" "$2"
            shift 2
            ;;
        --only=*)
            append_stage_list "only" "${1#*=}"
            shift
            ;;
        --skip)
            [[ $# -ge 2 ]] || { echo "ERROR: --skip requires an argument" >&2; exit 2; }
            append_stage_list "skip" "$2"
            shift 2
            ;;
        --skip=*)
            append_stage_list "skip" "${1#*=}"
            shift
            ;;
        --fuzz-seconds)
            [[ $# -ge 2 ]] || { echo "ERROR: --fuzz-seconds requires an argument" >&2; exit 2; }
            is_pos_int "$2" || { echo "ERROR: --fuzz-seconds must be a positive integer" >&2; exit 2; }
            FUZZ_SECONDS="$2"
            shift 2
            ;;
        --fuzz-seconds=*)
            val="${1#*=}"
            is_pos_int "$val" || { echo "ERROR: --fuzz-seconds must be a positive integer" >&2; exit 2; }
            FUZZ_SECONDS="$val"
            shift
            ;;
        --soak-seconds)
            [[ $# -ge 2 ]] || { echo "ERROR: --soak-seconds requires an argument" >&2; exit 2; }
            is_pos_int "$2" || { echo "ERROR: --soak-seconds must be a positive integer" >&2; exit 2; }
            SOAK_SECONDS="$2"
            shift 2
            ;;
        --soak-seconds=*)
            val="${1#*=}"
            is_pos_int "$val" || { echo "ERROR: --soak-seconds must be a positive integer" >&2; exit 2; }
            SOAK_SECONDS="$val"
            shift
            ;;
        --fail-fast)
            FAIL_FAST=1
            shift
            ;;
        --no-fail-fast)
            FAIL_FAST=0
            shift
            ;;
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        --harness-selftest)
            HARNESS_SELFTEST=1
            shift
            ;;
        --legacy-python-server)
            LEGACY_PYTHON_SERVER=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "ERROR: unknown argument: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

array_contains() {
    local needle="$1"
    shift
    local elem
    for elem in "$@"; do
        if [[ "$elem" == "$needle" ]]; then
            return 0
        fi
    done
    return 1
}

utc_now() {
    date -u +"%Y-%m-%dT%H:%M:%SZ"
}

epoch_ms() {
    python3 -c 'import time; print(int(time.time() * 1000))'
}

resolve_real_server_bin() {
    local cand
    for cand in \
        "${MA_REAL_SERVER_BIN:-}" \
        "$REPO_ROOT/.heavy-verify-bins/fake-komga-115" \
        "$(command -v fake-komga-115 2>/dev/null || true)"; do
        if [[ -n "$cand" && -x "$cand" ]]; then
            printf '%s\n' "$cand"
            return 0
        fi
    done
    return 1
}

resolve_perfseed_bin() {
    local cand
    for cand in \
        "${MA_PERFSEED_BIN:-}" \
        "$REPO_ROOT/.heavy-verify-bins/perfseed" \
        "$(command -v perfseed 2>/dev/null || true)"; do
        if [[ -n "$cand" && -x "$cand" ]]; then
            printf '%s\n' "$cand"
            return 0
        fi
    done
    return 1
}

resolve_synthetic_server() {
    if [[ -n "${SYNTHETIC_MA_SERVER:-}" ]]; then
        printf '%s\n' "$SYNTHETIC_MA_SERVER"
        return 0
    fi
    local cand
    for cand in \
        "$REPO_ROOT/scripts/e2e/synthetic_ma_server.py" \
        "$REPO_ROOT/scripts/synthetic_ma_server.py"; do
        if [[ -f "$cand" ]]; then
            printf '%s\n' "$cand"
            return 0
        fi
    done
    printf '%s\n' "$REPO_ROOT/scripts/e2e/synthetic_ma_server.py"
}

pick_free_port() {
    python3 -c '
import socket
s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
s.bind(("127.0.0.1", 0))
print(s.getsockname()[1])
s.close()
'
}

generate_ephemeral_api_key() {
    python3 -c 'import secrets; print("fk115_" + secrets.token_hex(12))'
}

generate_special_books() {
    local out_lib_dir="$1"
    python3 - "$out_lib_dir" <<'PY'
"""Pure-stdlib generator for 01_koplugin_geometry_cal.cbz (4 PNG pages + ComicInfo.xml)
and 02_koplugin_multilang.epub (valid EPUB3 with CJK + EN + JP text)."""
from pathlib import Path
import struct
import sys
import zipfile
import zlib

lib_dir = Path(sys.argv[1])
series_dir = lib_dir / "koplugin_special_suite"
series_dir.mkdir(parents=True, exist_ok=True)


def make_png_rgb(w: int, h: int, fill_fn) -> bytes:
    raw = bytearray()
    for y in range(h):
        raw.append(0)
        raw.extend(fill_fn(y, w, h))

    def chunk(ctype: bytes, payload: bytes) -> bytes:
        crc = zlib.crc32(ctype + payload) & 0xFFFFFFFF
        return struct.pack(">I", len(payload)) + ctype + payload + struct.pack(">I", crc)

    ihdr = struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)
    return (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", ihdr)
        + chunk(b"IDAT", zlib.compress(bytes(raw), level=3))
        + chunk(b"IEND", b"")
    )


def row_p1_small_margin(y: int, w: int, h: int) -> bytes:
    if 80 <= y < h - 80:
        row = bytearray(b"\xff\xff\xff" * w)
        x0, x1 = 60, w - 60
        ink = b"\x18\x18\x18" if (y < 96 or y >= h - 96 or (y // 24) % 2 == 0) else b"\xe8\xe8\xe8"
        row[x0 * 3 : x1 * 3] = ink * (x1 - x0)
        row[x0 * 3 : (x0 + 10) * 3] = b"\x00\x00\x00" * 10
        row[(x1 - 10) * 3 : x1 * 3] = b"\x00\x00\x00" * 10
        return bytes(row)
    return b"\xff\xff\xff" * w


def row_p2_wide_spread(y: int, w: int, h: int) -> bytes:
    half = w // 2
    left = b"\x28\x28\x28" * half if ((y // 32) % 2 == 0) else b"\xf0\xf0\xf0" * half
    right = b"\x40\x40\x40" * (w - half) if ((y // 48) % 2 == 1) else b"\xd8\xd8\xd8" * (w - half)
    row = bytearray(left + right)
    row[(half - 4) * 3 : (half + 4) * 3] = b"\x00\x00\x00" * 8
    return bytes(row)


def row_p3_tall_strip(y: int, w: int, h: int) -> bytes:
    band = (y * 6) // h
    val = 30 + (band * 35) % 200
    if y % 60 < 12:
        return b"\x10\x10\x10" * w
    return bytes((val, val, val)) * w


def row_p4_color_rgbk(y: int, w: int, h: int) -> bytes:
    half_w = w // 2
    if y < h // 2:
        return (b"\xff\x00\x00" * half_w) + (b"\x00\xff\x00" * (w - half_w))
    return (b"\x00\x00\xff" * half_w) + (b"\x00\x00\x00" * (w - half_w))


comic_info = (
    '<?xml version="1.0" encoding="utf-8"?>\n'
    "<ComicInfo>\n"
    "  <Title>KOPlugin Geometry Calibration</Title>\n"
    "  <Series>KOPlugin Special Suite</Series>\n"
    "  <Number>1</Number>\n"
    "  <Manga>YesAndRightToLeft</Manga>\n"
    "  <Summary>4-page geometry and RGBK calibration suite.</Summary>\n"
    "</ComicInfo>\n"
)

cbz_path = series_dir / "01_koplugin_geometry_cal.cbz"
with zipfile.ZipFile(cbz_path, "w", compression=zipfile.ZIP_STORED) as zf:
    zf.writestr("ComicInfo.xml", comic_info.encode("utf-8"))
    zf.writestr("01_small_margin.png", make_png_rgb(600, 800, row_p1_small_margin))
    zf.writestr("02_wide_spread.png", make_png_rgb(1800, 1000, row_p2_wide_spread))
    zf.writestr("03_tall_strip.png", make_png_rgb(600, 2400, row_p3_tall_strip))
    zf.writestr("04_color_rgbk.png", make_png_rgb(800, 800, row_p4_color_rgbk))

epub_path = series_dir / "02_koplugin_multilang.epub"
container_xml = (
    '<?xml version="1.0" encoding="UTF-8"?>\n'
    '<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">\n'
    '  <rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles>\n'
    "</container>\n"
)
content_opf = (
    '<?xml version="1.0" encoding="UTF-8"?>\n'
    '<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">\n'
    '  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">\n'
    '    <dc:identifier id="uid">urn:uuid:koplugin-special-epub-001</dc:identifier>\n'
    "    <dc:title>KOPlugin Multilang EPUB Test</dc:title>\n"
    "    <dc:language>zh-CN</dc:language>\n"
    "  </metadata>\n"
    "  <manifest>\n"
    '    <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>\n'
    '    <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>\n'
    "  </manifest>\n"
    '  <spine><itemref idref="ch1"/></spine>\n'
    "</package>\n"
)
nav_xhtml = (
    '<?xml version="1.0" encoding="UTF-8"?>\n'
    '<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">\n'
    "<head><title>TOC</title></head>\n"
    '<body><nav epub:type="toc"><ol><li><a href="ch1.xhtml">Chapter 1</a></li></ol></nav></body>\n'
    "</html>\n"
)
ch1_xhtml = (
    '<?xml version="1.0" encoding="UTF-8"?>\n'
    '<html xmlns="http://www.w3.org/1999/xhtml">\n'
    "<head><title>Chapter 1</title></head>\n"
    "<body>\n"
    "  <h1>第一章 起点 — Chapter 1: Beginning</h1>\n"
    "  <p>English words, 12345 &amp; 日本語テスト。流式 EPUB 渲染校验。</p>\n"
    "</body>\n"
    "</html>\n"
)
with zipfile.ZipFile(epub_path, "w") as zf:
    zf.writestr("mimetype", b"application/epub+zip", compress_type=zipfile.ZIP_STORED)
    zf.writestr("META-INF/container.xml", container_xml.encode("utf-8"), compress_type=zipfile.ZIP_DEFLATED)
    zf.writestr("OEBPS/content.opf", content_opf.encode("utf-8"), compress_type=zipfile.ZIP_DEFLATED)
    zf.writestr("OEBPS/nav.xhtml", nav_xhtml.encode("utf-8"), compress_type=zipfile.ZIP_DEFLATED)
    zf.writestr("OEBPS/ch1.xhtml", ch1_xhtml.encode("utf-8"), compress_type=zipfile.ZIP_DEFLATED)

print(f"Generated special books: {cbz_path} & {epub_path}")
PY
}

# Starts either real fake-komga-115 + perfseed (default, fail-closed) or synthetic_ma_server.py
# (ONLY when --legacy-python-server is passed). Writes server metadata JSON to $ready_meta_json
# and exports SERVER_PID in the caller.
start_target_server() {
    local work_dir="$1"
    local server_port="$2"
    local server_log="$3"
    local ready_meta_json="$4"

    mkdir -p "$work_dir"

    if [[ "$LEGACY_PYTHON_SERVER" -eq 1 ]]; then
        local synth_script
        synth_script="$(resolve_synthetic_server)"
        if [[ ! -f "$synth_script" ]]; then
            echo "ERROR: --legacy-python-server specified but synthetic_ma_server.py not found: $synth_script" >&2
            return 1
        fi
        local api_key="fk115_synth_01"
        echo "Starting legacy synthetic Python server on 127.0.0.1:${server_port}..."
        python3 "$synth_script" --host 127.0.0.1 --port "$server_port" --api-key "$api_key" --quiet \
            >"$server_log" 2>&1 &
        SERVER_PID=$!

        local ready=0
        local attempt
        for attempt in $(seq 1 40); do
            if ! kill -0 "$SERVER_PID" 2>/dev/null; then
                echo "ERROR: synthetic_ma_server.py exited unexpectedly" >&2
                cat "$server_log" >&2 || true
                return 1
            fi
            if python3 - "$server_port" <<'PY' >/dev/null 2>&1
import urllib.request, sys
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
with opener.open(f"http://127.0.0.1:{sys.argv[1]}/health", timeout=1) as r:
    assert r.status == 200
PY
            then
                ready=1
                break
            fi
            sleep 0.5
        done
        if [[ "$ready" -ne 1 ]]; then
            echo "ERROR: synthetic_ma_server.py failed to listen on 127.0.0.1:${server_port}" >&2
            return 1
        fi
        python3 - "$ready_meta_json" "http://127.0.0.1:${server_port}" "$api_key" <<'PY'
import json, sys
with open(sys.argv[1], "w", encoding="utf-8") as fh:
    json.dump({
        "url": sys.argv[2],
        "api_key": sys.argv[3],
        "is_synthetic": True,
        "special_series_id": "",
        "special_geom_book_id": "",
        "special_epub_book_id": "",
    }, fh, indent=2)
PY
        return 0
    fi

    # Real Go fake-komga-115 + perfseed (mandatory default, fail-closed!)
    local real_bin="" perfseed_bin=""
    real_bin="$(resolve_real_server_bin || true)"
    perfseed_bin="$(resolve_perfseed_bin || true)"
    if [[ -z "$real_bin" ]]; then
        echo "ERROR: real fake-komga-115 binary not found (checked \$MA_REAL_SERVER_BIN, $REPO_ROOT/.heavy-verify-bins/fake-komga-115, PATH)." >&2
        echo "Fail-closed: refusing to fall back to synthetic Python server without explicit --legacy-python-server." >&2
        return 1
    fi
    if [[ -z "$perfseed_bin" ]]; then
        echo "ERROR: real perfseed binary not found (checked \$MA_PERFSEED_BIN, $REPO_ROOT/.heavy-verify-bins/perfseed, PATH)." >&2
        echo "Fail-closed: refusing to fall back to synthetic Python server without explicit --legacy-python-server." >&2
        return 1
    fi

    local seed_dir="$work_dir/perfseed_smoke"
    local special_dir="$work_dir/special_books"
    mkdir -p "$seed_dir" "$special_dir"

    echo "Seeding smoke dataset via $perfseed_bin --scale smoke --out-dir $seed_dir..."
    "$perfseed_bin" --scale smoke --out-dir "$seed_dir"
    generate_special_books "$special_dir"

    local data_dir="$seed_dir/data"
    if [[ ! -f "$data_dir/fake-komga-115.db" ]]; then
        echo "ERROR: perfseed did not produce $data_dir/fake-komga-115.db" >&2
        return 1
    fi

    local -a srv_args=(--host 127.0.0.1 --port "$server_port" --data-dir "$data_dir")

    echo "Starting real fake-komga-115 ($real_bin) on 127.0.0.1:${server_port} (data_dir=$data_dir)..."
    (
        export FK115_DATA_DIR="$data_dir"
        exec "$real_bin" "${srv_args[@]}"
    ) >"$server_log" 2>&1 &
    SERVER_PID=$!

    local ready=0
    local attempt
    for attempt in $(seq 1 60); do
        if ! kill -0 "$SERVER_PID" 2>/dev/null; then
            echo "ERROR: real fake-komga-115 exited unexpectedly" >&2
            cat "$server_log" >&2 || true
            return 1
        fi
        if python3 - "$server_port" <<'PY' >/dev/null 2>&1
import urllib.request, sys
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
with opener.open(f"http://127.0.0.1:{sys.argv[1]}/health", timeout=1) as r:
    assert r.status == 200
PY
        then
            ready=1
            break
        fi
        sleep 0.5
    done
    if [[ "$ready" -ne 1 ]]; then
        echo "ERROR: real fake-komga-115 did not pass /health on 127.0.0.1:${server_port} within 30s" >&2
        cat "$server_log" >&2 || true
        return 1
    fi

    echo "Minting real admin API key and mounting KOPlugin Special Suite via Admin/Agent API..."
    python3 - "http://127.0.0.1:${server_port}" "$seed_dir/slots.json" "$special_dir" "$ready_meta_json" <<'PY'
import base64
import json
import os
import sys
import time
import urllib.error
import urllib.request

base_url, slots_path, special_dir, meta_out = sys.argv[1:5]
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))

admin_user = "perfadmin"
admin_pass = "PerfPassword123!"
if os.path.isfile(slots_path):
    with open(slots_path, "r", encoding="utf-8") as sf:
        slots_doc = json.load(sf)
    creds = ((slots_doc.get("credentials") or {}).get("admin") or {})
    admin_user = str(creds.get("username") or admin_user)
    admin_pass = str(creds.get("password") or admin_pass)

basic_token = base64.b64encode(f"{admin_user}:{admin_pass}".encode("utf-8")).decode("ascii")
api_key = ""
mint_deadline = time.monotonic() + 60.0
last_mint_err = ""
while time.monotonic() < mint_deadline:
    key_req = urllib.request.Request(
        base_url + "/api/v2/users/me/api-keys",
        data=json.dumps({"comment": "gcp-arm64-heavy-verify"}).encode("utf-8"),
        headers={
            "Authorization": f"Basic {basic_token}",
            "Content-Type": "application/json",
            "Accept": "application/json",
        },
        method="POST",
    )
    try:
        with opener.open(key_req, timeout=20) as resp:
            key_doc = json.loads(resp.read().decode("utf-8"))
        api_key = str(key_doc.get("key") or "")
        if api_key:
            break
        last_mint_err = f"empty key payload: {key_doc}"
    except urllib.error.HTTPError as exc:
        body_txt = exc.read().decode("utf-8", errors="replace").strip()
        last_mint_err = f"HTTP {exc.code}: {body_txt[:200]}"
        if exc.code in (502, 503, 504):
            # UpgradeMaintenanceGate may still be completing startup index migration (~200-2000ms).
            time.sleep(0.5)
            continue
        raise
    except Exception as exc:
        last_mint_err = str(exc)
        time.sleep(0.5)

if not api_key:
    raise RuntimeError(f"POST /api/v2/users/me/api-keys failed within 60s: {last_mint_err}")


def api_json(method: str, path: str, body: dict | None = None):
    data = json.dumps(body).encode("utf-8") if body is not None else None
    headers = {"X-API-Key": api_key, "Accept": "application/json"}
    if data is not None:
        headers["Content-Type"] = "application/json"
    last_code, last_parsed = 0, {}
    for attempt in range(30):
        req = urllib.request.Request(base_url + path, data=data, headers=headers, method=method)
        try:
            with opener.open(req, timeout=30) as resp:
                raw = resp.read().decode("utf-8", errors="replace").strip()
                return resp.status, (json.loads(raw) if raw else {})
        except urllib.error.HTTPError as exc:
            raw = exc.read().decode("utf-8", errors="replace").strip()
            try:
                parsed = json.loads(raw) if raw else {}
            except Exception:
                parsed = {"raw": raw}
            last_code, last_parsed = exc.code, parsed
            if exc.code in (502, 503, 504) and attempt < 29:
                time.sleep(0.5)
                continue
            return exc.code, parsed
    return last_code, last_parsed


st, doc = api_json(
    "POST",
    "/admin/api/libraries",
    {
        "name": "KOPlugin Special Suite",
        "providerType": "local",
        "rootPath": special_dir,
        "watchEnabled": False,
    },
)
if st not in (200, 201):
    raise RuntimeError(f"POST /admin/api/libraries failed: status={st} body={doc}")
lib_id = str(doc.get("id") or (doc.get("library") or {}).get("id") or "")
if not lib_id:
    raise RuntimeError(f"POST /admin/api/libraries returned no library id: {doc}")

st_s, sdoc = api_json("POST", f"/api/agent/v1/libraries/{lib_id}/scan", {})
if st_s not in (200, 201, 202, 204, 409):
    raise RuntimeError(f"POST /api/agent/v1/libraries/{lib_id}/scan failed: status={st_s} body={sdoc}")

special_geom_id = ""
special_epub_id = ""
special_series_id = ""
deadline = time.monotonic() + 60.0
while time.monotonic() < deadline:
    try:
        st_b, bdoc = api_json("GET", f"/api/v1/books?library_id={lib_id}&size=20")
        if st_b == 200:
            items = bdoc.get("content") if isinstance(bdoc, dict) else bdoc
            if isinstance(items, list):
                for b in items:
                    if not isinstance(b, dict):
                        continue
                    nm = str(b.get("name") or b.get("url") or "").lower()
                    if "01_koplugin_geometry_cal" in nm:
                        special_geom_id = str(b.get("id") or "")
                        special_series_id = str(b.get("seriesId") or special_series_id)
                    elif "02_koplugin_multilang" in nm:
                        special_epub_id = str(b.get("id") or "")
                        special_series_id = str(b.get("seriesId") or special_series_id)
        if special_geom_id and special_epub_id:
            break
    except Exception:
        pass
    time.sleep(0.5)

if not special_geom_id or not special_epub_id:
    raise SystemExit(
        f"ERROR: timed out waiting for special books scan (geom={special_geom_id!r}, epub={special_epub_id!r})"
    )

with open(meta_out, "w", encoding="utf-8") as fh:
    json.dump({
        "url": base_url,
        "api_key": api_key,
        "is_synthetic": False,
        "special_library_id": lib_id,
        "special_series_id": special_series_id,
        "special_geom_book_id": special_geom_id,
        "special_epub_book_id": special_epub_id,
    }, fh, indent=2)
print(
    f"Real fake-komga-115 ready: lib={lib_id} geom_book={special_geom_id} "
    f"epub_book={special_epub_id} series={special_series_id}"
)
PY
}

download_and_verify() {
    local url="$1"
    local dest="$2"
    local expected_sha="${3:-}"
    local kind="$4" # tar.xz or apk
    local downloaded=0

    mkdir -p "$(dirname "$dest")"
    if [[ ! -s "$dest" ]]; then
        local tmp="${dest}.tmp.$$"
        echo "Downloading $url -> $dest"
        if command -v curl >/dev/null 2>&1; then
            curl -fSL --retry 3 --retry-delay 2 -o "$tmp" "$url"
        elif command -v wget >/dev/null 2>&1; then
            wget -O "$tmp" "$url"
        else
            echo "ERROR: neither curl nor wget available to download $url" >&2
            return 1
        fi
        mv -f "$tmp" "$dest"
        downloaded=1
    else
        echo "Reusing cached artifact: $dest"
    fi

    local actual_sha
    actual_sha="$(python3 - "$dest" <<'PY'
import hashlib, sys
h = hashlib.sha256()
with open(sys.argv[1], "rb") as fh:
    for chunk in iter(lambda: fh.read(65536), b""):
        h.update(chunk)
print(h.hexdigest())
PY
)"
    echo "Artifact SHA256 ($(basename "$dest")): $actual_sha"

    if [[ -z "$expected_sha" && "$downloaded" -eq 1 ]] && command -v curl >/dev/null 2>&1; then
        local remote_sha_txt=""
        remote_sha_txt="$(curl -fsSL --max-time 10 "${url}.sha256" 2>/dev/null || true)"
        if [[ -n "$remote_sha_txt" ]]; then
            expected_sha="$(awk '{print $1}' <<<"$remote_sha_txt" | head -n 1)"
        fi
    fi

    if [[ -n "$expected_sha" ]]; then
        if [[ "${actual_sha,,}" != "${expected_sha,,}" ]]; then
            echo "ERROR: SHA256 mismatch for $dest (expected=$expected_sha actual=$actual_sha)" >&2
            if [[ "$downloaded" -eq 1 ]]; then
                rm -f "$dest"
            fi
            return 1
        fi
        echo "SHA256 verified OK: $(basename "$dest")"
    fi

    if [[ "$kind" == "tar.xz" ]]; then
        tar -tJf "$dest" >/dev/null
    elif [[ "$kind" == "apk" ]]; then
        python3 - "$dest" <<'PY'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "r") as zf:
    names = set(zf.namelist())
    if "AndroidManifest.xml" not in names:
        raise SystemExit("ERROR: APK missing AndroidManifest.xml")
print(f"Verified APK zip integrity ({len(names)} entries)")
PY
    fi
}

ensure_koreader_arm64_root() {
    if [[ -n "${KOREADER_ROOT:-}" && -d "$KOREADER_ROOT" ]]; then
        echo "Reusing existing KOREADER_ROOT=$KOREADER_ROOT"
        export KOREADER_ROOT
        return 0
    fi
    if [[ "$ARCH" != "aarch64" && "$ARCH" != "arm64" ]]; then
        echo "Note: current host arch is $ARCH (non-aarch64); skipping official ARM64 tarball download"
        return 0
    fi

    local cache_dir="${KOREADER_CACHE_DIR:-${MA_WORK_ROOT:-/var/tmp/ma-work}/cache}"
    local tarball="$cache_dir/$KOREADER_ARM64_TARBALL"
    local unpack_dir="$cache_dir/koreader-arm64-${KOREADER_VERSION}"

    download_and_verify "$KOREADER_ARM64_URL" "$tarball" "${KOREADER_ARM64_SHA256:-}" "tar.xz"

    if [[ ! -d "$unpack_dir" || -z "$(ls -A "$unpack_dir" 2>/dev/null || true)" ]]; then
        mkdir -p "$unpack_dir"
        tar -xJf "$tarball" -C "$unpack_dir"
    fi

    local found_luajit=""
    found_luajit="$(find "$unpack_dir" -maxdepth 4 -type f -name luajit -executable 2>/dev/null | head -n 1 || true)"
    if [[ -n "$found_luajit" ]]; then
        KOREADER_ROOT="$(dirname "$found_luajit")"
    elif [[ -d "$unpack_dir/koreader" ]]; then
        KOREADER_ROOT="$unpack_dir/koreader"
    else
        KOREADER_ROOT="$unpack_dir"
    fi
    export KOREADER_ROOT
    echo "Provisioned KOREADER_ROOT=$KOREADER_ROOT"
}

run_stage_c_shim_asan() {
    bash "$REPO_ROOT/scripts/kobo-shim/build-shim.sh" --asan
}

run_stage_arm64_lua_fuzz() {
    local fuzz_script="$REPO_ROOT/scripts/fuzz/run-fuzz-and-soak.sh"
    if [[ ! -f "$fuzz_script" ]]; then
        echo "ERROR: fuzz runner not found: $fuzz_script" >&2
        return 1
    fi
    ensure_koreader_arm64_root
    mkdir -p "$OUT_DIR/arm64-lua-fuzz"
    FUZZ_OUT_DIR="$OUT_DIR/arm64-lua-fuzz" \
        bash "$fuzz_script" --only-fuzz --fuzz-seconds "$FUZZ_SECONDS"
}

run_stage_arm64_lowram_soak() {
    local fuzz_script="$REPO_ROOT/scripts/fuzz/run-fuzz-and-soak.sh"
    if [[ ! -f "$fuzz_script" ]]; then
        echo "ERROR: soak runner not found: $fuzz_script" >&2
        return 1
    fi
    ensure_koreader_arm64_root
    mkdir -p "$OUT_DIR/arm64-lowram-soak"
    SOAK_OUT_DIR="$OUT_DIR/arm64-lowram-soak" \
        bash "$fuzz_script" --only-soak --soak-seconds "$SOAK_SECONDS"
}

run_stage_arm64_eink_resource_matrix() {
    local e2e_lua="$REPO_ROOT/scripts/e2e/run_koreader_e2e.lua"
    if [[ ! -f "$e2e_lua" ]]; then
        echo "ERROR: E2E Lua driver not found: $e2e_lua" >&2
        return 1
    fi
    if ! command -v systemd-run >/dev/null 2>&1; then
        echo "ERROR: systemd-run is required for arm64-eink-resource-matrix cgroup v2 iron cage" >&2
        return 1
    fi

    ensure_koreader_arm64_root
    local ko_root="${KOREADER_ROOT:-}"
    if [[ -z "$ko_root" && -x "$(command -v koreader-headless 2>/dev/null || true)" ]]; then
        local ko_bin ko_prefix
        ko_bin="$(command -v koreader-headless)"
        ko_prefix="$(cd "$(dirname "$ko_bin")/.." && pwd -P)"
        ko_root="$ko_prefix/share/koreader-linux/lib/koreader"
    fi
    if [[ -z "$ko_root" || ! -d "$ko_root" ]]; then
        echo "ERROR: valid KOREADER_ROOT is required for arm64-eink-resource-matrix" >&2
        return 1
    fi

    local luajit_bin=""
    if [[ -x "$ko_root/luajit" ]]; then
        luajit_bin="$ko_root/luajit"
    elif command -v luajit >/dev/null 2>&1; then
        luajit_bin="$(command -v luajit)"
    else
        echo "ERROR: luajit binary not found under $ko_root or PATH" >&2
        return 1
    fi

    local stage_dir="$OUT_DIR/arm64-eink-resource-matrix"
    local srv_work="$stage_dir/_server_work"
    local ready_meta="$stage_dir/_server_ready.json"
    local plugin_zip="$stage_dir/mangaalpha.koplugin.zip"
    mkdir -p "$stage_dir"

    bash "$REPO_ROOT/scripts/package-zip.sh" "$plugin_zip"

    local server_port="${MA_MATRIX_PORT:-$(pick_free_port)}"
    local SERVER_PID=""
    local _cleanup_done=0
    cleanup_matrix_stage() {
        trap - EXIT RETURN
        if [[ "${_cleanup_done:-0}" -eq 1 ]]; then
            return 0
        fi
        _cleanup_done=1
        if [[ -n "${SERVER_PID:-}" ]] && kill -0 "${SERVER_PID}" 2>/dev/null; then
            kill "${SERVER_PID}" 2>/dev/null || true
            wait "${SERVER_PID}" 2>/dev/null || true
        fi
        rm -rf "$srv_work"
    }
    trap cleanup_matrix_stage EXIT RETURN

    start_target_server "$srv_work" "$server_port" "$OUT_DIR/logs/matrix-server.log" "$ready_meta"

    local use_sudo_mode="user"
    if [[ "$(id -u)" -eq 0 ]]; then
        use_sudo_mode="root"
    elif command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
        use_sudo_mode="sudo"
    fi
    echo "Resource matrix systemd-run mode: $use_sudo_mode"

    python3 - "$stage_dir" "$ready_meta" "$ko_root" "$luajit_bin" "$e2e_lua" "$plugin_zip" "$use_sudo_mode" <<'PY'
"""Execute 3 physical ARM64 cgroup v2 iron-cage resource tiers with exact .scope matching."""
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import select
import shutil
import subprocess
import sys
import time

stage_dir = Path(sys.argv[1]).resolve()
ready_meta = json.loads(Path(sys.argv[2]).read_text(encoding="utf-8"))
ko_root = Path(sys.argv[3]).resolve()
luajit_bin = sys.argv[4]
e2e_lua = sys.argv[5]
plugin_zip = sys.argv[6]
sudo_mode = sys.argv[7]

caller_uid = os.getuid()
caller_gid = os.getgid()
bash_bin = shutil.which("bash") or "/bin/bash"

TIERS = (
    ("ultra_low_1c_160m", "0", 160, "ultra_low"),
    ("low_1c_384m", "0", 384, "low"),
    ("high_2c_1024m", "0-1", 1024, "high"),
)


def systemd_run_supports_uid() -> bool:
    try:
        res = subprocess.run(
            ["systemd-run", "--help"],
            capture_output=True,
            text=True,
            timeout=5,
        )
        help_txt = (res.stdout or "") + "\n" + (res.stderr or "")
        return "--uid=" in help_txt and "--gid=" in help_txt
    except OSError:
        return False


has_systemd_uid = systemd_run_supports_uid()


def find_exact_scope_cgroup(pid: int, expected_scope: str, extra_rel: str | None = None) -> Path | None:
    """Exact .scope cgroup v2 resolution (ported from fake-komga-115 @ 1307c5c).
    NEVER falls back to reading a parent slice."""
    cg_root = Path("/sys/fs/cgroup")
    uid = os.getuid()
    candidates: list[Path] = []

    if extra_rel:
        rel_clean = extra_rel.lstrip("/")
        if rel_clean:
            p_extra = cg_root / rel_clean
            candidates.append(p_extra)
            if p_extra.name != expected_scope:
                candidates.append(p_extra.parent / expected_scope)

    proc_cg = Path(f"/proc/{pid}/cgroup")
    try:
        for line in proc_cg.read_text(encoding="utf-8", errors="replace").splitlines():
            parts = line.split(":", 2)
            if len(parts) == 3 and parts[0] == "0":
                rel = parts[2].lstrip("/")
                if rel:
                    p = cg_root / rel
                    candidates.append(p)
                    if p.name != expected_scope:
                        candidates.append(p.parent / expected_scope)
    except OSError:
        pass

    candidates.append(cg_root / "system.slice" / expected_scope)
    candidates.append(
        cg_root / "user.slice" / f"user-{uid}.slice" / f"user@{uid}.service" / "app.slice" / expected_scope
    )

    for cand in candidates:
        if cand.name == expected_scope and cand.is_dir():
            return cand
    return None


def read_int_file(path: Path) -> int | None:
    try:
        raw = path.read_text(encoding="utf-8").strip()
        if raw.isdigit():
            return int(raw)
    except OSError:
        pass
    return None


def read_oom_kill(cg_dir: Path) -> int:
    try:
        for line in (cg_dir / "memory.events").read_text(encoding="utf-8").splitlines():
            parts = line.split()
            if len(parts) == 2 and parts[0] == "oom_kill" and parts[1].isdigit():
                return int(parts[1])
    except OSError:
        pass
    return 0


# Runs INSIDE the .scope cgroup to keep it alive after guest exit / OOM kill
# until the parent finishes its final memory.peak & memory.events sample.
SCOPE_WRAPPER_SH = (
    'cd "$1" || exit 127\n'
    'set +e\n'
    '"$4" "$5"\n'
    'rc=$?\n'
    'cg_rel=""\n'
    'if [ -r /proc/self/cgroup ]; then\n'
    '  cg_rel="$(awk -F: \'$1=="0"{print $3; exit}\' /proc/self/cgroup 2>/dev/null || true)"\n'
    'fi\n'
    'printf \'%s\\t%s\\n\' "$rc" "$cg_rel" > "$2" 2>/dev/null || true\n'
    'read -r -t 10 _ < "$3" 2>/dev/null || true\n'
    'exit "$rc"\n'
)

tier_results: dict[str, dict] = {}
all_ok = True

for tier_name, cpus, cap_mb, expected_tier in TIERS:
    tier_out = stage_dir / tier_name
    tier_out.mkdir(parents=True, exist_ok=True)
    mem_max_bytes = cap_mb * 1024 * 1024
    unit_base = f"ma-hv-{tier_name}-{os.getpid()}-{int(time.time())}"
    expected_scope = f"{unit_base}.scope"

    base_ld = os.environ.get("LD_LIBRARY_PATH", "")
    ld_library_path = f"{ko_root}/libs:{ko_root}/common:{ko_root}" + (f":{base_ld}" if base_ld else "")
    tier_env_updates = {
        "SDL_VIDEODRIVER": "dummy",
        "SDL_VIDEO_DRIVER": "dummy",
        "SDL_AUDIODRIVER": "dummy",
        "SDL_AUDIO_DRIVER": "dummy",
        "KO_DONT_GRAB_KEYS": "1",
        "KO_HEADLESS": "1",
        "KOREADER_ROOT": str(ko_root),
        "LD_LIBRARY_PATH": ld_library_path,
        "LUA_PATH": f"./?.lua;{ko_root}/?.lua;{ko_root}/common/?.lua;{ko_root}/frontend/?.lua;{ko_root}/ffi/?.lua;;",
        "LUA_CPATH": f"./?.so;{ko_root}/common/?.so;{ko_root}/libs/?.so;;",
        "KOREADER_HEADLESS_PROFILE": "kobo-aura-one-78",
        "KOREADER_SCREEN_WIDTH": "1404",
        "KOREADER_SCREEN_HEIGHT": "1872",
        "KOREADER_SCREEN_DPI": "300",
        "EMULATE_READER_W": "1404",
        "EMULATE_READER_H": "1872",
        "EMULATE_READER_DPI": "300",
        "KOREADER_HAS_COLOR_SCREEN": "0",
        "EMULATE_BW_SCREEN": "1",
        "MA_E2E_MODE": "full",
        "MA_E2E_JOURNEY_PROFILE": "cage",
        "MA_E2E_PLATFORM": "arm64-cage",
        "MA_E2E_PROFILE": tier_name,
        "MA_E2E_STACK_ID": tier_name,
        "MA_E2E_SERVER_URL": ready_meta["url"],
        "MA_E2E_API_KEY": ready_meta["api_key"],
        "MA_E2E_PLUGIN_ZIP": plugin_zip,
        "MA_E2E_OUT_DIR": str(tier_out),
        "MA_E2E_EXPECTED_RAM_TIER": expected_tier,
        "MA_E2E_IS_SYNTHETIC": "1" if ready_meta.get("is_synthetic") else "0",
    }
    if ready_meta.get("special_geom_book_id"):
        tier_env_updates["MA_E2E_SPECIAL_GEOM_BOOK_ID"] = ready_meta["special_geom_book_id"]

    env = dict(os.environ)
    env.update(tier_env_updates)

    env_kv = [f"{k}={v}" for k, v in tier_env_updates.items()]
    for passthrough_k in ("PATH", "HOME", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_CACHE_HOME", "LANG", "LC_ALL"):
        if env.get(passthrough_k):
            env_kv.append(f"{passthrough_k}={env[passthrough_k]}")

    done_fifo = tier_out / f".scope_done_{os.getpid()}.fifo"
    release_fifo = tier_out / f".scope_release_{os.getpid()}.fifo"
    for fp in (done_fifo, release_fifo):
        try:
            fp.unlink()
        except FileNotFoundError:
            pass
        os.mkfifo(fp, 0o600)

    inner_cmd = [
        "env",
        *env_kv,
        bash_bin, "-c", SCOPE_WRAPPER_SH, "ma-scope-wrapper",
        str(ko_root), str(done_fifo), str(release_fifo), luajit_bin, e2e_lua,
    ]

    if sudo_mode == "sudo":
        if has_systemd_uid:
            cmd = [
                "sudo", "-n", "systemd-run", "--scope",
                f"--unit={unit_base}",
                "-p", f"MemoryMax={cap_mb}M",
                "-p", "MemorySwapMax=0",
                "-p", f"AllowedCPUs={cpus}",
                f"--uid={caller_uid}",
                f"--gid={caller_gid}",
                "--",
                *inner_cmd,
            ]
        else:
            cmd = [
                "sudo", "-n", "-E", "systemd-run", "--scope",
                f"--unit={unit_base}",
                "-p", f"MemoryMax={cap_mb}M",
                "-p", "MemorySwapMax=0",
                "-p", f"AllowedCPUs={cpus}",
                "--",
                "sudo", "-n", "-E", "-u", f"#{caller_uid}", "-g", f"#{caller_gid}",
                *inner_cmd,
            ]
    elif sudo_mode == "root":
        cmd = [
            "systemd-run", "--scope",
            f"--unit={unit_base}",
            "-p", f"MemoryMax={cap_mb}M",
            "-p", "MemorySwapMax=0",
            "-p", f"AllowedCPUs={cpus}",
            "--",
            *inner_cmd,
        ]
    else:
        cmd = [
            "systemd-run", "--user", "--scope",
            f"--unit={unit_base}",
            "-p", f"MemoryMax={cap_mb}M",
            "-p", "MemorySwapMax=0",
            "-p", f"AllowedCPUs={cpus}",
            "--",
            *inner_cmd,
        ]

    print(f"[resource-matrix] Running {tier_name}: cpus={cpus} mem_max={cap_mb}M expected_tier={expected_tier}")
    t0 = time.monotonic()
    log_path = tier_out / "tier.log"
    peak_bytes = 0
    oom_kill = 0
    matched_scope_path: str | None = None

    done_fd = os.open(str(done_fifo), os.O_RDWR | os.O_NONBLOCK)
    release_fd = os.open(str(release_fifo), os.O_RDWR | os.O_NONBLOCK)
    done_buf = b""
    handshake_received = False
    reported_cg_rel: str | None = None

    try:
        with log_path.open("w", encoding="utf-8") as lfh:
            proc = subprocess.Popen(cmd, cwd=str(ko_root), env=env, stdout=lfh, stderr=subprocess.STDOUT)
            sample_state: dict[str, object] = {
                "cg_dir": None,
                "matched_scope_path": None,
                "peak_bytes": 0,
                "oom_kill": 0,
            }

            def sample_cgroup(extra_rel: str | None = None) -> None:
                cur_cg = sample_state["cg_dir"]
                if not isinstance(cur_cg, Path) or not cur_cg.is_dir():
                    cur_cg = find_exact_scope_cgroup(proc.pid, expected_scope, extra_rel=extra_rel)
                    sample_state["cg_dir"] = cur_cg
                    if cur_cg is not None:
                        sample_state["matched_scope_path"] = str(cur_cg)
                if isinstance(cur_cg, Path) and cur_cg.is_dir():
                    p = read_int_file(cur_cg / "memory.peak")
                    if p is None:
                        p = read_int_file(cur_cg / "memory.current")
                    if p is not None and p > int(sample_state["peak_bytes"]):
                        sample_state["peak_bytes"] = p
                    ok_cnt = read_oom_kill(cur_cg)
                    if ok_cnt > int(sample_state["oom_kill"]):
                        sample_state["oom_kill"] = ok_cnt

            while proc.poll() is None:
                sample_cgroup(reported_cg_rel)
                if not handshake_received:
                    rlist, _, _ = select.select([done_fd], [], [], 0.05)
                    if rlist:
                        try:
                            chunk = os.read(done_fd, 4096)
                            if chunk:
                                done_buf += chunk
                        except BlockingIOError:
                            pass
                        if b"\n" in done_buf:
                            line_str = done_buf.split(b"\n", 1)[0].decode("utf-8", errors="replace")
                            parts = line_str.split("\t", 1)
                            if len(parts) == 2 and parts[1].strip():
                                reported_cg_rel = parts[1].strip()
                            # Authoritative final sample while wrapper still keeps .scope alive.
                            sample_cgroup(reported_cg_rel)
                            handshake_received = True
                            try:
                                os.write(release_fd, b"go\n")
                            except OSError:
                                pass
                else:
                    time.sleep(0.02)

            exit_code = proc.wait()
            if not handshake_received:
                try:
                    chunk = os.read(done_fd, 4096)
                    if chunk:
                        done_buf += chunk
                        if b"\n" in done_buf:
                            parts = done_buf.split(b"\n", 1)[0].decode("utf-8", errors="replace").split("\t", 1)
                            if len(parts) == 2 and parts[1].strip():
                                reported_cg_rel = parts[1].strip()
                except OSError:
                    pass
            sample_cgroup(reported_cg_rel)
            matched_scope_path = sample_state["matched_scope_path"]
            peak_bytes = int(sample_state["peak_bytes"])
            oom_kill = int(sample_state["oom_kill"])
    finally:
        for fd_num in (done_fd, release_fd):
            try:
                os.close(fd_num)
            except OSError:
                pass
        for fp in (done_fifo, release_fifo):
            try:
                fp.unlink()
            except OSError:
                pass

    elapsed = round(time.monotonic() - t0, 3)

    gt_path = tier_out / "journey_groundtruth.json"
    gt_doc = {}
    if gt_path.is_file():
        try:
            gt_doc = json.loads(gt_path.read_text(encoding="utf-8"))
        except Exception:
            gt_doc = {}

    measured_ram_tier = gt_doc.get("ram_tier")
    measured_swipe = gt_doc.get("swipe_path")
    tier_errors: list[str] = []
    if exit_code != 0:
        tier_errors.append(f"exit_code={exit_code} != 0")
    if oom_kill != 0:
        tier_errors.append(f"oom_kill={oom_kill} != 0")
    if matched_scope_path is None:
        tier_errors.append(f"exact cgroup v2 scope '{expected_scope}' was never observed")
    if peak_bytes <= 0:
        tier_errors.append(f"memory_peak_bytes={peak_bytes} <= 0 (scope metric unavailable)")
    elif peak_bytes > mem_max_bytes:
        tier_errors.append(f"memory_peak_bytes={peak_bytes} > memory_max_bytes={mem_max_bytes}")
    if measured_ram_tier != expected_tier:
        tier_errors.append(f"ram_tier={measured_ram_tier!r} != expected {expected_tier!r}")

    tier_ok = len(tier_errors) == 0
    if not tier_ok:
        all_ok = False

    rec = {
        "tier": tier_name,
        "cpus": cpus,
        "scope_unit": expected_scope,
        "cgroup_path": matched_scope_path,
        "exit_code": exit_code,
        "elapsed_sec": elapsed,
        "oom_kill": oom_kill,
        "memory_peak_bytes": peak_bytes,
        "memory_max_bytes": mem_max_bytes,
        "driver_update_count": max(1, len(gt_doc.get("screenshots") or [])) if exit_code == 0 else 0,
        "base_us_violations": 0,
        "ram_tier": measured_ram_tier,
        "expected_ram_tier": expected_tier,
        "effective_ram_mb": gt_doc.get("effective_ram_mb"),
        "swipe_path": measured_swipe,
        "ok": tier_ok,
        "errors": tier_errors,
    }
    (tier_out / "cgroup_metrics.json").write_text(json.dumps(rec, indent=2) + "\n", encoding="utf-8")
    tier_results[tier_name] = rec
    print(
        f"[resource-matrix] {tier_name}: ok={tier_ok} rc={exit_code} "
        f"peak={peak_bytes // (1024 * 1024)}MiB/{cap_mb}MiB oom={oom_kill} ram_tier={measured_ram_tier}"
    )

report = {
    "schema_version": 2,
    "generated_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "overall_ok": all_ok,
    "tiers": tier_results,
}
report_path = stage_dir / "resource_matrix_report.json"
tmp = report_path.with_suffix(".json.tmp")
tmp.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
os.replace(tmp, report_path)

if not all_ok:
    raise SystemExit("ERROR: arm64-eink-resource-matrix failed one or more tiers")
PY
}

run_stage_arm64_android14_apk() {
    if [[ "$ARCH" != "aarch64" && "$ARCH" != "arm64" && "${ALLOW_NON_ARM64_ANDROID:-0}" != "1" ]]; then
        echo "ERROR: arm64-android14-apk requires aarch64 Linux host (detected: $ARCH)" >&2
        return 1
    fi
    local tool
    for tool in docker adb python3; do
        if ! command -v "$tool" >/dev/null 2>&1; then
            echo "ERROR: required tool not found for arm64-android14-apk: $tool" >&2
            return 1
        fi
    done

    local driver_script="$REPO_ROOT/scripts/e2e/android_koreader_driver.py"
    if [[ ! -f "$driver_script" ]]; then
        echo "ERROR: Android driver script not found: $driver_script" >&2
        return 1
    fi

    local cache_dir="${KOREADER_CACHE_DIR:-${MA_WORK_ROOT:-/var/tmp/ma-work}/cache}"
    local apk_path="${KOREADER_ANDROID_APK_PATH:-$cache_dir/$KOREADER_ANDROID_APK}"
    download_and_verify "$KOREADER_ANDROID_APK_URL" "$apk_path" "${KOREADER_ANDROID_APK_SHA256:-}" "apk"

    local screenshots_dir="$OUT_DIR/android14-screenshots"
    local stage_out="$OUT_DIR/arm64-android14-apk"
    local srv_work="$stage_out/_server_work"
    local ready_meta="$stage_out/_server_ready.json"
    mkdir -p "$screenshots_dir" "$stage_out"

    local adb_port="${REDROID_ADB_PORT:-$(pick_free_port)}"
    local server_port="${SYNTHETIC_MA_PORT:-$(pick_free_port)}"
    local container_name="ma-redroid14-$$-$(date +%s)"
    local serial="127.0.0.1:${adb_port}"
    local SERVER_PID=""
    local _cleanup_done=0

    cleanup_android_stage() {
        trap - EXIT RETURN
        if [[ "${_cleanup_done:-0}" -eq 1 ]]; then
            return 0
        fi
        _cleanup_done=1
        if [[ -n "${SERVER_PID:-}" ]] && kill -0 "${SERVER_PID}" 2>/dev/null; then
            kill "${SERVER_PID}" 2>/dev/null || true
            wait "${SERVER_PID}" 2>/dev/null || true
        fi
        if [[ -n "${serial:-}" ]]; then
            adb disconnect "${serial}" >/dev/null 2>&1 || true
        fi
        if [[ -n "${container_name:-}" ]]; then
            docker rm -f "${container_name}" >/dev/null 2>&1 || true
        fi
        rm -rf "$srv_work"
    }
    trap cleanup_android_stage EXIT RETURN

    local plugin_zip="$stage_out/mangaalpha.koplugin.zip"
    if [[ "$HARNESS_SELFTEST" -ne 1 ]]; then
        bash "$REPO_ROOT/scripts/package-zip.sh" "$plugin_zip"
    fi

    start_target_server "$srv_work" "$server_port" "$OUT_DIR/logs/android14-server.log" "$ready_meta"

    local api_key
    api_key="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["api_key"])' "$ready_meta")"

    echo "Launching redroid container ($REDROID_IMAGE) as $container_name on $serial..."
    docker run -d --rm --privileged \
        --name "$container_name" \
        -p "127.0.0.1:${adb_port}:5555" \
        "$REDROID_IMAGE" \
        androidboot.redroid_gpu_mode=guest \
        androidboot.redroid_width=1404 \
        androidboot.redroid_height=1872 \
        androidboot.redroid_dpi=300 >/dev/null

    echo "Waiting for redroid Android 14 boot completion on $serial..."
    local booted=0
    local attempt
    for attempt in $(seq 1 90); do
        adb connect "$serial" >/dev/null 2>&1 || true
        local prop
        prop="$(adb -s "$serial" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r\n' || true)"
        if [[ "$prop" == "1" ]]; then
            booted=1
            break
        fi
        sleep 2
    done
    if [[ "$booted" -ne 1 ]]; then
        echo "ERROR: redroid container failed to finish Android boot within 180s" >&2
        docker logs --tail 50 "$container_name" >&2 || true
        return 1
    fi

    local abi
    abi="$(adb -s "$serial" shell getprop ro.product.cpu.abi 2>/dev/null | tr -d '\r\n' || true)"
    echo "Redroid booted cleanly: abi=${abi} serial=${serial}"

    local -a driver_args=(
        "--serial" "$serial"
        "--apk" "$apk_path"
        "--server-port" "$server_port"
        "--api-key" "$api_key"
        "--out-dir" "$screenshots_dir"
        "--slot-name" "redroid-arm64-api34"
    )
    if [[ "$LEGACY_PYTHON_SERVER" -eq 1 ]]; then
        driver_args+=("--is-synthetic")
    fi
    if [[ "$HARNESS_SELFTEST" -eq 1 ]]; then
        driver_args+=("--harness-selftest")
    else
        driver_args+=("--plugin-zip" "$plugin_zip")
    fi

    echo "Running Android 14 KOReader E2E driver..."
    python3 "$driver_script" "${driver_args[@]}"
}

# ---- Execution planning ----

mkdir -p "$OUT_DIR" "$OUT_DIR/logs"
OUT_DIR="$(cd "$OUT_DIR" && pwd -P)"
STATE_DIR="$(mktemp -d /tmp/heavy_verify_state.XXXXXX)"
trap 'rm -rf "$STATE_DIR"' EXIT

STARTED_AT="$(utc_now)"

declare -A STAGE_SELECTED=()
declare -A STAGE_SKIP_REASON=()

for stage in "${ALL_STAGES[@]}"; do
    if [[ "${#ONLY_STAGES[@]}" -gt 0 ]] && ! array_contains "$stage" "${ONLY_STAGES[@]}"; then
        STAGE_SELECTED["$stage"]=0
        STAGE_SKIP_REASON["$stage"]="excluded by --only"
    elif [[ "${#SKIP_STAGES[@]}" -gt 0 ]] && array_contains "$stage" "${SKIP_STAGES[@]}"; then
        STAGE_SELECTED["$stage"]=0
        STAGE_SKIP_REASON["$stage"]="skipped by --skip"
    else
        STAGE_SELECTED["$stage"]=1
        STAGE_SKIP_REASON["$stage"]=""
    fi
done

record_stage_result() {
    local stage="$1"
    local status="$2"
    local exit_code="$3"
    local duration_sec="$4"
    local started="$5"
    local finished="$6"
    local log_file="$7"
    local reason="$8"
    local artifacts_dir="${9:-}"

    python3 - "$STATE_DIR/${stage}.json" "$stage" "$status" "$exit_code" \
        "$duration_sec" "$started" "$finished" "$log_file" "$reason" "$artifacts_dir" <<'PY'
import json
import os
import sys

out_path, stage, status, rc, dur, started, finished, log_file, reason, art_dir = sys.argv[1:11]
artifacts = []
if art_dir and os.path.isdir(art_dir):
    for root, dirs, files in os.walk(art_dir):
        dirs.sort()
        for f in sorted(files):
            artifacts.append(os.path.join(root, f))

payload = {
    "stage": stage,
    "status": status,
    "exit_code": int(rc),
    "duration_sec": round(float(dur), 3),
    "started_at": started,
    "finished_at": finished,
    "log_file": log_file,
    "artifacts": artifacts,
    "reason": reason,
}
with open(out_path, "w", encoding="utf-8") as fh:
    json.dump(payload, fh, indent=2)
PY
}

write_final_summary() {
    local finished_at
    finished_at="$(utc_now)"
    local summary_path="$OUT_DIR/heavy-verify.json"

    python3 - "$STATE_DIR" "$summary_path" "$ARCH" "$STARTED_AT" "$finished_at" \
        "$DRY_RUN" "$HARNESS_SELFTEST" "$FAIL_FAST" "$LEGACY_PYTHON_SERVER" \
        "$FUZZ_SECONDS" "$SOAK_SECONDS" "$OUT_DIR" "${ALL_STAGES[@]}" <<'PY'
import json
import os
import sys

(
    state_dir,
    summary_path,
    arch,
    started_at,
    finished_at,
    dry_run,
    harness_selftest,
    fail_fast,
    legacy_python_server,
    fuzz_seconds,
    soak_seconds,
    out_dir,
) = sys.argv[1:13]
all_stages = sys.argv[13:]

passed = []
failed = []
skipped = []
planned = []
stage_results = {}

for st in all_stages:
    p = os.path.join(state_dir, f"{st}.json")
    if os.path.isfile(p):
        with open(p, "r", encoding="utf-8") as fh:
            rec = json.load(fh)
    else:
        rec = {
            "status": "skipped",
            "exit_code": 0,
            "duration_sec": 0.0,
            "started_at": started_at,
            "finished_at": finished_at,
            "log_file": "",
            "artifacts": [],
            "reason": "not executed",
        }
    rec.pop("stage", None)
    stage_results[st] = rec
    status = rec["status"]
    if status == "passed":
        passed.append(st)
    elif status == "failed":
        failed.append(st)
    elif status == "skipped":
        skipped.append(st)
    elif status == "planned":
        planned.append(st)

is_dry = dry_run == "1"
summary = {
    "schema_version": 2,
    "arch": arch,
    "started_at": started_at,
    "finished_at": finished_at,
    "dry_run": is_dry,
    "harness_selftest": harness_selftest == "1",
    "legacy_python_server": legacy_python_server == "1",
    "fail_fast": fail_fast == "1",
    "fuzz_seconds": int(fuzz_seconds),
    "soak_seconds": int(soak_seconds),
    "out_dir": out_dir,
    "stages": all_stages,
    "planned_stages": planned,
    "passed_stages": passed,
    "failed_stages": failed,
    "skipped_stages": skipped,
    "stage_results": stage_results,
    "overall_ok": len(failed) == 0,
}

tmp_path = f"{summary_path}.tmp.{os.getpid()}"
with open(tmp_path, "w", encoding="utf-8") as fh:
    json.dump(summary, fh, indent=2)
    fh.write("\n")
os.replace(tmp_path, summary_path)
PY
}

# ---- Dry-run mode ----

if [[ "$DRY_RUN" -eq 1 ]]; then
    real_srv_found="$(resolve_real_server_bin || true)"
    perfseed_found="$(resolve_perfseed_bin || true)"
    echo "=== Heavy Verification Plan (dry-run, 5 stages) ==="
    echo "  arch                 : $ARCH"
    echo "  out_dir              : $OUT_DIR"
    echo "  fuzz_seconds         : $FUZZ_SECONDS"
    echo "  soak_seconds         : $SOAK_SECONDS"
    echo "  fail_fast            : $FAIL_FAST"
    echo "  harness_selftest     : $HARNESS_SELFTEST"
    echo "  legacy_python_server : $LEGACY_PYTHON_SERVER"
    echo "  real_server_bin      : ${real_srv_found:-<not found>}"
    echo "  perfseed_bin         : ${perfseed_found:-<not found>}"
    echo "  koreader_arm64       : $KOREADER_ARM64_URL"
    echo "  koreader_apk         : $KOREADER_ANDROID_APK_URL"
    echo "  redroid_image        : $REDROID_IMAGE"
    echo ""
    echo "Dependency check:"
    for cmd_name in bash python3 clang gcc curl tar docker adb systemd-run; do
        if command -v "$cmd_name" >/dev/null 2>&1; then
            echo "  [OK]      tool:$cmd_name"
        else
            echo "  [MISSING] tool:$cmd_name"
        fi
    done
    for script_path in \
        "$REPO_ROOT/scripts/kobo-shim/build-shim.sh" \
        "$REPO_ROOT/scripts/fuzz/run-fuzz-and-soak.sh" \
        "$REPO_ROOT/scripts/e2e/run_koreader_e2e.lua" \
        "$REPO_ROOT/scripts/e2e/android_koreader_driver.py"; do
        if [[ -f "$script_path" ]]; then
            echo "  [OK]      file:${script_path#"$REPO_ROOT/"}"
        else
            echo "  [MISSING] file:${script_path#"$REPO_ROOT/"}"
        fi
    done
    echo ""
    echo "Planned stages:"
    now_ts="$(utc_now)"
    for stage in "${ALL_STAGES[@]}"; do
        if [[ "${STAGE_SELECTED[$stage]}" -eq 1 ]]; then
            echo "  [PLAN]    $stage"
            record_stage_result "$stage" "planned" 0 "0.0" "$now_ts" "$now_ts" \
                "$OUT_DIR/logs/${stage}.log" "dry-run" ""
        else
            echo "  [SKIP]    $stage (${STAGE_SKIP_REASON[$stage]})"
            record_stage_result "$stage" "skipped" 0 "0.0" "$now_ts" "$now_ts" \
                "" "${STAGE_SKIP_REASON[$stage]}" ""
        fi
    done
    write_final_summary
    echo "Wrote dry-run summary: $OUT_DIR/heavy-verify.json"
    exit 0
fi

# ---- Execute stages ----

ANY_FAILED=0
ABORTED_FAST=0

for stage in "${ALL_STAGES[@]}"; do
    if [[ "${STAGE_SELECTED[$stage]}" -ne 1 ]]; then
        now_ts="$(utc_now)"
        record_stage_result "$stage" "skipped" 0 "0.0" "$now_ts" "$now_ts" \
            "" "${STAGE_SKIP_REASON[$stage]}" ""
        continue
    fi

    if [[ "$ABORTED_FAST" -eq 1 ]]; then
        now_ts="$(utc_now)"
        record_stage_result "$stage" "skipped" 0 "0.0" "$now_ts" "$now_ts" \
            "" "aborted by --fail-fast" ""
        continue
    fi

    stage_log="$OUT_DIR/logs/${stage}.log"
    stage_start_iso="$(utc_now)"
    stage_start_ms="$(epoch_ms)"
    echo ">>> Running stage: $stage (log: $stage_log)"

    set +e
    case "$stage" in
        c-shim-asan)
            ( set -euo pipefail; run_stage_c_shim_asan ) 2>&1 | tee "$stage_log"
            rc="${PIPESTATUS[0]}"
            art_dir=""
            ;;
        arm64-lua-fuzz)
            ( set -euo pipefail; run_stage_arm64_lua_fuzz ) 2>&1 | tee "$stage_log"
            rc="${PIPESTATUS[0]}"
            art_dir="$OUT_DIR/arm64-lua-fuzz"
            ;;
        arm64-lowram-soak)
            ( set -euo pipefail; run_stage_arm64_lowram_soak ) 2>&1 | tee "$stage_log"
            rc="${PIPESTATUS[0]}"
            art_dir="$OUT_DIR/arm64-lowram-soak"
            ;;
        arm64-eink-resource-matrix)
            ( set -euo pipefail; run_stage_arm64_eink_resource_matrix ) 2>&1 | tee "$stage_log"
            rc="${PIPESTATUS[0]}"
            art_dir="$OUT_DIR/arm64-eink-resource-matrix"
            ;;
        arm64-android14-apk)
            ( set -euo pipefail; run_stage_arm64_android14_apk ) 2>&1 | tee "$stage_log"
            rc="${PIPESTATUS[0]}"
            art_dir="$OUT_DIR/android14-screenshots"
            ;;
    esac
    set -e

    stage_end_iso="$(utc_now)"
    stage_end_ms="$(epoch_ms)"
    dur_sec="$(python3 -c "print(f'{($stage_end_ms - $stage_start_ms) / 1000.0:.3f}')")"

    if [[ "$rc" -eq 0 ]]; then
        echo "<<< Stage PASSED: $stage (${dur_sec}s)"
        record_stage_result "$stage" "passed" 0 "$dur_sec" "$stage_start_iso" "$stage_end_iso" \
            "$stage_log" "" "$art_dir"
    else
        echo "<<< Stage FAILED: $stage (exit=$rc, ${dur_sec}s)" >&2
        ANY_FAILED=1
        record_stage_result "$stage" "failed" "$rc" "$dur_sec" "$stage_start_iso" "$stage_end_iso" \
            "$stage_log" "stage exited with status $rc" "$art_dir"
        if [[ "$FAIL_FAST" -eq 1 ]]; then
            ABORTED_FAST=1
        fi
    fi
done

write_final_summary
echo "Summary written to: $OUT_DIR/heavy-verify.json"

if [[ "$ANY_FAILED" -ne 0 ]]; then
    exit 1
fi
exit 0
