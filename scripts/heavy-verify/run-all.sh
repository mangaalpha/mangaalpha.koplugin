#!/usr/bin/env bash
# Unified heavy-verification entrypoint for local hosts and native ARM64 Linux cloud runners.
# Runs selected verification stages and emits structured <out-dir>/heavy-verify.json.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd -P)"
ARCH="$(uname -m)"

readonly ALL_STAGES=(
    "c-shim-asan"
    "arm64-lua-fuzz"
    "arm64-lowram-soak"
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
                            arm64-android14-apk
  --skip <stage>          Skip the specified stage(s); repeatable or comma-separated.
  --fuzz-seconds <n>      Duration for arm64-lua-fuzz (default: 120)
  --soak-seconds <n>      Duration for arm64-lowram-soak (default: 300)
  --fail-fast             Abort remaining stages on first failure
  --no-fail-fast          Continue running remaining stages after failure (default)
  --dry-run               Validate dependencies, print execution plan, write dry_run=true JSON, exit 0
  --harness-selftest      Enable selftest_canary.koplugin mode in arm64-android14-apk
  -h, --help              Show this help message

Environment overrides:
  KOREADER_ROOT               Reuse an existing unpacked KOReader directory
  KOREADER_CACHE_DIR          Cache directory for downloaded KOReader release artifacts
  KOREADER_ARM64_URL          Override official KOReader ARM64 tarball URL
  KOREADER_ARM64_SHA256       Expected SHA256 for KOReader ARM64 tarball
  KOREADER_ANDROID_APK_PATH   Reuse a local KOReader Android ARM64 APK
  KOREADER_ANDROID_APK_URL    Override official KOReader Android ARM64 APK URL
  KOREADER_ANDROID_APK_SHA256 Expected SHA256 for KOReader Android ARM64 APK
  REDROID_IMAGE               Override redroid Docker image (default: redroid/redroid:14.0.0_64only)
  SYNTHETIC_MA_SERVER         Override path to synthetic_ma_server.py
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

    local cache_dir="${KOREADER_CACHE_DIR:-$OUT_DIR/cache}"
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
    local server_script
    server_script="$(resolve_synthetic_server)"
    if [[ ! -f "$driver_script" ]]; then
        echo "ERROR: Android driver script not found: $driver_script" >&2
        return 1
    fi
    if [[ ! -f "$server_script" ]]; then
        echo "ERROR: synthetic server script not found: $server_script" >&2
        return 1
    fi

    local cache_dir="${KOREADER_CACHE_DIR:-$OUT_DIR/cache}"
    local apk_path="${KOREADER_ANDROID_APK_PATH:-$cache_dir/$KOREADER_ANDROID_APK}"
    download_and_verify "$KOREADER_ANDROID_APK_URL" "$apk_path" "${KOREADER_ANDROID_APK_SHA256:-}" "apk"

    local screenshots_dir="$OUT_DIR/android14-screenshots"
    local stage_out="$OUT_DIR/arm64-android14-apk"
    mkdir -p "$screenshots_dir" "$stage_out"

    local adb_port="${REDROID_ADB_PORT:-$(pick_free_port)}"
    local server_port="${SYNTHETIC_MA_PORT:-$(pick_free_port)}"
    local container_name="ma-redroid14-$$-$(date +%s)"
    local serial="127.0.0.1:${adb_port}"
    local server_pid=""
    local _cleanup_done=0

    cleanup_android_stage() {
        trap - EXIT RETURN
        if [[ "${_cleanup_done:-0}" -eq 1 ]]; then
            return 0
        fi
        _cleanup_done=1
        if [[ -n "${server_pid:-}" ]] && kill -0 "${server_pid}" 2>/dev/null; then
            kill "${server_pid}" 2>/dev/null || true
            wait "${server_pid}" 2>/dev/null || true
        fi
        if [[ -n "${serial:-}" ]]; then
            adb disconnect "${serial}" >/dev/null 2>&1 || true
        fi
        if [[ -n "${container_name:-}" ]]; then
            docker rm -f "${container_name}" >/dev/null 2>&1 || true
        fi
    }
    trap cleanup_android_stage EXIT RETURN

    local api_key="fk115_synth_01"
    local plugin_zip="$stage_out/mangaalpha.koplugin.zip"
    if [[ "$HARNESS_SELFTEST" -ne 1 ]]; then
        bash "$REPO_ROOT/scripts/package-zip.sh" "$plugin_zip"
    fi

    echo "Starting synthetic MangaAlpha server on 127.0.0.1:${server_port}..."
    python3 "$server_script" --host 127.0.0.1 --port "$server_port" --api-key "$api_key" --quiet \
        >"$OUT_DIR/logs/synthetic-ma-server.log" 2>&1 &
    server_pid=$!

    local ready=0
    local attempt
    for attempt in $(seq 1 30); do
        if ! kill -0 "$server_pid" 2>/dev/null; then
            echo "ERROR: synthetic_ma_server.py exited unexpectedly" >&2
            cat "$OUT_DIR/logs/synthetic-ma-server.log" >&2 || true
            return 1
        fi
        if python3 - "$server_port" <<'PY' >/dev/null 2>&1
import socket, sys
s = socket.create_connection(("127.0.0.1", int(sys.argv[1])), timeout=0.5)
s.close()
PY
        then
            ready=1
            break
        fi
        sleep 0.5
    done
    if [[ "$ready" -ne 1 ]]; then
        echo "ERROR: synthetic_ma_server.py did not listen on 127.0.0.1:${server_port} within 15s" >&2
        return 1
    fi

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
        "--is-synthetic"
    )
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
        "$DRY_RUN" "$HARNESS_SELFTEST" "$FAIL_FAST" "$FUZZ_SECONDS" "$SOAK_SECONDS" \
        "$OUT_DIR" "${ALL_STAGES[@]}" <<'PY'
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
    fuzz_seconds,
    soak_seconds,
    out_dir,
) = sys.argv[1:12]
all_stages = sys.argv[12:]

passed = []
failed = []
skipped = []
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

is_dry = dry_run == "1"
summary = {
    "schema_version": 1,
    "arch": arch,
    "started_at": started_at,
    "finished_at": finished_at,
    "dry_run": is_dry,
    "harness_selftest": harness_selftest == "1",
    "fail_fast": fail_fast == "1",
    "fuzz_seconds": int(fuzz_seconds),
    "soak_seconds": int(soak_seconds),
    "out_dir": out_dir,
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
    echo "=== Heavy Verification Plan (dry-run) ==="
    echo "  arch             : $ARCH"
    echo "  out_dir          : $OUT_DIR"
    echo "  fuzz_seconds     : $FUZZ_SECONDS"
    echo "  soak_seconds     : $SOAK_SECONDS"
    echo "  fail_fast        : $FAIL_FAST"
    echo "  harness_selftest : $HARNESS_SELFTEST"
    echo "  koreader_arm64   : $KOREADER_ARM64_URL"
    echo "  koreader_apk     : $KOREADER_ANDROID_APK_URL"
    echo "  redroid_image    : $REDROID_IMAGE"
    echo ""
    echo "Dependency check:"
    for cmd_name in bash python3 clang gcc curl tar docker adb; do
        if command -v "$cmd_name" >/dev/null 2>&1; then
            echo "  [OK]      tool:$cmd_name"
        else
            echo "  [MISSING] tool:$cmd_name"
        fi
    done
    synth_path="$(resolve_synthetic_server)"
    for script_path in \
        "$REPO_ROOT/scripts/kobo-shim/build-shim.sh" \
        "$REPO_ROOT/scripts/fuzz/run-fuzz-and-soak.sh" \
        "$REPO_ROOT/scripts/e2e/android_koreader_driver.py" \
        "$synth_path"; do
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
