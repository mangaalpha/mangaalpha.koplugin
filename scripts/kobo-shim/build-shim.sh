#!/usr/bin/env bash
# Build and self-test the Kobo mxcfb virtual framebuffer LD_PRELOAD shim.
# Supports native host, 32-bit ARMv7 hard-float (arm-linux-gnueabihf),
# 32-bit ARM soft-float (arm-linux-gnueabi), and ASan+UBSan verification.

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
  --target <host|arm-linux-gnueabihf|arm-linux-gnueabi>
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
    local expected_abi="${2:-hard}"
    if command -v file >/dev/null 2>&1; then
        local finfo
        finfo="$(file -b "$bin_path")"
        echo "ELF info: $finfo"
    fi
    python3 - "$bin_path" "$expected_abi" <<'PY'
import struct
import sys

path = sys.argv[1]
expected_abi = sys.argv[2]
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
if expected_abi == "soft":
    if (e_flags & 0x00000400) != 0:
        raise SystemExit(f"ERROR: built hard-float ARM ELF instead of soft-float (flags=0x{e_flags:08x})")
    if (e_flags & 0x00000200) == 0:
        raise SystemExit(f"ERROR: missing EF_ARM_ABI_FLOAT_SOFT (0x200) in soft-float ELF (flags=0x{e_flags:08x})")
else:
    if (e_flags & 0x00000200) != 0:
        raise SystemExit(f"ERROR: built soft-float ARM ELF instead of hard-float (flags=0x{e_flags:08x})")
print(f"Verified 32-bit ARM EABI5 ({expected_abi}-float) shared object: {path} (e_flags=0x{e_flags:08x})")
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
            for cand in \
                "$HOME/.local/share/kobo-armv7-env/sysroot" \
                /usr/arm-linux-gnueabihf \
                /opt/arm-linux-gnueabihf/sysroot; do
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
        if [[ -d "$sysroot/usr/include/arm-linux-gnueabihf" ]]; then
            cmd+=(-isystem "$sysroot/usr/include/arm-linux-gnueabihf")
        fi
    else
        echo "ERROR: no ARMv7 hard-float cross-compiler found (tried ARM_CC, arm-linux-gnueabihf-gcc, clang)." >&2
        exit 1
    fi

    echo "Building ARMv7 hard-float shim (${cmd[0]}) -> $out"
    "${cmd[@]}" -o "$out" "$SRC_FILE" -pthread -ldl
    verify_arm_elf "$out" "hard"
}

build_arm_softfp() {
    local out="$1"
    mkdir -p "$(dirname "$out")"
    local -a cmd=()
    if [[ -n "${ARM_CC:-}" ]] && command -v "$ARM_CC" >/dev/null 2>&1; then
        cmd=("$ARM_CC" -std=gnu99 -shared -fPIC -O2 -Wall -Wextra -Werror)
    elif command -v arm-linux-gnueabi-gcc >/dev/null 2>&1; then
        cmd=(arm-linux-gnueabi-gcc -std=gnu99 -shared -fPIC -O2 -Wall -Wextra -Werror -march=armv7-a -mfloat-abi=softfp)
    elif command -v clang >/dev/null 2>&1; then
        local sysroot="${ARM_SYSROOT:-}"
        if [[ -z "$sysroot" ]]; then
            for cand in \
                "$HOME/.local/share/kobo-armv7-env/sysroot-armel" \
                /usr/arm-linux-gnueabi \
                /opt/arm-linux-gnueabi/sysroot; do
                if [[ -d "$cand" ]]; then
                    sysroot="$cand"
                    break
                fi
            done
        fi
        if [[ -z "$sysroot" ]]; then
            echo "ERROR: arm-linux-gnueabi-gcc not found and no ARM softfp sysroot available for clang." >&2
            echo "Hint: install gcc-arm-linux-gnueabi or set ARM_CC / ARM_SYSROOT." >&2
            exit 1
        fi
        cmd=(clang -std=gnu99 --target=arm-linux-gnueabi "--sysroot=$sysroot"
             -shared -fPIC -O2 -Wall -Wextra -Werror -march=armv7-a -mfloat-abi=softfp)
        if [[ -d "$sysroot/usr/include/arm-linux-gnueabi" ]]; then
            cmd+=(-isystem "$sysroot/usr/include/arm-linux-gnueabi")
        fi
    else
        echo "ERROR: no ARMv7 soft-float cross-compiler found (tried ARM_CC, arm-linux-gnueabi-gcc, clang)." >&2
        exit 1
    fi

    echo "Building ARMv7 soft-float shim (${cmd[0]}) -> $out"
    "${cmd[@]}" -o "$out" "$SRC_FILE" -pthread -ldl
    verify_arm_elf "$out" "soft"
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
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/fb.h>
#include <linux/ioctl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

struct mxcfb_upd {
    uint32_t top, left, width, height;
    uint32_t waveform_mode, update_mode, update_marker;
    int32_t  temp;
    uint32_t flags;
    uint32_t pad[8];
};

struct hwtcon_upd {
    uint32_t top, left, width, height;
    uint32_t waveform_mode, update_mode, update_marker;
    uint32_t flags;
    int32_t  dither_mode;
};

struct sunxi_area {
    uint32_t x_top, y_top, x_bottom, y_bottom;
};

struct sunxi_upd2 {
    struct sunxi_area *area;
    unsigned long layer_num;
    unsigned long update_mode;
    void *lyr_cfg2;
    uint32_t *frame_id;
    uint32_t *rotate;
    unsigned long cfa_use;
};

int main(void) {
    const char *mode = getenv("TEST_CASE");
    if (!mode) mode = "mxcfb";

    if (strcmp(mode, "base_us_fatal") == 0) {
        (void)open("/mnt/base-us/forbidden.txt", O_RDONLY);
        return 0; /* Should never be reached when KO_SHIM_FORBID_BASE_US_FATAL=1 */
    }
    if (strcmp(mode, "base_us_fatal_remove") == 0) {
        (void)remove("/mnt/base-us/x");
        return 0;
    }
    if (strcmp(mode, "base_us_fatal_rename") == 0) {
        (void)rename("/mnt/base-us/a", "/mnt/base-us/b");
        return 0;
    }
    if (strcmp(mode, "base_us_fatal_rmdir") == 0) {
        (void)rmdir("/mnt/base-us/d");
        return 0;
    }

    if (strcmp(mode, "virtual_sandbox") == 0) {
        FILE *fp = fopen("/proc/usid", "r");
        if (!fp) { perror("fopen /proc/usid"); return 1; }
        char buf[64] = {0};
        if (!fgets(buf, sizeof(buf), fp)) { fclose(fp); return 1; }
        fclose(fp);
        if (strncmp(buf, "G0027J", 6) != 0) {
            fprintf(stderr, "unexpected usid: %s\n", buf);
            return 1;
        }
        struct stat st;
        if (stat("/proc/usid", &st) != 0 || access("/proc/usid", R_OK) != 0) {
            perror("stat/access /proc/usid");
            return 1;
        }
        int sfd = open("/mnt/us/probe.txt", O_WRONLY | O_CREAT | O_TRUNC, 0644);
        if (sfd < 0 || write(sfd, "ok", 2) != 2) { perror("sandbox /mnt/us"); return 1; }
        close(sfd);
        if (remove("/mnt/us/probe.txt") != 0) {
            perror("sandbox remove /mnt/us/probe.txt");
            return 1;
        }
        int afd = open("/mnt/us/a.tmp", O_WRONLY | O_CREAT | O_TRUNC, 0644);
        if (afd < 0 || write(afd, "atomic-ok", 9) != 9) { perror("sandbox /mnt/us/a.tmp"); return 1; }
        close(afd);
        if (rename("/mnt/us/a.tmp", "/mnt/us/a.lua") != 0) {
            perror("sandbox rename /mnt/us/a.tmp -> a.lua");
            return 1;
        }
        if (mkdir("/mnt/us/sub_rm", 0755) != 0 || rmdir("/mnt/us/sub_rm") != 0) {
            perror("sandbox mkdir/rmdir /mnt/us/sub_rm");
            return 1;
        }
        if (open("/mnt/base-us/trap.txt", O_RDONLY) != -1 || errno != EACCES) {
            fprintf(stderr, "base-us open not blocked\n");
            return 1;
        }
        if (opendir("/mnt/base-us") != NULL || errno != EACCES) {
            fprintf(stderr, "base-us opendir not blocked\n");
            return 1;
        }
        if (remove("/mnt/base-us/x") != -1 || errno != EACCES) {
            fprintf(stderr, "base-us remove not blocked\n");
            return 1;
        }
        if (rename("/mnt/base-us/a", "/mnt/base-us/b") != -1 || errno != EACCES) {
            fprintf(stderr, "base-us rename not blocked\n");
            return 1;
        }
        if (rmdir("/mnt/base-us/d") != -1 || errno != EACCES) {
            fprintf(stderr, "base-us rmdir not blocked\n");
            return 1;
        }
        return 0;
    }

    const char *bpp_env = getenv("KO_SHIM_BPP");
    if (!bpp_env) bpp_env = getenv("KOBO_SHIM_BPP");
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
    } else if (var.bits_per_pixel == 16) {
        const uint16_t px[5] = {0xF800U, 0x07E0U, 0x001FU, 0x0000U, 0xFFFFU};
        for (int i = 0; i < 5; i++) {
            fb[i * 2 + 0] = (uint8_t)(px[i] & 0xFFU);
            fb[i * 2 + 1] = (uint8_t)((px[i] >> 8) & 0xFFU);
        }
    } else if (var.bits_per_pixel == 8) {
        if (var.grayscale != 1) {
            fprintf(stderr, "8bpp grayscale != 1\n");
            return 1;
        }
        const uint8_t px[5] = {0, 64, 128, 200, 255};
        memcpy(fb, px, sizeof(px));
    }

    if (strcmp(mode, "hwtcon") == 0) {
        int cfd = open("/proc/hwtcon/cmd", O_WRONLY | O_CLOEXEC);
        if (cfd < 0 || write(cfd, "fiti_power 1", 12) != 12) { perror("/proc/hwtcon/cmd"); return 1; }
        close(cfd);

        /* Regression: fopen("/proc/hwtcon/cmd") -> fputs -> fclose MUST NOT leak fd tracking to next real file */
        FILE *hfp = fopen("/proc/hwtcon/cmd", "w");
        if (!hfp) { perror("fopen /proc/hwtcon/cmd"); return 1; }
        if (fputs("fiti_power 1\n", hfp) == EOF) { perror("fputs /proc/hwtcon/cmd"); fclose(hfp); return 1; }
        if (fclose(hfp) != 0) { perror("fclose /proc/hwtcon/cmd"); return 1; }
        const char *reg_out = getenv("TEST_REAL_OUT_FILE");
        if (!reg_out) { fprintf(stderr, "missing TEST_REAL_OUT_FILE\n"); return 1; }
        int rfd = open(reg_out, O_WRONLY | O_CREAT | O_TRUNC, 0644);
        if (rfd < 0 || write(rfd, "REAL_FILE_BYTES_OK", 18) != 18) {
            perror("write regular file after hwtcon fclose");
            if (rfd >= 0) close(rfd);
            return 1;
        }
        close(rfd);

        struct hwtcon_upd upd = {0, 0, var.xres, var.yres, 10, 1, 9, 1, 0x102};
        uint32_t sub = 9;
        struct { uint32_t m; uint32_t c; } w = {9, 1};
        if (ioctl(fd, 0x4024462eUL, &upd) != 0 ||
            ioctl(fd, 0x40044637UL, &sub) != 0 ||
            ioctl(fd, 0xc008462fUL, &w) != 0 || w.c != 0) {
            perror("hwtcon ioctl");
            return 1;
        }
    } else if (strcmp(mode, "sunxi") == 0) {
        /* Regression: 64-bit host handling 32-bit ION_IOC_ALLOC ioctl (size=20 -> 0xc0144900) */
        int ifd = open("/dev/ion", O_RDONLY | O_CLOEXEC);
        if (ifd < 0) { perror("open /dev/ion"); return 1; }
        struct {
            size_t len;
            size_t align;
            uint32_t heap_id_mask;
            uint32_t flags;
            int32_t handle;
        } ion_a = { (size_t)var.xres * var.yres, 4096U, 1U, 0U, 0 };
        if (ioctl(ifd, 0xc0144900UL, &ion_a) != 0 || ion_a.handle != 1) {
            fprintf(stderr, "ION_IOC_ALLOC 32-bit ioctl handle writeback failed (handle=%d)\n", ion_a.handle);
            close(ifd);
            return 1;
        }
        close(ifd);

        int dfd = open("/dev/disp", O_RDONLY | O_CLOEXEC);
        if (dfd < 0) { perror("open /dev/disp"); return 1; }
        if (ioctl(dfd, 0x07UL, NULL) != (int)var.xres ||
            ioctl(dfd, 0x08UL, NULL) != (int)var.yres) {
            fprintf(stderr, "sunxi screen dims mismatch\n");
            return 1;
        }
        struct sunxi_area ai = {0, 0, var.xres - 1, var.yres - 1};
        uint32_t fid = 0;
        struct sunxi_upd2 su = {&ai, 1, 4, NULL, &fid, NULL, 0};
        if (ioctl(dfd, 0x402UL, &su) != 0 ||
            ioctl(dfd, 0x409UL, &su) != 0 ||
            ioctl(dfd, 0x405UL, &fid) != 0) {
            perror("sunxi ioctl");
            return 1;
        }
        close(dfd);
    } else {
        struct mxcfb_upd upd;
        memset(&upd, 0, sizeof(upd));
        upd.width = var.xres;
        upd.height = var.yres;
        upd.waveform_mode = 2;
        upd.update_mode = 1;
        upd.update_marker = 7;
        if (ioctl(fd, 0x4044462eUL, &upd) != 0) { perror("MXCFB_SEND_UPDATE"); return 1; }
        if (ioctl(fd, 0x4004462fUL, &upd.update_marker) != 0) { perror("MXCFB_WAIT"); return 1; }
    }

    int ntx = open("/dev/ntx_io", O_RDWR);
    if (ntx < 0 || ioctl(ntx, 0x40044e01UL, (void *)0) != 0) { return 1; }
    close(ntx);

    munmap(fb, fix.smem_len);
    close(fd);
    return 0;
}
EOF
    "$host_cc" -std=gnu99 -O2 -Wall -Wextra -Werror -o "$workdir/preload_driver" "$workdir/preload_driver.c"

    for bpp in 32 16 8; do
        TEST_CASE=mxcfb \
        KO_SHIM_WIDTH=64 \
        KO_SHIM_HEIGHT=48 \
        KO_SHIM_BPP="$bpp" \
        KO_SHIM_FB_FILE="$workdir/fb_${bpp}.raw" \
        KO_SHIM_PNG_PATH="$workdir/out_${bpp}.png" \
        KO_SHIM_LOG_JSON="$workdir/log_${bpp}.jsonl" \
        LD_PRELOAD="$workdir/libkobo_mxcfb_shim.so" \
            "$workdir/preload_driver"
    done

    TEST_CASE=hwtcon \
    TEST_REAL_OUT_FILE="$workdir/after_hwtcon_fclose.txt" \
    KO_SHIM_DEVICE_FLAVOR=kobo_monza \
    KO_SHIM_WIDTH=64 \
    KO_SHIM_HEIGHT=48 \
    KO_SHIM_BPP=32 \
    KO_SHIM_FB_FILE="$workdir/fb_hwtcon.raw" \
    KO_SHIM_PNG_PATH="$workdir/out_hwtcon.png" \
    KO_SHIM_LOG_JSON="$workdir/log_hwtcon.jsonl" \
    LD_PRELOAD="$workdir/libkobo_mxcfb_shim.so" \
        "$workdir/preload_driver"

    TEST_CASE=sunxi \
    KO_SHIM_DEVICE_FLAVOR=kobo_cadmus \
    KO_SHIM_WIDTH=64 \
    KO_SHIM_HEIGHT=48 \
    KO_SHIM_BPP=8 \
    KO_SHIM_FB_FILE="$workdir/fb_sunxi.raw" \
    KO_SHIM_PNG_PATH="$workdir/out_sunxi.png" \
    KO_SHIM_LOG_JSON="$workdir/log_sunxi.jsonl" \
    LD_PRELOAD="$workdir/libkobo_mxcfb_shim.so" \
        "$workdir/preload_driver"

    mkdir -p "$workdir/sb_mnt_us"
    TEST_CASE=virtual_sandbox \
    KO_SHIM_FLAVOR=kindle_scribe \
    KO_SANDBOX_US_DIR="$workdir/sb_mnt_us" \
    KO_SHIM_VIOLATION_LOG="$workdir/violations.jsonl" \
    KO_SHIM_LOG_JSON="$workdir/log_virtual.jsonl" \
    LD_PRELOAD="$workdir/libkobo_mxcfb_shim.so" \
        "$workdir/preload_driver"

    for fatal_case in base_us_fatal base_us_fatal_remove base_us_fatal_rename base_us_fatal_rmdir; do
        set +e
        TEST_CASE="$fatal_case" \
        KO_SHIM_FORBID_BASE_US_FATAL=1 \
        KO_SHIM_VIOLATION_LOG="$workdir/violations_fatal.jsonl" \
        LD_PRELOAD="$workdir/libkobo_mxcfb_shim.so" \
            "$workdir/preload_driver" 2>/dev/null
        fatal_rc=$?
        set -e
        if [[ "$fatal_rc" -ne 86 ]]; then
            echo "ERROR: expected exit code 86 for $fatal_case under KO_SHIM_FORBID_BASE_US_FATAL=1, got $fatal_rc" >&2
            return 1
        fi
    done

    python3 - "$workdir" <<'PY'
import json
import os
import struct
import sys
import zlib

workdir = sys.argv[1]
expected_color = [(255, 0, 0), (0, 255, 0), (0, 0, 255), (0, 0, 0), (255, 255, 255)]
expected_gray = [(0, 0, 0), (64, 64, 64), (128, 128, 128), (200, 200, 200), (255, 255, 255)]

def verify_png(png_path, expected_pixels):
    with open(png_path, "rb") as fh:
        data = fh.read()
    assert data[:8] == b"\x89PNG\r\n\x1a\n", f"bad PNG magic for {png_path}"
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
    for idx, exp_rgb in enumerate(expected_pixels):
        got = tuple(raw[1 + idx * 3:1 + (idx + 1) * 3])
        assert got == exp_rgb, f"{png_path} pixel {idx} mismatch: got {got} expected {exp_rgb}"

for bpp in (32, 16, 8):
    verify_png(os.path.join(workdir, f"out_{bpp}.png"), expected_gray if bpp == 8 else expected_color)
    log_path = os.path.join(workdir, f"log_{bpp}.jsonl")
    with open(log_path, "r", encoding="utf-8") as fh:
        events = [json.loads(line) for line in fh if line.strip()]
    assert len(events) == 2, f"expected 2 events for {bpp}bpp, got {len(events)}"
    assert events[0]["driver"] == "mxcfb" and events[0]["event"] == "send_update" and events[0]["png_exported"] is True
    assert events[0]["fb"]["bpp"] == bpp
    assert events[1]["driver"] == "mxcfb" and events[1]["event"] == "wait_complete" and events[1]["update_marker"] == 7

verify_png(os.path.join(workdir, "out_hwtcon.png"), expected_color)
with open(os.path.join(workdir, "after_hwtcon_fclose.txt"), "rb") as fh:
    real_out = fh.read()
assert real_out == b"REAL_FILE_BYTES_OK", f"regular file write after hwtcon fclose corrupted: {real_out!r}"
with open(os.path.join(workdir, "log_hwtcon.jsonl"), "r", encoding="utf-8") as fh:
    hw_ev = [json.loads(line) for line in fh if line.strip()]
assert any(e["driver"] == "hwtcon" and e["event"] == "hwtcon_cmd" and e["cmd"] == "fiti_power 1" for e in hw_ev)
assert any(e["driver"] == "hwtcon" and e["event"] == "send_update" and e["png_exported"] is True for e in hw_ev)
assert any(e["driver"] == "hwtcon" and e["event"] == "wait_submission" for e in hw_ev)
assert any(e["driver"] == "hwtcon" and e["event"] == "wait_complete" for e in hw_ev)

verify_png(os.path.join(workdir, "out_sunxi.png"), expected_gray)
with open(os.path.join(workdir, "log_sunxi.jsonl"), "r", encoding="utf-8") as fh:
    sx_ev = [json.loads(line) for line in fh if line.strip()]
assert sum(1 for e in sx_ev if e["driver"] == "sunxi_disp" and e["event"] == "send_update" and e["png_exported"]) == 2
assert any(e["driver"] == "sunxi_disp" and e["event"] == "wait_complete" for e in sx_ev)

assert not os.path.exists(os.path.join(workdir, "sb_mnt_us", "probe.txt")), "sandbox remove(/mnt/us/probe.txt) failed"
assert not os.path.exists(os.path.join(workdir, "sb_mnt_us", "a.tmp")), "sandbox rename source still exists"
with open(os.path.join(workdir, "sb_mnt_us", "a.lua"), "rb") as fh:
    assert fh.read() == b"atomic-ok", "sandbox rename(/mnt/us/a.tmp -> a.lua) content mismatch"
assert not os.path.exists(os.path.join(workdir, "sb_mnt_us", "sub_rm")), "sandbox rmdir(/mnt/us/sub_rm) failed"

with open(os.path.join(workdir, "violations.jsonl"), "r", encoding="utf-8") as fh:
    v_ev = [json.loads(line) for line in fh if line.strip()]
v_ops = [e["op"] for e in v_ev]
assert len(v_ev) == 5 and all(e["event"] == "forbidden_path_access" for e in v_ev), f"unexpected violations: {v_ev}"
assert set(v_ops) == {"open", "opendir", "remove", "rename", "rmdir"}, f"missing op in violations: {v_ops}"

with open(os.path.join(workdir, "violations_fatal.jsonl"), "r", encoding="utf-8") as fh:
    vf_ev = [json.loads(line) for line in fh if line.strip()]
vf_ops = [e["op"] for e in vf_ev]
assert len(vf_ev) == 4 and all(e["event"] == "forbidden_path_access" for e in vf_ev), f"unexpected fatal violations: {vf_ev}"
assert set(vf_ops) == {"open", "remove", "rename", "rmdir"}, f"missing fatal ops: {vf_ops}"

print("LD_PRELOAD PNG + multi-driver JSONL + virtualization + /mnt/base-us trap verification: OK")
PY
}

if [[ "$RUN_ASAN" -eq 1 ]]; then
    run_asan_suite
    if [[ -n "$OUT_PATH" ]]; then
        case "$TARGET" in
            host) build_host "$OUT_PATH" ;;
            arm-linux-gnueabihf) build_arm_hf "$OUT_PATH" ;;
            arm-linux-gnueabi) build_arm_softfp "$OUT_PATH" ;;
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
    arm-linux-gnueabi)
        build_arm_softfp "$OUT_PATH"
        ;;
    *)
        echo "ERROR: unsupported --target '$TARGET' (expected 'host', 'arm-linux-gnueabihf', or 'arm-linux-gnueabi')" >&2
        exit 2
        ;;
esac
