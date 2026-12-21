#!/usr/bin/env bash
# Build and self-test the Kobo mxcfb virtual framebuffer LD_PRELOAD shim.
# Supports native host, 32-bit ARMv7 hard-float (arm-linux-gnueabihf), and ASan+UBSan verification.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd -P)"
SRC_FILE="$SCRIPT_DIR/kobo_mxcfb_shim.c"

TARGET="host"
OUT_PATH=""
RUN_ASAN=0

usage() {
    cat <<'EOF'
Usage: build-shim.sh [options]

Options:
  --target <host|arm-linux-gnueabihf>
                        Target architecture (default: host)
  --out <path>          Output shared library (.so) path
  --asan                Compile and run ASan + UBSan self-test and LD_PRELOAD verification
  -h, --help            Show this help message

Environment overrides:
  CC                    Host C compiler (default: auto-detect gcc or clang)
  ARM_CC                ARM cross compiler for --target arm-linux-gnueabihf
  ARM_SYSROOT           Sysroot path when cross-compiling with clang
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --target)
            [[ $# -ge 2 ]] || { echo "ERROR: --target requires an argument" >&2; exit 2; }
            TARGET="$2"
            shift 2
            ;;
        --out)
            [[ $# -ge 2 ]] || { echo "ERROR: --out requires an argument" >&2; exit 2; }
            OUT_PATH="$2"
            shift 2
            ;;
        --asan)
            RUN_ASAN=1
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

if [[ ! -f "$SRC_FILE" ]]; then
    echo "ERROR: shim source not found: $SRC_FILE" >&2
    exit 1
fi

pick_host_cc() {
    if [[ -n "${CC:-}" ]] && command -v "$CC" >/dev/null 2>&1; then
        printf '%s\n' "$CC"
        return 0
    fi
    if command -v gcc >/dev/null 2>&1; then
        printf '%s\n' "gcc"
        return 0
    fi
    if command -v clang >/dev/null 2>&1; then
        printf '%s\n' "clang"
        return 0
    fi
    echo "ERROR: neither gcc nor clang found in PATH" >&2
    return 1
}

pick_asan_cc() {
    if command -v clang >/dev/null 2>&1; then
        printf '%s\n' "clang"
        return 0
    fi
    if command -v gcc >/dev/null 2>&1; then
        printf '%s\n' "gcc"
        return 0
    fi
    echo "ERROR: neither clang nor gcc found in PATH for --asan" >&2
    return 1
}

verify_arm_elf() {
    local bin_path="$1"
    if command -v file >/dev/null 2>&1; then
        local finfo
        finfo="$(file -b "$bin_path")"
        echo "ELF info: $finfo"
    fi
    python3 - "$bin_path" <<'PY'
import struct
import sys

path = sys.argv[1]
with open(path, "rb") as fh:
    hdr = fh.read(52)
if len(hdr) < 52 or hdr[:4] != b"\x7fELF":
    raise SystemExit(f"ERROR: {path} is not a valid ELF binary")
ei_class = hdr[4]
ei_data = hdr[5]
if ei_class != 1 or ei_data != 1:
    raise SystemExit(f"ERROR: expected 32-bit little-endian ELF, got class={ei_class} data={ei_data}")
e_type, e_machine, _e_version, _e_entry, _e_phoff, _e_shoff, e_flags = struct.unpack("<HHIIIII", hdr[16:40])
if e_type != 3:
    raise SystemExit(f"ERROR: expected ELF shared object (ET_DYN=3), got e_type={e_type}")
if e_machine != 40:
    raise SystemExit(f"ERROR: expected ARM (EM_ARM=40), got e_machine={e_machine}")
eabi_ver = (e_flags >> 24) & 0xFF
if eabi_ver != 5:
    raise SystemExit(f"ERROR: expected ARM EABI5, got EABI version {eabi_ver} (flags=0x{e_flags:08x})")
if (e_flags & 0x00000200) != 0:
    raise SystemExit(f"ERROR: built soft-float ARM ELF instead of hard-float (flags=0x{e_flags:08x})")
print(f"Verified 32-bit ARM EABI5 shared object: {path} (e_flags=0x{e_flags:08x})")
PY
}

build_host() {
    local out="$1"
    local cc
    cc="$(pick_host_cc)"
    mkdir -p "$(dirname "$out")"
    echo "Building host shim ($cc) -> $out"
    "$cc" -std=gnu99 -shared -fPIC -O2 -Wall -Wextra -Werror \
        -o "$out" "$SRC_FILE" -pthread -ldl
    if command -v file >/dev/null 2>&1; then
        echo "Built: $(file -b "$out")"
    fi
}

build_arm_hf() {
    local out="$1"
    mkdir -p "$(dirname "$out")"
    local -a cmd=()
    if [[ -n "${ARM_CC:-}" ]] && command -v "$ARM_CC" >/dev/null 2>&1; then
        cmd=("$ARM_CC" -std=gnu99 -shared -fPIC -O2 -Wall -Wextra -Werror)
    elif command -v arm-linux-gnueabihf-gcc >/dev/null 2>&1; then
        cmd=(arm-linux-gnueabihf-gcc -std=gnu99 -shared -fPIC -O2 -Wall -Wextra -Werror -march=armv7-a -mfloat-abi=hard)
    elif command -v clang >/dev/null 2>&1; then
        local sysroot="${ARM_SYSROOT:-}"
        if [[ -z "$sysroot" ]]; then
            for cand in /usr/arm-linux-gnueabihf /opt/arm-linux-gnueabihf/sysroot; do
                if [[ -d "$cand" ]]; then
                    sysroot="$cand"
                    break
                fi
            done
        fi
        if [[ -z "$sysroot" ]]; then
            echo "ERROR: arm-linux-gnueabihf-gcc not found and no ARM sysroot available for clang." >&2
            echo "Hint: install gcc-arm-linux-gnueabihf or set ARM_CC / ARM_SYSROOT." >&2
            exit 1
        fi
        cmd=(clang -std=gnu99 --target=arm-linux-gnueabihf "--sysroot=$sysroot"
             -shared -fPIC -O2 -Wall -Wextra -Werror -march=armv7-a -mfloat-abi=hard)
    else
        echo "ERROR: no ARMv7 hard-float cross-compiler found (tried ARM_CC, arm-linux-gnueabihf-gcc, clang)." >&2
        exit 1
    fi

    echo "Building ARMv7 hard-float shim (${cmd[0]}) -> $out"
    "${cmd[@]}" -o "$out" "$SRC_FILE" -pthread -ldl
    verify_arm_elf "$out"
}

run_asan_suite() {
    local cc
    cc="$(pick_asan_cc)"
    local workdir
    workdir="$(mktemp -d /tmp/kobo_shim_asan.XXXXXX)"
    trap 'rm -rf "$workdir"' RETURN

    local asan_flags=(-std=gnu99 -fsanitize=address,undefined -fno-omit-frame-pointer -g -O1 -Wall -Wextra -Werror)

    echo "[1/3] Checking ASan+UBSan shared-object compile ($cc)..."
    "$cc" -shared -fPIC "${asan_flags[@]}" \
        -o "$workdir/libkobo_mxcfb_shim_asan.so" "$SRC_FILE" -pthread -ldl

    echo "[2/3] Building and running built-in ASan+UBSan self-test ($cc)..."
    "$cc" -DKOBO_SHIM_SELFTEST_MAIN "${asan_flags[@]}" \
        -o "$workdir/kobo_shim_selftest" "$SRC_FILE" -pthread -ldl

    if ! (
        ulimit -c 0 2>/dev/null || true
        ASAN_OPTIONS="detect_leaks=1:abort_on_error=0:halt_on_error=1:exitcode=1" \
        UBSAN_OPTIONS="print_stacktrace=1:halt_on_error=1" \
            "$workdir/kobo_shim_selftest"
    ) >"$workdir/selftest.out" 2>"$workdir/selftest.err"; then
        if grep -q "LeakSanitizer does not work under ptrace" "$workdir/selftest.err"; then
            echo "Note: ptrace restricted in current environment; re-running ASan+UBSan with detect_leaks=0"
            ASAN_OPTIONS="detect_leaks=0:abort_on_error=0:halt_on_error=1:exitcode=1" \
            UBSAN_OPTIONS="print_stacktrace=1:halt_on_error=1" \
                "$workdir/kobo_shim_selftest"
        else
            cat "$workdir/selftest.out"
            cat "$workdir/selftest.err" >&2
            return 1
        fi
    else
        cat "$workdir/selftest.out"
    fi

    echo "[3/3] Running real LD_PRELOAD interposition + Python PNG/JSONL verification..."
    local host_cc
    host_cc="$(pick_host_cc)"
    "$host_cc" -std=gnu99 -shared -fPIC -O2 -Wall -Wextra -Werror \
        -o "$workdir/libkobo_mxcfb_shim.so" "$SRC_FILE" -pthread -ldl

    cat >"$workdir/preload_driver.c" <<'EOF'
#define _GNU_SOURCE
#include <fcntl.h>
#include <linux/fb.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <unistd.h>

struct mxcfb_upd {
    uint32_t top, left, width, height;
    uint32_t waveform_mode, update_mode, update_marker;
    int32_t  temp;
    uint32_t flags;
    uint32_t pad[8];
};

int main(void) {
    const char *bpp_env = getenv("KOBO_SHIM_BPP");
    int use64 = (bpp_env && strcmp(bpp_env, "16") == 0);
    int fd = use64 ? open64("/dev/fb0", O_RDWR) : open("/dev/fb0", O_RDWR);
    if (fd < 0) { perror("open /dev/fb0"); return 1; }
    struct fb_var_screeninfo var;
    struct fb_fix_screeninfo fix;
    if (ioctl(fd, FBIOGET_VSCREENINFO, &var) != 0 ||
        ioctl(fd, FBIOGET_FSCREENINFO, &fix) != 0) {
        perror("ioctl screeninfo");
        close(fd);
        return 1;
    }
    uint8_t *fb = (uint8_t *)(use64
        ? mmap64(NULL, fix.smem_len, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0)
        : mmap(NULL, fix.smem_len, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0));
    if (fb == MAP_FAILED) { perror("mmap"); close(fd); return 1; }

    if (var.bits_per_pixel == 32) {
        const uint8_t px[5][4] = {
            {0x00, 0x00, 0xFF, 0xFF}, /* R */
            {0x00, 0xFF, 0x00, 0xFF}, /* G */
            {0xFF, 0x00, 0x00, 0xFF}, /* B */
            {0x00, 0x00, 0x00, 0xFF}, /* Black */
            {0xFF, 0xFF, 0xFF, 0xFF}, /* White */
        };
        memcpy(fb, px, sizeof(px));
    } else {
        const uint16_t px[5] = {0xF800U, 0x07E0U, 0x001FU, 0x0000U, 0xFFFFU};
        for (int i = 0; i < 5; i++) {
            fb[i * 2 + 0] = (uint8_t)(px[i] & 0xFFU);
            fb[i * 2 + 1] = (uint8_t)((px[i] >> 8) & 0xFFU);
        }
    }

    struct mxcfb_upd upd;
    memset(&upd, 0, sizeof(upd));
    upd.width = var.xres;
    upd.height = var.yres;
    upd.waveform_mode = 2;
    upd.update_mode = 1;
    upd.update_marker = 7;
    if (ioctl(fd, 0x4044462eUL, &upd) != 0) { perror("MXCFB_SEND_UPDATE"); return 1; }
    if (ioctl(fd, 0x4004462fUL, &upd.update_marker) != 0) { perror("MXCFB_WAIT"); return 1; }

    int ntx = open("/dev/ntx_io", O_RDWR);
    if (ntx < 0 || ioctl(ntx, 0x40044e01UL, (void *)0) != 0) { return 1; }
    close(ntx);

    munmap(fb, fix.smem_len);
    close(fd);
    return 0;
}
EOF
    "$host_cc" -std=gnu99 -O2 -Wall -Wextra -Werror -o "$workdir/preload_driver" "$workdir/preload_driver.c"

    for bpp in 32 16; do
        KOBO_SHIM_WIDTH=64 \
        KOBO_SHIM_HEIGHT=48 \
        KOBO_SHIM_BPP="$bpp" \
        KOBO_SHIM_FB_FILE="$workdir/fb_${bpp}.raw" \
        KOBO_SHIM_PNG_PATH="$workdir/out_${bpp}.png" \
        KOBO_SHIM_LOG_JSON="$workdir/log_${bpp}.jsonl" \
        LD_PRELOAD="$workdir/libkobo_mxcfb_shim.so" \
            "$workdir/preload_driver"
    done

    python3 - "$workdir" <<'PY'
import json
import os
import struct
import sys
import zlib

workdir = sys.argv[1]
expected = [(255, 0, 0), (0, 255, 0), (0, 0, 255), (0, 0, 0), (255, 255, 255)]

for bpp in (32, 16):
    png_path = os.path.join(workdir, f"out_{bpp}.png")
    with open(png_path, "rb") as fh:
        data = fh.read()
    assert data[:8] == b"\x89PNG\r\n\x1a\n", f"bad PNG magic for {bpp}bpp"
    pos = 8
    idat = bytearray()
    ihdr = None
    while pos < len(data):
        clen = struct.unpack(">I", data[pos:pos + 4])[0]
        ctype = data[pos + 4:pos + 8]
        cdata = data[pos + 8:pos + 8 + clen]
        crc = struct.unpack(">I", data[pos + 8 + clen:pos + 12 + clen])[0]
        assert (zlib.crc32(ctype + cdata) & 0xFFFFFFFF) == crc, f"CRC fail on {ctype}"
        if ctype == b"IHDR":
            ihdr = struct.unpack(">IIBBBBB", cdata)
        elif ctype == b"IDAT":
            idat.extend(cdata)
        elif ctype == b"IEND":
            break
        pos += 12 + clen
    assert ihdr == (64, 48, 8, 2, 0, 0, 0), f"IHDR mismatch: {ihdr}"
    raw = zlib.decompress(bytes(idat))
    assert len(raw) == 48 * (1 + 64 * 3), f"raw size mismatch: {len(raw)}"
    assert raw[0] == 0
    for idx, exp_rgb in enumerate(expected):
        got = tuple(raw[1 + idx * 3:1 + (idx + 1) * 3])
        assert got == exp_rgb, f"{bpp}bpp pixel {idx} mismatch: got {got} expected {exp_rgb}"

    log_path = os.path.join(workdir, f"log_{bpp}.jsonl")
    with open(log_path, "r", encoding="utf-8") as fh:
        events = [json.loads(line) for line in fh if line.strip()]
    assert len(events) == 2, f"expected 2 events for {bpp}bpp, got {len(events)}"
    assert events[0]["event"] == "send_update" and events[0]["png_exported"] is True
    assert events[0]["fb"]["bpp"] == bpp
    assert events[1]["event"] == "wait_complete" and events[1]["update_marker"] == 7

print("LD_PRELOAD PNG (zlib) + JSONL verification: OK (32bpp BGRA & 16bpp RGB565)")
PY
}

if [[ "$RUN_ASAN" -eq 1 ]]; then
    run_asan_suite
    if [[ -n "$OUT_PATH" ]]; then
        case "$TARGET" in
            host) build_host "$OUT_PATH" ;;
            arm-linux-gnueabihf) build_arm_hf "$OUT_PATH" ;;
            *) echo "ERROR: unsupported --target '$TARGET'" >&2; exit 2 ;;
        esac
    fi
    exit 0
fi

if [[ -z "$OUT_PATH" ]]; then
    OUT_PATH="$REPO_ROOT/build/kobo-shim/libkobo_mxcfb_shim_${TARGET}.so"
fi

case "$TARGET" in
    host)
        build_host "$OUT_PATH"
        ;;
    arm-linux-gnueabihf)
        build_arm_hf "$OUT_PATH"
        ;;
    *)
        echo "ERROR: unsupported --target '$TARGET' (expected 'host' or 'arm-linux-gnueabihf')" >&2
        exit 2
        ;;
esac
