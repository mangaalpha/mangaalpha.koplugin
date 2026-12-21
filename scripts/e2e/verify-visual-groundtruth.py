#!/usr/bin/env python3
"""Zero-dependency pure-stdlib visual groundtruth verifier & manifest builder.

Recursively scans an E2E screenshot directory for *.png files and
journey_groundtruth.json / android_groundtruth.json records, decodes every PNG
using pure Python 3 stdlib (IHDR + CRC32 + concatenated IDAT zlib decompression
+ exact PNG filter reconstruction for None/Sub/Up/Average/Paeth + Adam7),
enforces non-blank / color-calibration / fault-injection / selftest-text gates,
optionally emits a pure-stdlib PNG contact sheet, and writes visual_manifest.json
compatible with scripts/lib/gate_attestation.py.
"""

from __future__ import annotations

import argparse
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import struct
import sys
from typing import Any
import zlib


PNG_MAGIC = b"\x89PNG\r\n\x1a\n"
MIN_WIDTH = 320
MIN_HEIGHT = 320
MAX_DIMENSION = 16384
MIN_NON_WHITE_RATIO = 0.002
MIN_NON_BLACK_RATIO = 0.002

# Fast C-speed 256-byte lookup tables for 8-bit luminance thresholds.
_NON_WHITE_LUT = bytes(1 if v < 245 else 0 for v in range(256))
_NON_BLACK_LUT = bytes(1 if v > 10 else 0 for v in range(256))
_DARK_INK_LUT = bytes(1 if v < 120 else 0 for v in range(256))

_CHANNELS_BY_COLOR_TYPE = {
    0: 1,  # Grayscale
    2: 3,  # Truecolor RGB
    3: 1,  # Indexed palette
    4: 2,  # Grayscale + Alpha
    6: 4,  # Truecolor RGBA
}

_VALID_BIT_DEPTHS = {
    0: frozenset({1, 2, 4, 8, 16}),
    2: frozenset({8, 16}),
    3: frozenset({1, 2, 4, 8}),
    4: frozenset({8, 16}),
    6: frozenset({8, 16}),
}

_ADAM7_PASSES: tuple[tuple[int, int, int, int], ...] = (
    (0, 0, 8, 8),
    (4, 0, 8, 8),
    (0, 4, 4, 8),
    (2, 0, 4, 4),
    (0, 2, 2, 4),
    (1, 0, 2, 2),
    (0, 1, 1, 2),
)


class PngDecodeError(ValueError):
    """Raised when a PNG file is corrupted, truncated, or violates spec."""


class DecodedPng:
    """In-memory decoded PNG image with exact reconstructed pixel rows."""

    def __init__(
        self,
        width: int,
        height: int,
        bit_depth: int,
        color_type: int,
        interlace: int,
        rows: list[bytes],
        palette: list[tuple[int, int, int]] | None = None,
    ) -> None:
        self.width = width
        self.height = height
        self.bit_depth = bit_depth
        self.color_type = color_type
        self.interlace = interlace
        self.rows = rows
        self.palette = palette

    @property
    def is_color(self) -> bool:
        return self.color_type in (2, 3, 6)

    def get_rgb(self, x: int, y: int) -> tuple[int, int, int]:
        """Return exact 8-bit (R, G, B) tuple at pixel coordinate (x, y)."""
        row = self.rows[y]
        ct = self.color_type
        bd = self.bit_depth
        if bd == 8:
            if ct == 2:
                idx = x * 3
                return row[idx], row[idx + 1], row[idx + 2]
            if ct == 6:
                idx = x * 4
                return row[idx], row[idx + 1], row[idx + 2]
            if ct == 0:
                v = row[x]
                return v, v, v
            if ct == 4:
                v = row[x * 2]
                return v, v, v
            if ct == 3:
                assert self.palette is not None
                pidx = row[x]
                if pidx >= len(self.palette):
                    raise PngDecodeError(f"palette index {pidx} out of range ({len(self.palette)})")
                return self.palette[pidx]
        if bd == 16:
            if ct == 2:
                idx = x * 6
                return row[idx], row[idx + 2], row[idx + 4]
            if ct == 6:
                idx = x * 8
                return row[idx], row[idx + 2], row[idx + 4]
            if ct == 0:
                v = row[x * 2]
                return v, v, v
            if ct == 4:
                v = row[x * 4]
                return v, v, v
        # Sub-byte bit depths (1, 2, 4) for grayscale (0) or indexed (3)
        ppb = 8 // bd
        byte_val = row[x // ppb]
        shift = 8 - bd - (x % ppb) * bd
        mask = (1 << bd) - 1
        sample = (byte_val >> shift) & mask
        if ct == 3:
            assert self.palette is not None
            if sample >= len(self.palette):
                raise PngDecodeError(f"palette index {sample} out of range ({len(self.palette)})")
            return self.palette[sample]
        scaled = (sample * 255) // mask
        return scaled, scaled, scaled

    def compute_luma_stats(self) -> tuple[float, float]:
        """Compute exact (non_white_ratio, non_black_ratio) across all pixels."""
        total = self.width * self.height
        if total <= 0:
            return 0.0, 0.0

        non_white = 0
        non_black = 0
        ct = self.color_type
        bd = self.bit_depth

        if bd == 8 and ct == 0:
            nw_lut = _NON_WHITE_LUT
            nb_lut = _NON_BLACK_LUT
            for row in self.rows:
                non_white += row.translate(nw_lut).count(1)
                non_black += row.translate(nb_lut).count(1)
            return non_white / total, non_black / total

        if bd == 8 and ct == 4:
            nw_lut = _NON_WHITE_LUT
            nb_lut = _NON_BLACK_LUT
            for row in self.rows:
                gray = row[0::2]
                non_white += gray.translate(nw_lut).count(1)
                non_black += gray.translate(nb_lut).count(1)
            return non_white / total, non_black / total

        if bd == 8 and ct == 3 and self.palette is not None:
            pal_luma = [
                ((77 * r + 150 * g + 29 * b) >> 8)
                for (r, g, b) in self.palette
            ]
            while len(pal_luma) < 256:
                pal_luma.append(0)
            nw_lut = bytes(1 if pal_luma[i] < 245 else 0 for i in range(256))
            nb_lut = bytes(1 if pal_luma[i] > 10 else 0 for i in range(256))
            for row in self.rows:
                non_white += row.translate(nw_lut).count(1)
                non_black += row.translate(nb_lut).count(1)
            return non_white / total, non_black / total

        if bd == 8 and ct in (2, 6):
            step = 3 if ct == 2 else 4
            nw_lut = _NON_WHITE_LUT
            nb_lut = _NON_BLACK_LUT
            for row in self.rows:
                r_ch = row[0::step]
                g_ch = row[1::step]
                b_ch = row[2::step]
                # Exact fast path: (77*v + 150*v + 29*v) >> 8 == v for all v in 0..255.
                if r_ch == g_ch and g_ch == b_ch:
                    non_white += r_ch.translate(nw_lut).count(1)
                    non_black += r_ch.translate(nb_lut).count(1)
                else:
                    for r, g, b in zip(r_ch, g_ch, b_ch):
                        luma = (77 * r + 150 * g + 29 * b) >> 8
                        if luma < 245:
                            non_white += 1
                        if luma > 10:
                            non_black += 1
            return non_white / total, non_black / total

        # General fallback for 16-bit or sub-byte bit depths
        for y in range(self.height):
            for x in range(self.width):
                r, g, b = self.get_rgb(x, y)
                luma = (77 * r + 150 * g + 29 * b) >> 8
                if luma < 245:
                    non_white += 1
                if luma > 10:
                    non_black += 1
        return non_white / total, non_black / total

    def count_dark_ink_in_box(self, x0: int, y0: int, x1: int, y1: int) -> tuple[int, int]:
        """Count (dark_ink_pixels [luma < 120], total_pixels) inside [x0, x1) x [y0, y1)."""
        x0 = max(0, min(self.width, x0))
        x1 = max(x0, min(self.width, x1))
        y0 = max(0, min(self.height, y0))
        y1 = max(y0, min(self.height, y1))
        total = (x1 - x0) * (y1 - y0)
        if total <= 0:
            return 0, 0

        dark = 0
        ct = self.color_type
        bd = self.bit_depth
        ink_lut = _DARK_INK_LUT

        if bd == 8 and ct == 0:
            for y in range(y0, y1):
                dark += self.rows[y][x0:x1].translate(ink_lut).count(1)
            return dark, total

        if bd == 8 and ct in (2, 6):
            step = 3 if ct == 2 else 4
            s0 = x0 * step
            s1 = x1 * step
            for y in range(y0, y1):
                sl = self.rows[y][s0:s1]
                r_ch = sl[0::step]
                g_ch = sl[1::step]
                b_ch = sl[2::step]
                if r_ch == g_ch and g_ch == b_ch:
                    dark += r_ch.translate(ink_lut).count(1)
                else:
                    for r, g, b in zip(r_ch, g_ch, b_ch):
                        if ((77 * r + 150 * g + 29 * b) >> 8) < 120:
                            dark += 1
            return dark, total

        for y in range(y0, y1):
            for x in range(x0, x1):
                r, g, b = self.get_rgb(x, y)
                if ((77 * r + 150 * g + 29 * b) >> 8) < 120:
                    dark += 1
        return dark, total

    def sample_box_mean_rgb(self, x: int, y: int, w: int, h: int) -> tuple[float, float, float, int]:
        """Compute mean (R, G, B, sample_count) inside an inset region of the given box."""
        if w <= 0 or h <= 0:
            return 0.0, 0.0, 0.0, 0
        inset_x = min(4, max(0, w // 4))
        inset_y = min(4, max(0, h // 4))
        x0 = max(0, min(self.width, x + inset_x))
        x1 = max(x0, min(self.width, x + w - inset_x))
        y0 = max(0, min(self.height, y + inset_y))
        y1 = max(y0, min(self.height, y + h - inset_y))
        if x1 <= x0 or y1 <= y0:
            x0 = max(0, min(self.width - 1, x))
            x1 = max(x0 + 1, min(self.width, x + w))
            y0 = max(0, min(self.height - 1, y))
            y1 = max(y0 + 1, min(self.height, y + h))

        sum_r = 0
        sum_g = 0
        sum_b = 0
        count = 0
        # Stride at most 2px for huge blocks while keeping dense coverage.
        sx = 1 if (x1 - x0) <= 128 else 2
        sy = 1 if (y1 - y0) <= 128 else 2
        for py in range(y0, y1, sy):
            for px in range(x0, x1, sx):
                r, g, b = self.get_rgb(px, py)
                sum_r += r
                sum_g += g
                sum_b += b
                count += 1
        if count == 0:
            return 0.0, 0.0, 0.0, 0
        return sum_r / count, sum_g / count, sum_b / count, count


def _unfilter_scanline(ftype: int, raw_row: memoryview, prev_row: bytes, bpp: int) -> bytes:
    """Reconstruct one PNG scanline for filter types 0..4 (None/Sub/Up/Average/Paeth)."""
    n = len(raw_row)
    if ftype == 0:
        return bytes(raw_row)
    if ftype == 1:
        recon = bytearray(raw_row)
        for i in range(bpp, n):
            recon[i] = (recon[i] + recon[i - bpp]) & 0xFF
        return bytes(recon)
    if ftype == 2:
        return bytes((a + b) & 0xFF for a, b in zip(raw_row, prev_row))
    if ftype == 3:
        recon = bytearray(n)
        for i in range(bpp):
            recon[i] = (raw_row[i] + (prev_row[i] >> 1)) & 0xFF
        for i in range(bpp, n):
            recon[i] = (raw_row[i] + ((recon[i - bpp] + prev_row[i]) >> 1)) & 0xFF
        return bytes(recon)
    if ftype == 4:
        recon = bytearray(n)
        for i in range(bpp):
            recon[i] = (raw_row[i] + prev_row[i]) & 0xFF
        for i in range(bpp, n):
            a = recon[i - bpp]
            b = prev_row[i]
            c = prev_row[i - bpp]
            p = a + b - c
            pa = p - a
            if pa < 0:
                pa = -pa
            pb = p - b
            if pb < 0:
                pb = -pb
            pc = p - c
            if pc < 0:
                pc = -pc
            if pa <= pb and pa <= pc:
                pr = a
            elif pb <= pc:
                pr = b
            else:
                pr = c
            recon[i] = (raw_row[i] + pr) & 0xFF
        return bytes(recon)
    raise PngDecodeError(f"unsupported PNG scanline filter type: {ftype}")


def _decode_interlaced_adam7(
    raw_stream: memoryview,
    width: int,
    height: int,
    channels: int,
    bit_depth: int,
    bpp: int,
) -> list[bytes]:
    """Decode Adam7 interlaced PNG passes into normalized full-resolution rows."""
    bits_per_px = channels * bit_depth
    full_row_bytes = (width * bits_per_px + 7) // 8
    out_rows = [bytearray(full_row_bytes) for _ in range(height)]
    pos = 0
    total_len = len(raw_stream)

    for x0, y0, x_step, y_step in _ADAM7_PASSES:
        pw = (width - x0 + x_step - 1) // x_step if width > x0 else 0
        ph = (height - y0 + y_step - 1) // y_step if height > y0 else 0
        if pw <= 0 or ph <= 0:
            continue
        pass_row_bytes = (pw * bits_per_px + 7) // 8
        prev = bytes(pass_row_bytes)
        for py in range(ph):
            if pos + 1 + pass_row_bytes > total_len:
                raise PngDecodeError("truncated Adam7 decompressed image data")
            ftype = raw_stream[pos]
            pos += 1
            recon = _unfilter_scanline(ftype, raw_stream[pos : pos + pass_row_bytes], prev, bpp)
            pos += pass_row_bytes
            prev = recon

            dst_row = out_rows[y0 + py * y_step]
            if bit_depth >= 8:
                px_bytes = bits_per_px // 8
                for px in range(pw):
                    dst_x = (x0 + px * x_step) * px_bytes
                    src_x = px * px_bytes
                    dst_row[dst_x : dst_x + px_bytes] = recon[src_x : src_x + px_bytes]
            else:
                ppb = 8 // bit_depth
                mask = (1 << bit_depth) - 1
                for px in range(pw):
                    s_byte = recon[px // ppb]
                    s_shift = 8 - bit_depth - (px % ppb) * bit_depth
                    val = (s_byte >> s_shift) & mask
                    dx = x0 + px * x_step
                    d_shift = 8 - bit_depth - (dx % ppb) * bit_depth
                    dst_row[dx // ppb] = (dst_row[dx // ppb] & ~(mask << d_shift)) | (val << d_shift)

    if pos != total_len:
        raise PngDecodeError(f"Adam7 stream length mismatch: consumed {pos}, total {total_len}")
    return [bytes(r) for r in out_rows]


def decode_png_bytes(data: bytes) -> DecodedPng:
    """Decode PNG bytes strictly using Python 3 stdlib (zero Pillow dependency)."""
    if len(data) < 33 or data[:8] != PNG_MAGIC:
        raise PngDecodeError("invalid PNG signature")

    offset = 8
    total_len = len(data)
    ihdr_seen = False
    iend_seen = False
    width = height = bit_depth = color_type = interlace = 0
    palette: list[tuple[int, int, int]] | None = None
    idat_parts: list[bytes] = []

    while offset < total_len:
        if offset + 12 > total_len:
            raise PngDecodeError("truncated PNG chunk header")
        chunk_len = struct.unpack(">I", data[offset : offset + 4])[0]
        chunk_type = data[offset + 4 : offset + 8]
        data_start = offset + 8
        data_end = data_start + chunk_len
        crc_end = data_end + 4
        if crc_end > total_len:
            raise PngDecodeError(f"truncated PNG chunk {chunk_type!r} (expected {chunk_len} bytes)")
        chunk_data = data[data_start:data_end]
        expected_crc = struct.unpack(">I", data[data_end:crc_end])[0]
        actual_crc = zlib.crc32(chunk_type)
        actual_crc = zlib.crc32(chunk_data, actual_crc) & 0xFFFFFFFF
        if actual_crc != expected_crc:
            raise PngDecodeError(
                f"CRC mismatch in chunk {chunk_type!r}: got 0x{actual_crc:08x}, want 0x{expected_crc:08x}"
            )
        offset = crc_end

        if not ihdr_seen:
            if chunk_type != b"IHDR" or chunk_len != 13:
                raise PngDecodeError("first PNG chunk must be 13-byte IHDR")
            width, height, bit_depth, color_type, comp, flt, interlace = struct.unpack(
                ">IIBBBBB", chunk_data
            )
            if width <= 0 or height <= 0:
                raise PngDecodeError(f"invalid PNG dimensions: {width}x{height}")
            if width > MAX_DIMENSION or height > MAX_DIMENSION:
                raise PngDecodeError(f"PNG dimensions exceed safety bound: {width}x{height}")
            if comp != 0 or flt != 0 or interlace not in (0, 1):
                raise PngDecodeError(
                    f"unsupported PNG IHDR params: comp={comp} filter={flt} interlace={interlace}"
                )
            if color_type not in _VALID_BIT_DEPTHS or bit_depth not in _VALID_BIT_DEPTHS[color_type]:
                raise PngDecodeError(
                    f"invalid PNG color_type={color_type} bit_depth={bit_depth}"
                )
            ihdr_seen = True
        elif chunk_type == b"PLTE":
            if chunk_len == 0 or chunk_len % 3 != 0:
                raise PngDecodeError(f"invalid PLTE length: {chunk_len}")
            palette = [
                (chunk_data[i], chunk_data[i + 1], chunk_data[i + 2])
                for i in range(0, chunk_len, 3)
            ]
        elif chunk_type == b"IDAT":
            idat_parts.append(chunk_data)
        elif chunk_type == b"IEND":
            if chunk_len != 0:
                raise PngDecodeError(f"non-empty IEND chunk ({chunk_len} bytes)")
            iend_seen = True
            break

    if not ihdr_seen:
        raise PngDecodeError("missing IHDR chunk")
    if not iend_seen:
        raise PngDecodeError("missing IEND chunk")
    if not idat_parts:
        raise PngDecodeError("missing IDAT chunk")
    if color_type == 3 and not palette:
        raise PngDecodeError("indexed PNG missing PLTE palette chunk")

    compressed = b"".join(idat_parts)
    decomp = zlib.decompressobj()
    try:
        raw_bytes = decomp.decompress(compressed) + decomp.flush()
    except zlib.error as exc:
        raise PngDecodeError(f"IDAT zlib decompression failed: {exc}") from exc
    if not decomp.eof:
        raise PngDecodeError("truncated zlib stream in IDAT (missing EOF)")

    channels = _CHANNELS_BY_COLOR_TYPE[color_type]
    bpp = max(1, (channels * bit_depth + 7) // 8)
    raw_mv = memoryview(raw_bytes)

    if interlace == 1:
        rows = _decode_interlaced_adam7(raw_mv, width, height, channels, bit_depth, bpp)
    else:
        row_bytes = (width * channels * bit_depth + 7) // 8
        stride = 1 + row_bytes
        expected_len = stride * height
        if len(raw_bytes) != expected_len:
            raise PngDecodeError(
                f"decompressed IDAT length mismatch: got {len(raw_bytes)}, want {expected_len}"
            )
        rows = []
        prev = bytes(row_bytes)
        pos = 0
        for _y in range(height):
            ftype = raw_mv[pos]
            recon = _unfilter_scanline(ftype, raw_mv[pos + 1 : pos + stride], prev, bpp)
            rows.append(recon)
            prev = recon
            pos += stride

    return DecodedPng(
        width=width,
        height=height,
        bit_depth=bit_depth,
        color_type=color_type,
        interlace=interlace,
        rows=rows,
        palette=palette,
    )


def _png_chunk(chunk_type: bytes, payload: bytes) -> bytes:
    crc = zlib.crc32(chunk_type + payload) & 0xFFFFFFFF
    return struct.pack(">I", len(payload)) + chunk_type + payload + struct.pack(">I", crc)


def write_contact_sheet_png(decoded_items: list[tuple[str, DecodedPng]], out_path: Path) -> None:
    """Emit a pure-stdlib RGB PNG contact sheet of downsampled screenshots."""
    if not decoded_items:
        return
    tile_w = 240
    tile_h = 320
    pad = 12
    border = 2
    cols = min(4, len(decoded_items))
    rows_n = (len(decoded_items) + cols - 1) // cols
    sheet_w = pad + cols * (tile_w + 2 * border + pad)
    sheet_h = pad + rows_n * (tile_h + 2 * border + pad)

    bg = (232, 232, 232)
    border_rgb = (40, 40, 40)
    canvas = bytearray(bytes(bg) * (sheet_w * sheet_h))

    for idx, (_rel, img) in enumerate(decoded_items):
        c = idx % cols
        r = idx // cols
        ox = pad + c * (tile_w + 2 * border + pad)
        oy = pad + r * (tile_h + 2 * border + pad)

        # Preserve aspect ratio inside tile_w x tile_h.
        scale = min(tile_w / float(img.width), tile_h / float(img.height))
        dw = max(1, int(round(img.width * scale)))
        dh = max(1, int(round(img.height * scale)))
        off_x = ox + border + (tile_w - dw) // 2
        off_y = oy + border + (tile_h - dh) // 2

        # Paint tile border box.
        for by in range(oy, oy + tile_h + 2 * border):
            row_base = by * sheet_w * 3
            if by < oy + border or by >= oy + tile_h + border:
                for bx in range(ox, ox + tile_w + 2 * border):
                    p = row_base + bx * 3
                    canvas[p : p + 3] = bytes(border_rgb)
            else:
                for bx in range(ox, ox + border):
                    p = row_base + bx * 3
                    canvas[p : p + 3] = bytes(border_rgb)
                for bx in range(ox + tile_w + border, ox + tile_w + 2 * border):
                    p = row_base + bx * 3
                    canvas[p : p + 3] = bytes(border_rgb)

        # Nearest-neighbor downsample into tile interior.
        for dy in range(dh):
            sy = min(img.height - 1, int((dy * img.height) / dh))
            dst_row = (off_y + dy) * sheet_w * 3
            for dx in range(dw):
                sx = min(img.width - 1, int((dx * img.width) / dw))
                pr, pg, pb = img.get_rgb(sx, sy)
                p = dst_row + (off_x + dx) * 3
                canvas[p] = pr
                canvas[p + 1] = pg
                canvas[p + 2] = pb

    ihdr = struct.pack(">IIBBBBB", sheet_w, sheet_h, 8, 2, 0, 0, 0)
    comp = zlib.compressobj(level=6)
    idat_parts: list[bytes] = []
    row_stride = sheet_w * 3
    mv = memoryview(canvas)
    for y in range(sheet_h):
        chunk = comp.compress(b"\x00" + mv[y * row_stride : (y + 1) * row_stride].tobytes())
        if chunk:
            idat_parts.append(chunk)
    tail = comp.flush()
    if tail:
        idat_parts.append(tail)

    png_bytes = (
        PNG_MAGIC
        + _png_chunk(b"IHDR", ihdr)
        + _png_chunk(b"IDAT", b"".join(idat_parts))
        + _png_chunk(b"IEND", b"")
    )
    out_path.parent.mkdir(parents=True, exist_ok=True)
    tmp = out_path.with_suffix(out_path.suffix + ".tmp")
    tmp.write_bytes(png_bytes)
    os.replace(tmp, out_path)


def _check_color_calibration(
    img: DecodedPng,
    blocks: dict[str, Any] | None,
) -> tuple[bool, dict[str, Any], list[str]]:
    """Verify color channel integrity (guards against monochrome washout & R/B swap)."""
    errs: list[str] = []
    details: dict[str, Any] = {}

    if not img.is_color:
        errs.append(
            f"expect_color_calibration=true but PNG is grayscale (color_type={img.color_type})"
        )
        return False, details, errs

    if isinstance(blocks, dict) and blocks:
        for name in ("red", "green", "blue", "black"):
            rect = blocks.get(name)
            if not isinstance(rect, dict):
                if name in ("red", "green", "blue"):
                    errs.append(f"missing {name} block coordinate in calibration_blocks/color_blocks")
                continue
            bx = int(rect.get("x", 0))
            by = int(rect.get("y", 0))
            bw = int(rect.get("w", 0))
            bh = int(rect.get("h", 0))
            if bw <= 0 or bh <= 0 or bx < 0 or by < 0 or bx >= img.width or by >= img.height:
                errs.append(f"invalid calibration block {name!r}: ({bx},{by},{bw},{bh})")
                continue
            ar, ag, ab, cnt = img.sample_box_mean_rgb(bx, by, bw, bh)
            details[name] = {
                "mean_rgb": [round(ar, 1), round(ag, 1), round(ab, 1)],
                "samples": cnt,
            }
            if cnt == 0:
                errs.append(f"calibration block {name!r} sampled 0 pixels")
            elif name == "red":
                if not (ar >= 120.0 and ar > ag + 40.0 and ar > ab + 40.0):
                    errs.append(
                        f"red calibration block failed (possible R/B swap): rgb=({ar:.1f},{ag:.1f},{ab:.1f})"
                    )
            elif name == "green":
                if not (ag >= 120.0 and ag > ar + 40.0 and ag > ab + 40.0):
                    errs.append(
                        f"green calibration block failed: rgb=({ar:.1f},{ag:.1f},{ab:.1f})"
                    )
            elif name == "blue":
                if not (ab >= 120.0 and ab > ar + 40.0 and ab > ag + 40.0):
                    errs.append(
                        f"blue calibration block failed (possible R/B swap): rgb=({ar:.1f},{ag:.1f},{ab:.1f})"
                    )
            elif name == "black":
                if not (ar < 80.0 and ag < 80.0 and ab < 80.0):
                    errs.append(
                        f"black calibration block failed: rgb=({ar:.1f},{ag:.1f},{ab:.1f})"
                    )
        return len(errs) == 0, details, errs

    # Fallback when expect_color_calibration=true without explicit block coordinates:
    # sample a grid across the image and confirm distinct R, G, and B dominant pixels exist.
    r_dom = g_dom = b_dom = 0
    step_x = max(1, img.width // 160)
    step_y = max(1, img.height // 160)
    for py in range(0, img.height, step_y):
        for px in range(0, img.width, step_x):
            r, g, b = img.get_rgb(px, py)
            if r >= 120 and r > g + 40 and r > b + 40:
                r_dom += 1
            elif g >= 120 and g > r + 40 and g > b + 40:
                g_dom += 1
            elif b >= 120 and b > r + 40 and b > g + 40:
                b_dom += 1
    details["sampled_dominant_pixels"] = {"red": r_dom, "green": g_dom, "blue": b_dom}
    if r_dom == 0 or g_dom == 0 or b_dom == 0:
        errs.append(
            f"color calibration fallback failed: missing dominant RGB channels (r={r_dom}, g={g_dom}, b={b_dom})"
        )
    return len(errs) == 0, details, errs


def _is_truthy_fault(val: Any) -> bool:
    if isinstance(val, bool):
        return val
    if isinstance(val, (int, float)):
        return val != 0
    if isinstance(val, str):
        low = val.strip().lower()
        return low not in ("", "0", "false", "none", "null")
    return bool(val)


def _validate_groundtruth_doc(rel_path: str, doc: Any) -> list[str]:
    errs: list[str] = []
    if not isinstance(doc, dict):
        return [f"{rel_path}: groundtruth JSON root must be an object"]

    crash_count = doc.get("crash_count")
    if isinstance(crash_count, (int, float)) and crash_count > 0:
        errs.append(f"{rel_path}: crash_count={crash_count} > 0")

    crash_error = doc.get("crash_error")
    if isinstance(crash_error, str) and crash_error.strip():
        errs.append(f"{rel_path}: crash_error={crash_error.strip()[:200]}")

    if _is_truthy_fault(doc.get("fault_injected")):
        errs.append(f"{rel_path}: fault_injected={doc.get('fault_injected')!r}")

    if doc.get("rendered_text_mismatch") is True:
        errs.append(f"{rel_path}: rendered_text_mismatch=true")

    if doc.get("ok") is False:
        errs.append(f"{rel_path}: ok=false")

    logcat_fatal = doc.get("logcat_fatal_count")
    if isinstance(logcat_fatal, (int, float)) and logcat_fatal > 0:
        errs.append(f"{rel_path}: logcat_fatal_count={logcat_fatal} > 0")

    logcat_summary = doc.get("logcat_summary")
    if isinstance(logcat_summary, dict):
        crash_events = logcat_summary.get("crash_events")
        if isinstance(crash_events, list) and len(crash_events) > 0:
            errs.append(f"{rel_path}: logcat_summary.crash_events has {len(crash_events)} fatal event(s)")

    shots = doc.get("screenshots")
    if isinstance(shots, list):
        for idx, item in enumerate(shots):
            if isinstance(item, dict) and item.get("rendered_text_mismatch") is True:
                fname = item.get("filename") or f"#{idx}"
                errs.append(f"{rel_path}: screenshot {fname!r} has rendered_text_mismatch=true")

    return errs


def verify_directory(
    input_dir: Path,
    *,
    manifest_out: Path | None = None,
    contact_sheet_out: Path | None = None,
    check_selftest_text: bool = False,
    strict: bool = False,
) -> tuple[bool, dict[str, Any]]:
    input_dir = input_dir.resolve()
    contact_resolved = contact_sheet_out.resolve() if contact_sheet_out is not None else None

    png_files: list[Path] = []
    gt_files: list[Path] = []

    if not input_dir.is_dir():
        err_msg = f"input directory not found: {input_dir}"
        report = {
            "schema_version": 2,
            "generated_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
            "input_dir": str(input_dir),
            "ok": False,
            "strict": strict,
            "check_selftest_text": check_selftest_text,
            "screenshot_count": 0,
            "groundtruth_count": 0,
            "screenshots": [],
            "groundtruth_files": [],
            "errors": [err_msg],
        }
        return False, report

    for root, dirs, files in os.walk(input_dir):
        # Skip isolated plugin staging dirs created by run_koreader_e2e.lua.
        dirs[:] = sorted(d for d in dirs if d != "_isolated_plugins" and not d.startswith("."))
        root_path = Path(root)
        for fname in sorted(files):
            fpath = root_path / fname
            if contact_resolved is not None and fpath.resolve() == contact_resolved:
                continue
            low = fname.lower()
            if low.endswith(".png"):
                png_files.append(fpath)
            elif fname in ("journey_groundtruth.json", "android_groundtruth.json"):
                gt_files.append(fpath)

    global_errors: list[str] = []
    gt_records: list[dict[str, Any]] = []
    dir_gt_map: dict[Path, dict[str, Any]] = {}
    shot_meta_map: dict[tuple[Path, str], dict[str, Any]] = {}

    for gt_path in gt_files:
        rel_gt = gt_path.relative_to(input_dir).as_posix()
        try:
            doc = json.loads(gt_path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError) as exc:
            err = f"{rel_gt}: failed to parse JSON: {exc}"
            global_errors.append(err)
            gt_records.append({"path": rel_gt, "ok": False, "errors": [err]})
            continue

        gt_errs = _validate_groundtruth_doc(rel_gt, doc)
        # Verify referenced screenshots exist on disk.
        if isinstance(doc, dict) and isinstance(doc.get("screenshots"), list):
            for item in doc["screenshots"]:
                if isinstance(item, dict) and isinstance(item.get("filename"), str):
                    expected_png = gt_path.parent / item["filename"]
                    if not expected_png.is_file():
                        gt_errs.append(f"{rel_gt}: referenced screenshot missing: {item['filename']}")
                    else:
                        shot_meta_map[(gt_path.parent.resolve(), item["filename"])] = item
        if isinstance(doc, dict):
            # Merge directory-level groundtruth metadata (prefer journey_groundtruth or merge keys).
            dkey = gt_path.parent.resolve()
            prev = dir_gt_map.get(dkey)
            if prev is None:
                dir_gt_map[dkey] = dict(doc)
            else:
                for k, v in doc.items():
                    if k not in prev or prev[k] in (None, "", [], False):
                        prev[k] = v

        global_errors.extend(gt_errs)
        gt_records.append({
            "path": rel_gt,
            "mode": doc.get("mode") if isinstance(doc, dict) else None,
            "platform": doc.get("platform") if isinstance(doc, dict) else None,
            "profile": doc.get("profile") if isinstance(doc, dict) else None,
            "ok": len(gt_errs) == 0,
            "errors": gt_errs,
        })

    if len(png_files) == 0:
        msg = f"0 PNG screenshots found under {input_dir}"
        if strict:
            global_errors.append(msg)

    # P0-1 Fail-Closed guard: in --strict mode, EVERY directory containing PNG screenshots
    # MUST also contain a valid journey_groundtruth.json so metadata/expected_texts/color checks
    # can never silently degrade to empty {}.
    if strict:
        png_dirs = sorted({p.parent.resolve() for p in png_files})
        for pdir in png_dirs:
            rel_dir = pdir.relative_to(input_dir).as_posix() if pdir != input_dir else "."
            jt_path = pdir / "journey_groundtruth.json"
            if not jt_path.is_file():
                global_errors.append(
                    f"{rel_dir}: missing required journey_groundtruth.json alongside PNG screenshots"
                )
            elif pdir not in dir_gt_map:
                global_errors.append(
                    f"{rel_dir}: journey_groundtruth.json failed to parse or load"
                )

    screenshot_entries: list[dict[str, Any]] = []
    decoded_for_sheet: list[tuple[str, DecodedPng]] = []
    selftest_text_checked_count = 0

    for png_path in png_files:
        rel_png = png_path.relative_to(input_dir).as_posix()
        raw = png_path.read_bytes()
        sha256_hex = hashlib.sha256(raw).hexdigest()

        parent_key = png_path.parent.resolve()
        dir_meta = dir_gt_map.get(parent_key, {})
        shot_meta = shot_meta_map.get((parent_key, png_path.name), {})

        shot_errors: list[str] = []
        width = 0
        height = 0
        bit_depth = 0
        color_type = -1
        non_white_ratio = 0.0
        non_black_ratio = 0.0
        color_cal_checked = False
        color_cal_ok: bool | None = None
        color_cal_details: dict[str, Any] = {}
        text_band_info: dict[str, Any] | None = None

        try:
            decoded = decode_png_bytes(raw)
        except PngDecodeError as exc:
            shot_errors.append(f"{rel_png}: PNG decode failed: {exc}")
            decoded = None

        if decoded is not None:
            width = decoded.width
            height = decoded.height
            bit_depth = decoded.bit_depth
            color_type = decoded.color_type
            decoded_for_sheet.append((rel_png, decoded))

            if width < MIN_WIDTH or height < MIN_HEIGHT:
                shot_errors.append(
                    f"{rel_png}: dimensions {width}x{height} below minimum {MIN_WIDTH}x{MIN_HEIGHT}"
                )

            non_white_ratio, non_black_ratio = decoded.compute_luma_stats()
            if non_white_ratio < MIN_NON_WHITE_RATIO:
                shot_errors.append(
                    f"{rel_png}: blank/all-white screen detected "
                    f"(non_white_ratio={non_white_ratio:.6f} < {MIN_NON_WHITE_RATIO})"
                )
            if non_black_ratio < MIN_NON_BLACK_RATIO:
                shot_errors.append(
                    f"{rel_png}: dead/all-black screen detected "
                    f"(non_black_ratio={non_black_ratio:.6f} < {MIN_NON_BLACK_RATIO})"
                )

            expect_color = bool(
                shot_meta.get("expect_color_calibration")
                if "expect_color_calibration" in shot_meta
                else dir_meta.get("expect_color_calibration", False)
            )
            if expect_color:
                color_cal_checked = True
                blocks = (
                    shot_meta.get("calibration_blocks")
                    or shot_meta.get("color_blocks")
                    or dir_meta.get("calibration_blocks")
                    or dir_meta.get("color_blocks")
                )
                cal_ok, cal_details, cal_errs = _check_color_calibration(decoded, blocks)
                color_cal_ok = cal_ok
                color_cal_details = cal_details
                for ce in cal_errs:
                    shot_errors.append(f"{rel_png}: {ce}")

            if check_selftest_text:
                expected_texts = shot_meta.get("expected_texts")
                if not expected_texts:
                    expected_texts = dir_meta.get("expected_texts")
                is_selftest_shot = (
                    dir_meta.get("mode") == "selftest"
                    or (isinstance(expected_texts, list) and len(expected_texts) > 0)
                )
                if is_selftest_shot:
                    selftest_text_checked_count += 1
                    if shot_meta.get("rendered_text_mismatch") is True or dir_meta.get("rendered_text_mismatch") is True:
                        shot_errors.append(f"{rel_png}: selftest rendered_text_mismatch=true")
                    # Sample interior central text region (clear of outer border & corner color blocks).
                    tx0 = int(width * 0.05)
                    tx1 = int(width * 0.95)
                    ty0 = int(height * 0.22)
                    ty1 = int(height * 0.78)
                    dark_px, band_total = decoded.count_dark_ink_in_box(tx0, ty0, tx1, ty1)
                    dark_ratio = (dark_px / band_total) if band_total > 0 else 0.0
                    text_band_info = {
                        "dark_ink_pixels": dark_px,
                        "band_pixels": band_total,
                        "dark_ink_ratio": round(dark_ratio, 6),
                    }
                    if dark_px < 50 or dark_ratio < 0.0005:
                        shot_errors.append(
                            f"{rel_png}: selftest text band lacks rendered ink "
                            f"(dark_px={dark_px}, ratio={dark_ratio:.6f})"
                        )

        raw_expected_texts = shot_meta.get("expected_texts")
        if not isinstance(raw_expected_texts, list) or len(raw_expected_texts) == 0:
            dir_texts = dir_meta.get("expected_texts")
            raw_expected_texts = dir_texts if isinstance(dir_texts, list) else []
        expected_texts_list = [str(t) for t in raw_expected_texts if isinstance(t, str) and t != ""]

        global_errors.extend(shot_errors)
        entry: dict[str, Any] = {
            "path": rel_png,
            "name": png_path.name,
            "sha256": sha256_hex,
            "size_bytes": len(raw),
            "width": width,
            "height": height,
            "bit_depth": bit_depth,
            "color_type": color_type,
            "non_white_ratio": round(non_white_ratio, 6),
            "non_black_ratio": round(non_black_ratio, 6),
            "platform": shot_meta.get("platform") or dir_meta.get("platform") or "unknown",
            "profile": shot_meta.get("profile") or dir_meta.get("profile") or "unknown",
            "step": shot_meta.get("step") or png_path.stem,
            "expected_texts": expected_texts_list,
            "color_calibration_checked": color_cal_checked,
            "color_calibration_ok": color_cal_ok,
            "checks_ok": len(shot_errors) == 0,
            "errors": shot_errors,
        }
        if color_cal_details:
            entry["color_calibration"] = color_cal_details
        if text_band_info is not None:
            entry["selftest_text_band"] = text_band_info
        screenshot_entries.append(entry)

    if check_selftest_text and strict and selftest_text_checked_count == 0:
        global_errors.append("--check-selftest-text requested in --strict mode but 0 selftest screenshots found")

    if contact_sheet_out is not None and decoded_for_sheet:
        write_contact_sheet_png(decoded_for_sheet, contact_sheet_out)

    overall_ok = len(global_errors) == 0
    manifest: dict[str, Any] = {
        "schema_version": 2,
        "generated_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "input_dir": str(input_dir),
        "ok": overall_ok,
        "strict": strict,
        "check_selftest_text": check_selftest_text,
        "screenshot_count": len(screenshot_entries),
        "groundtruth_count": len(gt_records),
        "screenshots": screenshot_entries,
        "groundtruth_files": gt_records,
        "errors": global_errors,
    }
    if contact_sheet_out is not None and decoded_for_sheet:
        manifest["contact_sheet_path"] = str(contact_sheet_out.resolve())

    if manifest_out is not None:
        manifest_out.parent.mkdir(parents=True, exist_ok=True)
        tmp_path = manifest_out.with_suffix(manifest_out.suffix + ".tmp")
        tmp_path.write_text(
            json.dumps(manifest, ensure_ascii=False, indent=2) + "\n",
            encoding="utf-8",
        )
        os.replace(tmp_path, manifest_out)

    return overall_ok, manifest


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Pure-stdlib visual groundtruth verifier and visual_manifest.json generator"
    )
    parser.add_argument("--input-dir", required=True, help="Directory containing PNG screenshots & groundtruth JSON")
    parser.add_argument(
        "--manifest-out",
        default="",
        help="Output path for visual_manifest.json (default: <input-dir>/visual_manifest.json)",
    )
    parser.add_argument(
        "--contact-sheet-out",
        default="",
        help="Optional output path for pure-stdlib PNG contact sheet",
    )
    parser.add_argument(
        "--check-selftest-text",
        action="store_true",
        help="Enforce selftest canary rendered text ink presence & zero rendered_text_mismatch",
    )
    parser.add_argument(
        "--strict",
        action="store_true",
        help="Strict mode: fail on 0 PNGs or missing selftest metadata",
    )
    args = parser.parse_args(argv)

    input_dir = Path(args.input_dir)
    manifest_out = Path(args.manifest_out) if args.manifest_out else (input_dir / "visual_manifest.json")
    contact_out = Path(args.contact_sheet_out) if args.contact_sheet_out else None

    ok, manifest = verify_directory(
        input_dir,
        manifest_out=manifest_out,
        contact_sheet_out=contact_out,
        check_selftest_text=args.check_selftest_text,
        strict=args.strict,
    )

    if not ok:
        sys.stderr.write(
            f"VISUAL_GROUNDTRUTH_FAILED screenshots={manifest['screenshot_count']} "
            f"errors={len(manifest['errors'])}\n"
        )
        for err in manifest["errors"][:40]:
            sys.stderr.write(f"  - {err}\n")
        return 1

    print(
        f"VISUAL_GROUNDTRUTH_OK screenshots={manifest['screenshot_count']} "
        f"groundtruth={manifest['groundtruth_count']} manifest={manifest_out}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
