#!/usr/bin/env bash
# Zero-mock LuaJIT FFI/IPC/FSM Fuzz & 512MB Low-RAM Chaos Soak runner.
# Starts synthetic_ma_server.py --chaos on an ephemeral loopback port, runs
# scripts/fuzz/run_lua_fuzz_suite.lua inside real KOReader runtime (cwd == $KOREADER_ROOT),
# optionally runs 32-bit ARMv7 (armhf + softfp) FFI/magic fuzzing (--with-32bit-ffi-fuzz),
# cleans up all background processes & temp dirs on exit, and optionally issues a
# Schema v2 HMAC lua_ffi_fuzz_soak=PASS receipt via scripts/lib/gate_attestation.py.

set -euo pipefail

export PATH="$HOME/.local/bin:$PATH"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd -P)"
SUITE_LUA="$SCRIPT_DIR/run_lua_fuzz_suite.lua"
SERVER_PY="$REPO_ROOT/scripts/e2e/synthetic_ma_server.py"

readonly FUZZ_TARGETS_DEFAULT="fuzz_ffi_ipc,fuzz_image_magic,fuzz_redaction_auth,fuzz_render_slot_fsm,fuzz_outbox_storage"
readonly SOAK_TARGET_DEFAULT="soak_lowram_chaos"
readonly ALL_TARGETS_DEFAULT="${FUZZ_TARGETS_DEFAULT},${SOAK_TARGET_DEFAULT}"
readonly FUZZ_32BIT_TARGETS="fuzz_ffi_ipc:fuzz_image_magic"

ONLY_FUZZ=0
ONLY_SOAK=0
EXPLICIT_TARGETS=""
FUZZ_SECONDS=5
SOAK_SECONDS=10
WITH_32BIT_FFI_FUZZ=0
FUZZ_32BIT_SECONDS=15
HARNESS_SELFTEST=0
INJECT_FAIL=0
REPORT_JSON=""
RECEIPTS_DIR=""
RECORD_RECEIPT=0
API_KEY="fk115_synth_01"

usage() {
    cat <<'EOF'
Usage: run-fuzz-and-soak.sh [options]

Options:
  --only-fuzz                 Run only the 5 fuzz targets (exclude soak_lowram_chaos)
  --only-soak                 Run only soak_lowram_chaos
  --targets <csv>             Comma-separated subset of targets:
                                fuzz_ffi_ipc,fuzz_image_magic,fuzz_redaction_auth,
                                fuzz_render_slot_fsm,fuzz_outbox_storage,soak_lowram_chaos
  --fuzz-seconds <n>          Total wall-clock seconds for fuzz targets (default: 5)
  --soak-seconds <n>          Wall-clock seconds for soak_lowram_chaos (default: 10)
  --with-32bit-ffi-fuzz       After native run, execute 32-bit armhf & softfp FFI/magic
                              fuzzing (fuzz_ffi_ipc,fuzz_image_magic); fail-closed if no
                              32-bit runtime is available
  --32bit-fuzz-seconds <n>    Wall-clock seconds per 32-bit ABI run (default: 15)
  --harness-selftest          Stage-A harness self-test mode (never loads business modules
                              and never records gate receipts)
  --inject-fail               Fault injection mode (must fail and exit non-zero)
  --report-json <path>        Write structured JSON report to <path>
  --receipts-dir <dir>        Override gate receipts directory for --record-receipt
  --record-receipt            Issue Schema v2 HMAC lua_ffi_fuzz_soak=PASS receipt on pass
                              (ignored/disallowed under --harness-selftest)
  -h, --help                  Show this help message

Environment overrides (32-bit FFI fuzz):
  KO_32BIT_ARMHF_RUNNER       Explicit runner executable for 32-bit armhf LuaJIT runtime
  KO_32BIT_SOFTFP_RUNNER      Explicit runner executable for 32-bit softfp LuaJIT runtime
  KO_32BIT_ENV_DIR            Override base dir for 32-bit runtime discovery
                              (default: $HOME/.local/share/kobo-armv7-env)
EOF
}

is_pos_int() {
    [[ "$1" =~ ^[1-9][0-9]*$ ]]
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --only-fuzz)
            ONLY_FUZZ=1
            shift
            ;;
        --only-soak)
            ONLY_SOAK=1
            shift
            ;;
        --targets)
            [[ $# -ge 2 ]] || { echo "ERROR: --targets requires a value" >&2; exit 2; }
            EXPLICIT_TARGETS="$2"
            shift 2
            ;;
        --targets=*)
            EXPLICIT_TARGETS="${1#*=}"
            shift
            ;;
        --fuzz-seconds)
            [[ $# -ge 2 ]] || { echo "ERROR: --fuzz-seconds requires a value" >&2; exit 2; }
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
            [[ $# -ge 2 ]] || { echo "ERROR: --soak-seconds requires a value" >&2; exit 2; }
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
        --with-32bit-ffi-fuzz)
            WITH_32BIT_FFI_FUZZ=1
            shift
            ;;
        --32bit-fuzz-seconds)
            [[ $# -ge 2 ]] || { echo "ERROR: --32bit-fuzz-seconds requires a value" >&2; exit 2; }
            is_pos_int "$2" || { echo "ERROR: --32bit-fuzz-seconds must be a positive integer" >&2; exit 2; }
            FUZZ_32BIT_SECONDS="$2"
            shift 2
            ;;
        --32bit-fuzz-seconds=*)
            val="${1#*=}"
            is_pos_int "$val" || { echo "ERROR: --32bit-fuzz-seconds must be a positive integer" >&2; exit 2; }
            FUZZ_32BIT_SECONDS="$val"
            shift
            ;;
        --harness-selftest)
            HARNESS_SELFTEST=1
            shift
            ;;
        --inject-fail)
            INJECT_FAIL=1
            shift
            ;;
        --report-json)
            [[ $# -ge 2 ]] || { echo "ERROR: --report-json requires a value" >&2; exit 2; }
            REPORT_JSON="$2"
            shift 2
            ;;
        --report-json=*)
            REPORT_JSON="${1#*=}"
            shift
            ;;
        --receipts-dir)
            [[ $# -ge 2 ]] || { echo "ERROR: --receipts-dir requires a value" >&2; exit 2; }
            RECEIPTS_DIR="$2"
            shift 2
            ;;
        --receipts-dir=*)
            RECEIPTS_DIR="${1#*=}"
            shift
            ;;
        --record-receipt)
            RECORD_RECEIPT=1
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

if [[ "$ONLY_FUZZ" -eq 1 && "$ONLY_SOAK" -eq 1 ]]; then
    echo "ERROR: --only-fuzz and --only-soak are mutually exclusive" >&2
    exit 2
fi

if [[ -n "$EXPLICIT_TARGETS" ]]; then
    TARGETS="$EXPLICIT_TARGETS"
elif [[ "$ONLY_FUZZ" -eq 1 ]]; then
    TARGETS="$FUZZ_TARGETS_DEFAULT"
elif [[ "$ONLY_SOAK" -eq 1 ]]; then
    TARGETS="$SOAK_TARGET_DEFAULT"
else
    TARGETS="$ALL_TARGETS_DEFAULT"
fi

if [[ ! -f "$SUITE_LUA" ]]; then
    echo "ERROR: missing fuzz suite script: $SUITE_LUA" >&2
    exit 1
fi
if [[ ! -f "$SERVER_PY" ]]; then
    echo "ERROR: missing synthetic server script: $SERVER_PY" >&2
    exit 1
fi
if ! command -v python3 >/dev/null 2>&1; then
    echo "ERROR: python3 is required" >&2
    exit 1
fi

# Create isolated working directory outside /tmp so INVARIANT §1.4 (/tmp zero-cache check)
# runs against a realistic non-/tmp data storage root.
WORK_PARENT="${XDG_CACHE_HOME:-$HOME/.cache}/mangaalpha-fuzz"
if mkdir -p "$WORK_PARENT" 2>/dev/null; then
    WORK_DIR="$(mktemp -d "$WORK_PARENT/run-XXXXXX")"
else
    WORK_DIR="$(mktemp -d "/var/tmp/mangaalpha-fuzz-XXXXXX")"
fi

SERVER_PID=""
cleanup() {
    local rc=$?
    if [[ -n "$SERVER_PID" ]] && kill -0 "$SERVER_PID" 2>/dev/null; then
        kill "$SERVER_PID" 2>/dev/null || true
        local i
        for i in 1 2 3 4 5 6 7 8 9 10; do
            if ! kill -0 "$SERVER_PID" 2>/dev/null; then
                break
            fi
            sleep 0.1
        done
        if kill -0 "$SERVER_PID" 2>/dev/null; then
            kill -9 "$SERVER_PID" 2>/dev/null || true
        fi
        wait "$SERVER_PID" 2>/dev/null || true
    fi
    rm -rf "$WORK_DIR"
    return "$rc"
}
trap cleanup EXIT INT TERM

if [[ -z "$REPORT_JSON" ]]; then
    if [[ "$ONLY_FUZZ" -eq 1 && -n "${FUZZ_OUT_DIR:-}" ]]; then
        REPORT_JSON="${FUZZ_OUT_DIR%/}/fuzz_report.json"
    elif [[ "$ONLY_SOAK" -eq 1 && -n "${SOAK_OUT_DIR:-}" ]]; then
        REPORT_JSON="${SOAK_OUT_DIR%/}/soak_report.json"
    else
        REPORT_JSON="$WORK_DIR/fuzz_report.json"
    fi
fi

# Normalize REPORT_JSON to an absolute path so subshell cd $KOREADER_ROOT writes cleanly.
if [[ "$REPORT_JSON" != /* ]]; then
    REPORT_JSON="$(pwd -P)/$REPORT_JSON"
fi
mkdir -p "$(dirname "$REPORT_JSON")"

READY_FILE="$WORK_DIR/server_ready.json"
SERVER_LOG="$WORK_DIR/synthetic_server.log"

python3 "$SERVER_PY" \
    --host 127.0.0.1 \
    --port 0 \
    --api-key "$API_KEY" \
    --chaos \
    --quiet \
    --ready-file "$READY_FILE" \
    >"$SERVER_LOG" 2>&1 &
SERVER_PID=$!

SERVER_URL=""
for _attempt in $(seq 1 150); do
    if ! kill -0 "$SERVER_PID" 2>/dev/null; then
        echo "ERROR: synthetic_ma_server.py exited unexpectedly:" >&2
        cat "$SERVER_LOG" >&2 || true
        exit 1
    fi
    if [[ -s "$READY_FILE" ]]; then
        SERVER_URL="$(python3 - "$READY_FILE" <<'PY' 2>/dev/null || true
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as fh:
    doc = json.load(fh)
url = doc.get("url", "")
if url:
    print(url)
PY
)"
        if [[ -n "$SERVER_URL" ]]; then
            break
        fi
    fi
    sleep 0.1
done

if [[ -z "$SERVER_URL" ]]; then
    echo "ERROR: synthetic_ma_server.py did not become ready within 15s" >&2
    cat "$SERVER_LOG" >&2 || true
    exit 1
fi

export KO_MULTIUSER=1
export XDG_CONFIG_HOME="$WORK_DIR/xdg_config"
export XDG_DATA_HOME="$WORK_DIR/xdg_data"
mkdir -p "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$WORK_DIR/fuzz_data"

export MA_FUZZ_REPO="$REPO_ROOT"
export MA_FUZZ_SERVER_URL="$SERVER_URL"
export MA_FUZZ_API_KEY="$API_KEY"
export MA_FUZZ_TARGETS="$TARGETS"
export MA_FUZZ_SECONDS="$FUZZ_SECONDS"
export MA_SOAK_SECONDS="$SOAK_SECONDS"
export MA_FUZZ_REPORT_JSON="$REPORT_JSON"
export MA_FUZZ_DATA_ROOT="$WORK_DIR/fuzz_data"
export MA_HARNESS_SELFTEST="$HARNESS_SELFTEST"
export MA_FUZZ_INJECT_FAIL="$INJECT_FAIL"

run_in_koreader_runtime() {
    if command -v koreader-headless >/dev/null 2>&1; then
        local ko_bin ko_prefix ko_root
        ko_bin="$(command -v koreader-headless)"
        ko_prefix="$(cd "$(dirname "$ko_bin")/.." && pwd -P)"
        ko_root="${KOREADER_ROOT:-$ko_prefix/share/koreader-linux/lib/koreader}"
        if [[ ! -d "$ko_root" ]]; then
            echo "ERROR: KOREADER_ROOT directory not found: $ko_root" >&2
            return 1
        fi
        (
            cd "$ko_root"
            exec koreader-headless --profile kobo-aura-one-78 -- "$SUITE_LUA"
        )
        return $?
    fi

    # Fallback for native ARM64/aarch64 hosts provisioned with an unpacked official KOReader tarball.
    local ko_root="${KOREADER_ROOT:-}"
    if [[ -z "$ko_root" || ! -d "$ko_root" ]]; then
        echo "ERROR: neither koreader-headless nor valid KOREADER_ROOT is available" >&2
        return 1
    fi

    local luajit_bin=""
    if [[ -x "$ko_root/luajit" ]]; then
        luajit_bin="$ko_root/luajit"
    elif command -v luajit >/dev/null 2>&1; then
        luajit_bin="$(command -v luajit)"
    else
        echo "ERROR: luajit binary not found under KOREADER_ROOT ($ko_root) or PATH" >&2
        return 1
    fi

    (
        cd "$ko_root"
        export SDL_VIDEODRIVER="${SDL_VIDEODRIVER:-dummy}"
        export SDL_VIDEO_DRIVER="${SDL_VIDEO_DRIVER:-dummy}"
        export SDL_AUDIODRIVER="${SDL_AUDIODRIVER:-dummy}"
        export SDL_AUDIO_DRIVER="${SDL_AUDIO_DRIVER:-dummy}"
        export KO_DONT_GRAB_KEYS=1
        export KO_HEADLESS=1
        export KOREADER_ROOT="$ko_root"
        export LD_LIBRARY_PATH="$ko_root/libs:$ko_root/common:$ko_root${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
        export LUA_PATH="./?.lua;$ko_root/?.lua;$ko_root/common/?.lua;$ko_root/frontend/?.lua;$ko_root/ffi/?.lua;;"
        export LUA_CPATH="./?.so;$ko_root/common/?.so;$ko_root/libs/?.so;;"
        export KOREADER_HEADLESS_PROFILE="kobo-aura-one-78"
        export KOREADER_SCREEN_WIDTH=1404
        export KOREADER_SCREEN_HEIGHT=1872
        export KOREADER_SCREEN_DPI=300
        export EMULATE_READER_W=1404
        export EMULATE_READER_H=1872
        export EMULATE_READER_DPI=300
        export KOREADER_HAS_COLOR_SCREEN=0
        export EMULATE_BW_SCREEN=1
        export KOREADER_HAS_HW_DITHER=0
        export KOREADER_SIM_RAM_MB=512
        if [[ "${KOREADER_SKIP_ULIMIT:-0}" != "1" ]]; then
            local target_kb=$(( 512 * 1024 ))
            local cur_kb
            cur_kb="$(ulimit -Sv 2>/dev/null || echo unlimited)"
            if [[ "$cur_kb" == "unlimited" ]] || { [[ "$cur_kb" =~ ^[0-9]+$ ]] && [[ "$cur_kb" -gt "$target_kb" ]]; }; then
                ulimit -Sv "$target_kb" 2>/dev/null || true
            fi
        fi
        exec "$luajit_bin" "$SUITE_LUA"
    )
}

# ---- 32-bit ARMv7 (armhf / softfp) FFI & Image Magic Fuzz Discovery & Runner ----

discover_32bit_runtime() {
    local abi="$1" # armhf or softfp
    local env_var="KO_32BIT_${abi^^}_RUNNER"
    local explicit="${!env_var:-}"
    if [[ -n "$explicit" ]]; then
        if [[ -x "$explicit" ]] || command -v "$explicit" >/dev/null 2>&1; then
            printf 'exec:%s\n' "$explicit"
            return 0
        fi
        echo "ERROR: $env_var is set to '$explicit' but is not executable" >&2
        return 2
    fi

    if command -v koreader-closed-eink-stack >/dev/null 2>&1; then
        printf 'stack-cli:%s\n' "$(command -v koreader-closed-eink-stack)"
        return 0
    fi

    local base_env="${KO_32BIT_ENV_DIR:-$HOME/.local/share/kobo-armv7-env}"
    local -a candidates=()
    if [[ "$abi" == "armhf" ]]; then
        candidates=(
            "$base_env/koreader-kobo/.adds/koreader"
            "$base_env/kobo-armhf/koreader"
            "$base_env/armhf/koreader"
            "$base_env/koreader"
            "$HOME/.local/share/koreader-closed-eink-stack/kobo-armhf/koreader"
        )
    else
        candidates=(
            "$base_env/koreader-kindlepw2/koreader"
            "$base_env/kindle-softfp/koreader"
            "$base_env/softfp/koreader"
            "$HOME/.local/share/kindle-softfp-env/koreader"
            "$HOME/.local/share/koreader-closed-eink-stack/kindle-softfp/koreader"
        )
    fi

    local cand
    for cand in "${candidates[@]}"; do
        if [[ -x "$cand/luajit" ]]; then
            printf 'ko-dir:%s\n' "$cand"
            return 0
        fi
    done

    return 1
}

run_single_32bit_abi() {
    local abi="$1"
    local spec="$2"
    local sub_report="$3"
    local sub_data="$WORK_DIR/fuzz_data_${abi}_32bit"
    mkdir -p "$sub_data"

    local mode="${spec%%:*}"
    local target="${spec#*:}"

    echo "[run-fuzz-and-soak] Running 32-bit ${abi} FFI/magic fuzz (${FUZZ_32BIT_SECONDS}s): targets=${FUZZ_32BIT_TARGETS}"

    case "$mode" in
        exec)
            (
                export MA_FUZZ_TARGETS="$FUZZ_32BIT_TARGETS"
                export MA_FUZZ_SECONDS="$FUZZ_32BIT_SECONDS"
                export MA_SOAK_SECONDS="1"
                export MA_FUZZ_REPORT_JSON="$sub_report"
                export MA_FUZZ_DATA_ROOT="$sub_data"
                export MA_FUZZ_32BIT_ABI="$abi"
                exec "$target" "$SUITE_LUA"
            )
            ;;
        stack-cli)
            local fw="kobo"
            local flavor="kobo_daylight"
            if [[ "$abi" == "softfp" ]]; then
                fw="kindlepw2"
                flavor="kindle_pw2"
            fi
            (
                export MA_FUZZ_TARGETS="$FUZZ_32BIT_TARGETS"
                export MA_FUZZ_SECONDS="$FUZZ_32BIT_SECONDS"
                export MA_SOAK_SECONDS="1"
                export MA_FUZZ_REPORT_JSON="$sub_report"
                export MA_FUZZ_DATA_ROOT="$sub_data"
                export MA_FUZZ_32BIT_ABI="$abi"
                export KO_SHIM_DEVICE_FLAVOR="$flavor"
                exec "$target" --firmware "$fw" --flavor "$flavor" -- "$SUITE_LUA"
            )
            ;;
        ko-dir)
            local ko_dir="$target"
            local parent_dir
            parent_dir="$(cd "$ko_dir/.." && pwd -P)"
            local sysroot=""
            local -a sysroot_cands=()
            if [[ "$abi" == "softfp" ]]; then
                sysroot_cands=(
                    "$parent_dir/sysroot-armel"
                    "$HOME/.local/share/kobo-armv7-env/sysroot-armel"
                    "/usr/arm-linux-gnueabi"
                    "$parent_dir/sysroot"
                )
            else
                sysroot_cands=(
                    "$parent_dir/sysroot"
                    "$HOME/.local/share/kobo-armv7-env/sysroot"
                    "/usr/arm-linux-gnueabihf"
                )
            fi
            local s_cand
            for s_cand in "${sysroot_cands[@]}"; do
                if [[ -d "$s_cand" ]]; then
                    sysroot="$s_cand"
                    break
                fi
            done
            local shim_so=""
            local -a shim_cands=()
            if [[ "$abi" == "softfp" ]]; then
                shim_cands=(
                    "$parent_dir/libkobo_mxcfb_shim_softfp.so"
                    "$HOME/.local/share/kobo-armv7-env/lib/libkobo_mxcfb_shim_softfp.so"
                    "$HOME/.local/share/kobo-armv7-env/libkobo_mxcfb_shim_softfp.so"
                )
            else
                shim_cands=(
                    "$parent_dir/libkobo_mxcfb_shim.so"
                    "$HOME/.local/share/kobo-armv7-env/lib/libkobo_mxcfb_shim.so"
                    "$HOME/.local/share/kobo-armv7-env/libkobo_mxcfb_shim.so"
                )
            fi
            local sh_cand
            for sh_cand in "${shim_cands[@]}"; do
                if [[ -f "$sh_cand" ]]; then
                    shim_so="$sh_cand"
                    break
                fi
            done
            local -a cmd=()
            local host_arch
            host_arch="$(uname -m)"
            if [[ "$host_arch" != armv7* && "$host_arch" != armv6* ]]; then
                local qemu_bin=""
                if [[ -x "$HOME/.local/share/kobo-armv7-env/bin/qemu-arm-static" ]]; then
                    qemu_bin="$HOME/.local/share/kobo-armv7-env/bin/qemu-arm-static"
                elif command -v qemu-arm-static >/dev/null 2>&1; then
                    qemu_bin="$(command -v qemu-arm-static)"
                elif command -v qemu-arm >/dev/null 2>&1; then
                    qemu_bin="$(command -v qemu-arm)"
                else
                    echo "ERROR: qemu-arm/qemu-arm-static is required to execute 32-bit ARM runtime $ko_dir on $host_arch" >&2
                    return 1
                fi
                cmd=("$qemu_bin")
                if [[ -n "$sysroot" ]]; then
                    cmd+=(-L "$sysroot")
                fi
            fi
            (
                cd "$ko_dir"
                export KOREADER_ROOT="$ko_dir"
                export MA_FUZZ_TARGETS="$FUZZ_32BIT_TARGETS"
                export MA_FUZZ_SECONDS="$FUZZ_32BIT_SECONDS"
                export MA_SOAK_SECONDS="1"
                export MA_FUZZ_REPORT_JSON="$sub_report"
                export MA_FUZZ_DATA_ROOT="$sub_data"
                export MA_FUZZ_32BIT_ABI="$abi"
                export KO_SHIM_FB_FILE="$sub_data/fb0.raw"
                export KO_SHIM_LOG_JSON="$sub_data/updates.jsonl"
                export LD_LIBRARY_PATH="$ko_dir/libs:$ko_dir/common:$ko_dir${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
                if [[ -n "$shim_so" ]]; then
                    export LD_PRELOAD="$shim_so${LD_PRELOAD:+:$LD_PRELOAD}"
                fi
                exec "${cmd[@]}" "$ko_dir/luajit" "$SUITE_LUA"
            )
            ;;
        *)
            echo "ERROR: unknown 32-bit runner mode: $mode" >&2
            return 1
            ;;
    esac
}

run_32bit_ffi_fuzz_phase() {
    local armhf_spec="" softfp_spec=""
    local rc_armhf=0 rc_softfp=0

    armhf_spec="$(discover_32bit_runtime armhf)" || rc_armhf=$?
    if [[ "$rc_armhf" -eq 2 ]]; then
        return 1
    fi
    softfp_spec="$(discover_32bit_runtime softfp)" || rc_softfp=$?
    if [[ "$rc_softfp" -eq 2 ]]; then
        return 1
    fi

    if [[ -z "$armhf_spec" && -z "$softfp_spec" ]]; then
        echo "ERROR: --with-32bit-ffi-fuzz requested, but NO 32-bit armhf or softfp runtime was found (fail-closed)." >&2
        echo "Hint: install koreader-closed-eink-stack / ~/.local/share/kobo-armv7-env, or set KO_32BIT_ARMHF_RUNNER / KO_32BIT_SOFTFP_RUNNER." >&2
        return 1
    fi

    local armhf_report="$WORK_DIR/armhf_32bit_report.json"
    local softfp_report="$WORK_DIR/softfp_32bit_report.json"
    local armhf_status="not_installed"
    local softfp_status="not_installed"
    local armhf_elapsed="0"
    local softfp_elapsed="0"
    local any_fail=0

    if [[ -n "$armhf_spec" ]]; then
        local t0 t1
        t0="$(python3 -c 'import time; print(time.monotonic())')"
        if run_single_32bit_abi "armhf" "$armhf_spec" "$armhf_report"; then
            armhf_status="PASS"
        else
            armhf_status="FAIL"
            any_fail=1
        fi
        t1="$(python3 -c 'import time; print(time.monotonic())')"
        armhf_elapsed="$(python3 -c "print(round($t1 - $t0, 3))")"
    fi

    if [[ -n "$softfp_spec" && "$any_fail" -eq 0 ]]; then
        local t0 t1
        t0="$(python3 -c 'import time; print(time.monotonic())')"
        if run_single_32bit_abi "softfp" "$softfp_spec" "$softfp_report"; then
            softfp_status="PASS"
        else
            softfp_status="FAIL"
            any_fail=1
        fi
        t1="$(python3 -c 'import time; print(time.monotonic())')"
        softfp_elapsed="$(python3 -c "print(round($t1 - $t0, 3))")"
    fi

    python3 - "$REPORT_JSON" "$FUZZ_32BIT_SECONDS" "$FUZZ_32BIT_TARGETS" \
        "$armhf_status" "$armhf_elapsed" "$armhf_spec" "$armhf_report" \
        "$softfp_status" "$softfp_elapsed" "$softfp_spec" "$softfp_report" <<'PY'
import json
import os
from pathlib import Path
import re
import sys

(
    report_path_s,
    sec_s,
    targets_csv,
    armhf_status,
    armhf_elapsed,
    armhf_spec,
    armhf_rep_s,
    softfp_status,
    softfp_elapsed,
    softfp_spec,
    softfp_rep_s,
) = sys.argv[1:12]

report_path = Path(report_path_s)
if report_path.is_file():
    doc = json.loads(report_path.read_text(encoding="utf-8"))
else:
    doc = {"schema_version": 2, "ok": True, "results": {}}


def summarize_abi(status: str, elapsed_s: str, spec: str, sub_path_s: str) -> dict:
    entry = {
        "status": status,
        "elapsed_sec": float(elapsed_s),
        "runner": spec or None,
        "iterations": 0,
        "targets": {},
    }
    p = Path(sub_path_s)
    if p.is_file():
        try:
            sub = json.loads(p.read_text(encoding="utf-8"))
            res = sub.get("results") or {}
            total_iters = 0
            for tname, tres in res.items():
                if isinstance(tres, dict):
                    it = int(tres.get("iterations") or 0)
                    total_iters += it
                    entry["targets"][tname] = {
                        "ok": bool(tres.get("ok")),
                        "iterations": it,
                        "elapsed_sec": tres.get("elapsed_sec"),
                    }
            entry["iterations"] = total_iters
            if isinstance(sub.get("elapsed_sec"), (int, float)):
                entry["elapsed_sec"] = round(float(sub["elapsed_sec"]), 3)
            if sub.get("ok") is False:
                entry["status"] = "FAIL"
                entry["error"] = sub.get("error")
        except Exception as exc:
            entry["parse_error"] = str(exc)
    return entry


armhf_info = summarize_abi(armhf_status, armhf_elapsed, armhf_spec, armhf_rep_s)
softfp_info = summarize_abi(softfp_status, softfp_elapsed, softfp_spec, softfp_rep_s)

doc["armhf_32bit"] = armhf_info
doc["softfp_32bit"] = softfp_info
doc["fuzz_32bit"] = {
    "enabled": True,
    "seconds": int(sec_s),
    "targets": [t.strip() for t in re.split(r"[,;:\s]+", targets_csv) if t.strip()],
    "armhf_32bit": armhf_info,
    "softfp_32bit": softfp_info,
}
if armhf_info["status"] == "FAIL" or softfp_info["status"] == "FAIL":
    doc["ok"] = False

tmp = report_path.with_suffix(report_path.suffix + ".tmp")
tmp.write_text(json.dumps(doc, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
os.replace(tmp, report_path)
PY

    if [[ "$any_fail" -ne 0 ]]; then
        echo "ERROR: 32-bit FFI/magic fuzzing failed (armhf=$armhf_status softfp=$softfp_status)" >&2
        return 1
    fi
    return 0
}

run_in_koreader_runtime

if [[ "$WITH_32BIT_FFI_FUZZ" -eq 1 ]]; then
    run_32bit_ffi_fuzz_phase
fi

if [[ "$RECORD_RECEIPT" -eq 1 ]]; then
    if [[ "$HARNESS_SELFTEST" -eq 1 || "$INJECT_FAIL" -eq 1 ]]; then
        echo "[run-fuzz-and-soak] Skipping gate receipt issuance under --harness-selftest/--inject-fail." >&2
    else
        echo "[run-fuzz-and-soak] Issuing Schema v2 HMAC receipt for lua_ffi_fuzz_soak..."
        python3 - "$REPO_ROOT" "$RECEIPTS_DIR" "$TARGETS" "$FUZZ_SECONDS" "$SOAK_SECONDS" "$REPORT_JSON" "$WITH_32BIT_FFI_FUZZ" <<'PY'
import json
import sys
from pathlib import Path

repo = Path(sys.argv[1]).resolve()
receipts_dir = sys.argv[2].strip() or None
targets = [t.strip() for t in sys.argv[3].split(",") if t.strip()]
fuzz_seconds = int(sys.argv[4])
soak_seconds = int(sys.argv[5])
report_path = Path(sys.argv[6])
with_32bit = sys.argv[7] == "1"

sys.path.insert(0, str(repo / "scripts"))
from lib import gate_attestation as ga

details = {
    "targets": targets,
    "fuzz_seconds": fuzz_seconds,
    "soak_seconds": soak_seconds,
    "with_32bit_ffi_fuzz": with_32bit,
}
if report_path.is_file():
    try:
        rep = json.loads(report_path.read_text(encoding="utf-8"))
        details["mode"] = rep.get("mode")
        details["elapsed_sec"] = rep.get("elapsed_sec")
        details["fd_suite_base"] = rep.get("fd_suite_base")
        details["fd_suite_end"] = rep.get("fd_suite_end")
        details["rss_suite_base_kb"] = rep.get("rss_suite_base_kb")
        details["rss_suite_end_kb"] = rep.get("rss_suite_end_kb")
        if "armhf_32bit" in rep:
            details["armhf_32bit"] = rep["armhf_32bit"]
        if "softfp_32bit" in rep:
            details["softfp_32bit"] = rep["softfp_32bit"]
    except Exception:
        pass

doc = ga.record_gate_receipt(
    repo,
    "lua_ffi_fuzz_soak",
    status="PASS",
    runner="scripts/fuzz/run-fuzz-and-soak.sh",
    receipts_dir=receipts_dir,
    details=details,
)
print(f"[run-fuzz-and-soak] Receipt recorded: commit={doc['commit_sha'][:12]} gate=lua_ffi_fuzz_soak status=PASS")
PY
    fi
fi
