#!/usr/bin/env bash
# Zero-mock LuaJIT FFI/IPC/FSM Fuzz & 512MB Low-RAM Chaos Soak runner.
# Starts synthetic_ma_server.py --chaos on an ephemeral loopback port, runs
# scripts/fuzz/run_lua_fuzz_suite.lua inside real KOReader runtime (cwd == $KOREADER_ROOT),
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

ONLY_FUZZ=0
ONLY_SOAK=0
EXPLICIT_TARGETS=""
FUZZ_SECONDS=5
SOAK_SECONDS=10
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
  --only-fuzz             Run only the 5 fuzz targets (exclude soak_lowram_chaos)
  --only-soak             Run only soak_lowram_chaos
  --targets <csv>         Comma-separated subset of targets:
                            fuzz_ffi_ipc,fuzz_image_magic,fuzz_redaction_auth,
                            fuzz_render_slot_fsm,fuzz_outbox_storage,soak_lowram_chaos
  --fuzz-seconds <n>      Total wall-clock seconds for fuzz targets (default: 5)
  --soak-seconds <n>      Wall-clock seconds for soak_lowram_chaos (default: 10)
  --harness-selftest      Stage-A harness self-test mode (never loads business modules
                          and never records gate receipts)
  --inject-fail           Fault injection mode (must fail and exit non-zero)
  --report-json <path>    Write structured JSON report to <path>
  --receipts-dir <dir>    Override gate receipts directory for --record-receipt
  --record-receipt        Issue Schema v2 HMAC lua_ffi_fuzz_soak=PASS receipt on pass
                          (ignored/disallowed under --harness-selftest)
  -h, --help              Show this help message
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

run_in_koreader_runtime

if [[ "$RECORD_RECEIPT" -eq 1 ]]; then
    if [[ "$HARNESS_SELFTEST" -eq 1 || "$INJECT_FAIL" -eq 1 ]]; then
        echo "[run-fuzz-and-soak] Skipping gate receipt issuance under --harness-selftest/--inject-fail." >&2
    else
        echo "[run-fuzz-and-soak] Issuing Schema v2 HMAC receipt for lua_ffi_fuzz_soak..."
        python3 - "$REPO_ROOT" "$RECEIPTS_DIR" "$TARGETS" "$FUZZ_SECONDS" "$SOAK_SECONDS" "$REPORT_JSON" <<'PY'
import json
import sys
from pathlib import Path

repo = Path(sys.argv[1]).resolve()
receipts_dir = sys.argv[2].strip() or None
targets = [t.strip() for t in sys.argv[3].split(",") if t.strip()]
fuzz_seconds = int(sys.argv[4])
soak_seconds = int(sys.argv[5])
report_path = Path(sys.argv[6])

sys.path.insert(0, str(repo / "scripts"))
from lib import gate_attestation as ga

details = {
    "targets": targets,
    "fuzz_seconds": fuzz_seconds,
    "soak_seconds": soak_seconds,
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
