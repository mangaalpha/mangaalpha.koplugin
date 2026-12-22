/*
 * Kobo mxcfb virtual e-ink framebuffer LD_PRELOAD shim (zero external deps).
 *
 * Intercepts open/open64/close/ioctl/mmap/mmap64/munmap for /dev/fb0 (or
 * $KOBO_SHIM_FB_DEV) and /dev/ntx_io so KOReader's Kobo mxcfb backend can run
 * headless with pixel-exact RGB24 PNG export and JSONL refresh event logging.
 *
 * License: AGPL-3.0-or-later (matching mangaalpha.koplugin / KOReader).
 */

#define _GNU_SOURCE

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
#define KOBO_MAX_TRACKED_FDS 64
#define KOBO_MAX_MAPPINGS    16
#define KOBO_DEFLATE_MAX_BLK 65535U

/* Common 36-byte prefix shared by mxcfb_update_data v1/v2/Mark5/6/7 variants */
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

enum kobo_fd_kind {
    KOBO_FD_NONE = 0,
    KOBO_FD_FB   = 1,
    KOBO_FD_NTX  = 2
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
    uint32_t line_length;
    uint32_t smem_len;
    uint32_t rotate;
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

/* Underlying libc syscall wrappers */
typedef int   (*fn_open_t)(const char *, int, ...);
typedef int   (*fn_close_t)(int);
typedef int   (*fn_ioctl_t)(int, unsigned long, ...);
typedef void *(*fn_mmap_t)(void *, size_t, int, int, int, off_t);
typedef int   (*fn_munmap_t)(void *, size_t);
typedef void *(*fn_mremap_t)(void *, size_t, size_t, int, ...);
#if defined(__GLIBC__)
typedef void *(*fn_mmap64_t)(void *, size_t, int, int, int, off64_t);
#endif

static fn_open_t   g_real_open   = NULL;
static fn_open_t   g_real_open64 = NULL;
static fn_close_t  g_real_close  = NULL;
static fn_ioctl_t  g_real_ioctl  = NULL;
static fn_mmap_t   g_real_mmap   = NULL;
static fn_munmap_t g_real_munmap = NULL;
static fn_mremap_t g_real_mremap = NULL;
#if defined(__GLIBC__)
static fn_mmap64_t g_real_mmap64 = NULL;
#endif

static void resolve_real_syms_once(void) {
#ifdef KOBO_SHIM_SELFTEST_MAIN
    g_real_open   = open;
    g_real_close  = close;
    g_real_ioctl  = ioctl;
    g_real_mmap   = mmap;
    g_real_munmap = munmap;
    g_real_mremap = mremap;
#if defined(__GLIBC__)
    g_real_open64 = open64;
    g_real_mmap64 = mmap64;
#endif
#else
    void *sym;
    sym = dlsym(RTLD_NEXT, "open");
    memcpy(&g_real_open, &sym, sizeof(g_real_open));
    sym = dlsym(RTLD_NEXT, "open64");
    memcpy(&g_real_open64, &sym, sizeof(g_real_open64));
    sym = dlsym(RTLD_NEXT, "close");
    memcpy(&g_real_close, &sym, sizeof(g_real_close));
    sym = dlsym(RTLD_NEXT, "ioctl");
    memcpy(&g_real_ioctl, &sym, sizeof(g_real_ioctl));
    sym = dlsym(RTLD_NEXT, "mmap");
    memcpy(&g_real_mmap, &sym, sizeof(g_real_mmap));
#if defined(__GLIBC__)
    sym = dlsym(RTLD_NEXT, "mmap64");
    memcpy(&g_real_mmap64, &sym, sizeof(g_real_mmap64));
#endif
    sym = dlsym(RTLD_NEXT, "munmap");
    memcpy(&g_real_munmap, &sym, sizeof(g_real_munmap));
    sym = dlsym(RTLD_NEXT, "mremap");
    memcpy(&g_real_mremap, &sym, sizeof(g_real_mremap));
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

static uint32_t parse_env_u32(const char *name, uint32_t def_val, uint32_t min_v, uint32_t max_v) {
    const char *s = getenv(name);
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

static void state_recompute_geometry_locked(void) {
    uint32_t bytes_pp = (g_state.bpp == 16U) ? 2U : 4U;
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
    g_state.width  = parse_env_u32("KOBO_SHIM_WIDTH",  KOBO_DEFAULT_WIDTH,  KOBO_MIN_DIM, KOBO_MAX_DIM);
    g_state.height = parse_env_u32("KOBO_SHIM_HEIGHT", KOBO_DEFAULT_HEIGHT, KOBO_MIN_DIM, KOBO_MAX_DIM);
    uint32_t bpp   = parse_env_u32("KOBO_SHIM_BPP",    KOBO_DEFAULT_BPP,    16U,          32U);
    g_state.bpp    = (bpp == 16U) ? 16U : 32U;
    g_state.xres_virtual = g_state.width;
    g_state.yres_virtual = g_state.height;
    g_state.xoffset = 0U;
    g_state.yoffset = 0U;
    g_state.rotate  = 0U;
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
            g_state.fds[i].kind = kind;
            return;
        }
        if (g_state.fds[i].kind == KOBO_FD_NONE && empty < 0) {
            empty = i;
        }
    }
    if (empty >= 0) {
        g_state.fds[empty].fd   = fd;
        g_state.fds[empty].kind = kind;
    }
}

static void untrack_fd_locked(int fd) {
    for (int i = 0; i < KOBO_MAX_TRACKED_FDS; i++) {
        if (g_state.fds[i].kind != KOBO_FD_NONE && g_state.fds[i].fd == fd) {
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

static int write_all_fd(int fd, const uint8_t *buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t n = write(fd, buf + off, len - off);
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
    if (bpp == 16U) {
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
        /* 32bpp Kobo daylight BGRA: blue(0,8), green(8,8), red(16,8), transp(24,8) */
        for (uint32_t x = 0; x < width; x++) {
            const uint8_t *p = src + (size_t)x * 4U;
            dst_rgb[x * 3U + 0U] = p[2]; /* R */
            dst_rgb[x * 3U + 1U] = p[1]; /* G */
            dst_rgb[x * 3U + 2U] = p[0]; /* B */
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
    uint32_t bytes_pp = (bpp == 16U) ? 2U : 4U;
    uint32_t stride = g_state.line_length;
    size_t row_fb_bytes = (size_t)w * bytes_pp;
    size_t row_png_bytes = 1U + (size_t)w * 3U;
    size_t needed = (size_t)(g_state.yoffset + h) * stride;

    const uint8_t *fb_mem = find_fb_mapping_locked(needed);
    uint8_t *row_raw = fb_mem ? NULL : (uint8_t *)malloc(row_fb_bytes);
    uint8_t *row_png = (uint8_t *)malloc(row_png_bytes);
    uint8_t *blk_buf = (uint8_t *)malloc(KOBO_DEFLATE_MAX_BLK);
    if ((!fb_mem && !row_raw) || !row_png || !blk_buf) {
        free(row_raw);
        free(row_png);
        free(blk_buf);
        return -1;
    }

    char tmp_path[1024];
    int n = snprintf(tmp_path, sizeof(tmp_path), "%s.tmp.%ld.%llu",
                     png_path, (long)getpid(), (unsigned long long)g_state.event_seq);
    if (n <= 0 || (size_t)n >= sizeof(tmp_path)) {
        free(row_raw);
        free(row_png);
        free(blk_buf);
        return -1;
    }

    int out_fd = g_real_open(tmp_path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (out_fd < 0) {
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
            ssize_t r = pread(fb_fd, row_raw, row_fb_bytes, (off_t)fb_off);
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
    free(row_raw);
    free(row_png);
    free(blk_buf);

    if (rc != 0 || rename(tmp_path, png_path) != 0) {
        unlink(tmp_path);
        return -1;
    }
    return 0;
}

static uint64_t now_ms_utc(void) {
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)(ts.tv_nsec / 1000000L);
}

static void append_log_line(const char *line, size_t len) {
    const char *log_path = getenv("KOBO_SHIM_LOG_JSON");
    if (!log_path || !*log_path) {
        return;
    }
    int fd = g_real_open(log_path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0644);
    if (fd >= 0) {
        (void)write_all_fd(fd, (const uint8_t *)line, len);
        g_real_close(fd);
    }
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
    var->grayscale    = 0U;
    if (g_state.bpp == 16U) {
        var->blue.offset  = 0U;  var->blue.length  = 5U;
        var->green.offset = 5U;  var->green.length = 6U;
        var->red.offset   = 11U; var->red.length   = 5U;
        var->transp.offset = 0U; var->transp.length = 0U;
    } else {
        var->blue.offset   = 0U;  var->blue.length   = 8U;
        var->green.offset  = 8U;  var->green.length  = 8U;
        var->red.offset    = 16U; var->red.length    = 8U;
        var->transp.offset = 24U; var->transp.length = 8U;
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
    fix->visual      = FB_VISUAL_TRUECOLOR;
    fix->line_length = g_state.line_length;
}

static int is_mxcfb_send_update(uint32_t req) {
    if (req == 0x4040462eU || req == 0x4044462eU ||
        req == 0x4048462eU || req == 0x404c462eU) {
        return 1;
    }
    return (_IOC_TYPE(req) == 'F' && _IOC_NR(req) == 0x2eU);
}

static int is_mxcfb_wait_complete(uint32_t req) {
    return (_IOC_TYPE(req) == 'F' &&
            (_IOC_NR(req) == 0x2fU || _IOC_NR(req) == 0x35U));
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

    const char *fb_dev = getenv("KOBO_SHIM_FB_DEV");
    if (!fb_dev || !*fb_dev) {
        fb_dev = KOBO_DEFAULT_FB_DEV;
    }

    if (strcmp(pathname, fb_dev) == 0) {
        pthread_mutex_lock(&g_lock);
        int had_active = count_active_fb_fds_locked();
        if (had_active == 0) {
            state_load_env_locked();
        }
        uint32_t target_len = g_state.smem_len;
        const char *fb_file = getenv("KOBO_SHIM_FB_FILE");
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
            if (had_active == 0 || cur_len < (size_t)target_len) {
                if (ftruncate(fd, (off_t)target_len) == 0) {
                    size_t fill_from = (had_active == 0) ? 0U : cur_len;
                    (void)pwrite_white_range(fd, fill_from, (size_t)target_len);
                }
            }
            track_fd_locked(fd, KOBO_FD_FB);
        }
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

    return has_mode ? real_fn(pathname, flags, mode) : real_fn(pathname, flags);
}

static int shim_close_impl(int fd) {
    resolve_real_syms();
    pthread_mutex_lock(&g_lock);
    untrack_fd_locked(fd);
    pthread_mutex_unlock(&g_lock);
    return g_real_close(fd);
}

static int shim_ioctl_impl(int fd, unsigned long request, void *arg) {
    resolve_real_syms();
    pthread_mutex_lock(&g_lock);
    enum kobo_fd_kind kind = lookup_fd_locked(fd);
    if (kind == KOBO_FD_NONE) {
        pthread_mutex_unlock(&g_lock);
        return g_real_ioctl(fd, request, arg);
    }

    if (kind == KOBO_FD_NTX) {
        pthread_mutex_unlock(&g_lock);
        return 0;
    }

    if (!g_state.initialized) {
        state_load_env_locked();
    }

    uint32_t req = (uint32_t)request;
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
            if (var.bits_per_pixel == 16U || var.bits_per_pixel == 32U) {
                g_state.bpp = var.bits_per_pixel;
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
            g_state.event_seq++;
            int exported = 0;
            const char *png_path = getenv("KOBO_SHIM_PNG_PATH");
            if (png_path && *png_path) {
                exported = (export_fb_png_locked(fd, png_path) == 0) ? 1 : 0;
            }
            char line[512];
            int n = snprintf(
                line, sizeof(line),
                "{\"seq\":%llu,\"ts_ms\":%llu,\"event\":\"send_update\",\"ioctl\":\"0x%08x\","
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
    } else if (is_mxcfb_wait_complete(req)) {
        uint32_t marker = 0U;
        if (arg) {
            memcpy(&marker, arg, sizeof(marker));
            if ((_IOC_DIR(req) & _IOC_READ) && _IOC_SIZE(req) >= 8U) {
                uint32_t zero = 0U;
                memcpy((uint8_t *)arg + 4, &zero, sizeof(zero));
            }
        }
        g_state.event_seq++;
        char line[256];
        int n = snprintf(
            line, sizeof(line),
            "{\"seq\":%llu,\"ts_ms\":%llu,\"event\":\"wait_complete\","
            "\"ioctl\":\"0x%08x\",\"update_marker\":%u}\n",
            (unsigned long long)g_state.event_seq,
            (unsigned long long)now_ms_utc(),
            req, marker);
        if (n > 0 && (size_t)n < sizeof(line)) {
            append_log_line(line, (size_t)n);
        }
    } else if (_IOC_TYPE(req) == 'F') {
        /* MXCFB_GET_PWRDOWN_DELAY (0x31) and other Kobo mxcfb control ioctls */
        if (_IOC_NR(req) == 0x31U && arg) {
            int32_t delay = 0;
            memcpy(arg, &delay, sizeof(delay));
        }
        ret = 0;
    } else {
        ret = 0;
    }

    pthread_mutex_unlock(&g_lock);
    return ret;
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

int ioctl(int fd, unsigned long request, ...) {
    va_list ap;
    va_start(ap, request);
    void *arg = va_arg(ap, void *);
    va_end(ap);
    return shim_ioctl_impl(fd, request, arg);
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

/* ---- Built-in ASan/UBSan self-test (32bpp BGRA + 16bpp RGB565 + concurrency) ---- */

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
    char fb_path[512], png32_path[512], png16_path[512], log_path[512];
    snprintf(fb_path, sizeof(fb_path), "%s/fb0.raw", tmp_dir);
    snprintf(png32_path, sizeof(png32_path), "%s/out32.png", tmp_dir);
    snprintf(png16_path, sizeof(png16_path), "%s/out16.png", tmp_dir);
    snprintf(log_path, sizeof(log_path), "%s/events.jsonl", tmp_dir);

    setenv("KOBO_SHIM_FB_FILE", fb_path, 1);
    setenv("KOBO_SHIM_LOG_JSON", log_path, 1);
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
    /* BGRA: Red, Green, Blue, Black, White, Asymmetric(0x12,0x34,0x56) */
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
    /* Also verify pread fallback when no mmap is active */
    if (shim_ioctl_impl(fd16, 0x4044462eUL, &u16) != 0 ||
        verify_png_pixels(png16_path, 64, 48, exp_rgb16, 6) != 0) {
        fprintf(stderr, "FAIL: pread fallback PNG export\n");
        return 1;
    }
    shim_close_impl(fd16);

    /* 4. Multi-threaded concurrency stress */
    unsetenv("KOBO_SHIM_PNG_PATH");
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

    /* 5. Verify mremap() shrink preserves adjacent live mmap (QEMU 7.2 target_mremap regression) */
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

    /* 6. Verify JSONL log was populated */
    FILE *lfp = fopen(log_path, "r");
    if (!lfp) {
        fprintf(stderr, "FAIL: missing JSONL log\n");
        return 1;
    }
    int lines = 0;
    char lbuf[1024];
    while (fgets(lbuf, sizeof(lbuf), lfp)) {
        if (strstr(lbuf, "\"event\":\"send_update\"") || strstr(lbuf, "\"event\":\"wait_complete\"")) {
            lines++;
        }
    }
    fclose(lfp);
    if (lines < 5) {
        fprintf(stderr, "FAIL: expected >=5 JSONL events, got %d\n", lines);
        return 1;
    }

    unlink(fb_path);
    unlink(png32_path);
    unlink(png16_path);
    unlink(log_path);
    rmdir(tmp_dir);
    printf("kobo_mxcfb_shim selftest: OK (32bpp BGRA + 16bpp RGB565 + 4-thread stress, %d JSONL events)\n", lines);
    return 0;
}

#endif /* KOBO_SHIM_SELFTEST_MAIN */
