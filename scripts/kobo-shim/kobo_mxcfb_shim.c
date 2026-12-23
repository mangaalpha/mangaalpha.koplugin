/*
 * Multi-driver virtual e-ink framebuffer & device sandbox LD_PRELOAD shim (zero external deps).
 *
 * Supported framebuffer bit depths (KO_SHIM_BPP / KOBO_SHIM_BPP):
 *   - 8bpp  : 8-bit grayscale (0..255), FBIOGET_VSCREENINFO grayscale=1, exported as RGB24 PNG
 *   - 16bpp : RGB565 little-endian, pixel-exact RGB24 PNG export (zero R/B swap)
 *   - 32bpp : BGRA (default Kobo) / RGBA honoring red/green/blue offsets, pixel-exact RGB24 PNG
 *
 * Supported hardware e-ink refresh drivers (logged with `"driver"` in updates.jsonl):
 *   - NXP mxcfb      ("mxcfb")      : /dev/fb0 MXCFB_SEND_UPDATE* / WAIT* / MTK flags & panel info
 *   - Kobo MTK hwtcon("hwtcon")     : /dev/fb0 HWTCON_SEND_UPDATE / WAIT_SUBMISSION / WAIT_COMPLETE
 *                                     + virtual /proc/hwtcon/cmd open/write logging
 *   - Kobo Sunxi disp("sunxi_disp") : /dev/disp DISP_EINK_UPDATE(0x402), DISP_EINK_UPDATE2(0x406/0x409),
 *                                     WAIT_FRAME_SYNC(0x405/0x4014), SET/GET_TEMP(0x403/0x404),
 *                                     OVERLAP_SKIP(0x406), GET_SCN_WIDTH/HEIGHT(0x07/0x08),
 *                                     plus /dev/ion ION_IOC_ALLOC/MAP/FREE for framebuffer_ion
 *
 * Closed device feature virtualization & /mnt/base-us violation trap:
 *   - KO_SHIM_DEVICE_FLAVOR: kobo_daylight, kobo_monza, kobo_cadmus,
 *                            kindle_pw2, kindle_scribe, kindle_colorsoft
 *   - Virtual read-only /proc/usid, /bin/kobo_config.sh, /sys/devices/platform/ntx_hwconfig
 *   - Sandbox path redirection for /mnt/us (KO_SHIM_SANDBOX_MNT_US) & /mnt/onboard (KO_SHIM_SANDBOX_MNT_ONBOARD)
 *   - Strict trap on /mnt/base-us with atomic violation counter, JSONL logging, and optional fatal _exit(86)
 *
 * Safety invariants:
 *   - All ioctl argument reads check NULL and _IOC_SIZE / safe minimum word size before memcpy to prevent OOB.
 *   - write() interposition uses a lock-free atomic active-fd counter so non-hwtcon writes bypass mutex/ASan recursion.
 *   - Virtual read-only files unlink their mkstemp backing immediately so zero temp files leak on exit/crash.
 *
 * License: AGPL-3.0-or-later (matching mangaalpha.koplugin / KOReader).
 */

#define _GNU_SOURCE

#include <dirent.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/fb.h>
#include <linux/ioctl.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

#define KOBO_DEFAULT_FB_DEV  "/dev/fb0"
#define KOBO_DEFAULT_FB_FILE "/tmp/kobo_shim_fb0.raw"
#define KOBO_DEFAULT_WIDTH   1404U
#define KOBO_DEFAULT_HEIGHT  1872U
#define KOBO_DEFAULT_BPP     32U
#define KOBO_MIN_DIM         16U
#define KOBO_MAX_DIM         8192U
#define KOBO_MAX_TRACKED_FDS 128
#define KOBO_MAX_MAPPINGS    16
#define KOBO_DEFLATE_MAX_BLK 65535U

/* Common 36-byte prefix shared by mxcfb_update_data v1/v2/Mark5/6/7/Zelda/Rex/MTK variants */
struct mxcfb_rect_shim {
    uint32_t top;
    uint32_t left;
    uint32_t width;
    uint32_t height;
};

struct mxcfb_update_common {
    struct mxcfb_rect_shim update_region;
    uint32_t waveform_mode;
    uint32_t update_mode;
    uint32_t update_marker;
    int32_t  temp;
    uint32_t flags;
};

/* Exact 36-byte Kobo MTK struct hwtcon_update_data (ffi/mxcfb_kobo_h.lua) */
struct hwtcon_update_data_shim {
    struct mxcfb_rect_shim update_region;
    uint32_t waveform_mode;
    uint32_t update_mode;
    uint32_t update_marker;
    uint32_t flags;
    int32_t  dither_mode;
};

/* Sunxi /dev/disp structures (ffi/sunxi_kobo_h.lua) */
struct sunxi_area_info_shim {
    uint32_t x_top;
    uint32_t y_top;
    uint32_t x_bottom;
    uint32_t y_bottom;
};

struct sunxi_eink_update2_shim {
    struct sunxi_area_info_shim *area;
    unsigned long layer_num;
    unsigned long update_mode;
    void         *lyr_cfg2;
    uint32_t     *frame_id;
    uint32_t     *rotate;
    unsigned long cfa_use;
};

/* Sunxi /dev/ion structures (ffi/ion_kobo_h.lua) */
struct ion_allocation_data_shim {
    size_t   len;
    size_t   align;
    uint32_t heap_id_mask;
    uint32_t flags;
    int32_t  handle;
};

struct ion_fd_data_shim {
    int32_t handle;
    int32_t fd;
};

/* Sunxi /dev/disp ioctl numbers (both generic Allwinner disp2 and Kobo Mk8 sunxi_kobo_h.lua) */
#define SUNXI_DISP_GET_SCN_WIDTH                 0x0007U
#define SUNXI_DISP_GET_SCN_HEIGHT                0x0008U
#define SUNXI_DISP_EINK_UPDATE                   0x0402U
#define SUNXI_DISP_EINK_SET_TEMP                 0x0403U
#define SUNXI_DISP_EINK_GET_TEMP                 0x0404U
#define SUNXI_DISP_EINK_WAIT_FRAME_SYNC          0x0405U
#define SUNXI_DISP_EINK_OVERLAP_SKIP_OR_UPDATE2  0x0406U /* 1030 in Kobo sunxi_kobo_h.lua = DISP_EINK_UPDATE2 */
#define SUNXI_DISP_EINK_UPDATE2_ALT              0x0409U
#define SUNXI_DISP_EINK_WAIT_BEFORE_LCD          0x4012U /* 16402 */
#define SUNXI_DISP_EINK_SET_UPDATE_CONTROL       0x4013U /* 16403 */
#define SUNXI_DISP_EINK_WAIT_FRAME_SYNC_COMPLETE 0x4014U /* 16404 */
#define SUNXI_DISP_EINK_SET_NTX_HANDWRITE        0x4015U /* 16405 */
#define SUNXI_DISP_EINK_SET_WAIT_MODE            0x4016U /* 16406 */

/* Kobo MTK HWTCON ioctl numbers (ffi/mxcfb_kobo_h.lua) */
#define HWTCON_SET_TEMPERATURE_CMD               0x4004462cU
#define HWTCON_SEND_UPDATE_CMD                   0x4024462eU /* size == 36 bytes */
#define HWTCON_WAIT_FOR_UPDATE_SUBMISSION_CMD    0x40044637U
#define HWTCON_WAIT_FOR_UPDATE_COMPLETE_CMD      0xc008462fU

/* Kindle MTK extra ioctl numbers (ffi/mxcfb_kindle_h.lua) */
#define MXCFB_SET_UPDATE_FLAGS_MTK_CMD           0x4004463bU
#define MXCFB_GET_UPDATE_FLAGS_MTK_CMD           0xc004463cU
#define MXCFB_WAIT_FOR_ANY_UPDATE_MTK_CMD        0xc0044637U
#define MXCFB_GET_PANEL_INFO_MTK_CMD             0x80704730U

enum kobo_fd_kind {
    KOBO_FD_NONE       = 0,
    KOBO_FD_FB         = 1,
    KOBO_FD_NTX        = 2,
    KOBO_FD_DISP       = 3,
    KOBO_FD_ION        = 4,
    KOBO_FD_HWTCON_CMD = 5
};

enum kobo_fb_driver {
    KOBO_DRV_MXCFB  = 0,
    KOBO_DRV_HWTCON = 1
};

struct kobo_fd_entry {
    int fd;
    enum kobo_fd_kind kind;
};

struct kobo_map_entry {
    void  *addr;
    size_t len;
    off_t  offset;
    int    fd;
};

struct kobo_fb_state {
    uint32_t width;
    uint32_t height;
    uint32_t xres_virtual;
    uint32_t yres_virtual;
    uint32_t xoffset;
    uint32_t yoffset;
    uint32_t bpp;
    uint32_t red_offset;
    uint32_t green_offset;
    uint32_t blue_offset;
    uint32_t line_length;
    uint32_t smem_len;
    uint32_t rotate;
    int32_t  eink_temp;
    uint32_t mtk_update_flags;
    uint32_t sunxi_frame_id;
    size_t   ion_alloc_len;
    enum kobo_fb_driver active_fb_driver;
    uint64_t event_seq;
    int      initialized;
    struct kobo_fd_entry  fds[KOBO_MAX_TRACKED_FDS];
    struct kobo_map_entry maps[KOBO_MAX_MAPPINGS];
};

static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_once_t  g_syms_once = PTHREAD_ONCE_INIT;
static struct kobo_fb_state g_state;
static uint32_t g_crc32_table[256];
static int g_crc32_ready = 0;

/* Lock-free counters for hot-path write() bypass and atomic /mnt/base-us violation tracking */
static volatile int      g_hwtcon_cmd_fd_count = 0;
static volatile uint64_t g_base_us_violations  = 0;

/* Underlying libc syscall wrappers */
typedef int     (*fn_open_t)(const char *, int, ...);
typedef int     (*fn_close_t)(int);
typedef ssize_t (*fn_write_t)(int, const void *, size_t);
typedef int     (*fn_ioctl_t)(int, unsigned long, ...);
typedef void   *(*fn_mmap_t)(void *, size_t, int, int, int, off_t);
typedef int     (*fn_munmap_t)(void *, size_t);
typedef void   *(*fn_mremap_t)(void *, size_t, size_t, int, ...);
typedef FILE   *(*fn_fopen_t)(const char *, const char *);
typedef int     (*fn_fclose_t)(FILE *);
typedef DIR    *(*fn_opendir_t)(const char *);
typedef int     (*fn_access_t)(const char *, int);
typedef int     (*fn_stat_t)(const char *, struct stat *);
typedef int     (*fn_xstat_t)(int, const char *, struct stat *);
typedef int     (*fn_unlink_t)(const char *);
typedef int     (*fn_remove_t)(const char *);
typedef int     (*fn_rmdir_t)(const char *);
typedef int     (*fn_rename_t)(const char *, const char *);
typedef int     (*fn_mkdir_t)(const char *, mode_t);
#if defined(__GLIBC__)
typedef void   *(*fn_mmap64_t)(void *, size_t, int, int, int, off64_t);
typedef int     (*fn_stat64_t)(const char *, struct stat64 *);
typedef int     (*fn_xstat64_t)(int, const char *, struct stat64 *);
#endif

static fn_open_t    g_real_open    = NULL;
static fn_open_t    g_real_open64  = NULL;
static fn_close_t   g_real_close   = NULL;
static fn_write_t   g_real_write   = NULL;
static fn_ioctl_t   g_real_ioctl   = NULL;
static fn_mmap_t    g_real_mmap    = NULL;
static fn_munmap_t  g_real_munmap  = NULL;
static fn_mremap_t  g_real_mremap  = NULL;
static fn_fopen_t   g_real_fopen   = NULL;
static fn_fopen_t   g_real_fopen64 = NULL;
static fn_fclose_t  g_real_fclose  = NULL;
static fn_opendir_t g_real_opendir = NULL;
static fn_access_t  g_real_access  = NULL;
static fn_stat_t    g_real_stat    = NULL;
static fn_stat_t    g_real_lstat   = NULL;
static fn_xstat_t   g_real_xstat   = NULL;
static fn_xstat_t   g_real_lxstat  = NULL;
static fn_unlink_t  g_real_unlink  = NULL;
static fn_remove_t  g_real_remove  = NULL;
static fn_rmdir_t   g_real_rmdir   = NULL;
static fn_rename_t  g_real_rename  = NULL;
static fn_mkdir_t   g_real_mkdir   = NULL;
#if defined(__GLIBC__)
static fn_mmap64_t   g_real_mmap64   = NULL;
static fn_stat64_t   g_real_stat64   = NULL;
static fn_stat64_t   g_real_lstat64  = NULL;
static fn_xstat64_t  g_real_xstat64  = NULL;
static fn_xstat64_t  g_real_lxstat64 = NULL;
#endif

#if defined(__GLIBC__)
extern int __xstat(int ver, const char *path, struct stat *buf);
extern int __lxstat(int ver, const char *path, struct stat *buf);
extern int __xstat64(int ver, const char *path, struct stat64 *buf);
extern int __lxstat64(int ver, const char *path, struct stat64 *buf);
#endif

static void resolve_real_syms_once(void) {
#ifdef KOBO_SHIM_SELFTEST_MAIN
    g_real_open    = open;
    g_real_close   = close;
    g_real_write   = write;
    g_real_ioctl   = ioctl;
    g_real_mmap    = mmap;
    g_real_munmap  = munmap;
    g_real_mremap  = mremap;
    g_real_fopen   = fopen;
    g_real_fclose  = fclose;
    g_real_opendir = opendir;
    g_real_access  = access;
    g_real_stat    = stat;
    g_real_lstat   = lstat;
    g_real_unlink  = unlink;
    g_real_remove  = remove;
    g_real_rmdir   = rmdir;
    g_real_rename  = rename;
    g_real_mkdir   = mkdir;
#if defined(__GLIBC__)
    g_real_open64   = open64;
    g_real_mmap64   = mmap64;
    g_real_fopen64  = fopen64;
    g_real_xstat    = __xstat;
    g_real_lxstat   = __lxstat;
    g_real_stat64   = stat64;
    g_real_lstat64  = lstat64;
    g_real_xstat64  = __xstat64;
    g_real_lxstat64 = __lxstat64;
#endif
#else
    void *sym;
    sym = dlsym(RTLD_NEXT, "open");
    memcpy(&g_real_open, &sym, sizeof(g_real_open));
    sym = dlsym(RTLD_NEXT, "open64");
    memcpy(&g_real_open64, &sym, sizeof(g_real_open64));
    sym = dlsym(RTLD_NEXT, "close");
    memcpy(&g_real_close, &sym, sizeof(g_real_close));
    sym = dlsym(RTLD_NEXT, "write");
    memcpy(&g_real_write, &sym, sizeof(g_real_write));
    sym = dlsym(RTLD_NEXT, "ioctl");
    memcpy(&g_real_ioctl, &sym, sizeof(g_real_ioctl));
    sym = dlsym(RTLD_NEXT, "mmap");
    memcpy(&g_real_mmap, &sym, sizeof(g_real_mmap));
#if defined(__GLIBC__)
    sym = dlsym(RTLD_NEXT, "mmap64");
    memcpy(&g_real_mmap64, &sym, sizeof(g_real_mmap64));
    sym = dlsym(RTLD_NEXT, "fopen64");
    memcpy(&g_real_fopen64, &sym, sizeof(g_real_fopen64));
    sym = dlsym(RTLD_NEXT, "__xstat");
    memcpy(&g_real_xstat, &sym, sizeof(g_real_xstat));
    sym = dlsym(RTLD_NEXT, "__lxstat");
    memcpy(&g_real_lxstat, &sym, sizeof(g_real_lxstat));
    sym = dlsym(RTLD_NEXT, "stat64");
    memcpy(&g_real_stat64, &sym, sizeof(g_real_stat64));
    sym = dlsym(RTLD_NEXT, "lstat64");
    memcpy(&g_real_lstat64, &sym, sizeof(g_real_lstat64));
    sym = dlsym(RTLD_NEXT, "__xstat64");
    memcpy(&g_real_xstat64, &sym, sizeof(g_real_xstat64));
    sym = dlsym(RTLD_NEXT, "__lxstat64");
    memcpy(&g_real_lxstat64, &sym, sizeof(g_real_lxstat64));
#endif
    sym = dlsym(RTLD_NEXT, "munmap");
    memcpy(&g_real_munmap, &sym, sizeof(g_real_munmap));
    sym = dlsym(RTLD_NEXT, "mremap");
    memcpy(&g_real_mremap, &sym, sizeof(g_real_mremap));
    sym = dlsym(RTLD_NEXT, "fopen");
    memcpy(&g_real_fopen, &sym, sizeof(g_real_fopen));
    sym = dlsym(RTLD_NEXT, "fclose");
    memcpy(&g_real_fclose, &sym, sizeof(g_real_fclose));
    sym = dlsym(RTLD_NEXT, "opendir");
    memcpy(&g_real_opendir, &sym, sizeof(g_real_opendir));
    sym = dlsym(RTLD_NEXT, "access");
    memcpy(&g_real_access, &sym, sizeof(g_real_access));
    sym = dlsym(RTLD_NEXT, "stat");
    memcpy(&g_real_stat, &sym, sizeof(g_real_stat));
    sym = dlsym(RTLD_NEXT, "lstat");
    memcpy(&g_real_lstat, &sym, sizeof(g_real_lstat));
    sym = dlsym(RTLD_NEXT, "unlink");
    memcpy(&g_real_unlink, &sym, sizeof(g_real_unlink));
    sym = dlsym(RTLD_NEXT, "remove");
    memcpy(&g_real_remove, &sym, sizeof(g_real_remove));
    sym = dlsym(RTLD_NEXT, "rmdir");
    memcpy(&g_real_rmdir, &sym, sizeof(g_real_rmdir));
    sym = dlsym(RTLD_NEXT, "rename");
    memcpy(&g_real_rename, &sym, sizeof(g_real_rename));
    sym = dlsym(RTLD_NEXT, "mkdir");
    memcpy(&g_real_mkdir, &sym, sizeof(g_real_mkdir));
#endif
}

static void resolve_real_syms(void) {
    (void)pthread_once(&g_syms_once, resolve_real_syms_once);
}

#ifndef KOBO_SHIM_SELFTEST_MAIN
__attribute__((constructor))
static void kobo_shim_ctor(void) {
    resolve_real_syms();
}
#endif

static const char *get_shim_env(const char *primary, const char *fallback) {
    const char *v = primary ? getenv(primary) : NULL;
    if (v && *v) {
        return v;
    }
    if (fallback) {
        v = getenv(fallback);
        if (v && *v) {
            return v;
        }
    }
    return NULL;
}

static const char *get_shim_env3(const char *p1, const char *p2, const char *p3) {
    const char *v = get_shim_env(p1, p2);
    if (v && *v) {
        return v;
    }
    if (p3) {
        v = getenv(p3);
        if (v && *v) {
            return v;
        }
    }
    return NULL;
}

static const char *get_shim_device_flavor(void) {
    return get_shim_env3("KO_SHIM_DEVICE_FLAVOR", "KO_SHIM_FLAVOR", "KOBO_SHIM_FLAVOR");
}

static uint32_t parse_env_u32_pair(const char *primary, const char *fallback,
                                   uint32_t def_val, uint32_t min_v, uint32_t max_v) {
    const char *s = get_shim_env(primary, fallback);
    if (!s || !*s) {
        return def_val;
    }
    char *end = NULL;
    unsigned long v = strtoul(s, &end, 10);
    if (!end || *end != '\0' || v < min_v || v > max_v) {
        return def_val;
    }
    return (uint32_t)v;
}

static uint32_t bytes_per_pixel_for_bpp(uint32_t bpp) {
    if (bpp == 8U) {
        return 1U;
    }
    if (bpp == 16U) {
        return 2U;
    }
    return 4U;
}

static void state_recompute_geometry_locked(void) {
    uint32_t bytes_pp = bytes_per_pixel_for_bpp(g_state.bpp);
    if (g_state.xres_virtual < g_state.width) {
        g_state.xres_virtual = g_state.width;
    }
    if (g_state.yres_virtual < g_state.height) {
        g_state.yres_virtual = g_state.height;
    }
    g_state.line_length = g_state.xres_virtual * bytes_pp;
    g_state.smem_len    = g_state.line_length * g_state.yres_virtual;
}

static void state_load_env_locked(void) {
    g_state.width  = parse_env_u32_pair("KO_SHIM_WIDTH",  "KOBO_SHIM_WIDTH",  KOBO_DEFAULT_WIDTH,  KOBO_MIN_DIM, KOBO_MAX_DIM);
    g_state.height = parse_env_u32_pair("KO_SHIM_HEIGHT", "KOBO_SHIM_HEIGHT", KOBO_DEFAULT_HEIGHT, KOBO_MIN_DIM, KOBO_MAX_DIM);
    uint32_t bpp   = parse_env_u32_pair("KO_SHIM_BPP",    "KOBO_SHIM_BPP",    KOBO_DEFAULT_BPP,    8U,           32U);
    if (bpp == 8U) {
        g_state.bpp = 8U;
    } else if (bpp == 16U) {
        g_state.bpp = 16U;
    } else {
        g_state.bpp = 32U;
    }

    const char *pix_order = get_shim_env("KO_SHIM_PIXEL_ORDER", "KOBO_SHIM_PIXEL_ORDER");
    if (pix_order && strcmp(pix_order, "rgba") == 0) {
        g_state.red_offset   = 0U;
        g_state.green_offset = 8U;
        g_state.blue_offset  = 16U;
    } else {
        /* Default Kobo 32bpp BGRA: blue(0,8), green(8,8), red(16,8), transp(24,8) */
        g_state.red_offset   = 16U;
        g_state.green_offset = 8U;
        g_state.blue_offset  = 0U;
    }

    g_state.xres_virtual = g_state.width;
    g_state.yres_virtual = g_state.height;
    g_state.xoffset = 0U;
    g_state.yoffset = 0U;
    g_state.rotate  = 0U;
    g_state.eink_temp = 25;
    g_state.mtk_update_flags = 0U;
    g_state.sunxi_frame_id = 0U;
    g_state.ion_alloc_len = 0U;

    const char *flavor = get_shim_device_flavor();
    const char *drv_env = get_shim_env("KO_SHIM_DRIVER", "KOBO_SHIM_DRIVER");
    if ((drv_env && strcmp(drv_env, "hwtcon") == 0) ||
        (flavor && strcmp(flavor, "kobo_monza") == 0)) {
        g_state.active_fb_driver = KOBO_DRV_HWTCON;
    } else {
        g_state.active_fb_driver = KOBO_DRV_MXCFB;
    }

    state_recompute_geometry_locked();
    g_state.initialized = 1;
}

static int count_active_fb_fds_locked(void) {
    int n = 0;
    for (int i = 0; i < KOBO_MAX_TRACKED_FDS; i++) {
        if (g_state.fds[i].kind == KOBO_FD_FB) {
            n++;
        }
    }
    return n;
}

static enum kobo_fd_kind lookup_fd_locked(int fd) {
    if (fd < 0) {
        return KOBO_FD_NONE;
    }
    for (int i = 0; i < KOBO_MAX_TRACKED_FDS; i++) {
        if (g_state.fds[i].kind != KOBO_FD_NONE && g_state.fds[i].fd == fd) {
            return g_state.fds[i].kind;
        }
    }
    return KOBO_FD_NONE;
}

static void track_fd_locked(int fd, enum kobo_fd_kind kind) {
    int empty = -1;
    for (int i = 0; i < KOBO_MAX_TRACKED_FDS; i++) {
        if (g_state.fds[i].kind != KOBO_FD_NONE && g_state.fds[i].fd == fd) {
            enum kobo_fd_kind prev = g_state.fds[i].kind;
            g_state.fds[i].kind = kind;
            if (prev != KOBO_FD_HWTCON_CMD && kind == KOBO_FD_HWTCON_CMD) {
                __sync_add_and_fetch(&g_hwtcon_cmd_fd_count, 1);
            } else if (prev == KOBO_FD_HWTCON_CMD && kind != KOBO_FD_HWTCON_CMD) {
                __sync_sub_and_fetch(&g_hwtcon_cmd_fd_count, 1);
            }
            return;
        }
        if (g_state.fds[i].kind == KOBO_FD_NONE && empty < 0) {
            empty = i;
        }
    }
    if (empty >= 0) {
        g_state.fds[empty].fd   = fd;
        g_state.fds[empty].kind = kind;
        if (kind == KOBO_FD_HWTCON_CMD) {
            __sync_add_and_fetch(&g_hwtcon_cmd_fd_count, 1);
        }
    }
}

static void untrack_fd_locked(int fd) {
    for (int i = 0; i < KOBO_MAX_TRACKED_FDS; i++) {
        if (g_state.fds[i].kind != KOBO_FD_NONE && g_state.fds[i].fd == fd) {
            if (g_state.fds[i].kind == KOBO_FD_HWTCON_CMD) {
                __sync_sub_and_fetch(&g_hwtcon_cmd_fd_count, 1);
            }
            g_state.fds[i].kind = KOBO_FD_NONE;
            g_state.fds[i].fd   = -1;
        }
    }
}

static void track_map_locked(void *addr, size_t len, off_t offset, int fd) {
    int slot = -1;
    for (int i = 0; i < KOBO_MAX_MAPPINGS; i++) {
        if (g_state.maps[i].addr == addr) {
            slot = i;
            break;
        }
        if (g_state.maps[i].addr == NULL && slot < 0) {
            slot = i;
        }
    }
    if (slot >= 0) {
        g_state.maps[slot].addr   = addr;
        g_state.maps[slot].len    = len;
        g_state.maps[slot].offset = offset;
        g_state.maps[slot].fd     = fd;
    }
}

static void untrack_map_locked(void *addr) {
    for (int i = 0; i < KOBO_MAX_MAPPINGS; i++) {
        if (g_state.maps[i].addr == addr) {
            g_state.maps[i].addr   = NULL;
            g_state.maps[i].len    = 0;
            g_state.maps[i].offset = 0;
            g_state.maps[i].fd     = -1;
        }
    }
}

static ssize_t raw_write_fd(int fd, const void *buf, size_t len) {
    if (g_real_write) {
        return g_real_write(fd, buf, len);
    }
    return (ssize_t)syscall(SYS_write, fd, buf, len);
}

static int write_all_fd(int fd, const uint8_t *buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t n = raw_write_fd(fd, buf + off, len - off);
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            return -1;
        }
        if (n == 0) {
            return -1;
        }
        off += (size_t)n;
    }
    return 0;
}

static int pwrite_white_range(int fd, size_t start, size_t end) {
    uint8_t white[4096];
    memset(white, 0xFF, sizeof(white));
    size_t pos = start;
    while (pos < end) {
        size_t chunk = end - pos;
        if (chunk > sizeof(white)) {
            chunk = sizeof(white);
        }
        ssize_t n = pwrite(fd, white, chunk, (off_t)pos);
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            return -1;
        }
        pos += (size_t)n;
    }
    return 0;
}

static uint64_t now_ms_utc(void) {
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)(ts.tv_nsec / 1000000L);
}

static void json_escape_into(char *dst, size_t dst_sz, const char *src, size_t src_len) {
    if (!dst || dst_sz == 0) {
        return;
    }
    size_t out = 0;
    for (size_t i = 0; i < src_len && out + 2 < dst_sz; i++) {
        unsigned char c = (unsigned char)src[i];
        if (c == '"' || c == '\\') {
            if (out + 2 >= dst_sz) {
                break;
            }
            dst[out++] = '\\';
            dst[out++] = (char)c;
        } else if (c == '\n') {
            if (out + 2 >= dst_sz) {
                break;
            }
            dst[out++] = '\\';
            dst[out++] = 'n';
        } else if (c == '\r') {
            if (out + 2 >= dst_sz) {
                break;
            }
            dst[out++] = '\\';
            dst[out++] = 'r';
        } else if (c == '\t') {
            if (out + 2 >= dst_sz) {
                break;
            }
            dst[out++] = '\\';
            dst[out++] = 't';
        } else if (c >= 0x20U && c < 0x7FU) {
            dst[out++] = (char)c;
        }
    }
    dst[out] = '\0';
}

static void append_line_to_path(const char *path, const char *line, size_t len) {
    if (!path || !*path || !g_real_open || !g_real_close) {
        return;
    }
    int fd = g_real_open(path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0644);
    if (fd >= 0) {
        (void)write_all_fd(fd, (const uint8_t *)line, len);
        g_real_close(fd);
    }
}

static void append_log_line(const char *line, size_t len) {
    const char *log_path = get_shim_env("KO_SHIM_LOG_JSON", "KOBO_SHIM_LOG_JSON");
    append_line_to_path(log_path, line, len);
}

/* ---- Closed Device Feature Virtualization & /mnt/base-us Violation Trap ---- */

static int is_forbidden_base_us_path(const char *path) {
    if (!path) {
        return 0;
    }
    if (strncmp(path, "/mnt/base-us", 12) != 0) {
        return 0;
    }
    return (path[12] == '\0' || path[12] == '/');
}

static void record_base_us_violation(const char *op, const char *path) {
    uint64_t count = __sync_add_and_fetch(&g_base_us_violations, 1ULL);
    uint64_t seq = 0ULL;
    pthread_mutex_lock(&g_lock);
    g_state.event_seq++;
    seq = g_state.event_seq;
    pthread_mutex_unlock(&g_lock);

    char esc_path[256];
    json_escape_into(esc_path, sizeof(esc_path), path ? path : "", path ? strlen(path) : 0U);
    char line[512];
    int n = snprintf(
        line, sizeof(line),
        "{\"seq\":%llu,\"ts_ms\":%llu,\"event\":\"forbidden_path_access\","
        "\"op\":\"%s\",\"path\":\"%s\",\"violations\":%llu}\n",
        (unsigned long long)seq,
        (unsigned long long)now_ms_utc(),
        op ? op : "unknown",
        esc_path,
        (unsigned long long)count);

    if (n > 0 && (size_t)n < sizeof(line)) {
        const char *vlog = get_shim_env("KO_SHIM_VIOLATION_LOG", "KOBO_SHIM_VIOLATION_LOG");
        const char *ulog = get_shim_env("KO_SHIM_LOG_JSON", "KOBO_SHIM_LOG_JSON");
        if (vlog && *vlog) {
            append_line_to_path(vlog, line, (size_t)n);
        }
        if (ulog && *ulog && (!vlog || strcmp(vlog, ulog) != 0)) {
            append_line_to_path(ulog, line, (size_t)n);
        }
    }

    const char *fatal_env = getenv("KO_SHIM_FORBID_BASE_US_FATAL");
    if (fatal_env && strcmp(fatal_env, "1") == 0) {
        const char *msg = "KO_SHIM FATAL: forbidden access to /mnt/base-us (exiting with 86)\n";
        (void)raw_write_fd(STDERR_FILENO, msg, strlen(msg));
        _exit(86);
    }
}

static const char *translate_sandbox_path(const char *pathname, char *buf, size_t buf_sz) {
    if (!pathname || pathname[0] != '/' || pathname[1] != 'm') {
        return NULL;
    }
    if (strncmp(pathname, "/mnt/us", 7) == 0 && (pathname[7] == '\0' || pathname[7] == '/')) {
        const char *sb = get_shim_env("KO_SHIM_SANDBOX_MNT_US", "KO_SANDBOX_US_DIR");
        if (sb && *sb) {
            int n = snprintf(buf, buf_sz, "%s%s", sb, pathname + 7);
            if (n > 0 && (size_t)n < buf_sz) {
                return buf;
            }
        }
    }
    if (strncmp(pathname, "/mnt/onboard", 12) == 0 && (pathname[12] == '\0' || pathname[12] == '/')) {
        const char *sb = get_shim_env3("KO_SHIM_SANDBOX_MNT_ONBOARD", "KO_SANDBOX_ONBOARD_DIR", "KOBO_ONBOARD_DIR");
        if (sb && *sb) {
            int n = snprintf(buf, buf_sz, "%s%s", sb, pathname + 12);
            if (n > 0 && (size_t)n < buf_sz) {
                return buf;
            }
        }
    }
    return NULL;
}

static int get_virtual_usid(char *buf, size_t buf_sz) {
    const char *explicit_usid = getenv("KO_SHIM_USID");
    if (explicit_usid && *explicit_usid) {
        int n = snprintf(buf, buf_sz, "%s\n", explicit_usid);
        return (n > 0 && (size_t)n < buf_sz) ? n : 0;
    }
    const char *flavor = get_shim_device_flavor();
    if (!flavor || !*flavor) {
        return 0;
    }
    const char *usid = NULL;
    if (strcmp(flavor, "kindle_pw2") == 0) {
        /* Lead 'B', devcode chars 3..4 = "D4" -> KindlePaperWhite2 (8bpp softfp) */
        usid = "B0D4170123456789";
    } else if (strcmp(flavor, "kindle_scribe") == 0) {
        /* Lead 'G', devcode_v2 chars 4..6 = "27J" -> KindleScribe (isMTK=yes, mtk_p2sw) */
        usid = "G0027J0123456789";
    } else if (strcmp(flavor, "kindle_colorsoft") == 0) {
        /* Lead 'G', devcode_v2 chars 4..6 = "3H2" -> KindleColorSoft (isMTK=yes, color) */
        usid = "G003H20123456789";
    }
    if (!usid) {
        return 0;
    }
    int n = snprintf(buf, buf_sz, "%s\n", usid);
    return (n > 0 && (size_t)n < buf_sz) ? n : 0;
}

static const char *get_virtual_kobo_codename(void) {
    const char *explicit_cn = getenv("KO_SHIM_KOBO_CODENAME");
    if (explicit_cn && *explicit_cn) {
        return explicit_cn;
    }
    const char *flavor = get_shim_device_flavor();
    if (flavor && *flavor) {
        if (strcmp(flavor, "kobo_daylight") == 0) {
            return "daylight";
        }
        if (strcmp(flavor, "kobo_monza") == 0) {
            return "monza";
        }
        if (strcmp(flavor, "kobo_cadmus") == 0) {
            return "cadmus";
        }
    }
    const char *prod = getenv("PRODUCT");
    if (prod && *prod) {
        return prod;
    }
    return NULL;
}

/* Returns content length (>0) if pathname is a virtualized read-only device feature file */
static int build_virtual_ro_file(const char *pathname, char *buf, size_t buf_sz, mode_t *mode_out) {
    if (!pathname) {
        return 0;
    }
    if (strcmp(pathname, "/proc/usid") == 0) {
        int n = get_virtual_usid(buf, buf_sz);
        if (n > 0 && mode_out) {
            *mode_out = (mode_t)(S_IFREG | 0444);
        }
        return n;
    }
    if (strcmp(pathname, "/bin/kobo_config.sh") == 0) {
        const char *cn = get_virtual_kobo_codename();
        if (!cn) {
            return 0;
        }
        int n = snprintf(buf, buf_sz, "#!/bin/sh\necho %s\n", cn);
        if (n > 0 && (size_t)n < buf_sz) {
            if (mode_out) {
                *mode_out = (mode_t)(S_IFREG | 0755);
            }
            return n;
        }
        return 0;
    }
    if (strcmp(pathname, "/sys/devices/platform/ntx_hwconfig") == 0) {
        const char *cn = get_virtual_kobo_codename();
        if (!cn) {
            return 0;
        }
        int n = snprintf(buf, buf_sz, "codename=%s\nmodel=Kobo_%s\n", cn, cn);
        if (n > 0 && (size_t)n < buf_sz) {
            if (mode_out) {
                *mode_out = (mode_t)(S_IFREG | 0444);
            }
            return n;
        }
        return 0;
    }
    return 0;
}

static int is_virtual_char_device(const char *pathname) {
    if (!pathname) {
        return 0;
    }
    const char *fb_dev = get_shim_env("KO_SHIM_FB_DEV", "KOBO_SHIM_FB_DEV");
    if (!fb_dev || !*fb_dev) {
        fb_dev = KOBO_DEFAULT_FB_DEV;
    }
    return (strcmp(pathname, fb_dev) == 0 ||
            strcmp(pathname, "/dev/ntx_io") == 0 ||
            strcmp(pathname, "/dev/disp") == 0 ||
            strcmp(pathname, "/dev/ion") == 0);
}

static int is_virtual_sunxi_dispdbg(const char *pathname) {
    return (pathname && strncmp(pathname, "/sys/kernel/debug/dispdbg/", 26) == 0);
}

static int open_unlinked_memfile(const char *content, size_t len, int flags) {
    char tmpl[] = "/tmp/ko_shim_vf_XXXXXX";
    int fd = mkstemp(tmpl);
    if (fd < 0) {
        return -1;
    }
    if (g_real_unlink) {
        (void)g_real_unlink(tmpl);
    } else {
        (void)unlink(tmpl);
    }
    if ((flags & O_CLOEXEC) != 0) {
        (void)fcntl(fd, F_SETFD, FD_CLOEXEC);
    }
    if (len > 0 && write_all_fd(fd, (const uint8_t *)content, len) != 0) {
        g_real_close(fd);
        return -1;
    }
    if (lseek(fd, 0, SEEK_SET) < 0) {
        g_real_close(fd);
        return -1;
    }
    return fd;
}

/* ---- Minimal zero-dependency IEEE CRC32 + RFC 1950/1951/2083 PNG writer ---- */

static void crc32_init_locked(void) {
    if (g_crc32_ready) {
        return;
    }
    for (uint32_t i = 0; i < 256U; i++) {
        uint32_t c = i;
        for (int k = 0; k < 8; k++) {
            c = (c & 1U) ? ((c >> 1) ^ 0xEDB88320U) : (c >> 1);
        }
        g_crc32_table[i] = c;
    }
    g_crc32_ready = 1;
}

static uint32_t crc32_update(uint32_t crc, const uint8_t *buf, size_t len) {
    uint32_t c = crc;
    for (size_t i = 0; i < len; i++) {
        c = g_crc32_table[(c ^ buf[i]) & 0xFFU] ^ (c >> 8);
    }
    return c;
}

static void put_be32(uint8_t dst[4], uint32_t v) {
    dst[0] = (uint8_t)((v >> 24) & 0xFFU);
    dst[1] = (uint8_t)((v >> 16) & 0xFFU);
    dst[2] = (uint8_t)((v >> 8) & 0xFFU);
    dst[3] = (uint8_t)(v & 0xFFU);
}

static int png_write_chunk(int fd, const char type[4], const uint8_t *data, uint32_t len) {
    uint8_t hdr[8];
    put_be32(hdr, len);
    memcpy(hdr + 4, type, 4);
    if (write_all_fd(fd, hdr, 8) != 0) {
        return -1;
    }
    if (len > 0 && write_all_fd(fd, data, len) != 0) {
        return -1;
    }
    uint32_t crc = crc32_update(0xFFFFFFFFU, (const uint8_t *)type, 4);
    if (len > 0) {
        crc = crc32_update(crc, data, len);
    }
    crc ^= 0xFFFFFFFFU;
    uint8_t crc_be[4];
    put_be32(crc_be, crc);
    return write_all_fd(fd, crc_be, 4);
}

static int png_flush_deflate_block(int fd, const uint8_t *blk, uint16_t len, int is_final) {
    uint8_t idat_hdr[5];
    uint16_t nlen = (uint16_t)(~len);
    idat_hdr[0] = is_final ? 0x01U : 0x00U;
    idat_hdr[1] = (uint8_t)(len & 0xFFU);
    idat_hdr[2] = (uint8_t)((len >> 8) & 0xFFU);
    idat_hdr[3] = (uint8_t)(nlen & 0xFFU);
    idat_hdr[4] = (uint8_t)((nlen >> 8) & 0xFFU);

    uint32_t total = 5U + (uint32_t)len;
    uint8_t chunk_hdr[8];
    put_be32(chunk_hdr, total);
    memcpy(chunk_hdr + 4, "IDAT", 4);
    if (write_all_fd(fd, chunk_hdr, 8) != 0) {
        return -1;
    }
    if (write_all_fd(fd, idat_hdr, 5) != 0) {
        return -1;
    }
    if (len > 0 && write_all_fd(fd, blk, len) != 0) {
        return -1;
    }
    uint32_t crc = crc32_update(0xFFFFFFFFU, (const uint8_t *)"IDAT", 4);
    crc = crc32_update(crc, idat_hdr, 5);
    if (len > 0) {
        crc = crc32_update(crc, blk, len);
    }
    crc ^= 0xFFFFFFFFU;
    uint8_t crc_be[4];
    put_be32(crc_be, crc);
    return write_all_fd(fd, crc_be, 4);
}

static void convert_row_to_rgb24(const uint8_t *src, uint8_t *dst_rgb, uint32_t width, uint32_t bpp) {
    if (bpp == 8U) {
        for (uint32_t x = 0; x < width; x++) {
            uint8_t v = src[x];
            dst_rgb[x * 3U + 0U] = v;
            dst_rgb[x * 3U + 1U] = v;
            dst_rgb[x * 3U + 2U] = v;
        }
    } else if (bpp == 16U) {
        for (uint32_t x = 0; x < width; x++) {
            uint16_t px = (uint16_t)src[x * 2U] | ((uint16_t)src[x * 2U + 1U] << 8);
            uint32_t r5 = (px >> 11) & 0x1FU;
            uint32_t g6 = (px >> 5)  & 0x3FU;
            uint32_t b5 = px & 0x1FU;
            dst_rgb[x * 3U + 0U] = (uint8_t)((r5 << 3) | (r5 >> 2));
            dst_rgb[x * 3U + 1U] = (uint8_t)((g6 << 2) | (g6 >> 4));
            dst_rgb[x * 3U + 2U] = (uint8_t)((b5 << 3) | (b5 >> 2));
        }
    } else {
        uint32_t r_idx = (g_state.red_offset   / 8U) & 3U;
        uint32_t g_idx = (g_state.green_offset / 8U) & 3U;
        uint32_t b_idx = (g_state.blue_offset  / 8U) & 3U;
        for (uint32_t x = 0; x < width; x++) {
            const uint8_t *p = src + (size_t)x * 4U;
            dst_rgb[x * 3U + 0U] = p[r_idx];
            dst_rgb[x * 3U + 1U] = p[g_idx];
            dst_rgb[x * 3U + 2U] = p[b_idx];
        }
    }
}

static const uint8_t *find_fb_mapping_locked(size_t needed_bytes) {
    for (int i = 0; i < KOBO_MAX_MAPPINGS; i++) {
        if (g_state.maps[i].addr != NULL &&
            g_state.maps[i].offset == 0 &&
            g_state.maps[i].len >= needed_bytes) {
            return (const uint8_t *)g_state.maps[i].addr;
        }
    }
    return NULL;
}

static int export_fb_png_locked(int fb_fd, const char *png_path) {
    crc32_init_locked();

    uint32_t w = g_state.width;
    uint32_t h = g_state.height;
    uint32_t bpp = g_state.bpp;
    uint32_t bytes_pp = bytes_per_pixel_for_bpp(bpp);
    uint32_t stride = g_state.line_length;
    size_t row_fb_bytes = (size_t)w * bytes_pp;
    size_t row_png_bytes = 1U + (size_t)w * 3U;
    size_t needed = (size_t)(g_state.yoffset + h) * stride;

    const uint8_t *fb_mem = find_fb_mapping_locked(needed);
    int read_fd = -1;
    int close_read_fd = 0;
    if (!fb_mem) {
        if (fb_fd >= 0 && lookup_fd_locked(fb_fd) == KOBO_FD_FB) {
            read_fd = fb_fd;
        } else {
            const char *fb_file = get_shim_env("KO_SHIM_FB_FILE", "KOBO_SHIM_FB_FILE");
            if (!fb_file || !*fb_file) {
                fb_file = KOBO_DEFAULT_FB_FILE;
            }
            read_fd = g_real_open(fb_file, O_RDONLY | O_CLOEXEC);
            if (read_fd >= 0) {
                close_read_fd = 1;
            }
        }
    }

    uint8_t *row_raw = fb_mem ? NULL : (uint8_t *)malloc(row_fb_bytes);
    uint8_t *row_png = (uint8_t *)malloc(row_png_bytes);
    uint8_t *blk_buf = (uint8_t *)malloc(KOBO_DEFLATE_MAX_BLK);
    if ((!fb_mem && !row_raw) || !row_png || !blk_buf) {
        if (close_read_fd && read_fd >= 0) {
            g_real_close(read_fd);
        }
        free(row_raw);
        free(row_png);
        free(blk_buf);
        return -1;
    }

    char tmp_path[1024];
    int n = snprintf(tmp_path, sizeof(tmp_path), "%s.tmp.%ld.%llu",
                     png_path, (long)getpid(), (unsigned long long)g_state.event_seq);
    if (n <= 0 || (size_t)n >= sizeof(tmp_path)) {
        if (close_read_fd && read_fd >= 0) {
            g_real_close(read_fd);
        }
        free(row_raw);
        free(row_png);
        free(blk_buf);
        return -1;
    }

    int out_fd = g_real_open(tmp_path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (out_fd < 0) {
        if (close_read_fd && read_fd >= 0) {
            g_real_close(read_fd);
        }
        free(row_raw);
        free(row_png);
        free(blk_buf);
        return -1;
    }

    int rc = 0;
    static const uint8_t png_sig[8] = {137, 80, 78, 71, 13, 10, 26, 10};
    uint8_t ihdr[13];
    put_be32(ihdr + 0, w);
    put_be32(ihdr + 4, h);
    ihdr[8]  = 8; /* 8-bit channel depth */
    ihdr[9]  = 2; /* Truecolour RGB24 */
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = 0;

    static const uint8_t zlib_hdr[2] = {0x78, 0x01};
    if (write_all_fd(out_fd, png_sig, 8) != 0 ||
        png_write_chunk(out_fd, "IHDR", ihdr, 13) != 0 ||
        png_write_chunk(out_fd, "IDAT", zlib_hdr, 2) != 0) {
        rc = -1;
    }

    uint32_t adler_s1 = 1U;
    uint32_t adler_s2 = 0U;
    size_t blk_used = 0U;

    for (uint32_t y = 0; rc == 0 && y < h; y++) {
        size_t fb_off = (size_t)(g_state.yoffset + y) * stride + (size_t)g_state.xoffset * bytes_pp;
        const uint8_t *src_row = NULL;
        if (fb_mem && fb_off + row_fb_bytes <= needed) {
            src_row = fb_mem + fb_off;
        } else if (row_raw) {
            ssize_t r = (read_fd >= 0) ? pread(read_fd, row_raw, row_fb_bytes, (off_t)fb_off) : -1;
            if (r < (ssize_t)row_fb_bytes) {
                memset(row_raw, 0xFF, row_fb_bytes);
            }
            src_row = row_raw;
        } else {
            rc = -1;
            break;
        }

        row_png[0] = 0x00U; /* PNG filter: None */
        convert_row_to_rgb24(src_row, row_png + 1, w, bpp);

        for (size_t i = 0; i < row_png_bytes; i++) {
            uint8_t v = row_png[i];
            adler_s1 += v;
            if (adler_s1 >= 65521U) {
                adler_s1 -= 65521U;
            }
            adler_s2 += adler_s1;
            if (adler_s2 >= 65521U) {
                adler_s2 -= 65521U;
            }
            blk_buf[blk_used++] = v;
            if (blk_used == KOBO_DEFLATE_MAX_BLK) {
                int last_byte = (y == h - 1U && i == row_png_bytes - 1U);
                if (png_flush_deflate_block(out_fd, blk_buf, (uint16_t)blk_used, last_byte) != 0) {
                    rc = -1;
                    break;
                }
                blk_used = 0U;
            }
        }
    }

    if (rc == 0 && blk_used > 0U) {
        if (png_flush_deflate_block(out_fd, blk_buf, (uint16_t)blk_used, 1) != 0) {
            rc = -1;
        }
    }
    if (rc == 0) {
        uint8_t adler_be[4];
        put_be32(adler_be, (adler_s2 << 16) | adler_s1);
        if (png_write_chunk(out_fd, "IDAT", adler_be, 4) != 0 ||
            png_write_chunk(out_fd, "IEND", NULL, 0) != 0) {
            rc = -1;
        }
    }

    g_real_close(out_fd);
    if (close_read_fd && read_fd >= 0) {
        g_real_close(read_fd);
    }
    free(row_raw);
    free(row_png);
    free(blk_buf);

    if (rc != 0 || (g_real_rename ? g_real_rename(tmp_path, png_path) : rename(tmp_path, png_path)) != 0) {
        if (g_real_unlink) {
            (void)g_real_unlink(tmp_path);
        } else {
            (void)unlink(tmp_path);
        }
        return -1;
    }
    return 0;
}

static void fill_vscreeninfo_locked(struct fb_var_screeninfo *var) {
    memset(var, 0, sizeof(*var));
    var->xres         = g_state.width;
    var->yres         = g_state.height;
    var->xres_virtual = g_state.xres_virtual;
    var->yres_virtual = g_state.yres_virtual;
    var->xoffset      = g_state.xoffset;
    var->yoffset      = g_state.yoffset;
    var->bits_per_pixel = g_state.bpp;
    if (g_state.bpp == 8U) {
        var->grayscale     = 1U;
        var->red.offset    = 0U;  var->red.length    = 8U;
        var->green.offset  = 0U;  var->green.length  = 8U;
        var->blue.offset   = 0U;  var->blue.length   = 8U;
        var->transp.offset = 0U;  var->transp.length = 0U;
    } else if (g_state.bpp == 16U) {
        var->grayscale     = 0U;
        var->blue.offset   = 0U;  var->blue.length   = 5U;
        var->green.offset  = 5U;  var->green.length  = 6U;
        var->red.offset    = 11U; var->red.length    = 5U;
        var->transp.offset = 0U;  var->transp.length = 0U;
    } else {
        var->grayscale     = 0U;
        var->blue.offset   = g_state.blue_offset;  var->blue.length   = 8U;
        var->green.offset  = g_state.green_offset; var->green.length  = 8U;
        var->red.offset    = g_state.red_offset;   var->red.length    = 8U;
        var->transp.offset = 24U;                  var->transp.length = 8U;
    }
    var->activate = FB_ACTIVATE_NOW;
    var->width    = (g_state.width * 254U) / 3000U;
    var->height   = (g_state.height * 254U) / 3000U;
    var->rotate   = g_state.rotate;
}

static void fill_fscreeninfo_locked(struct fb_fix_screeninfo *fix) {
    memset(fix, 0, sizeof(*fix));
    memcpy(fix->id, "mxc_epdc_fb", 12);
    fix->smem_len    = g_state.smem_len;
    fix->type        = FB_TYPE_PACKED_PIXELS;
    fix->visual      = (g_state.bpp == 8U) ? FB_VISUAL_STATIC_PSEUDOCOLOR : FB_VISUAL_TRUECOLOR;
    fix->line_length = g_state.line_length;
}

static int is_hwtcon_send_update(uint32_t req) {
    return (req == HWTCON_SEND_UPDATE_CMD);
}

static int is_mxcfb_send_update(uint32_t req) {
    if (is_hwtcon_send_update(req)) {
        return 0;
    }
    if (req == 0x4040462eU || req == 0x4044462eU ||
        req == 0x4048462eU || req == 0x404c462eU ||
        req == 0x4050462eU || req == 0x4058462eU ||
        req == 0x4060462eU) {
        return 1;
    }
    return (_IOC_TYPE(req) == 'F' && _IOC_NR(req) == 0x2eU);
}

static int is_fb_wait_submission(uint32_t req) {
    return (req == HWTCON_WAIT_FOR_UPDATE_SUBMISSION_CMD ||
            req == MXCFB_WAIT_FOR_ANY_UPDATE_MTK_CMD ||
            (_IOC_TYPE(req) == 'F' && _IOC_NR(req) == 0x37U));
}

static int is_fb_wait_complete(uint32_t req) {
    return (_IOC_TYPE(req) == 'F' &&
            (_IOC_NR(req) == 0x2fU || _IOC_NR(req) == 0x35U));
}

static const char *active_fb_driver_name_locked(void) {
    return (g_state.active_fb_driver == KOBO_DRV_HWTCON) ? "hwtcon" : "mxcfb";
}

static int open_backing_fb_locked(fn_open_t real_fn, int flags, size_t min_len) {
    int had_active = count_active_fb_fds_locked();
    if (had_active == 0) {
        state_load_env_locked();
    }
    size_t target_len = (size_t)g_state.smem_len;
    if (min_len > target_len) {
        target_len = min_len;
    }
    const char *fb_file = get_shim_env("KO_SHIM_FB_FILE", "KOBO_SHIM_FB_FILE");
    if (!fb_file || !*fb_file) {
        fb_file = KOBO_DEFAULT_FB_FILE;
    }
    int open_flags = O_RDWR | O_CREAT | (flags & O_CLOEXEC);
    int fd = real_fn(fb_file, open_flags, (mode_t)0644);
    if (fd >= 0) {
        struct stat st;
        size_t cur_len = 0;
        if (fstat(fd, &st) == 0 && st.st_size > 0) {
            cur_len = (size_t)st.st_size;
        }
        if (had_active == 0 || cur_len < target_len) {
            if (ftruncate(fd, (off_t)target_len) == 0) {
                size_t fill_from = (had_active == 0) ? 0U : cur_len;
                (void)pwrite_white_range(fd, fill_from, target_len);
            }
        }
        track_fd_locked(fd, KOBO_FD_FB);
    }
    return fd;
}

/* ---- Core shim operations ---- */

static int shim_open_impl(fn_open_t real_fn, const char *pathname, int flags, int has_mode, mode_t mode) {
    resolve_real_syms();
    if (!real_fn) {
        real_fn = g_real_open;
    }
    if (!pathname) {
        return has_mode ? real_fn(pathname, flags, mode) : real_fn(pathname, flags);
    }

    if (is_forbidden_base_us_path(pathname)) {
        record_base_us_violation("open", pathname);
        errno = EACCES;
        return -1;
    }

    const char *fb_dev = get_shim_env("KO_SHIM_FB_DEV", "KOBO_SHIM_FB_DEV");
    if (!fb_dev || !*fb_dev) {
        fb_dev = KOBO_DEFAULT_FB_DEV;
    }

    if (strcmp(pathname, fb_dev) == 0) {
        pthread_mutex_lock(&g_lock);
        int fd = open_backing_fb_locked(real_fn, flags, 0U);
        pthread_mutex_unlock(&g_lock);
        return fd;
    }

    if (strcmp(pathname, "/dev/ntx_io") == 0) {
        int open_flags = O_RDWR | (flags & O_CLOEXEC);
        int fd = real_fn("/dev/null", open_flags, (mode_t)0644);
        if (fd >= 0) {
            pthread_mutex_lock(&g_lock);
            track_fd_locked(fd, KOBO_FD_NTX);
            pthread_mutex_unlock(&g_lock);
        }
        return fd;
    }

    if (strcmp(pathname, "/dev/disp") == 0) {
        int open_flags = O_RDWR | (flags & O_CLOEXEC);
        int fd = real_fn("/dev/null", open_flags, (mode_t)0644);
        if (fd >= 0) {
            pthread_mutex_lock(&g_lock);
            if (!g_state.initialized) {
                state_load_env_locked();
            }
            track_fd_locked(fd, KOBO_FD_DISP);
            pthread_mutex_unlock(&g_lock);
        }
        return fd;
    }

    if (strcmp(pathname, "/dev/ion") == 0) {
        int open_flags = O_RDWR | (flags & O_CLOEXEC);
        int fd = real_fn("/dev/null", open_flags, (mode_t)0644);
        if (fd >= 0) {
            pthread_mutex_lock(&g_lock);
            if (!g_state.initialized) {
                state_load_env_locked();
            }
            track_fd_locked(fd, KOBO_FD_ION);
            pthread_mutex_unlock(&g_lock);
        }
        return fd;
    }

    if (strcmp(pathname, "/proc/hwtcon/cmd") == 0) {
        int open_flags = O_RDWR | (flags & O_CLOEXEC);
        int fd = real_fn("/dev/null", open_flags, (mode_t)0644);
        if (fd >= 0) {
            pthread_mutex_lock(&g_lock);
            if (!g_state.initialized) {
                state_load_env_locked();
            }
            g_state.active_fb_driver = KOBO_DRV_HWTCON;
            track_fd_locked(fd, KOBO_FD_HWTCON_CMD);
            pthread_mutex_unlock(&g_lock);
        }
        return fd;
    }

    if (is_virtual_sunxi_dispdbg(pathname)) {
        int open_flags = O_RDWR | (flags & O_CLOEXEC);
        int fd = real_fn("/dev/null", open_flags, (mode_t)0644);
        if (fd >= 0) {
            pthread_mutex_lock(&g_lock);
            untrack_fd_locked(fd);
            pthread_mutex_unlock(&g_lock);
        }
        return fd;
    }

    char vbuf[256];
    int vlen = build_virtual_ro_file(pathname, vbuf, sizeof(vbuf), NULL);
    if (vlen > 0) {
        int fd = open_unlinked_memfile(vbuf, (size_t)vlen, flags);
        if (fd >= 0) {
            pthread_mutex_lock(&g_lock);
            untrack_fd_locked(fd);
            pthread_mutex_unlock(&g_lock);
        }
        return fd;
    }

    char sb_buf[1024];
    const char *redir = translate_sandbox_path(pathname, sb_buf, sizeof(sb_buf));
    const char *target = redir ? redir : pathname;
    int fd = has_mode ? real_fn(target, flags, mode) : real_fn(target, flags);
    if (fd >= 0) {
        pthread_mutex_lock(&g_lock);
        untrack_fd_locked(fd);
        pthread_mutex_unlock(&g_lock);
    }
    return fd;
}

static int shim_close_impl(int fd) {
    resolve_real_syms();
    pthread_mutex_lock(&g_lock);
    untrack_fd_locked(fd);
    pthread_mutex_unlock(&g_lock);
    return g_real_close(fd);
}

static int shim_fclose_impl(FILE *fp) {
    resolve_real_syms();
    if (fp != NULL) {
        int saved_errno = errno;
        int fd = fileno(fp);
        errno = saved_errno;
        if (fd >= 0) {
            pthread_mutex_lock(&g_lock);
            untrack_fd_locked(fd);
            pthread_mutex_unlock(&g_lock);
        }
    }
    return g_real_fclose(fp);
}

static ssize_t shim_write_impl(int fd, const void *buf, size_t count) {
    resolve_real_syms();
    /* Lock-free fast path: skip mutex whenever no /proc/hwtcon/cmd fd is open */
    if (__sync_fetch_and_add(&g_hwtcon_cmd_fd_count, 0) > 0 && fd >= 0) {
        pthread_mutex_lock(&g_lock);
        enum kobo_fd_kind kind = lookup_fd_locked(fd);
        if (kind == KOBO_FD_HWTCON_CMD) {
            g_state.event_seq++;
            g_state.active_fb_driver = KOBO_DRV_HWTCON;
            size_t cap = (count > 128U) ? 128U : count;
            char esc_cmd[280];
            json_escape_into(esc_cmd, sizeof(esc_cmd), buf ? (const char *)buf : "", cap);
            char line[512];
            int n = snprintf(
                line, sizeof(line),
                "{\"seq\":%llu,\"ts_ms\":%llu,\"driver\":\"hwtcon\",\"event\":\"hwtcon_cmd\","
                "\"cmd\":\"%s\",\"bytes\":%zu}\n",
                (unsigned long long)g_state.event_seq,
                (unsigned long long)now_ms_utc(),
                esc_cmd,
                count);
            if (n > 0 && (size_t)n < sizeof(line)) {
                append_log_line(line, (size_t)n);
            }
            pthread_mutex_unlock(&g_lock);
            return (ssize_t)count;
        }
        pthread_mutex_unlock(&g_lock);
    }
    return raw_write_fd(fd, buf, count);
}

static int handle_sunxi_disp_ioctl_locked(uint32_t req, void *arg) {
    if (!g_state.initialized) {
        state_load_env_locked();
    }

    if (req == SUNXI_DISP_GET_SCN_WIDTH) {
        return (int)g_state.width;
    }
    if (req == SUNXI_DISP_GET_SCN_HEIGHT) {
        return (int)g_state.height;
    }
    if (req == SUNXI_DISP_EINK_SET_TEMP) {
        if (arg) {
            int32_t t = 25;
            memcpy(&t, arg, sizeof(t));
            g_state.eink_temp = t;
        }
        return 0;
    }
    if (req == SUNXI_DISP_EINK_GET_TEMP) {
        if (arg) {
            int32_t t = g_state.eink_temp;
            memcpy(arg, &t, sizeof(t));
            return 0;
        }
        return g_state.eink_temp;
    }

    /*
     * Disambiguate 0x406:
     *   - Kobo Mk8 sunxi_kobo_h.lua defines DISP_EINK_UPDATE2 = 1030 (0x406) whose arg[0]
     *     is a non-NULL user-space pointer (struct area_info *area, >= 0x10000).
     *   - Older Allwinner trees define DISP_EINK_OVERLAP_SKIP = 0x406 whose arg[0] is
     *     unsigned long skip (0 or 1, < 0x10000). Reading only the first unsigned long
     *     avoids OOB reads on 1-word overlap_skip structs under ASan.
     */
    if (req == SUNXI_DISP_EINK_OVERLAP_SKIP_OR_UPDATE2) {
        unsigned long first_word = 0UL;
        if (arg) {
            memcpy(&first_word, arg, sizeof(first_word));
        }
        if (first_word < 0x10000UL) {
            g_state.event_seq++;
            char line[256];
            int n = snprintf(
                line, sizeof(line),
                "{\"seq\":%llu,\"ts_ms\":%llu,\"driver\":\"sunxi_disp\","
                "\"event\":\"overlap_skip\",\"ioctl\":\"0x%08x\",\"skip\":%lu}\n",
                (unsigned long long)g_state.event_seq,
                (unsigned long long)now_ms_utc(),
                req, first_word);
            if (n > 0 && (size_t)n < sizeof(line)) {
                append_log_line(line, (size_t)n);
            }
            return 0;
        }
        /* Fall through to DISP_EINK_UPDATE2 handling below */
    }

    if (req == SUNXI_DISP_EINK_UPDATE ||
        req == SUNXI_DISP_EINK_UPDATE2_ALT ||
        req == SUNXI_DISP_EINK_OVERLAP_SKIP_OR_UPDATE2) {
        uint32_t r_top = 0U, r_left = 0U, r_w = g_state.width, r_h = g_state.height;
        uint32_t upd_mode = 0U;
        uint32_t marker = 0U;

        if (arg) {
            struct sunxi_eink_update2_shim u2;
            memset(&u2, 0, sizeof(u2));
            memcpy(&u2, arg, sizeof(u2));
            upd_mode = (uint32_t)u2.update_mode;
            if ((uintptr_t)u2.area >= 0x10000UL) {
                struct sunxi_area_info_shim ai;
                memcpy(&ai, u2.area, sizeof(ai));
                r_left = ai.x_top;
                r_top  = ai.y_top;
                if (ai.x_bottom >= ai.x_top) {
                    r_w = ai.x_bottom - ai.x_top + 1U;
                }
                if (ai.y_bottom >= ai.y_top) {
                    r_h = ai.y_bottom - ai.y_top + 1U;
                }
            }
            g_state.sunxi_frame_id++;
            marker = g_state.sunxi_frame_id;
            if ((req == SUNXI_DISP_EINK_OVERLAP_SKIP_OR_UPDATE2 || req == SUNXI_DISP_EINK_UPDATE2_ALT) &&
                (uintptr_t)u2.frame_id >= 0x10000UL) {
                memcpy(u2.frame_id, &marker, sizeof(marker));
            }
        } else {
            g_state.sunxi_frame_id++;
            marker = g_state.sunxi_frame_id;
        }

        g_state.event_seq++;
        int exported = 0;
        const char *png_path = get_shim_env("KO_SHIM_PNG_PATH", "KOBO_SHIM_PNG_PATH");
        if (png_path && *png_path) {
            exported = (export_fb_png_locked(-1, png_path) == 0) ? 1 : 0;
        }

        char line[512];
        int n = snprintf(
            line, sizeof(line),
            "{\"seq\":%llu,\"ts_ms\":%llu,\"driver\":\"sunxi_disp\",\"event\":\"send_update\","
            "\"ioctl\":\"0x%08x\",\"region\":{\"top\":%u,\"left\":%u,\"width\":%u,\"height\":%u},"
            "\"update_mode\":%u,\"update_marker\":%u,"
            "\"fb\":{\"width\":%u,\"height\":%u,\"bpp\":%u,\"rotate\":%u},"
            "\"png_exported\":%s}\n",
            (unsigned long long)g_state.event_seq,
            (unsigned long long)now_ms_utc(),
            req, r_top, r_left, r_w, r_h,
            upd_mode, marker,
            g_state.width, g_state.height, g_state.bpp, g_state.rotate,
            exported ? "true" : "false");
        if (n > 0 && (size_t)n < sizeof(line)) {
            append_log_line(line, (size_t)n);
        }
        return 0;
    }

    if (req == SUNXI_DISP_EINK_WAIT_FRAME_SYNC ||
        req == SUNXI_DISP_EINK_WAIT_FRAME_SYNC_COMPLETE ||
        req == SUNXI_DISP_EINK_WAIT_BEFORE_LCD) {
        uint32_t marker = 0U;
        if (arg) {
            memcpy(&marker, arg, sizeof(marker));
        }
        g_state.event_seq++;
        char line[256];
        int n = snprintf(
            line, sizeof(line),
            "{\"seq\":%llu,\"ts_ms\":%llu,\"driver\":\"sunxi_disp\",\"event\":\"wait_complete\","
            "\"ioctl\":\"0x%08x\",\"update_marker\":%u}\n",
            (unsigned long long)g_state.event_seq,
            (unsigned long long)now_ms_utc(),
            req, marker);
        if (n > 0 && (size_t)n < sizeof(line)) {
            append_log_line(line, (size_t)n);
        }
        return 0;
    }

    /* Layer config queries & Sunxi eink control toggles (0x40..0x49, 0x4013, 0x4015, 0x4016) */
    return 0;
}

static int handle_ion_ioctl_locked(uint32_t req, void *arg) {
    if (!g_state.initialized) {
        state_load_env_locked();
    }
    if (_IOC_TYPE(req) != 'I') {
        return 0;
    }
    uint32_t nr = _IOC_NR(req);
    if (nr == 0U) { /* ION_IOC_ALLOC */
        if (!arg) {
            errno = EFAULT;
            return -1;
        }
        struct ion_allocation_data_shim alloc;
        memset(&alloc, 0, sizeof(alloc));
        uint32_t ioc_sz = _IOC_SIZE(req);
        size_t copy_len = (ioc_sz == 0U || ioc_sz > sizeof(alloc)) ? sizeof(alloc) : ioc_sz;
        if (sizeof(size_t) == 8U && ioc_sz == 20U) {
            copy_len = sizeof(alloc);
        }
        memcpy(&alloc, arg, copy_len);
        g_state.ion_alloc_len = alloc.len;
        alloc.handle = 1;
        memcpy(arg, &alloc, copy_len);
        return 0;
    }
    if (nr == 2U) { /* ION_IOC_MAP */
        if (!arg) {
            errno = EFAULT;
            return -1;
        }
        struct ion_fd_data_shim fd_data;
        memset(&fd_data, 0, sizeof(fd_data));
        memcpy(&fd_data, arg, sizeof(fd_data));
        int fb_fd = open_backing_fb_locked(g_real_open, O_RDWR | O_CLOEXEC, g_state.ion_alloc_len);
        if (fb_fd < 0) {
            return -1;
        }
        fd_data.fd = fb_fd;
        memcpy(arg, &fd_data, sizeof(fd_data));
        return 0;
    }
    if (nr == 1U) { /* ION_IOC_FREE */
        return 0;
    }
    return 0;
}

static int shim_ioctl_impl(int fd, unsigned long request, void *arg) {
    resolve_real_syms();
    pthread_mutex_lock(&g_lock);
    enum kobo_fd_kind kind = lookup_fd_locked(fd);
    if (kind == KOBO_FD_NONE) {
        pthread_mutex_unlock(&g_lock);
        return g_real_ioctl(fd, request, arg);
    }

    if (kind == KOBO_FD_NTX || kind == KOBO_FD_HWTCON_CMD) {
        pthread_mutex_unlock(&g_lock);
        return 0;
    }

    uint32_t req = (uint32_t)request;

    if (kind == KOBO_FD_DISP) {
        int rc = handle_sunxi_disp_ioctl_locked(req, arg);
        pthread_mutex_unlock(&g_lock);
        return rc;
    }

    if (kind == KOBO_FD_ION) {
        int rc = handle_ion_ioctl_locked(req, arg);
        pthread_mutex_unlock(&g_lock);
        return rc;
    }

    if (!g_state.initialized) {
        state_load_env_locked();
    }

    int ret = 0;

    if (req == FBIOGET_VSCREENINFO) {
        if (!arg) {
            errno = EFAULT;
            ret = -1;
        } else {
            struct fb_var_screeninfo var;
            fill_vscreeninfo_locked(&var);
            memcpy(arg, &var, sizeof(var));
        }
    } else if (req == FBIOPUT_VSCREENINFO) {
        if (!arg) {
            errno = EFAULT;
            ret = -1;
        } else {
            struct fb_var_screeninfo var;
            memcpy(&var, arg, sizeof(var));
            uint32_t old_len = g_state.smem_len;
            if (var.xres >= KOBO_MIN_DIM && var.xres <= KOBO_MAX_DIM &&
                var.yres >= KOBO_MIN_DIM && var.yres <= KOBO_MAX_DIM) {
                g_state.width  = var.xres;
                g_state.height = var.yres;
            }
            g_state.xres_virtual = (var.xres_virtual >= g_state.width && var.xres_virtual <= KOBO_MAX_DIM)
                                       ? var.xres_virtual : g_state.width;
            g_state.yres_virtual = (var.yres_virtual >= g_state.height && var.yres_virtual <= KOBO_MAX_DIM)
                                       ? var.yres_virtual : g_state.height;
            g_state.xoffset = (var.xoffset + g_state.width <= g_state.xres_virtual) ? var.xoffset : 0U;
            g_state.yoffset = (var.yoffset + g_state.height <= g_state.yres_virtual) ? var.yoffset : 0U;
            if (var.bits_per_pixel == 8U || var.bits_per_pixel == 16U || var.bits_per_pixel == 32U) {
                g_state.bpp = var.bits_per_pixel;
            }
            if (g_state.bpp == 32U && var.red.length == 8U && var.green.length == 8U && var.blue.length == 8U) {
                if ((var.red.offset == 0U || var.red.offset == 8U || var.red.offset == 16U || var.red.offset == 24U) &&
                    (var.green.offset == 0U || var.green.offset == 8U || var.green.offset == 16U || var.green.offset == 24U) &&
                    (var.blue.offset == 0U || var.blue.offset == 8U || var.blue.offset == 16U || var.blue.offset == 24U)) {
                    g_state.red_offset   = var.red.offset;
                    g_state.green_offset = var.green.offset;
                    g_state.blue_offset  = var.blue.offset;
                }
            }
            g_state.rotate = var.rotate & 3U;
            state_recompute_geometry_locked();
            if (g_state.smem_len > old_len && ftruncate(fd, (off_t)g_state.smem_len) == 0) {
                (void)pwrite_white_range(fd, (size_t)old_len, (size_t)g_state.smem_len);
            }
        }
    } else if (req == FBIOGET_FSCREENINFO) {
        if (!arg) {
            errno = EFAULT;
            ret = -1;
        } else {
            struct fb_fix_screeninfo fix;
            fill_fscreeninfo_locked(&fix);
            memcpy(arg, &fix, sizeof(fix));
        }
    } else if (is_hwtcon_send_update(req)) {
        struct hwtcon_update_data_shim upd;
        memset(&upd, 0, sizeof(upd));
        uint32_t ioc_sz = _IOC_SIZE(req);
        if (!arg) {
            errno = EFAULT;
            ret = -1;
        } else {
            size_t copy_len = (ioc_sz == 0U || ioc_sz >= sizeof(upd)) ? sizeof(upd) : ioc_sz;
            memcpy(&upd, arg, copy_len);
            g_state.active_fb_driver = KOBO_DRV_HWTCON;
            g_state.event_seq++;
            int exported = 0;
            const char *png_path = get_shim_env("KO_SHIM_PNG_PATH", "KOBO_SHIM_PNG_PATH");
            if (png_path && *png_path) {
                exported = (export_fb_png_locked(fd, png_path) == 0) ? 1 : 0;
            }
            char line[512];
            int n = snprintf(
                line, sizeof(line),
                "{\"seq\":%llu,\"ts_ms\":%llu,\"driver\":\"hwtcon\",\"event\":\"send_update\",\"ioctl\":\"0x%08x\","
                "\"region\":{\"top\":%u,\"left\":%u,\"width\":%u,\"height\":%u},"
                "\"waveform_mode\":%u,\"update_mode\":%u,\"update_marker\":%u,"
                "\"flags\":%u,\"dither_mode\":%d,"
                "\"fb\":{\"width\":%u,\"height\":%u,\"bpp\":%u,\"rotate\":%u},"
                "\"png_exported\":%s}\n",
                (unsigned long long)g_state.event_seq,
                (unsigned long long)now_ms_utc(),
                req,
                upd.update_region.top, upd.update_region.left,
                upd.update_region.width, upd.update_region.height,
                upd.waveform_mode, upd.update_mode, upd.update_marker,
                upd.flags, upd.dither_mode,
                g_state.width, g_state.height, g_state.bpp, g_state.rotate,
                exported ? "true" : "false");
            if (n > 0 && (size_t)n < sizeof(line)) {
                append_log_line(line, (size_t)n);
            }
        }
    } else if (is_mxcfb_send_update(req)) {
        struct mxcfb_update_common upd;
        memset(&upd, 0, sizeof(upd));
        uint32_t ioc_sz = _IOC_SIZE(req);
        if (!arg) {
            errno = EFAULT;
            ret = -1;
        } else {
            size_t copy_len = (ioc_sz == 0U || ioc_sz >= sizeof(upd)) ? sizeof(upd) : ioc_sz;
            memcpy(&upd, arg, copy_len);
            g_state.active_fb_driver = KOBO_DRV_MXCFB;
            g_state.event_seq++;
            int exported = 0;
            const char *png_path = get_shim_env("KO_SHIM_PNG_PATH", "KOBO_SHIM_PNG_PATH");
            if (png_path && *png_path) {
                exported = (export_fb_png_locked(fd, png_path) == 0) ? 1 : 0;
            }
            char line[512];
            int n = snprintf(
                line, sizeof(line),
                "{\"seq\":%llu,\"ts_ms\":%llu,\"driver\":\"mxcfb\",\"event\":\"send_update\",\"ioctl\":\"0x%08x\","
                "\"region\":{\"top\":%u,\"left\":%u,\"width\":%u,\"height\":%u},"
                "\"waveform_mode\":%u,\"update_mode\":%u,\"update_marker\":%u,"
                "\"temp\":%d,\"flags\":%u,"
                "\"fb\":{\"width\":%u,\"height\":%u,\"bpp\":%u,\"rotate\":%u},"
                "\"png_exported\":%s}\n",
                (unsigned long long)g_state.event_seq,
                (unsigned long long)now_ms_utc(),
                req,
                upd.update_region.top, upd.update_region.left,
                upd.update_region.width, upd.update_region.height,
                upd.waveform_mode, upd.update_mode, upd.update_marker,
                upd.temp, upd.flags,
                g_state.width, g_state.height, g_state.bpp, g_state.rotate,
                exported ? "true" : "false");
            if (n > 0 && (size_t)n < sizeof(line)) {
                append_log_line(line, (size_t)n);
            }
        }
    } else if (is_fb_wait_submission(req)) {
        uint32_t marker = 0U;
        uint32_t ioc_sz = _IOC_SIZE(req);
        if (arg && (ioc_sz == 0U || ioc_sz >= sizeof(marker))) {
            memcpy(&marker, arg, sizeof(marker));
        }
        g_state.event_seq++;
        char line[256];
        int n = snprintf(
            line, sizeof(line),
            "{\"seq\":%llu,\"ts_ms\":%llu,\"driver\":\"%s\",\"event\":\"wait_submission\","
            "\"ioctl\":\"0x%08x\",\"update_marker\":%u}\n",
            (unsigned long long)g_state.event_seq,
            (unsigned long long)now_ms_utc(),
            active_fb_driver_name_locked(),
            req, marker);
        if (n > 0 && (size_t)n < sizeof(line)) {
            append_log_line(line, (size_t)n);
        }
    } else if (is_fb_wait_complete(req)) {
        uint32_t marker = 0U;
        uint32_t ioc_sz = _IOC_SIZE(req);
        if (arg && (ioc_sz == 0U || ioc_sz >= sizeof(marker))) {
            memcpy(&marker, arg, sizeof(marker));
            if ((_IOC_DIR(req) & _IOC_READ) && ioc_sz >= 8U) {
                uint32_t zero = 0U;
                memcpy((uint8_t *)arg + 4, &zero, sizeof(zero));
            }
        }
        g_state.event_seq++;
        char line[256];
        int n = snprintf(
            line, sizeof(line),
            "{\"seq\":%llu,\"ts_ms\":%llu,\"driver\":\"%s\",\"event\":\"wait_complete\","
            "\"ioctl\":\"0x%08x\",\"update_marker\":%u}\n",
            (unsigned long long)g_state.event_seq,
            (unsigned long long)now_ms_utc(),
            active_fb_driver_name_locked(),
            req, marker);
        if (n > 0 && (size_t)n < sizeof(line)) {
            append_log_line(line, (size_t)n);
        }
    } else if (req == MXCFB_SET_UPDATE_FLAGS_MTK_CMD) {
        if (arg) {
            memcpy(&g_state.mtk_update_flags, arg, sizeof(g_state.mtk_update_flags));
        }
        ret = 0;
    } else if (req == MXCFB_GET_UPDATE_FLAGS_MTK_CMD) {
        if (arg) {
            memcpy(arg, &g_state.mtk_update_flags, sizeof(g_state.mtk_update_flags));
        }
        ret = 0;
    } else if (req == MXCFB_GET_PANEL_INFO_MTK_CMD) {
        if (arg) {
            uint32_t sz = _IOC_SIZE(req);
            if (sz > 0U && sz <= 256U) {
                memset(arg, 0, sz);
            }
        }
        ret = 0;
    } else if (_IOC_TYPE(req) == 'F') {
        uint32_t nr = _IOC_NR(req);
        uint32_t ioc_sz = _IOC_SIZE(req);
        if (nr == 0x31U && arg && (ioc_sz == 0U || ioc_sz >= sizeof(int32_t))) {
            int32_t delay = 0;
            memcpy(arg, &delay, sizeof(delay));
        } else if (nr == 0x2cU && arg && (ioc_sz == 0U || ioc_sz >= sizeof(int32_t))) {
            memcpy(&g_state.eink_temp, arg, sizeof(g_state.eink_temp));
        } else if (nr == 0x38U && arg && (ioc_sz == 0U || ioc_sz >= sizeof(int32_t))) {
            memcpy(arg, &g_state.eink_temp, sizeof(g_state.eink_temp));
        }
        ret = 0;
    } else {
        ret = 0;
    }

    pthread_mutex_unlock(&g_lock);
    return ret;
}

static FILE *shim_fopen_impl(fn_fopen_t real_fn, const char *pathname, const char *mode) {
    resolve_real_syms();
    if (!real_fn) {
        real_fn = g_real_fopen;
    }
    if (!pathname) {
        return real_fn(pathname, mode);
    }
    if (is_forbidden_base_us_path(pathname)) {
        record_base_us_violation("fopen", pathname);
        errno = EACCES;
        return NULL;
    }
    if (strcmp(pathname, "/proc/hwtcon/cmd") == 0) {
        int fd = shim_open_impl(g_real_open, pathname, O_RDWR, 0, 0);
        if (fd < 0) {
            return NULL;
        }
        FILE *fp = fdopen(fd, mode ? mode : "w");
        if (!fp) {
            shim_close_impl(fd);
        }
        return fp;
    }
    if (is_virtual_sunxi_dispdbg(pathname)) {
        return real_fn("/dev/null", mode ? mode : "w");
    }
    char vbuf[256];
    int vlen = build_virtual_ro_file(pathname, vbuf, sizeof(vbuf), NULL);
    if (vlen > 0) {
        int fd = open_unlinked_memfile(vbuf, (size_t)vlen, O_RDONLY);
        if (fd < 0) {
            return NULL;
        }
        FILE *fp = fdopen(fd, "r");
        if (!fp) {
            g_real_close(fd);
        }
        return fp;
    }
    char sb_buf[1024];
    const char *redir = translate_sandbox_path(pathname, sb_buf, sizeof(sb_buf));
    if (redir) {
        return real_fn(redir, mode);
    }
    return real_fn(pathname, mode);
}

static DIR *shim_opendir_impl(const char *name) {
    resolve_real_syms();
    if (!name) {
        return g_real_opendir(name);
    }
    if (is_forbidden_base_us_path(name)) {
        record_base_us_violation("opendir", name);
        errno = EACCES;
        return NULL;
    }
    char sb_buf[1024];
    const char *redir = translate_sandbox_path(name, sb_buf, sizeof(sb_buf));
    if (redir) {
        return g_real_opendir(redir);
    }
    return g_real_opendir(name);
}

static int shim_access_impl(const char *pathname, int mode) {
    resolve_real_syms();
    if (!pathname) {
        return g_real_access(pathname, mode);
    }
    if (is_forbidden_base_us_path(pathname)) {
        record_base_us_violation("access", pathname);
        errno = EACCES;
        return -1;
    }
    if (is_virtual_char_device(pathname) ||
        strcmp(pathname, "/proc/hwtcon/cmd") == 0 ||
        is_virtual_sunxi_dispdbg(pathname)) {
        return 0;
    }
    char vbuf[256];
    if (build_virtual_ro_file(pathname, vbuf, sizeof(vbuf), NULL) > 0) {
        return 0;
    }
    char sb_buf[1024];
    const char *redir = translate_sandbox_path(pathname, sb_buf, sizeof(sb_buf));
    if (redir) {
        return g_real_access(redir, mode);
    }
    return g_real_access(pathname, mode);
}

static int fill_virtual_stat(const char *pathname, struct stat *st) {
    if (!pathname || !st) {
        return 0;
    }
    if (is_virtual_char_device(pathname)) {
        memset(st, 0, sizeof(*st));
        st->st_mode = (mode_t)(S_IFCHR | 0666);
        st->st_nlink = 1;
        return 1;
    }
    if (strcmp(pathname, "/proc/hwtcon/cmd") == 0 || is_virtual_sunxi_dispdbg(pathname)) {
        memset(st, 0, sizeof(*st));
        st->st_mode = (mode_t)(S_IFREG | 0644);
        st->st_nlink = 1;
        return 1;
    }
    char vbuf[256];
    mode_t vmode = (mode_t)(S_IFREG | 0444);
    int vlen = build_virtual_ro_file(pathname, vbuf, sizeof(vbuf), &vmode);
    if (vlen > 0) {
        memset(st, 0, sizeof(*st));
        st->st_mode = vmode;
        st->st_nlink = 1;
        st->st_size = (off_t)vlen;
        return 1;
    }
    return 0;
}

static int shim_stat_common(const char *op, const char *pathname, struct stat *buf,
                            int use_lstat, int xstat_ver) {
    resolve_real_syms();
    if (!pathname) {
        errno = EFAULT;
        return -1;
    }
    if (is_forbidden_base_us_path(pathname)) {
        record_base_us_violation(op, pathname);
        errno = EACCES;
        return -1;
    }
    if (fill_virtual_stat(pathname, buf)) {
        return 0;
    }
    char sb_buf[1024];
    const char *redir = translate_sandbox_path(pathname, sb_buf, sizeof(sb_buf));
    const char *target = redir ? redir : pathname;

    if (xstat_ver >= 0) {
        fn_xstat_t xfn = use_lstat ? g_real_lxstat : g_real_xstat;
        if (xfn) {
            return xfn(xstat_ver, target, buf);
        }
    }
    fn_stat_t sfn = use_lstat ? g_real_lstat : g_real_stat;
    if (sfn) {
        return sfn(target, buf);
    }
    errno = ENOSYS;
    return -1;
}

#if defined(__GLIBC__)
static int shim_stat64_common(const char *op, const char *pathname, struct stat64 *buf,
                              int use_lstat, int xstat_ver) {
    resolve_real_syms();
    if (!pathname) {
        errno = EFAULT;
        return -1;
    }
    if (is_forbidden_base_us_path(pathname)) {
        record_base_us_violation(op, pathname);
        errno = EACCES;
        return -1;
    }
    struct stat vst;
    if (fill_virtual_stat(pathname, &vst)) {
        memset(buf, 0, sizeof(*buf));
        buf->st_mode  = vst.st_mode;
        buf->st_nlink = vst.st_nlink;
        buf->st_size  = (off64_t)vst.st_size;
        return 0;
    }
    char sb_buf[1024];
    const char *redir = translate_sandbox_path(pathname, sb_buf, sizeof(sb_buf));
    const char *target = redir ? redir : pathname;

    if (xstat_ver >= 0) {
        fn_xstat64_t xfn = use_lstat ? g_real_lxstat64 : g_real_xstat64;
        if (xfn) {
            return xfn(xstat_ver, target, buf);
        }
    }
    fn_stat64_t sfn = use_lstat ? g_real_lstat64 : g_real_stat64;
    if (sfn) {
        return sfn(target, buf);
    }
    errno = ENOSYS;
    return -1;
}
#endif

static int shim_unlink_impl(const char *pathname) {
    resolve_real_syms();
    if (pathname && pathname[0] == '/' && pathname[1] == 'm') {
        if (is_forbidden_base_us_path(pathname)) {
            record_base_us_violation("unlink", pathname);
            errno = EACCES;
            return -1;
        }
        char sb_buf[1024];
        const char *redir = translate_sandbox_path(pathname, sb_buf, sizeof(sb_buf));
        if (redir) {
            return g_real_unlink(redir);
        }
    }
    return g_real_unlink(pathname);
}

static int shim_remove_impl(const char *pathname) {
    resolve_real_syms();
    if (pathname && pathname[0] == '/' && pathname[1] == 'm') {
        if (is_forbidden_base_us_path(pathname)) {
            record_base_us_violation("remove", pathname);
            errno = EACCES;
            return -1;
        }
        char sb_buf[1024];
        const char *redir = translate_sandbox_path(pathname, sb_buf, sizeof(sb_buf));
        if (redir) {
            return g_real_remove(redir);
        }
    }
    return g_real_remove(pathname);
}

static int shim_rmdir_impl(const char *pathname) {
    resolve_real_syms();
    if (pathname && pathname[0] == '/' && pathname[1] == 'm') {
        if (is_forbidden_base_us_path(pathname)) {
            record_base_us_violation("rmdir", pathname);
            errno = EACCES;
            return -1;
        }
        char sb_buf[1024];
        const char *redir = translate_sandbox_path(pathname, sb_buf, sizeof(sb_buf));
        if (redir) {
            return g_real_rmdir(redir);
        }
    }
    return g_real_rmdir(pathname);
}

static int shim_rename_impl(const char *oldpath, const char *newpath) {
    resolve_real_syms();
    if (oldpath && is_forbidden_base_us_path(oldpath)) {
        record_base_us_violation("rename", oldpath);
        errno = EACCES;
        return -1;
    }
    if (newpath && is_forbidden_base_us_path(newpath)) {
        record_base_us_violation("rename", newpath);
        errno = EACCES;
        return -1;
    }
    char old_buf[1024];
    char new_buf[1024];
    const char *old_redir = translate_sandbox_path(oldpath, old_buf, sizeof(old_buf));
    const char *new_redir = translate_sandbox_path(newpath, new_buf, sizeof(new_buf));
    return g_real_rename(old_redir ? old_redir : oldpath, new_redir ? new_redir : newpath);
}

static int shim_mkdir_impl(const char *pathname, mode_t mode) {
    resolve_real_syms();
    if (pathname && pathname[0] == '/' && pathname[1] == 'm') {
        if (is_forbidden_base_us_path(pathname)) {
            record_base_us_violation("mkdir", pathname);
            errno = EACCES;
            return -1;
        }
        char sb_buf[1024];
        const char *redir = translate_sandbox_path(pathname, sb_buf, sizeof(sb_buf));
        if (redir) {
            return g_real_mkdir(redir, mode);
        }
    }
    return g_real_mkdir(pathname, mode);
}

static void *shim_mmap_impl(void *addr, size_t length, int prot, int flags, int fd, off_t offset) {
    resolve_real_syms();
    void *ptr = g_real_mmap(addr, length, prot, flags, fd, offset);
    if (ptr != MAP_FAILED && fd >= 0) {
        pthread_mutex_lock(&g_lock);
        if (lookup_fd_locked(fd) == KOBO_FD_FB) {
            track_map_locked(ptr, length, offset, fd);
        }
        pthread_mutex_unlock(&g_lock);
    }
    return ptr;
}

#if defined(__GLIBC__)
static void *shim_mmap64_impl(void *addr, size_t length, int prot, int flags, int fd, off64_t offset) {
    resolve_real_syms();
    void *ptr = g_real_mmap64
        ? g_real_mmap64(addr, length, prot, flags, fd, offset)
        : g_real_mmap(addr, length, prot, flags, fd, (off_t)offset);
    if (ptr != MAP_FAILED && fd >= 0) {
        pthread_mutex_lock(&g_lock);
        if (lookup_fd_locked(fd) == KOBO_FD_FB) {
            track_map_locked(ptr, length, (off_t)offset, fd);
        }
        pthread_mutex_unlock(&g_lock);
    }
    return ptr;
}
#endif

static int shim_munmap_impl(void *addr, size_t length) {
    resolve_real_syms();
    pthread_mutex_lock(&g_lock);
    untrack_map_locked(addr);
    pthread_mutex_unlock(&g_lock);
    return g_real_munmap(addr, length);
}

/*
 * Work around QEMU 7.2 linux-user target_mremap() shrink over-unmap bug:
 * when LuaJIT's lj_alloc shrinks a heap segment via mremap(old, old_sz, new_sz < old_sz, 0),
 * QEMU 7.2 marks [old + new_sz, old + new_sz + old_sz) PROT_NONE, silently clobbering
 * unrelated adjacent live mmap allocations (e.g. BlitBuffer canvases) with SEGV_ACCERR.
 * Faithful Linux kernel shrink semantics (mm/mremap.c do_mremap) is exact tail munmap().
 */
static void *shim_mremap_impl(void *old_address, size_t old_size, size_t new_size,
                              int flags, void *new_address) {
    resolve_real_syms();
    long ps_raw = sysconf(_SC_PAGESIZE);
    size_t ps = (ps_raw > 0) ? (size_t)ps_raw : 4096U;
    if (old_address != NULL && old_address != MAP_FAILED &&
        ((uintptr_t)old_address & (ps - 1U)) == 0U &&
        new_size > 0U && new_size < old_size &&
        (flags & MREMAP_FIXED) == 0 &&
        old_size <= SIZE_MAX - (ps - 1U)) {
        size_t old_aligned = (old_size + (ps - 1U)) & ~(ps - 1U);
        size_t new_aligned = (new_size + (ps - 1U)) & ~(ps - 1U);
        if (old_aligned > new_aligned) {
            if (g_real_munmap((uint8_t *)old_address + new_aligned, old_aligned - new_aligned) != 0) {
                return MAP_FAILED;
            }
        }
        return old_address;
    }
    if (!g_real_mremap) {
        errno = ENOSYS;
        return MAP_FAILED;
    }
    if ((flags & MREMAP_FIXED) != 0) {
        return g_real_mremap(old_address, old_size, new_size, flags, new_address);
    }
    return g_real_mremap(old_address, old_size, new_size, flags);
}

/* ---- Exported LD_PRELOAD interposers ---- */

#ifndef KOBO_SHIM_SELFTEST_MAIN

int open(const char *pathname, int flags, ...) {
    resolve_real_syms();
    mode_t mode = 0;
    int has_mode = 0;
    if ((flags & O_CREAT) != 0
#ifdef O_TMPFILE
        || (flags & O_TMPFILE) == O_TMPFILE
#endif
    ) {
        va_list ap;
        va_start(ap, flags);
        mode = (mode_t)va_arg(ap, unsigned int);
        va_end(ap);
        has_mode = 1;
    }
    return shim_open_impl(g_real_open, pathname, flags, has_mode, mode);
}

#if defined(__GLIBC__)
int open64(const char *pathname, int flags, ...) {
    resolve_real_syms();
    mode_t mode = 0;
    int has_mode = 0;
    if ((flags & O_CREAT) != 0
#ifdef O_TMPFILE
        || (flags & O_TMPFILE) == O_TMPFILE
#endif
    ) {
        va_list ap;
        va_start(ap, flags);
        mode = (mode_t)va_arg(ap, unsigned int);
        va_end(ap);
        has_mode = 1;
    }
    return shim_open_impl(g_real_open64, pathname, flags, has_mode, mode);
}
#endif

int close(int fd) {
    return shim_close_impl(fd);
}

ssize_t write(int fd, const void *buf, size_t count) {
    return shim_write_impl(fd, buf, count);
}

int ioctl(int fd, unsigned long request, ...) {
    va_list ap;
    va_start(ap, request);
    void *arg = va_arg(ap, void *);
    va_end(ap);
    return shim_ioctl_impl(fd, request, arg);
}

FILE *fopen(const char *pathname, const char *mode) {
    return shim_fopen_impl(g_real_fopen, pathname, mode);
}

#if defined(__GLIBC__)
FILE *fopen64(const char *pathname, const char *mode) {
    return shim_fopen_impl(g_real_fopen64 ? g_real_fopen64 : g_real_fopen, pathname, mode);
}
#endif

int fclose(FILE *fp) {
    return shim_fclose_impl(fp);
}

DIR *opendir(const char *name) {
    return shim_opendir_impl(name);
}

int access(const char *pathname, int mode) {
    return shim_access_impl(pathname, mode);
}

#if !defined(__GLIBC__) || (__GLIBC__ > 2) || (__GLIBC__ == 2 && __GLIBC_MINOR__ >= 33)
int stat(const char *pathname, struct stat *statbuf) {
    return shim_stat_common("stat", pathname, statbuf, 0, -1);
}

int lstat(const char *pathname, struct stat *statbuf) {
    return shim_stat_common("lstat", pathname, statbuf, 1, -1);
}
#endif

#if defined(__GLIBC__)
int __xstat(int ver, const char *pathname, struct stat *statbuf) {
    return shim_stat_common("__xstat", pathname, statbuf, 0, ver);
}

int __lxstat(int ver, const char *pathname, struct stat *statbuf) {
    return shim_stat_common("__lxstat", pathname, statbuf, 1, ver);
}

#if (__GLIBC__ > 2) || (__GLIBC__ == 2 && __GLIBC_MINOR__ >= 33)
int stat64(const char *pathname, struct stat64 *statbuf) {
    return shim_stat64_common("stat64", pathname, statbuf, 0, -1);
}

int lstat64(const char *pathname, struct stat64 *statbuf) {
    return shim_stat64_common("lstat64", pathname, statbuf, 1, -1);
}
#endif

int __xstat64(int ver, const char *pathname, struct stat64 *statbuf) {
    return shim_stat64_common("__xstat64", pathname, statbuf, 0, ver);
}

int __lxstat64(int ver, const char *pathname, struct stat64 *statbuf) {
    return shim_stat64_common("__lxstat64", pathname, statbuf, 1, ver);
}
#endif

int unlink(const char *pathname) {
    return shim_unlink_impl(pathname);
}

int remove(const char *pathname) {
    return shim_remove_impl(pathname);
}

int rmdir(const char *pathname) {
    return shim_rmdir_impl(pathname);
}

int rename(const char *oldpath, const char *newpath) {
    return shim_rename_impl(oldpath, newpath);
}

int mkdir(const char *pathname, mode_t mode) {
    return shim_mkdir_impl(pathname, mode);
}

void *mmap(void *addr, size_t length, int prot, int flags, int fd, off_t offset) {
    return shim_mmap_impl(addr, length, prot, flags, fd, offset);
}

#if defined(__GLIBC__)
void *mmap64(void *addr, size_t length, int prot, int flags, int fd, off64_t offset) {
    return shim_mmap64_impl(addr, length, prot, flags, fd, offset);
}
#endif

int munmap(void *addr, size_t length) {
    return shim_munmap_impl(addr, length);
}

void *mremap(void *old_address, size_t old_size, size_t new_size, int flags, ...) {
    void *new_address = NULL;
    if ((flags & MREMAP_FIXED) != 0) {
        va_list ap;
        va_start(ap, flags);
        new_address = va_arg(ap, void *);
        va_end(ap);
    }
    return shim_mremap_impl(old_address, old_size, new_size, flags, new_address);
}

#else /* KOBO_SHIM_SELFTEST_MAIN */

/* ---- Built-in ASan/UBSan self-test (8/16/32bpp + mxcfb/hwtcon/sunxi + virtualization + /mnt/base-us trap) ---- */

static uint32_t get_be32(const uint8_t *p) {
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) |
           ((uint32_t)p[2] << 8)  | (uint32_t)p[3];
}

static int verify_png_pixels(const char *path, uint32_t exp_w, uint32_t exp_h,
                             const uint8_t exp_rgb[][3], size_t num_px) {
    FILE *fp = fopen(path, "rb");
    if (!fp) {
        fprintf(stderr, "FAIL: cannot open PNG %s\n", path);
        return -1;
    }
    fseek(fp, 0, SEEK_END);
    long fsz = ftell(fp);
    fseek(fp, 0, SEEK_SET);
    if (fsz < 33) {
        fclose(fp);
        fprintf(stderr, "FAIL: PNG too small (%ld)\n", fsz);
        return -1;
    }
    uint8_t *buf = (uint8_t *)malloc((size_t)fsz);
    if (!buf || fread(buf, 1, (size_t)fsz, fp) != (size_t)fsz) {
        free(buf);
        fclose(fp);
        return -1;
    }
    fclose(fp);

    static const uint8_t sig[8] = {137, 80, 78, 71, 13, 10, 26, 10};
    if (memcmp(buf, sig, 8) != 0) {
        free(buf);
        fprintf(stderr, "FAIL: bad PNG signature\n");
        return -1;
    }

    uint8_t *zstream = (uint8_t *)malloc((size_t)fsz);
    size_t zlen = 0;
    int seen_ihdr = 0, seen_iend = 0;
    size_t pos = 8;

    pthread_mutex_lock(&g_lock);
    crc32_init_locked();
    pthread_mutex_unlock(&g_lock);

    while (pos + 12 <= (size_t)fsz) {
        uint32_t clen = get_be32(buf + pos);
        const uint8_t *ctype = buf + pos + 4;
        if (pos + 12 + clen > (size_t)fsz) {
            fprintf(stderr, "FAIL: truncated PNG chunk\n");
            free(zstream);
            free(buf);
            return -1;
        }
        const uint8_t *cdata = buf + pos + 8;
        uint32_t got_crc = get_be32(cdata + clen);
        uint32_t exp_crc = crc32_update(0xFFFFFFFFU, ctype, 4 + clen) ^ 0xFFFFFFFFU;
        if (got_crc != exp_crc) {
            fprintf(stderr, "FAIL: CRC mismatch in %.4s\n", (const char *)ctype);
            free(zstream);
            free(buf);
            return -1;
        }
        if (memcmp(ctype, "IHDR", 4) == 0 && clen == 13) {
            uint32_t w = get_be32(cdata + 0);
            uint32_t h = get_be32(cdata + 4);
            if (w != exp_w || h != exp_h || cdata[8] != 8 || cdata[9] != 2) {
                fprintf(stderr, "FAIL: IHDR mismatch got %ux%u d=%u ct=%u\n", w, h, cdata[8], cdata[9]);
                free(zstream);
                free(buf);
                return -1;
            }
            seen_ihdr = 1;
        } else if (memcmp(ctype, "IDAT", 4) == 0) {
            memcpy(zstream + zlen, cdata, clen);
            zlen += clen;
        } else if (memcmp(ctype, "IEND", 4) == 0) {
            seen_iend = 1;
        }
        pos += 12 + clen;
    }
    free(buf);

    if (!seen_ihdr || !seen_iend || zlen < 6 || zstream[0] != 0x78 || zstream[1] != 0x01) {
        fprintf(stderr, "FAIL: missing PNG chunks or bad zlib header\n");
        free(zstream);
        return -1;
    }

    size_t expected_raw = (size_t)exp_h * (1U + (size_t)exp_w * 3U);
    uint8_t *raw = (uint8_t *)malloc(expected_raw);
    size_t raw_off = 0, zp = 2;
    int final_seen = 0;
    while (zp + 5 <= zlen - 4 && !final_seen) {
        uint8_t hdr = zstream[zp];
        uint16_t blen = (uint16_t)zstream[zp + 1] | ((uint16_t)zstream[zp + 2] << 8);
        uint16_t nlen = (uint16_t)zstream[zp + 3] | ((uint16_t)zstream[zp + 4] << 8);
        if ((hdr & 0xFEU) != 0 || ((unsigned)blen + (unsigned)nlen) != 0xFFFFU || zp + 5 + blen > zlen - 4 ||
            raw_off + blen > expected_raw) {
            fprintf(stderr, "FAIL: invalid stored DEFLATE block\n");
            free(raw);
            free(zstream);
            return -1;
        }
        memcpy(raw + raw_off, zstream + zp + 5, blen);
        raw_off += blen;
        zp += 5 + blen;
        final_seen = (hdr & 1U) != 0;
    }

    uint32_t s1 = 1U, s2 = 0U;
    for (size_t i = 0; i < raw_off; i++) {
        s1 = (s1 + raw[i]) % 65521U;
        s2 = (s2 + s1) % 65521U;
    }
    uint32_t got_adler = get_be32(zstream + zlen - 4);
    free(zstream);
    if (!final_seen || raw_off != expected_raw || got_adler != ((s2 << 16) | s1)) {
        fprintf(stderr, "FAIL: DEFLATE length/Adler32 mismatch\n");
        free(raw);
        return -1;
    }

    if (raw[0] != 0) {
        fprintf(stderr, "FAIL: unexpected PNG filter byte %u\n", raw[0]);
        free(raw);
        return -1;
    }
    for (size_t i = 0; i < num_px; i++) {
        const uint8_t *px = raw + 1 + i * 3;
        if (px[0] != exp_rgb[i][0] || px[1] != exp_rgb[i][1] || px[2] != exp_rgb[i][2]) {
            fprintf(stderr, "FAIL: pixel %zu mismatch got (%u,%u,%u) exp (%u,%u,%u)\n",
                    i, px[0], px[1], px[2], exp_rgb[i][0], exp_rgb[i][1], exp_rgb[i][2]);
            free(raw);
            return -1;
        }
    }
    free(raw);
    return 0;
}

static void *stress_worker(void *arg) {
    int tid = *(int *)arg;
    for (int i = 0; i < 16; i++) {
        int fd = shim_open_impl(open, "/dev/fb0", O_RDWR, 0, 0);
        if (fd < 0) {
            return (void *)(intptr_t)-1;
        }
        struct fb_var_screeninfo var;
        struct fb_fix_screeninfo fix;
        if (shim_ioctl_impl(fd, FBIOGET_VSCREENINFO, &var) != 0 ||
            shim_ioctl_impl(fd, FBIOGET_FSCREENINFO, &fix) != 0) {
            shim_close_impl(fd);
            return (void *)(intptr_t)-2;
        }
        struct mxcfb_update_common upd;
        memset(&upd, 0, sizeof(upd));
        upd.update_region.top    = (uint32_t)(tid * 4);
        upd.update_region.left   = (uint32_t)(i * 2);
        upd.update_region.width  = 8;
        upd.update_region.height = 8;
        upd.waveform_mode = 2;
        upd.update_mode   = 0;
        upd.update_marker = (uint32_t)(tid * 100 + i + 1);
        if (shim_ioctl_impl(fd, 0x4044462eUL, &upd) != 0 ||
            shim_ioctl_impl(fd, 0x4004462fUL, &upd.update_marker) != 0) {
            shim_close_impl(fd);
            return (void *)(intptr_t)-3;
        }
        shim_close_impl(fd);
    }
    return NULL;
}

int main(void) {
    char tmp_dir[] = "/tmp/kobo_shim_selftest_XXXXXX";
    if (!mkdtemp(tmp_dir)) {
        perror("mkdtemp");
        return 1;
    }
    char fb_path[512], png32_path[512], png16_path[512], png8_path[512];
    char png_hw_path[512], png_sunxi_path[512], log_path[512], v_log_path[512];
    char sb_us[512], sb_us_file[600];
    snprintf(fb_path, sizeof(fb_path), "%s/fb0.raw", tmp_dir);
    snprintf(png32_path, sizeof(png32_path), "%s/out32.png", tmp_dir);
    snprintf(png16_path, sizeof(png16_path), "%s/out16.png", tmp_dir);
    snprintf(png8_path, sizeof(png8_path), "%s/out8.png", tmp_dir);
    snprintf(png_hw_path, sizeof(png_hw_path), "%s/out_hwtcon.png", tmp_dir);
    snprintf(png_sunxi_path, sizeof(png_sunxi_path), "%s/out_sunxi.png", tmp_dir);
    snprintf(log_path, sizeof(log_path), "%s/events.jsonl", tmp_dir);
    snprintf(v_log_path, sizeof(v_log_path), "%s/violations.jsonl", tmp_dir);
    snprintf(sb_us, sizeof(sb_us), "%s/mnt_us", tmp_dir);
    snprintf(sb_us_file, sizeof(sb_us_file), "%s/hello.txt", sb_us);
    if (mkdir(sb_us, 0755) != 0) {
        perror("mkdir sb_us");
        return 1;
    }

    setenv("KOBO_SHIM_FB_FILE", fb_path, 1);
    setenv("KOBO_SHIM_LOG_JSON", log_path, 1);
    setenv("KO_SHIM_VIOLATION_LOG", v_log_path, 1);
    unsetenv("KO_SHIM_WIDTH");
    unsetenv("KO_SHIM_HEIGHT");
    unsetenv("KO_SHIM_BPP");
    unsetenv("KO_SHIM_PNG_PATH");
    unsetenv("KO_SHIM_PIXEL_ORDER");
    unsetenv("KO_SHIM_DEVICE_FLAVOR");
    unsetenv("KO_SHIM_USID");
    unsetenv("KO_SHIM_FORBID_BASE_US_FATAL");
    unsetenv("KOBO_SHIM_WIDTH");
    unsetenv("KOBO_SHIM_HEIGHT");
    unsetenv("KOBO_SHIM_BPP");
    unsetenv("KOBO_SHIM_PNG_PATH");

    /* 1. Default 1404x1872x32 geometry + /dev/ntx_io check */
    int fd0 = shim_open_impl(open, "/dev/fb0", O_RDWR, 0, 0);
    if (fd0 < 0) {
        fprintf(stderr, "FAIL: default open /dev/fb0\n");
        return 1;
    }
    struct fb_var_screeninfo v0;
    struct fb_fix_screeninfo f0;
    if (shim_ioctl_impl(fd0, FBIOGET_VSCREENINFO, &v0) != 0 ||
        shim_ioctl_impl(fd0, FBIOGET_FSCREENINFO, &f0) != 0) {
        fprintf(stderr, "FAIL: default screeninfo ioctl\n");
        return 1;
    }
    if (v0.xres != 1404U || v0.yres != 1872U || v0.bits_per_pixel != 32U ||
        v0.blue.offset != 0U || v0.green.offset != 8U || v0.red.offset != 16U ||
        v0.transp.offset != 24U || strcmp(f0.id, "mxc_epdc_fb") != 0 ||
        f0.line_length != 1404U * 4U || f0.smem_len != 1404U * 1872U * 4U) {
        fprintf(stderr, "FAIL: default 1404x1872x32 fields mismatch\n");
        return 1;
    }
    if (shim_ioctl_impl(fd0, FBIOGET_VSCREENINFO, NULL) != -1 || errno != EFAULT) {
        fprintf(stderr, "FAIL: NULL arg did not return EFAULT\n");
        return 1;
    }
    shim_close_impl(fd0);

    int ntx_fd = shim_open_impl(open, "/dev/ntx_io", O_RDWR, 0, 0);
    if (ntx_fd < 0 || shim_ioctl_impl(ntx_fd, 0x40044e01UL, (void *)(uintptr_t)50) != 0) {
        fprintf(stderr, "FAIL: /dev/ntx_io open/ioctl\n");
        return 1;
    }
    shim_close_impl(ntx_fd);

    /* 2. 32bpp BGRA pixel-exact export + partial/full update + wait_complete */
    setenv("KOBO_SHIM_WIDTH", "160", 1);
    setenv("KOBO_SHIM_HEIGHT", "160", 1); /* >65535 raw bytes to exercise multi-block DEFLATE */
    setenv("KOBO_SHIM_BPP", "32", 1);
    setenv("KOBO_SHIM_PNG_PATH", png32_path, 1);

    int fd32 = shim_open_impl(open, "/dev/fb0", O_RDWR, 0, 0);
    if (fd32 < 0) {
        fprintf(stderr, "FAIL: open 32bpp\n");
        return 1;
    }
    struct fb_fix_screeninfo f32;
    shim_ioctl_impl(fd32, FBIOGET_FSCREENINFO, &f32);
    uint8_t *p32 = (uint8_t *)shim_mmap_impl(NULL, f32.smem_len, PROT_READ | PROT_WRITE, MAP_SHARED, fd32, 0);
    if (p32 == MAP_FAILED || p32[0] != 0xFF || p32[f32.smem_len - 1] != 0xFF) {
        fprintf(stderr, "FAIL: mmap 32bpp initial white check\n");
        return 1;
    }
    const uint8_t bgra_px[6][4] = {
        {0x00, 0x00, 0xFF, 0xFF},
        {0x00, 0xFF, 0x00, 0xFF},
        {0xFF, 0x00, 0x00, 0xFF},
        {0x00, 0x00, 0x00, 0xFF},
        {0xFF, 0xFF, 0xFF, 0xFF},
        {0x56, 0x34, 0x12, 0xFF}
    };
    const uint8_t exp_rgb32[6][3] = {
        {255, 0, 0}, {0, 255, 0}, {0, 0, 255},
        {0, 0, 0}, {255, 255, 255}, {0x12, 0x34, 0x56}
    };
    memcpy(p32, bgra_px, sizeof(bgra_px));

    struct mxcfb_update_common u_part = {{0, 0, 32, 16}, 2, 0, 10, 4097, 0};
    struct mxcfb_update_common u_full = {{0, 0, 160, 160}, 2, 1, 11, 4097, 0};
    if (shim_ioctl_impl(fd32, 0x4044462eUL, &u_part) != 0 ||
        shim_ioctl_impl(fd32, 0x4048462eUL, &u_full) != 0 ||
        shim_ioctl_impl(fd32, 0x4004462fUL, &u_full.update_marker) != 0) {
        fprintf(stderr, "FAIL: 32bpp mxcfb ioctl\n");
        return 1;
    }
    if (verify_png_pixels(png32_path, 160, 160, exp_rgb32, 6) != 0) {
        return 1;
    }
    shim_munmap_impl(p32, f32.smem_len);
    shim_close_impl(fd32);

    /* 3. 16bpp RGB565 pixel-exact export + FBIOPUT_VSCREENINFO + mmap64/open64 check */
    setenv("KOBO_SHIM_WIDTH", "64", 1);
    setenv("KOBO_SHIM_HEIGHT", "48", 1);
    setenv("KOBO_SHIM_BPP", "16", 1);
    setenv("KOBO_SHIM_PNG_PATH", png16_path, 1);

#if defined(__GLIBC__)
    int fd16 = shim_open_impl(open64, "/dev/fb0", O_RDWR, 0, 0);
#else
    int fd16 = shim_open_impl(open, "/dev/fb0", O_RDWR, 0, 0);
#endif
    struct fb_var_screeninfo v16;
    struct fb_fix_screeninfo f16;
    shim_ioctl_impl(fd16, FBIOGET_VSCREENINFO, &v16);
    shim_ioctl_impl(fd16, FBIOGET_FSCREENINFO, &f16);
    if (v16.bits_per_pixel != 16U || v16.blue.offset != 0U || v16.blue.length != 5U ||
        v16.green.offset != 5U || v16.green.length != 6U ||
        v16.red.offset != 11U || v16.red.length != 5U || f16.line_length != 128U) {
        fprintf(stderr, "FAIL: 16bpp screeninfo mismatch\n");
        return 1;
    }
    v16.rotate = 1U;
    if (shim_ioctl_impl(fd16, FBIOPUT_VSCREENINFO, &v16) != 0) {
        fprintf(stderr, "FAIL: FBIOPUT_VSCREENINFO\n");
        return 1;
    }
#if defined(__GLIBC__)
    uint8_t *p16 = (uint8_t *)shim_mmap64_impl(NULL, f16.smem_len, PROT_READ | PROT_WRITE, MAP_SHARED, fd16, 0);
#else
    uint8_t *p16 = (uint8_t *)shim_mmap_impl(NULL, f16.smem_len, PROT_READ | PROT_WRITE, MAP_SHARED, fd16, 0);
#endif
    if (p16 == MAP_FAILED) {
        fprintf(stderr, "FAIL: mmap 16bpp\n");
        return 1;
    }
    const uint16_t rgb565_px[6] = {
        0xF800U, 0x07E0U, 0x001FU, 0x0000U, 0xFFFFU,
        (uint16_t)((20U << 11) | (10U << 5) | 5U)
    };
    for (int i = 0; i < 6; i++) {
        p16[i * 2 + 0] = (uint8_t)(rgb565_px[i] & 0xFFU);
        p16[i * 2 + 1] = (uint8_t)((rgb565_px[i] >> 8) & 0xFFU);
    }
    const uint8_t exp_rgb16[6][3] = {
        {255, 0, 0}, {0, 255, 0}, {0, 0, 255},
        {0, 0, 0}, {255, 255, 255}, {165, 40, 41}
    };
    struct mxcfb_update_common u16 = {{0, 0, 64, 48}, 2, 1, 20, 4097, 0};
    struct { uint32_t marker; uint32_t collision; } wait_v3 = {20, 99};
    int32_t pwrdown = -1;
    uint32_t auto_mode = 1U;
    if (shim_ioctl_impl(fd16, 0x4040462eUL, &u16) != 0 ||
        shim_ioctl_impl(fd16, 0x404c462eUL, &u16) != 0 ||
        shim_ioctl_impl(fd16, 0xc0084635UL, &wait_v3) != 0 || wait_v3.collision != 0U ||
        shim_ioctl_impl(fd16, (unsigned long)_IOR('F', 0x31, int32_t), &pwrdown) != 0 || pwrdown != 0 ||
        shim_ioctl_impl(fd16, (unsigned long)_IOW('F', 0x2d, uint32_t), &auto_mode) != 0) {
        fprintf(stderr, "FAIL: 16bpp mxcfb ioctl\n");
        return 1;
    }
    if (verify_png_pixels(png16_path, 64, 48, exp_rgb16, 6) != 0) {
        return 1;
    }
    shim_munmap_impl(p16, f16.smem_len);
    if (shim_ioctl_impl(fd16, 0x4044462eUL, &u16) != 0 ||
        verify_png_pixels(png16_path, 64, 48, exp_rgb16, 6) != 0) {
        fprintf(stderr, "FAIL: pread fallback PNG export\n");
        return 1;
    }
    shim_close_impl(fd16);

    /* 4. 8bpp grayscale (KO_SHIM_BPP=8) + exact gray PNG export */
    setenv("KO_SHIM_WIDTH", "64", 1);
    setenv("KO_SHIM_HEIGHT", "48", 1);
    setenv("KO_SHIM_BPP", "8", 1);
    setenv("KO_SHIM_PNG_PATH", png8_path, 1);

    int fd8 = shim_open_impl(open, "/dev/fb0", O_RDWR, 0, 0);
    if (fd8 < 0) {
        fprintf(stderr, "FAIL: open 8bpp\n");
        return 1;
    }
    struct fb_var_screeninfo v8;
    struct fb_fix_screeninfo f8;
    shim_ioctl_impl(fd8, FBIOGET_VSCREENINFO, &v8);
    shim_ioctl_impl(fd8, FBIOGET_FSCREENINFO, &f8);
    if (v8.bits_per_pixel != 8U || v8.grayscale != 1U ||
        v8.red.length != 8U || v8.green.length != 8U || v8.blue.length != 8U ||
        f8.line_length != 64U || f8.smem_len != 64U * 48U) {
        fprintf(stderr, "FAIL: 8bpp screeninfo mismatch\n");
        return 1;
    }
    uint8_t *p8 = (uint8_t *)shim_mmap_impl(NULL, f8.smem_len, PROT_READ | PROT_WRITE, MAP_SHARED, fd8, 0);
    if (p8 == MAP_FAILED) {
        fprintf(stderr, "FAIL: mmap 8bpp\n");
        return 1;
    }
    const uint8_t gray_px[5] = {0, 64, 128, 200, 255};
    memcpy(p8, gray_px, sizeof(gray_px));
    const uint8_t exp_rgb8[5][3] = {
        {0, 0, 0}, {64, 64, 64}, {128, 128, 128}, {200, 200, 200}, {255, 255, 255}
    };
    struct mxcfb_update_common u8 = {{0, 0, 64, 48}, 2, 1, 30, 4097, 0};
    if (shim_ioctl_impl(fd8, 0x4048462eUL, &u8) != 0 ||
        verify_png_pixels(png8_path, 64, 48, exp_rgb8, 5) != 0) {
        fprintf(stderr, "FAIL: 8bpp mxcfb PNG export\n");
        return 1;
    }
    shim_munmap_impl(p8, f8.smem_len);
    shim_close_impl(fd8);

    /* 5. Kobo MTK HWTCON ioctls + /proc/hwtcon/cmd open/write */
    setenv("KO_SHIM_BPP", "32", 1);
    setenv("KO_SHIM_PNG_PATH", png_hw_path, 1);
    setenv("KO_SHIM_DEVICE_FLAVOR", "kobo_monza", 1);

    int hcmd_fd = shim_open_impl(open, "/proc/hwtcon/cmd", O_WRONLY | O_CLOEXEC, 0, 0);
    if (hcmd_fd < 0 || shim_write_impl(hcmd_fd, "fiti_power 1", 12) != 12) {
        fprintf(stderr, "FAIL: /proc/hwtcon/cmd write\n");
        return 1;
    }
    shim_close_impl(hcmd_fd);

    /* 5b. fopen("/proc/hwtcon/cmd") -> fputs -> fclose must NOT leak KOBO_FD_HWTCON_CMD to subsequent regular writes */
    {
        FILE *hfp = shim_fopen_impl(fopen, "/proc/hwtcon/cmd", "w");
        if (!hfp) {
            fprintf(stderr, "FAIL: fopen /proc/hwtcon/cmd\n");
            return 1;
        }
        (void)fputs("fiti_power 1\n", hfp);
        if (shim_fclose_impl(hfp) != 0 || __sync_fetch_and_add(&g_hwtcon_cmd_fd_count, 0) != 0) {
            fprintf(stderr, "FAIL: fclose /proc/hwtcon/cmd leaked hwtcon fd tracking\n");
            return 1;
        }
        char reg_path[600];
        snprintf(reg_path, sizeof(reg_path), "%s/after_hwtcon_fclose.txt", tmp_dir);
        int rfd = shim_open_impl(open, reg_path, O_WRONLY | O_CREAT | O_TRUNC, 1, 0644);
        if (rfd < 0 || shim_write_impl(rfd, "REAL_BYTES_OK", 13) != 13) {
            fprintf(stderr, "FAIL: write regular file after hwtcon fclose\n");
            if (rfd >= 0) shim_close_impl(rfd);
            return 1;
        }
        shim_close_impl(rfd);
        FILE *chk = fopen(reg_path, "rb");
        char rbuf[32] = {0};
        size_t rn = chk ? fread(rbuf, 1, sizeof(rbuf) - 1, chk) : 0U;
        if (chk) fclose(chk);
        unlink(reg_path);
        if (rn != 13U || strcmp(rbuf, "REAL_BYTES_OK") != 0) {
            fprintf(stderr, "FAIL: regular file bytes swallowed after hwtcon fclose (got %zu '%s')\n", rn, rbuf);
            return 1;
        }
    }

    int fdhw = shim_open_impl(open, "/dev/fb0", O_RDWR, 0, 0);
    struct fb_fix_screeninfo fhw;
    shim_ioctl_impl(fdhw, FBIOGET_FSCREENINFO, &fhw);
    uint8_t *phw = (uint8_t *)shim_mmap_impl(NULL, fhw.smem_len, PROT_READ | PROT_WRITE, MAP_SHARED, fdhw, 0);
    if (phw == MAP_FAILED) {
        fprintf(stderr, "FAIL: mmap hwtcon\n");
        return 1;
    }
    memcpy(phw, bgra_px, sizeof(bgra_px));
    struct hwtcon_update_data_shim hw_upd = {{0, 0, 64, 48}, 10, 1, 41, 1, 0x102};
    uint32_t sub_marker = 41U;
    struct { uint32_t marker; uint32_t collision; } hw_wait = {41U, 77U};
    if (shim_ioctl_impl(fdhw, HWTCON_SEND_UPDATE_CMD, &hw_upd) != 0 ||
        shim_ioctl_impl(fdhw, HWTCON_WAIT_FOR_UPDATE_SUBMISSION_CMD, &sub_marker) != 0 ||
        shim_ioctl_impl(fdhw, HWTCON_WAIT_FOR_UPDATE_COMPLETE_CMD, &hw_wait) != 0 ||
        hw_wait.collision != 0U ||
        verify_png_pixels(png_hw_path, 64, 48, exp_rgb32, 6) != 0) {
        fprintf(stderr, "FAIL: hwtcon ioctl / PNG export\n");
        return 1;
    }
    shim_munmap_impl(phw, fhw.smem_len);
    shim_close_impl(fdhw);

    /* 6. Kobo Sunxi /dev/disp + /dev/ion ioctls & PNG export */
    setenv("KO_SHIM_BPP", "8", 1);
    setenv("KO_SHIM_PNG_PATH", png_sunxi_path, 1);
    setenv("KO_SHIM_DEVICE_FLAVOR", "kobo_cadmus", 1);

    int ion_fd = shim_open_impl(open, "/dev/ion", O_RDONLY | O_CLOEXEC, 0, 0);
    if (ion_fd < 0) {
        fprintf(stderr, "FAIL: open /dev/ion\n");
        return 1;
    }
    struct ion_allocation_data_shim ion_alloc = {64U * 48U, 4096U, 1U, 0U, 0};
    struct ion_fd_data_shim ion_map = {0, -1};
    /* Exercise hardcoded 32-bit ION_IOC_ALLOC (size=20 -> 0xc0144900) writeback on 64-bit host as well */
    if (shim_ioctl_impl(ion_fd, 0xc0144900UL, &ion_alloc) != 0 ||
        ion_alloc.handle != 1) {
        fprintf(stderr, "FAIL: 32-bit ioctl ION_IOC_ALLOC (0xc0144900) handle writeback\n");
        return 1;
    }
    ion_alloc.handle = 0;
    if (shim_ioctl_impl(ion_fd, (unsigned long)_IOWR('I', 0, struct ion_allocation_data_shim), &ion_alloc) != 0 ||
        ion_alloc.handle <= 0) {
        fprintf(stderr, "FAIL: ION_IOC_ALLOC\n");
        return 1;
    }
    ion_map.handle = ion_alloc.handle;
    if (shim_ioctl_impl(ion_fd, (unsigned long)_IOWR('I', 2, struct ion_fd_data_shim), &ion_map) != 0 ||
        ion_map.fd < 0) {
        fprintf(stderr, "FAIL: ION_IOC_MAP\n");
        return 1;
    }
    uint8_t *pion = (uint8_t *)shim_mmap_impl(NULL, 64U * 48U, PROT_READ | PROT_WRITE, MAP_SHARED, ion_map.fd, 0);
    if (pion == MAP_FAILED) {
        fprintf(stderr, "FAIL: mmap ion fb\n");
        return 1;
    }
    memcpy(pion, gray_px, sizeof(gray_px));

    int disp_fd = shim_open_impl(open, "/dev/disp", O_RDONLY | O_CLOEXEC, 0, 0);
    if (disp_fd < 0) {
        fprintf(stderr, "FAIL: open /dev/disp\n");
        return 1;
    }
    if (shim_ioctl_impl(disp_fd, SUNXI_DISP_GET_SCN_WIDTH, NULL) != 64 ||
        shim_ioctl_impl(disp_fd, SUNXI_DISP_GET_SCN_HEIGHT, NULL) != 48) {
        fprintf(stderr, "FAIL: DISP_GET_SCN_WIDTH/HEIGHT\n");
        return 1;
    }
    int32_t set_t = 28, got_t = 0;
    unsigned long skip_val = 1UL;
    struct sunxi_area_info_shim ai = {0, 0, 63, 47};
    uint32_t sunxi_fid = 0U;
    struct sunxi_eink_update2_shim su2;
    memset(&su2, 0, sizeof(su2));
    su2.area = &ai;
    su2.layer_num = 1;
    su2.update_mode = 4;
    su2.frame_id = &sunxi_fid;
    if (shim_ioctl_impl(disp_fd, SUNXI_DISP_EINK_SET_TEMP, &set_t) != 0 ||
        shim_ioctl_impl(disp_fd, SUNXI_DISP_EINK_GET_TEMP, &got_t) != 0 || got_t != 28 ||
        shim_ioctl_impl(disp_fd, SUNXI_DISP_EINK_OVERLAP_SKIP_OR_UPDATE2, &skip_val) != 0 ||
        shim_ioctl_impl(disp_fd, SUNXI_DISP_EINK_UPDATE, &su2) != 0 ||
        shim_ioctl_impl(disp_fd, SUNXI_DISP_EINK_OVERLAP_SKIP_OR_UPDATE2, &su2) != 0 || sunxi_fid == 0U ||
        shim_ioctl_impl(disp_fd, SUNXI_DISP_EINK_UPDATE2_ALT, &su2) != 0 ||
        shim_ioctl_impl(disp_fd, SUNXI_DISP_EINK_WAIT_FRAME_SYNC, &sunxi_fid) != 0 ||
        shim_ioctl_impl(disp_fd, SUNXI_DISP_EINK_WAIT_FRAME_SYNC_COMPLETE, &sunxi_fid) != 0 ||
        verify_png_pixels(png_sunxi_path, 64, 48, exp_rgb8, 5) != 0) {
        fprintf(stderr, "FAIL: sunxi_disp ioctls / PNG export\n");
        return 1;
    }
    shim_close_impl(disp_fd);
    shim_munmap_impl(pion, 64U * 48U);
    shim_close_impl(ion_map.fd);
    int32_t ion_free_h = ion_alloc.handle;
    (void)shim_ioctl_impl(ion_fd, (unsigned long)_IOWR('I', 1, int32_t), &ion_free_h);
    shim_close_impl(ion_fd);

    /* 7. Device feature virtualization (/proc/usid, /bin/kobo_config.sh) + /mnt/us sandbox + /mnt/base-us trap */
    setenv("KO_SHIM_DEVICE_FLAVOR", "kindle_scribe", 1);
    FILE *ufp = shim_fopen_impl(fopen, "/proc/usid", "r");
    char usid_line[64] = {0};
    if (!ufp || !fgets(usid_line, sizeof(usid_line), ufp) || strncmp(usid_line, "G0027J", 6) != 0) {
        fprintf(stderr, "FAIL: virtual /proc/usid for kindle_scribe got '%s'\n", usid_line);
        if (ufp) fclose(ufp);
        return 1;
    }
    fclose(ufp);
    struct stat ust;
    if (shim_stat_common("stat", "/proc/usid", &ust, 0, -1) != 0 || !S_ISREG(ust.st_mode)) {
        fprintf(stderr, "FAIL: stat virtual /proc/usid\n");
        return 1;
    }

    setenv("KO_SHIM_DEVICE_FLAVOR", "kobo_cadmus", 1);
    FILE *kfp = shim_fopen_impl(fopen, "/bin/kobo_config.sh", "r");
    char kbuf[128] = {0};
    if (!kfp || fread(kbuf, 1, sizeof(kbuf) - 1, kfp) == 0 || !strstr(kbuf, "cadmus")) {
        fprintf(stderr, "FAIL: virtual /bin/kobo_config.sh got '%s'\n", kbuf);
        if (kfp) fclose(kfp);
        return 1;
    }
    fclose(kfp);

    setenv("KO_SHIM_SANDBOX_MNT_US", sb_us, 1);
    if (shim_mkdir_impl("/mnt/us/sub", 0755) != 0) {
        fprintf(stderr, "FAIL: /mnt/us sandbox redirect mkdir\n");
        return 1;
    }
    int sfd = shim_open_impl(open, "/mnt/us/hello.txt", O_WRONLY | O_CREAT | O_TRUNC, 1, 0644);
    if (sfd < 0 || write_all_fd(sfd, (const uint8_t *)"sandbox-ok", 10) != 0) {
        fprintf(stderr, "FAIL: /mnt/us sandbox redirect open/write\n");
        return 1;
    }
    shim_close_impl(sfd);
    if (access(sb_us_file, F_OK) != 0 || shim_access_impl("/mnt/us/hello.txt", F_OK) != 0) {
        fprintf(stderr, "FAIL: /mnt/us sandbox file missing\n");
        return 1;
    }
#if defined(__GLIBC__)
    struct stat64 st64;
    if (shim_stat64_common("stat64", "/mnt/us/hello.txt", &st64, 0, -1) != 0 || st64.st_size != 10) {
        fprintf(stderr, "FAIL: stat64 /mnt/us sandbox file\n");
        return 1;
    }
#endif
    if (shim_unlink_impl("/mnt/us/hello.txt") != 0 || access(sb_us_file, F_OK) == 0) {
        fprintf(stderr, "FAIL: unlink /mnt/us sandbox file\n");
        return 1;
    }
    /* Test rename/remove/rmdir sandbox translation + alias env vars */
    {
        char sb_tmp[600], sb_dst[600], sb_rm[600];
        snprintf(sb_tmp, sizeof(sb_tmp), "%s/a.tmp", sb_us);
        snprintf(sb_dst, sizeof(sb_dst), "%s/a.lua", sb_us);
        snprintf(sb_rm, sizeof(sb_rm), "%s/rm.txt", sb_us);
        int tfd = shim_open_impl(open, "/mnt/us/a.tmp", O_WRONLY | O_CREAT | O_TRUNC, 1, 0644);
        if (tfd < 0 || write_all_fd(tfd, (const uint8_t *)"atomic", 6) != 0) {
            fprintf(stderr, "FAIL: create /mnt/us/a.tmp\n");
            return 1;
        }
        shim_close_impl(tfd);
        if (shim_rename_impl("/mnt/us/a.tmp", "/mnt/us/a.lua") != 0 ||
            access(sb_tmp, F_OK) == 0 || access(sb_dst, F_OK) != 0) {
            fprintf(stderr, "FAIL: rename /mnt/us/a.tmp -> /mnt/us/a.lua\n");
            return 1;
        }
        if (shim_remove_impl("/mnt/us/a.lua") != 0 || access(sb_dst, F_OK) == 0) {
            fprintf(stderr, "FAIL: remove /mnt/us/a.lua\n");
            return 1;
        }
        if (shim_rmdir_impl("/mnt/us/sub") != 0) {
            fprintf(stderr, "FAIL: rmdir /mnt/us/sub\n");
            return 1;
        }
        /* Verify alias env vars (KO_SHIM_FLAVOR / KO_SANDBOX_US_DIR / KOBO_ONBOARD_DIR) */
        unsetenv("KO_SHIM_DEVICE_FLAVOR");
        setenv("KO_SHIM_FLAVOR", "kindle_colorsoft", 1);
        char alias_usid[64] = {0};
        if (get_virtual_usid(alias_usid, sizeof(alias_usid)) <= 0 || strncmp(alias_usid, "G003H2", 6) != 0) {
            fprintf(stderr, "FAIL: KO_SHIM_FLAVOR alias for kindle_colorsoft\n");
            return 1;
        }
        unsetenv("KO_SHIM_FLAVOR");
        setenv("KOBO_SHIM_FLAVOR", "kobo_daylight", 1);
        const char *alias_cn = get_virtual_kobo_codename();
        if (!alias_cn || strcmp(alias_cn, "daylight") != 0) {
            fprintf(stderr, "FAIL: KOBO_SHIM_FLAVOR alias for kobo_daylight\n");
            return 1;
        }
        unsetenv("KOBO_SHIM_FLAVOR");
        unsetenv("KO_SHIM_SANDBOX_MNT_US");
        setenv("KO_SANDBOX_US_DIR", sb_us, 1);
        int afd = shim_open_impl(open, "/mnt/us/rm.txt", O_WRONLY | O_CREAT | O_TRUNC, 1, 0644);
        if (afd < 0) {
            fprintf(stderr, "FAIL: KO_SANDBOX_US_DIR alias open\n");
            return 1;
        }
        shim_close_impl(afd);
        if (access(sb_rm, F_OK) != 0 || shim_remove_impl("/mnt/us/rm.txt") != 0) {
            fprintf(stderr, "FAIL: KO_SANDBOX_US_DIR alias remove\n");
            return 1;
        }
        unsetenv("KO_SANDBOX_US_DIR");
        setenv("KO_SHIM_SANDBOX_MNT_US", sb_us, 1);
    }

    uint64_t v_before = __sync_fetch_and_add(&g_base_us_violations, 0ULL);
    if (shim_open_impl(open, "/mnt/base-us/secret.txt", O_RDONLY, 0, 0) != -1 || errno != EACCES ||
        shim_opendir_impl("/mnt/base-us") != NULL || errno != EACCES ||
        shim_access_impl("/mnt/base-us", F_OK) != -1 || errno != EACCES ||
        shim_unlink_impl("/mnt/base-us/secret.txt") != -1 || errno != EACCES ||
        shim_remove_impl("/mnt/base-us/x") != -1 || errno != EACCES ||
        shim_rename_impl("/mnt/base-us/a", "/mnt/base-us/b") != -1 || errno != EACCES ||
        shim_rmdir_impl("/mnt/base-us/d") != -1 || errno != EACCES ||
        shim_mkdir_impl("/mnt/base-us/dir", 0755) != -1 || errno != EACCES ||
        __sync_fetch_and_add(&g_base_us_violations, 0ULL) != v_before + 8ULL) {
        fprintf(stderr, "FAIL: /mnt/base-us trap did not intercept/count violations\n");
        return 1;
    }

    /* 8. Multi-threaded concurrency stress */
    unsetenv("KO_SHIM_PNG_PATH");
    unsetenv("KOBO_SHIM_PNG_PATH");
    setenv("KO_SHIM_BPP", "32", 1);
    pthread_t th[4];
    int tids[4] = {0, 1, 2, 3};
    for (int i = 0; i < 4; i++) {
        if (pthread_create(&th[i], NULL, stress_worker, &tids[i]) != 0) {
            fprintf(stderr, "FAIL: pthread_create\n");
            return 1;
        }
    }
    for (int i = 0; i < 4; i++) {
        void *res = NULL;
        pthread_join(th[i], &res);
        if (res != NULL) {
            fprintf(stderr, "FAIL: stress thread %d returned %ld\n", i, (long)(intptr_t)res);
            return 1;
        }
    }

    /* 9. Verify mremap() shrink preserves adjacent live mmap (QEMU 7.2 target_mremap regression) */
    {
        size_t ps = (size_t)sysconf(_SC_PAGESIZE);
        if (ps == 0U) {
            ps = 4096U;
        }
        size_t seg_a_sz = 16U * ps;
        size_t seg_b_sz = 8U * ps;
        uint8_t *base = (uint8_t *)mmap(NULL, seg_a_sz + seg_b_sz, PROT_READ | PROT_WRITE,
                                        MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        if (base == MAP_FAILED) {
            fprintf(stderr, "FAIL: mremap test reserve mmap\n");
            return 1;
        }
        uint8_t *seg_a = base;
        uint8_t *seg_b = base + seg_a_sz;
        seg_a[0] = 0xAA;
        seg_b[0] = 0x5A;
        seg_b[seg_b_sz - 1U] = 0xA5;
        void *shrunk = shim_mremap_impl(seg_a, seg_a_sz, 4U * ps, 0, NULL);
        if (shrunk != seg_a || seg_a[0] != 0xAA || seg_b[0] != 0x5A || seg_b[seg_b_sz - 1U] != 0xA5) {
            fprintf(stderr, "FAIL: shim_mremap_impl shrink corrupted adjacent mapping\n");
            return 1;
        }
        munmap(seg_a, 4U * ps);
        munmap(seg_b, seg_b_sz);
    }

    /* 10. Verify JSONL logs recorded all 3 drivers + forbidden_path_access */
    FILE *lfp = fopen(log_path, "r");
    if (!lfp) {
        fprintf(stderr, "FAIL: missing JSONL log\n");
        return 1;
    }
    int seen_mxcfb = 0, seen_hwtcon = 0, seen_hwtcon_cmd = 0, seen_sunxi = 0, seen_forbid = 0;
    int lines = 0;
    char lbuf[1024];
    while (fgets(lbuf, sizeof(lbuf), lfp)) {
        lines++;
        if (strstr(lbuf, "\"driver\":\"mxcfb\"")) seen_mxcfb++;
        if (strstr(lbuf, "\"driver\":\"hwtcon\"") && strstr(lbuf, "\"event\":\"send_update\"")) seen_hwtcon++;
        if (strstr(lbuf, "\"event\":\"hwtcon_cmd\"") && strstr(lbuf, "fiti_power 1")) seen_hwtcon_cmd++;
        if (strstr(lbuf, "\"driver\":\"sunxi_disp\"") && strstr(lbuf, "\"event\":\"send_update\"")) seen_sunxi++;
        if (strstr(lbuf, "\"event\":\"forbidden_path_access\"")) seen_forbid++;
    }
    fclose(lfp);
    if (!seen_mxcfb || !seen_hwtcon || !seen_hwtcon_cmd || !seen_sunxi || seen_forbid < 3) {
        fprintf(stderr, "FAIL: JSONL missing driver/trap events (mxcfb=%d hwtcon=%d cmd=%d sunxi=%d forbid=%d)\n",
                seen_mxcfb, seen_hwtcon, seen_hwtcon_cmd, seen_sunxi, seen_forbid);
        return 1;
    }

    unlink(sb_us_file);
    rmdir(sb_us);
    unlink(fb_path);
    unlink(png32_path);
    unlink(png16_path);
    unlink(png8_path);
    unlink(png_hw_path);
    unlink(png_sunxi_path);
    unlink(log_path);
    unlink(v_log_path);
    rmdir(tmp_dir);
    printf("kobo_mxcfb_shim selftest: OK (8/16/32bpp + mxcfb/hwtcon/sunxi_disp + virtualization + /mnt/base-us trap, %d JSONL events)\n", lines);
    return 0;
}

#endif /* KOBO_SHIM_SELFTEST_MAIN */
