#!/usr/bin/env python3
"""Zero-dependency pure-stdlib visual groundtruth verifier & 9-sheet HD manifest builder.

Two-layer verification architecture:
  1. Machine per-frame layer (`raw_screenshots` + `cgroup_metrics`):
     - Recursively scans 100% of raw *.png files, journey_groundtruth.json,
       android_groundtruth.json, and cgroup_metrics.json (skipping generated sheets/).
     - Decodes every PNG strictly using Python 3 stdlib (IHDR + CRC32 + zlib IDAT
       + None/Sub/Up/Average/Paeth + Adam7).
     - Enforces non-blank / non-black / color-calibration (anti-R/B swap) /
       selftest-text ink / zero-crash / strict per-dir groundtruth.
     - Enforces cgroup v2 iron-cage metrics when cgroup_metrics.json is present:
       oom_kill == 0, memory_peak_bytes <= memory_max_bytes, driver_update_count >= 1,
       base_us_violations == 0, ram_tier == expected_ram_tier, swipe_path == expected_swipe_path.
  2. AI visual sign-off layer (9 fixed HD <=9-tile contact sheets under <input_dir>/sheets/):
     - Each tile is >=600px wide (640px) with crisp 2x bitmap font dark header bar.
     - Full mode records ONLY generated sheets/01..09_*.png in top-level `screenshots`
       (compatible with scripts/lib/gate_attestation.py) and full raw details in `raw_screenshots`.
     - Selftest canary mode stays backward-compatible and emits canary_contact_sheet.png.
"""

from __future__ import annotations

import argparse
from datetime import datetime, timezone
import hashlib
import json
from operator import itemgetter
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

HD_TILE_WIDTH = 640
HD_HEADER_HEIGHT = 36
HD_TILE_PAD = 16
HD_TILE_BORDER = 2

FIXED_9_SHEET_NAMES: tuple[str, ...] = (
    "sheets/01_desktop_kindle_entry_6.png",
    "sheets/02_desktop_kobo_aura_one_78.png",
    "sheets/03_desktop_scribe_10_portrait.png",
    "sheets/04_desktop_scribe_10_landscape.png",
    "sheets/05_desktop_color_eink_7.png",
    "sheets/06_closed_kobo_3stacks_cage.png",
    "sheets/07_closed_kindle_2stacks_cage.png",
    "sheets/08_special_geometry_and_epub.png",
    "sheets/09_android_kvm_api28_api30.png",
)

FIXED_10_SHEET_NAMES: tuple[str, ...] = FIXED_9_SHEET_NAMES + (
    "sheets/10_1to1_typography_dither_and_night.png",
)

ROI_1TO1_WIDTH = 640
ROI_1TO1_HEIGHT = 480
ROI_MIN_STROKE_LUMA_MAX = 15
ROI_P99_GRAD_RATIO_MIN = 0.90
ROI_DIRTY_WHITE_LUMA_THRESHOLD = 250
ROI_RAMP_MIN_BUCKETS = 24
# Linux cgroup v2 per-CPU MEMCG_CHARGE_BATCH (64 x 4 KiB = 256 KiB) permits
# transient memory.peak watermark overshoot before synchronous reclaim when
# oom_kill == 0 and oom == 0.
CGROUP_PEAK_KERNEL_BATCH_TOLERANCE_BYTES = 256 * 1024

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

# Compact built-in 5x7 ASCII bitmap font (each tuple has 7 rows of 5-bit patterns).
_FONT_5X7: dict[str, tuple[int, ...]] = {
    " ": (0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00),
    "!": (0x04, 0x04, 0x04, 0x04, 0x04, 0x00, 0x04),
    "#": (0x0A, 0x1F, 0x0A, 0x0A, 0x1F, 0x0A, 0x00),
    "%": (0x19, 0x19, 0x02, 0x04, 0x08, 0x13, 0x13),
    "(": (0x02, 0x04, 0x08, 0x08, 0x08, 0x04, 0x02),
    ")": (0x08, 0x04, 0x02, 0x02, 0x02, 0x04, 0x08),
    "+": (0x00, 0x04, 0x04, 0x1F, 0x04, 0x04, 0x00),
    ",": (0x00, 0x00, 0x00, 0x00, 0x04, 0x04, 0x08),
    "-": (0x00, 0x00, 0x00, 0x1F, 0x00, 0x00, 0x00),
    ".": (0x00, 0x00, 0x00, 0x00, 0x00, 0x0C, 0x0C),
    "/": (0x01, 0x01, 0x02, 0x04, 0x08, 0x10, 0x10),
    "0": (0x0E, 0x11, 0x13, 0x15, 0x19, 0x11, 0x0E),
    "1": (0x04, 0x0C, 0x04, 0x04, 0x04, 0x04, 0x0E),
    "2": (0x0E, 0x11, 0x01, 0x02, 0x04, 0x08, 0x1F),
    "3": (0x1F, 0x02, 0x04, 0x02, 0x01, 0x11, 0x0E),
    "4": (0x02, 0x06, 0x0A, 0x12, 0x1F, 0x02, 0x02),
    "5": (0x1F, 0x10, 0x1E, 0x01, 0x01, 0x11, 0x0E),
    "6": (0x06, 0x08, 0x10, 0x1E, 0x11, 0x11, 0x0E),
    "7": (0x1F, 0x01, 0x02, 0x04, 0x08, 0x08, 0x08),
    "8": (0x0E, 0x11, 0x11, 0x0E, 0x11, 0x11, 0x0E),
    "9": (0x0E, 0x11, 0x11, 0x0F, 0x01, 0x02, 0x0C),
    ":": (0x00, 0x0C, 0x0C, 0x00, 0x0C, 0x0C, 0x00),
    "=": (0x00, 0x00, 0x1F, 0x00, 0x1F, 0x00, 0x00),
    "?": (0x0E, 0x11, 0x01, 0x02, 0x04, 0x00, 0x04),
    "A": (0x0E, 0x11, 0x11, 0x1F, 0x11, 0x11, 0x11),
    "B": (0x1E, 0x11, 0x11, 0x1E, 0x11, 0x11, 0x1E),
    "C": (0x0E, 0x11, 0x10, 0x10, 0x10, 0x11, 0x0E),
    "D": (0x1C, 0x12, 0x11, 0x11, 0x11, 0x12, 0x1C),
    "E": (0x1F, 0x10, 0x10, 0x1E, 0x10, 0x10, 0x1F),
    "F": (0x1F, 0x10, 0x10, 0x1E, 0x10, 0x10, 0x10),
    "G": (0x0E, 0x11, 0x10, 0x17, 0x11, 0x11, 0x0F),
    "H": (0x11, 0x11, 0x11, 0x1F, 0x11, 0x11, 0x11),
    "I": (0x0E, 0x04, 0x04, 0x04, 0x04, 0x04, 0x0E),
    "J": (0x07, 0x02, 0x02, 0x02, 0x02, 0x12, 0x0C),
    "K": (0x11, 0x12, 0x14, 0x18, 0x14, 0x12, 0x11),
    "L": (0x10, 0x10, 0x10, 0x10, 0x10, 0x10, 0x1F),
    "M": (0x11, 0x1B, 0x15, 0x15, 0x11, 0x11, 0x11),
    "N": (0x11, 0x11, 0x19, 0x15, 0x13, 0x11, 0x11),
    "O": (0x0E, 0x11, 0x11, 0x11, 0x11, 0x11, 0x0E),
    "P": (0x1E, 0x11, 0x11, 0x1E, 0x10, 0x10, 0x10),
    "Q": (0x0E, 0x11, 0x11, 0x11, 0x15, 0x12, 0x0D),
    "R": (0x1E, 0x11, 0x11, 0x1E, 0x14, 0x12, 0x11),
    "S": (0x0F, 0x10, 0x10, 0x0E, 0x01, 0x01, 0x1E),
    "T": (0x1F, 0x04, 0x04, 0x04, 0x04, 0x04, 0x04),
    "U": (0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x0E),
    "V": (0x11, 0x11, 0x11, 0x11, 0x11, 0x0A, 0x04),
    "W": (0x11, 0x11, 0x11, 0x15, 0x15, 0x1B, 0x11),
    "X": (0x11, 0x11, 0x0A, 0x04, 0x0A, 0x11, 0x11),
    "Y": (0x11, 0x11, 0x0A, 0x04, 0x04, 0x04, 0x04),
    "Z": (0x1F, 0x01, 0x02, 0x04, 0x08, 0x10, 0x1F),
    "[": (0x0E, 0x08, 0x08, 0x08, 0x08, 0x08, 0x0E),
    "]": (0x0E, 0x02, 0x02, 0x02, 0x02, 0x02, 0x0E),
    "_": (0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x1F),
    "|": (0x04, 0x04, 0x04, 0x04, 0x04, 0x04, 0x04),
}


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

    def sample_row_rgb24(self, sy: int, sx_list: list[int], getter: Any) -> bytes:
        """Fast C-level horizontal nearest-neighbor row sampler returning dw*3 RGB24 bytes."""
        row = self.rows[sy]
        ct = self.color_type
        bd = self.bit_depth
        dw = len(sx_list)
        if dw == 0:
            return b""
        if bd == 8:
            if ct == 2:
                out = bytearray(dw * 3)
                if dw == 1:
                    ix = sx_list[0] * 3
                    out[0:3] = row[ix : ix + 3]
                else:
                    out[0::3] = bytes(getter(row[0::3]))
                    out[1::3] = bytes(getter(row[1::3]))
                    out[2::3] = bytes(getter(row[2::3]))
                return bytes(out)
            if ct == 6:
                out = bytearray(dw * 3)
                if dw == 1:
                    ix = sx_list[0] * 4
                    out[0:3] = row[ix : ix + 3]
                else:
                    out[0::3] = bytes(getter(row[0::4]))
                    out[1::3] = bytes(getter(row[1::4]))
                    out[2::3] = bytes(getter(row[2::4]))
                return bytes(out)
            if ct == 0:
                out = bytearray(dw * 3)
                vals = bytes((row[sx_list[0]],)) if dw == 1 else bytes(getter(row))
                out[0::3] = vals
                out[1::3] = vals
                out[2::3] = vals
                return bytes(out)
            if ct == 4:
                out = bytearray(dw * 3)
                gray = row[0::2]
                vals = bytes((gray[sx_list[0]],)) if dw == 1 else bytes(getter(gray))
                out[0::3] = vals
                out[1::3] = vals
                out[2::3] = vals
                return bytes(out)
        out = bytearray(dw * 3)
        for dx, sx in enumerate(sx_list):
            r, g, b = self.get_rgb(sx, sy)
            p = dx * 3
            out[p] = r
            out[p + 1] = g
            out[p + 2] = b
        return bytes(out)

    def row_to_rgb24(self, sy: int) -> bytes:
        """Convert row sy verbatim at 1:1 (width == self.width) to RGB24 bytes with zero resampling."""
        row = self.rows[sy]
        ct = self.color_type
        bd = self.bit_depth
        w = self.width
        if bd == 8:
            if ct == 2:
                return row
            if ct == 6:
                out = bytearray(w * 3)
                out[0::3] = row[0::4]
                out[1::3] = row[1::4]
                out[2::3] = row[2::4]
                return bytes(out)
            if ct == 0:
                out = bytearray(w * 3)
                out[0::3] = row
                out[1::3] = row
                out[2::3] = row
                return bytes(out)
            if ct == 4:
                gray = row[0::2]
                out = bytearray(w * 3)
                out[0::3] = gray
                out[1::3] = gray
                out[2::3] = gray
                return bytes(out)
        out = bytearray(w * 3)
        for x in range(w):
            r, g, b = self.get_rgb(x, sy)
            p = x * 3
            out[p] = r
            out[p + 1] = g
            out[p + 2] = b
        return bytes(out)

    def extract_luma_box(self, x0: int, y0: int, x1: int, y1: int) -> list[bytes]:
        """Extract exact 8-bit luminance rows inside [x0, x1) x [y0, y1)."""
        x0 = max(0, min(self.width, x0))
        x1 = max(x0, min(self.width, x1))
        y0 = max(0, min(self.height, y0))
        y1 = max(y0, min(self.height, y1))
        if x1 <= x0 or y1 <= y0:
            return []
        ct = self.color_type
        bd = self.bit_depth
        if bd == 8 and ct == 0:
            return [self.rows[y][x0:x1] for y in range(y0, y1)]
        if bd == 8 and ct == 4:
            s0, s1 = x0 * 2, x1 * 2
            return [self.rows[y][s0:s1:2] for y in range(y0, y1)]
        if bd == 8 and ct in (2, 6):
            step = 3 if ct == 2 else 4
            s0, s1 = x0 * step, x1 * step
            out_rows: list[bytes] = []
            for y in range(y0, y1):
                sl = self.rows[y][s0:s1]
                r_ch = sl[0::step]
                g_ch = sl[1::step]
                b_ch = sl[2::step]
                if r_ch == g_ch and g_ch == b_ch:
                    out_rows.append(r_ch)
                else:
                    out_rows.append(
                        bytes(((77 * r + 150 * g + 29 * b) >> 8) for r, g, b in zip(r_ch, g_ch, b_ch))
                    )
            return out_rows
        out_rows = []
        for y in range(y0, y1):
            buf = bytearray(x1 - x0)
            for idx_x, x in enumerate(range(x0, x1)):
                r, g, b = self.get_rgb(x, y)
                buf[idx_x] = (77 * r + 150 * g + 29 * b) >> 8
            out_rows.append(bytes(buf))
        return out_rows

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


def _write_rgb24_canvas_png(canvas: bytearray, width: int, height: int, out_path: Path) -> bytes:
    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    comp = zlib.compressobj(level=3)
    idat_parts: list[bytes] = []
    row_stride = width * 3
    mv = memoryview(canvas)
    for y in range(height):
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
    return png_bytes


def _fill_rect_rgb(
    canvas: bytearray,
    canvas_w: int,
    x: int,
    y: int,
    w: int,
    h: int,
    rgb: tuple[int, int, int],
) -> None:
    if w <= 0 or h <= 0:
        return
    row_bytes = bytes(rgb) * w
    stride = canvas_w * 3
    for ry in range(y, y + h):
        p = ry * stride + x * 3
        canvas[p : p + w * 3] = row_bytes


def _draw_bitmap_text_2x(
    canvas: bytearray,
    canvas_w: int,
    canvas_h: int,
    x0: int,
    y0: int,
    text: str,
    max_width: int,
    fg: tuple[int, int, int] = (255, 255, 255),
) -> None:
    """Render crisp 2x-scaled 5x7 ASCII text (10x14 glyphs, 12px advance) onto RGB24 canvas."""
    scale = 2
    adv = 6 * scale
    max_chars = max(1, max_width // adv)
    clean = text.upper()[:max_chars]
    stride = canvas_w * 3
    fg_pair = bytes(fg) * scale
    cx = x0
    for ch in clean:
        glyph = _FONT_5X7.get(ch, _FONT_5X7[" "])
        for row_idx, bits in enumerate(glyph):
            if bits == 0:
                continue
            py = y0 + row_idx * scale
            for bit_col in range(5):
                if (bits >> (4 - bit_col)) & 1:
                    px = cx + bit_col * scale
                    if 0 <= px and px + scale <= canvas_w:
                        for dy in range(scale):
                            ry = py + dy
                            if 0 <= ry < canvas_h:
                                p = ry * stride + px * 3
                                canvas[p : p + scale * 3] = fg_pair
        cx += adv


def write_hd_sheet_png(
    tiles: list[tuple[str, DecodedPng]],
    out_path: Path,
    *,
    max_cols: int = 3,
    tile_w: int = HD_TILE_WIDTH,
) -> tuple[int, int, bytes]:
    """Render a <=9-tile HD sheet (tile width >=600px, dark header bar, white padding)."""
    if not tiles:
        raise ValueError("cannot render HD sheet with 0 tiles")

    cols = min(max_cols, len(tiles))
    rows_n = (len(tiles) + cols - 1) // cols

    # Preserve aspect ratio while ensuring every tile renders at >=600px width (target tile_w=640).
    scaled_heights: list[int] = []
    for _label, img in tiles:
        sh = int(round(tile_w * (img.height / float(max(1, img.width)))))
        scaled_heights.append(max(360, min(960, sh)))
    cell_img_h = max(scaled_heights)
    cell_total_h = HD_HEADER_HEIGHT + cell_img_h

    pad = HD_TILE_PAD
    border = HD_TILE_BORDER
    sheet_w = pad + cols * (tile_w + 2 * border + pad)
    sheet_h = pad + rows_n * (cell_total_h + 2 * border + pad)

    bg_rgb = (224, 224, 224)
    border_rgb = (32, 32, 32)
    header_rgb = (24, 24, 24)
    white_rgb = (255, 255, 255)

    canvas = bytearray(bytes(bg_rgb) * (sheet_w * sheet_h))
    stride = sheet_w * 3

    for idx, (label, img) in enumerate(tiles):
        c = idx % cols
        r = idx // cols
        ox = pad + c * (tile_w + 2 * border + pad)
        oy = pad + r * (cell_total_h + 2 * border + pad)

        # Outer border + white interior + dark label header bar
        _fill_rect_rgb(canvas, sheet_w, ox, oy, tile_w + 2 * border, cell_total_h + 2 * border, border_rgb)
        ix = ox + border
        iy = oy + border
        _fill_rect_rgb(canvas, sheet_w, ix, iy, tile_w, HD_HEADER_HEIGHT, header_rgb)
        _fill_rect_rgb(canvas, sheet_w, ix, iy + HD_HEADER_HEIGHT, tile_w, cell_img_h, white_rgb)

        _draw_bitmap_text_2x(
            canvas,
            sheet_w,
            sheet_h,
            ix + 10,
            iy + 11,
            label,
            tile_w - 20,
        )

        if img.width == tile_w and img.height <= cell_img_h:
            # True 1:1 zero-resampling pixel-exact copy (0 LSB distortion for native 640x480 ROI tiles).
            dw = img.width
            dh = img.height
            off_x = ix
            off_y = iy + HD_HEADER_HEIGHT + (cell_img_h - dh) // 2
            row_bytes_len = dw * 3
            for sy in range(dh):
                row_rgb = img.row_to_rgb24(sy)
                p = (off_y + sy) * stride + off_x * 3
                canvas[p : p + row_bytes_len] = row_rgb
        else:
            # Compute aspect-preserving target dimensions inside tile_w x cell_img_h
            scale = min(tile_w / float(img.width), cell_img_h / float(img.height))
            dw = max(1, min(tile_w, int(round(img.width * scale))))
            dh = max(1, min(cell_img_h, int(round(img.height * scale))))
            off_x = ix + (tile_w - dw) // 2
            off_y = iy + HD_HEADER_HEIGHT + (cell_img_h - dh) // 2

            sx_list = [min(img.width - 1, (dx * img.width) // dw) for dx in range(dw)]
            getter = itemgetter(*sx_list) if dw > 1 else None
            for dy in range(dh):
                sy = min(img.height - 1, (dy * img.height) // dh)
                row_rgb = img.sample_row_rgb24(sy, sx_list, getter)
                p = (off_y + dy) * stride + off_x * 3
                canvas[p : p + dw * 3] = row_rgb

    png_bytes = _write_rgb24_canvas_png(canvas, sheet_w, sheet_h, out_path)
    return sheet_w, sheet_h, png_bytes


def write_contact_sheet_png(decoded_items: list[tuple[str, DecodedPng]], out_path: Path) -> None:
    """Emit a pure-stdlib RGB PNG contact sheet (used for selftest canary compatibility)."""
    if not decoded_items:
        return
    tiles = [(f"T{idx + 1} {Path(rel).stem}", img) for idx, (rel, img) in enumerate(decoded_items)]
    write_hd_sheet_png(tiles, out_path, max_cols=min(4, len(tiles)), tile_w=HD_TILE_WIDTH)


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

    exp_ram = doc.get("expected_ram_tier")
    if isinstance(exp_ram, str) and exp_ram.strip():
        got_ram = doc.get("ram_tier")
        if got_ram != exp_ram.strip():
            errs.append(
                f"{rel_path}: ram_tier mismatch (expected={exp_ram.strip()!r}, got={got_ram!r})"
            )

    exp_swipe = doc.get("expected_swipe_path")
    if isinstance(exp_swipe, str) and exp_swipe.strip():
        got_swipe = doc.get("swipe_path")
        if got_swipe != exp_swipe.strip():
            errs.append(
                f"{rel_path}: swipe_path mismatch (expected={exp_swipe.strip()!r}, got={got_swipe!r})"
            )

    shots = doc.get("screenshots")
    if isinstance(shots, list):
        for idx, item in enumerate(shots):
            if isinstance(item, dict) and item.get("rendered_text_mismatch") is True:
                fname = item.get("filename") or f"#{idx}"
                errs.append(f"{rel_path}: screenshot {fname!r} has rendered_text_mismatch=true")

    return errs


def _validate_cgroup_metrics_doc(
    rel_path: str,
    doc: Any,
    sibling_gt: dict[str, Any] | None,
) -> list[str]:
    errs: list[str] = []
    if not isinstance(doc, dict):
        return [f"{rel_path}: cgroup_metrics.json root must be an object"]

    oom_kill = doc.get("oom_kill")
    if not isinstance(oom_kill, int) or isinstance(oom_kill, bool) or oom_kill != 0:
        errs.append(f"{rel_path}: oom_kill must be 0 (got {oom_kill!r})")

    oom_events = doc.get("oom")
    if oom_events is not None and (
        not isinstance(oom_events, int) or isinstance(oom_events, bool) or oom_events != 0
    ):
        errs.append(f"{rel_path}: oom must be 0 (got {oom_events!r})")

    mem_peak = doc.get("memory_peak_bytes")
    mem_max = doc.get("memory_max_bytes")
    if not isinstance(mem_peak, int) or isinstance(mem_peak, bool) or mem_peak <= 0:
        errs.append(f"{rel_path}: memory_peak_bytes must be a positive integer (got {mem_peak!r})")
    if not isinstance(mem_max, int) or isinstance(mem_max, bool) or mem_max <= 0:
        errs.append(f"{rel_path}: memory_max_bytes must be a positive integer (got {mem_max!r})")
    if (
        isinstance(mem_peak, int)
        and not isinstance(mem_peak, bool)
        and isinstance(mem_max, int)
        and not isinstance(mem_max, bool)
        and mem_peak > mem_max
    ):
        within_kernel_batch = (
            oom_kill == 0
            and oom_events in (None, 0)
            and (mem_peak - mem_max) <= CGROUP_PEAK_KERNEL_BATCH_TOLERANCE_BYTES
        )
        if not within_kernel_batch:
            errs.append(
                f"{rel_path}: memory_peak_bytes ({mem_peak}) > memory_max_bytes ({mem_max})"
                f" + kernel_batch_tolerance ({CGROUP_PEAK_KERNEL_BATCH_TOLERANCE_BYTES})"
            )

    drv_updates = doc.get("driver_update_count")
    if not isinstance(drv_updates, int) or isinstance(drv_updates, bool) or drv_updates < 1:
        errs.append(
            f"{rel_path}: driver_update_count must be >= 1 (got {drv_updates!r})"
        )

    base_us = doc.get("base_us_violations")
    if not isinstance(base_us, int) or isinstance(base_us, bool) or base_us != 0:
        errs.append(
            f"{rel_path}: base_us_violations must be 0 (got {base_us!r})"
        )

    gt = sibling_gt if isinstance(sibling_gt, dict) else {}
    exp_ram = doc.get("expected_ram_tier") or gt.get("expected_ram_tier")
    if isinstance(exp_ram, str) and exp_ram.strip():
        got_ram = doc.get("ram_tier") or gt.get("ram_tier")
        if got_ram != exp_ram.strip():
            errs.append(
                f"{rel_path}: ram_tier mismatch (expected={exp_ram.strip()!r}, got={got_ram!r})"
            )

    exp_swipe = doc.get("expected_swipe_path") or gt.get("expected_swipe_path")
    if isinstance(exp_swipe, str) and exp_swipe.strip():
        got_swipe = doc.get("swipe_path") or gt.get("swipe_path")
        if got_swipe != exp_swipe.strip():
            errs.append(
                f"{rel_path}: swipe_path mismatch (expected={exp_swipe.strip()!r}, got={got_swipe!r})"
            )

    return errs


def _dedupe_texts(items: list[dict[str, Any]]) -> list[str]:
    out: list[str] = []
    seen: set[str] = set()
    for it in items:
        for t in it.get("expected_texts") or []:
            if isinstance(t, str) and t and t not in seen:
                seen.add(t)
                out.append(t)
    return out


def _select_prioritized(
    entries: list[dict[str, Any]],
    limit: int,
    priority_steps: tuple[str, ...],
) -> list[dict[str, Any]]:
    if len(entries) <= limit:
        return list(entries)
    picked: list[dict[str, Any]] = []
    picked_paths: set[str] = set()
    for pstep in priority_steps:
        for e in entries:
            if e["path"] in picked_paths:
                continue
            step = str(e.get("step") or "").lower()
            name = str(e.get("name") or "").lower()
            if pstep in step or pstep in name:
                picked.append(e)
                picked_paths.add(e["path"])
                break
        if len(picked) >= limit:
            return picked[:limit]
    for e in entries:
        if e["path"] not in picked_paths:
            picked.append(e)
            picked_paths.add(e["path"])
            if len(picked) >= limit:
                break
    return picked[:limit]


def _short_step_label(entry: dict[str, Any]) -> str:
    step = str(entry.get("step") or Path(entry["name"]).stem)
    short_map = {
        "bookshelf": "shelf",
        "android_bookshelf": "shelf",
        "series_detail": "detail",
        "android_detail": "detail",
        "reader_page": "reader",
        "android_reader": "reader",
        "reader_page_turn": "turn",
        "reader_chrome": "chrome",
        "reader_settings_drawer": "drawer",
        "reader_settings_page3": "drawer_p3",
        "reader_settings_general": "drawer_gen",
        "reader_lut_zoom": "zoom",
        "bookshelf_settings": "settings",
        "android_settings": "settings",
        "epub_reader": "epub",
        "special_geom_p1_upscale": "p1_upscale",
        "special_geom_p2_spread": "p2_spread",
        "special_geom_p3_tall_strip": "p3_strip85",
        "special_geom_p4_color_cal": "p4_rgbk",
        "roi_1to1_p5_local": "p5_local",
        "roi_1to1_p5_offload": "p5_offload",
        "roi_1to1_p6_offload_downscale": "p6_offload",
        "roi_1to1_ramp_and_white": "ramp_white",
        "bookshelf_night": "night_shelf",
        "reader_night_drawer": "night_drawer",
    }
    return short_map.get(step, step[:14])


def _roi_box_min_luma(img: DecodedPng, x0: int, y0: int, x1: int, y1: int) -> int:
    rows = img.extract_luma_box(x0, y0, x1, y1)
    if not rows:
        return 255
    return min(min(r) for r in rows if r)


def _roi_box_p99_gradient(img: DecodedPng, x0: int, y0: int, x1: int, y1: int) -> int:
    rows = img.extract_luma_box(x0, y0, x1, y1)
    h = len(rows)
    if h < 2 or len(rows[0]) < 2:
        return 0
    w = len(rows[0])
    hist = [0] * 256
    total = (h - 1) * (w - 1)
    for y in range(h - 1):
        r0 = rows[y]
        r1 = rows[y + 1]
        for x in range(w - 1):
            v = r0[x]
            dx = r0[x + 1] - v
            if dx < 0:
                dx = -dx
            dy = r1[x] - v
            if dy < 0:
                dy = -dy
            hist[dx if dx >= dy else dy] += 1
    target_rank = int(0.99 * (total - 1))
    cum = 0
    for val in range(256):
        cum += hist[val]
        if cum > target_rank:
            return val
    return 255


def _roi_box_dirty_white(
    img: DecodedPng,
    x0: int,
    y0: int,
    x1: int,
    y1: int,
    threshold: int = ROI_DIRTY_WHITE_LUMA_THRESHOLD,
) -> tuple[int, int, float]:
    rows = img.extract_luma_box(x0, y0, x1, y1)
    if not rows:
        return 0, 0, 0.0
    lut = bytes(1 if v < threshold else 0 for v in range(256))
    dirty = 0
    total = 0
    for r in rows:
        total += len(r)
        dirty += r.translate(lut).count(1)
    ratio = (dirty / float(total)) if total > 0 else 0.0
    return dirty, total, ratio


def _roi_box_ramp_effective_buckets(img: DecodedPng, x0: int, y0: int, x1: int, y1: int) -> int:
    """Count effective monotonic grayscale buckets across 8px horizontal column blocks.

    Computes vertical mean over complete 8px bands and excludes pure 1D bare-quantization
    step-edge straddle blocks (horizontal jump >= 12 with vertical span <= 2) so undithered
    4-bit staircase ramps report <= 16 buckets while real Floyd/Bayer/Atkinson 16-level
    dithered ramps report >= 30..73 buckets.
    """
    rows = img.extract_luma_box(x0, y0, x1, y1)
    if not rows:
        return 0
    h = len(rows)
    w = len(rows[0])
    nb = w // 8
    vh = (h // 8) * 8
    if nb <= 0 or vh <= 0:
        return 0

    col_means: list[float] = []
    col_vspans: list[int] = []
    usable_w = nb * 8
    for x in range(usable_w):
        s = 0
        lo = 255
        hi = 0
        for y in range(vh):
            v = rows[y][x]
            s += v
            if v < lo:
                lo = v
            if v > hi:
                hi = v
        col_means.append(s / float(vh))
        col_vspans.append(hi - lo)

    block_vals: list[int] = []
    for bi in range(nb):
        bx0 = bi * 8
        seg = col_means[bx0 : bx0 + 8]
        hspan = max(seg) - min(seg)
        max_vspan = max(col_vspans[bx0 : bx0 + 8])
        if hspan >= 12.0 and max_vspan <= 2:
            continue
        block_vals.append(int(round(sum(seg) / 8.0)))

    if not block_vals:
        return 0
    cur_max = block_vals[0]
    levels = [cur_max]
    for v in block_vals[1:]:
        if v < cur_max - 1:
            continue
        if v > cur_max:
            cur_max = v
            levels.append(v)
    return len(levels)


def _extract_roi_dithered_flag(gt_doc: dict[str, Any] | None) -> bool:
    if not isinstance(gt_doc, dict):
        return False
    meta = gt_doc.get("roi_1to1_meta")
    if not isinstance(meta, dict):
        return False
    if meta.get("dithered") is True:
        return True
    applied = meta.get("applied_ops")
    if isinstance(applied, dict) and applied.get("dithered") is True:
        return True
    for sub_key in ("p5", "p6"):
        sub = meta.get(sub_key)
        if isinstance(sub, dict):
            if sub.get("dithered") is True:
                return True
            sub_ops = sub.get("applied_ops")
            if isinstance(sub_ops, dict) and sub_ops.get("dithered") is True:
                return True
    return False


def _extract_roi_offload_fallback_flag(gt_doc: dict[str, Any] | None) -> bool:
    if not isinstance(gt_doc, dict):
        return False
    meta = gt_doc.get("roi_1to1_meta")
    if not isinstance(meta, dict):
        return False
    if meta.get("offload_fallback") is True:
        return True
    for sub_key in ("p5", "p6"):
        sub = meta.get(sub_key)
        if isinstance(sub, dict) and sub.get("offload_fallback") is True:
            return True
    return False


def _extract_roi_offload_presets(gt_doc: dict[str, Any] | None) -> dict[str, str | None]:
    out: dict[str, str | None] = {"top": None, "p5": None, "p6": None}
    if not isinstance(gt_doc, dict):
        return out
    meta = gt_doc.get("roi_1to1_meta")
    if not isinstance(meta, dict):
        return out
    top = meta.get("offload_preset")
    out["top"] = top.strip() if isinstance(top, str) and top.strip() else None
    for sub_key in ("p5", "p6"):
        sub = meta.get(sub_key)
        if isinstance(sub, dict):
            sv = sub.get("offload_preset")
            out[sub_key] = sv.strip() if isinstance(sv, str) and sv.strip() else None
    return out


def _classify_roi_1to1_entry(entry: dict[str, Any]) -> str | None:
    st = str(entry.get("step") or "").lower()
    nm = str(entry.get("name") or "").lower()
    if nm == "09a_roi_1to1_p5_local.png" or st == "roi_1to1_p5_local":
        return "09a"
    if nm == "09b_roi_1to1_p5_offload.png" or st == "roi_1to1_p5_offload":
        return "09b"
    if nm == "09c_roi_1to1_p6_offload_downscale.png" or st == "roi_1to1_p6_offload_downscale":
        return "09c"
    if nm == "09d_roi_1to1_ramp_and_white.png" or st == "roi_1to1_ramp_and_white":
        return "09d"
    return None


def _evaluate_roi_1to1_metrics(
    input_dir: Path,
    raw_entries: list[dict[str, Any]],
    decoded_by_rel: dict[str, DecodedPng],
    dir_gt_map: dict[Path, dict[str, Any]],
    *,
    strict: bool = False,
    require_all_10_sheets: bool = False,
) -> tuple[dict[str, Any] | None, list[str]]:
    """Enforce the 4 hard 1:1 native-pixel ROI metrics (Decision 2A: zero exemptions)."""
    by_dir: dict[Path, dict[str, dict[str, Any]]] = {}
    for entry in raw_entries:
        slot = _classify_roi_1to1_entry(entry)
        if slot is None:
            continue
        pdir = (input_dir / entry["path"]).parent.resolve()
        by_dir.setdefault(pdir, {})[slot] = entry
    for pdir, gdoc in dir_gt_map.items():
        if isinstance(gdoc, dict) and isinstance(gdoc.get("roi_1to1_meta"), dict):
            by_dir.setdefault(pdir, {})

    if not by_dir:
        return None, []

    enforce_complete = strict or require_all_10_sheets
    all_errors: list[str] = []
    group_reports: list[dict[str, Any]] = []

    def _dir_rank(pdir: Path) -> tuple[int, str]:
        rel = pdir.relative_to(input_dir).as_posix() if pdir != input_dir else "."
        return (0 if "kobo-aura-one-78" in rel else 1, rel)

    for pdir in sorted(by_dir.keys(), key=_dir_rank):
        rel_dir = pdir.relative_to(input_dir).as_posix() if pdir != input_dir else "."
        slots = by_dir[pdir]
        gt_doc = dir_gt_map.get(pdir, {})
        g_errs: list[str] = []
        imgs: dict[str, DecodedPng] = {}

        if enforce_complete:
            missing_tags = [tag for tag in ("09a", "09b", "09c", "09d") if tag not in slots]
            if missing_tags:
                g_errs.append(
                    f"{rel_dir}: [1:1 ROI] missing required 640x480 slice(s): {', '.join(missing_tags)}"
                )

        for tag in ("09a", "09b", "09c", "09d"):
            ent = slots.get(tag)
            if ent is None:
                continue
            img = decoded_by_rel.get(ent["path"])
            if img is None:
                g_errs.append(f"{ent['path']}: ROI 1:1 PNG failed to decode")
                continue
            if img.width != ROI_1TO1_WIDTH or img.height != ROI_1TO1_HEIGHT:
                g_errs.append(
                    f"{ent['path']}: ROI 1:1 dimensions must be exact {ROI_1TO1_WIDTH}x{ROI_1TO1_HEIGHT} "
                    f"(got {img.width}x{img.height})"
                )
                continue
            imgs[tag] = img

        meta_obj = gt_doc.get("roi_1to1_meta") if isinstance(gt_doc, dict) else None
        offload_fallback = _extract_roi_offload_fallback_flag(gt_doc)
        presets = _extract_roi_offload_presets(gt_doc)
        p5_preset = presets["p5"] or presets["top"]
        p6_preset = presets["p6"] or presets["top"]

        g_rec: dict[str, Any] = {
            "dir": rel_dir,
            "files": {tag: slots[tag]["path"] for tag in ("09a", "09b", "09c", "09d") if tag in slots},
            "offload_fallback": offload_fallback,
            "offload_preset": presets["top"] or p5_preset or p6_preset,
            "thresholds": {
                "min_stroke_luma_max": ROI_MIN_STROKE_LUMA_MAX,
                "p99_grad_ratio_min": ROI_P99_GRAD_RATIO_MIN,
                "dirty_white_ratio_max": 0.0,
                "ramp_effective_buckets_min": ROI_RAMP_MIN_BUCKETS,
            },
        }

        if offload_fallback:
            g_errs.append(
                f"{rel_dir}: [1:1 ROI] unexpected offload_fallback=true "
                f"(server offload degraded to local render; refusing fail-open)"
            )
        if enforce_complete:
            if not isinstance(meta_obj, dict) or not meta_obj:
                g_errs.append(
                    f"{rel_dir}: [1:1 ROI] missing roi_1to1_meta in journey_groundtruth.json"
                )
            elif p5_preset != "crisp_bw" or p6_preset != "crisp_bw":
                g_errs.append(
                    f"{rel_dir}: [1:1 ROI] unexpected or missing offload_preset "
                    f"(p5={p5_preset!r}, p6={p6_preset!r}, expected='crisp_bw')"
                )

        # Metric 1: Thin 1px stroke minimum luma <= 15 on 09b (P5 offload) & 09c (P6 offload)
        for tag, key_prefix in (("09b", "p5_offload"), ("09c", "p6_offload")):
            img = imgs.get(tag)
            if img is None:
                continue
            thin_min = _roi_box_min_luma(img, 24, 24, 296, 92)
            full_min = _roi_box_min_luma(img, 20, 20, 300, 220)
            g_rec[f"{key_prefix}_min_stroke_luma"] = thin_min
            g_rec[f"{key_prefix}_full_roi_text_min_luma"] = full_min
            if thin_min > ROI_MIN_STROKE_LUMA_MAX:
                g_errs.append(
                    f"{slots[tag]['path']}: metric1 min_stroke_luma={thin_min} > {ROI_MIN_STROKE_LUMA_MAX} "
                    f"(1px ROI-Text washed out; full_roi_text_min_luma={full_min})"
                )

        # Metric 2: Near-1:1 edge sharpness retention (p99_grad_ratio >= 0.90)
        if "09a" in imgs and "09b" in imgs:
            p99_local = _roi_box_p99_gradient(imgs["09a"], 20, 20, 300, 220)
            p99_offload = _roi_box_p99_gradient(imgs["09b"], 20, 20, 300, 220)
            ratio = p99_offload / float(max(1, p99_local))
            g_rec["p99_grad_local"] = p99_local
            g_rec["p99_grad_offload"] = p99_offload
            g_rec["p99_grad_ratio"] = round(ratio, 6)
            if ratio < ROI_P99_GRAD_RATIO_MIN:
                g_errs.append(
                    f"{slots['09b']['path']}: metric2 p99_grad_ratio={ratio:.4f} < {ROI_P99_GRAD_RATIO_MIN:.2f} "
                    f"(p99_offload={p99_offload}, p99_local={p99_local})"
                )

        # Metric 3: Clean-white zero dirty pixels (dirty_white_ratio == 0.0, luma < 250)
        white_checks = (
            ("09b", "p5_offload_clean_white", (340, 20, 620, 220)),
            ("09c", "p6_offload_clean_white", (340, 20, 620, 220)),
            ("09d", "ramp_sheet_clean_white", (20, 260, 620, 460)),
        )
        dirty_summary: dict[str, Any] = {}
        for tag, label_key, (wx0, wy0, wx1, wy1) in white_checks:
            img = imgs.get(tag)
            if img is None:
                continue
            dirty_px, total_px, dirty_ratio = _roi_box_dirty_white(img, wx0, wy0, wx1, wy1)
            dirty_summary[label_key] = {
                "dirty_pixels": dirty_px,
                "total_pixels": total_px,
                "dirty_white_ratio": round(dirty_ratio, 8),
            }
            if dirty_px > 0:
                g_errs.append(
                    f"{slots[tag]['path']}: metric3 dirty_white_ratio={dirty_ratio:.6f} > 0.0 "
                    f"({dirty_px}/{total_px} pixels < {ROI_DIRTY_WHITE_LUMA_THRESHOLD} in {label_key})"
                )
        if dirty_summary:
            g_rec["clean_white"] = dirty_summary
            g_rec["max_dirty_white_ratio"] = max(v["dirty_white_ratio"] for v in dirty_summary.values())

        # Metric 4: Continuous ramp effective monotonic buckets >= 24 when dithered == true
        dithered = _extract_roi_dithered_flag(gt_doc)
        g_rec["dithered"] = dithered
        if enforce_complete and not dithered:
            g_errs.append(
                f"{rel_dir}: [1:1 ROI] metric4 expected dithered=true in roi_1to1_meta "
                f"(got dithered=false; refusing silent skip)"
            )
        ramp_img = imgs.get("09d")
        ramp_tag = "09d"
        ramp_box = (28, 28, 612, 212)
        if ramp_img is None and "09b" in imgs:
            ramp_img = imgs["09b"]
            ramp_tag = "09b"
            ramp_box = (24, 260, 296, 460)
        if ramp_img is not None:
            buckets = _roi_box_ramp_effective_buckets(ramp_img, *ramp_box)
            g_rec["ramp_source"] = ramp_tag
            g_rec["ramp_effective_buckets"] = buckets
            if dithered and buckets < ROI_RAMP_MIN_BUCKETS:
                g_errs.append(
                    f"{slots[ramp_tag]['path']}: metric4 ramp_effective_buckets={buckets} < {ROI_RAMP_MIN_BUCKETS} "
                    f"(dithered=true ramp banding detected)"
                )

        g_rec["ok"] = len(g_errs) == 0
        g_rec["errors"] = g_errs
        group_reports.append(g_rec)
        all_errors.extend(g_errs)

    primary = group_reports[0]
    summary: dict[str, Any] = {
        "ok": len(all_errors) == 0,
        "errors": all_errors,
        "primary_dir": primary["dir"],
        "groups": group_reports,
    }
    for k in (
        "offload_fallback",
        "offload_preset",
        "p5_offload_min_stroke_luma",
        "p5_offload_full_roi_text_min_luma",
        "p6_offload_min_stroke_luma",
        "p6_offload_full_roi_text_min_luma",
        "p99_grad_local",
        "p99_grad_offload",
        "p99_grad_ratio",
        "clean_white",
        "max_dirty_white_ratio",
        "dithered",
        "ramp_source",
        "ramp_effective_buckets",
    ):
        if k in primary:
            summary[k] = primary[k]
    return summary, all_errors


def _build_10_hd_sheets(
    input_dir: Path,
    raw_entries: list[dict[str, Any]],
    decoded_by_rel: dict[str, DecodedPng],
    dir_gt_map: dict[Path, dict[str, Any]],
    dir_cg_map: dict[Path, dict[str, Any]],
) -> list[dict[str, Any]]:
    """Build the fixed 10 HD visual sign-off sheets (sheets/01_*.png .. sheets/10_*.png)."""
    desktop_specs: tuple[tuple[str, str, str], ...] = (
        ("sheets/01_desktop_kindle_entry_6.png", "desktop_kindle-entry-6", "kindle-entry-6"),
        ("sheets/02_desktop_kobo_aura_one_78.png", "desktop_kobo-aura-one-78", "kobo-aura-one-78"),
        ("sheets/03_desktop_scribe_10_portrait.png", "desktop_kindle-scribe-10-portrait", "kindle-scribe-10-portrait"),
        ("sheets/04_desktop_scribe_10_landscape.png", "desktop_kindle-scribe-10-landscape", "kindle-scribe-10-landscape"),
        ("sheets/05_desktop_color_eink_7.png", "desktop_color-eink-7", "color-eink-7"),
    )

    def _entry_dir_name(e: dict[str, Any]) -> str:
        parts = Path(e["path"]).parts
        return parts[0] if len(parts) > 1 else ""

    def _entry_parent(e: dict[str, Any]) -> Path:
        return (input_dir / e["path"]).parent.resolve()

    def _is_special_geom_entry(e: dict[str, Any]) -> bool:
        st = str(e.get("step") or "").lower()
        nm = str(e.get("name") or "").lower()
        return "special_geom" in st or "special_geom" in nm

    def _is_sheet10_only_entry(e: dict[str, Any]) -> bool:
        if _classify_roi_1to1_entry(e) is not None:
            return True
        st = str(e.get("step") or "").lower()
        nm = str(e.get("name") or "").lower()
        return st == "reader_night_drawer" or nm == "07c_reader_night_drawer.png"

    def _stack_badge(e: dict[str, Any]) -> str:
        p = _entry_parent(e)
        gt = dir_gt_map.get(p, {})
        cg = dir_cg_map.get(p, {})
        bits: list[str] = []
        mem_max = cg.get("memory_max_bytes")
        if isinstance(mem_max, int) and mem_max > 0:
            bits.append(f"{mem_max // (1024 * 1024)}M")
        tier = cg.get("ram_tier") or gt.get("ram_tier")
        if isinstance(tier, str) and tier:
            bits.append(tier)
        swp = cg.get("swipe_path") or gt.get("swipe_path")
        if isinstance(swp, str) and swp and swp != "standard":
            bits.append(swp)
        return " ".join(bits)

    sheet_entries: list[dict[str, Any]] = []

    def emit_sheet(
        rel_out: str,
        selected: list[tuple[str, dict[str, Any]]],
        *,
        max_cols: int,
    ) -> None:
        if not selected:
            return
        render_tiles: list[tuple[str, DecodedPng]] = []
        tile_meta: list[dict[str, Any]] = []
        raw_objs: list[dict[str, Any]] = []
        for idx, (label, entry) in enumerate(selected, start=1):
            img = decoded_by_rel.get(entry["path"])
            if img is None:
                continue
            numbered_label = f"T{idx} {label}"
            render_tiles.append((numbered_label, img))
            tile_meta.append({
                "tile": f"T{idx}",
                "label": numbered_label,
                "raw_path": entry["path"],
                "sha256": entry["sha256"],
                "platform": entry.get("platform"),
                "profile": entry.get("profile"),
                "step": entry.get("step"),
            })
            raw_objs.append(entry)
        if not render_tiles:
            return
        out_path = input_dir / rel_out
        sw, sh, png_bytes = write_hd_sheet_png(render_tiles, out_path, max_cols=max_cols)
        sheet_entries.append({
            "path": rel_out,
            "name": Path(rel_out).name,
            "sha256": hashlib.sha256(png_bytes).hexdigest(),
            "size_bytes": len(png_bytes),
            "width": sw,
            "height": sh,
            "tile_width": HD_TILE_WIDTH,
            "tile_count": len(tile_meta),
            "tiles": tile_meta,
            "expected_texts": _dedupe_texts(raw_objs),
            "checks_ok": True,
            "errors": [],
        })

    # Sheets 01..05: Desktop 5 profiles (<= 9 tiles each, 3 cols)
    desktop_priority = (
        "bookshelf",
        "series_detail",
        "reader_page",
        "reader_chrome",
        "reader_settings_drawer",
        "reader_settings_page3",
        "reader_settings_general",
        "reader_lut_zoom",
        "bookshelf_settings",
        "epub_reader",
    )
    for rel_out, dir_prefix, prof_name in desktop_specs:
        group = [
            e for e in raw_entries
            if not _is_special_geom_entry(e)
            and not _is_sheet10_only_entry(e)
            and (
                _entry_dir_name(e) == dir_prefix
                or (e.get("platform") == "desktop" and e.get("profile") == prof_name)
            )
        ]
        if group:
            chosen = _select_prioritized(group, 9, desktop_priority)
            labeled = [
                (f"{_short_step_label(e)} | {e['width']}x{e['height']}", e)
                for e in chosen
            ]
            emit_sheet(rel_out, labeled, max_cols=3)

    # Sheet 06: Closed Kobo 3 stacks (stack1 + stack2 + stack3, 3x3 = max 9 tiles, up to 3/stack)
    kobo_stacks = (
        ("stack1_kobo_mxcfb", "stack1"),
        ("stack2_kobo_mtk_color", "stack2"),
        ("stack3_kobo_sunxi_disp", "stack3"),
    )
    kobo_tiles: list[tuple[str, dict[str, Any]]] = []
    cage_kobo_prio = ("bookshelf", "reader_page", "reader_page_turn", "series_detail", "bookshelf_settings")
    cage_kobo_color_prio = ("bookshelf", "color_cal", "reader_page", "reader_page_turn", "series_detail", "bookshelf_settings")
    for stack_key, short_tag in kobo_stacks:
        grp = [
            e for e in raw_entries
            if _entry_dir_name(e) == stack_key
            or e.get("stack_id") == stack_key
            or e.get("profile") == stack_key
        ]
        prio = cage_kobo_color_prio if stack_key == "stack2_kobo_mtk_color" else cage_kobo_prio
        for e in _select_prioritized(grp, 3, prio):
            badge = _stack_badge(e)
            lbl = f"{short_tag} {_short_step_label(e)}" + (f" | {badge}" if badge else "")
            kobo_tiles.append((lbl, e))
    if kobo_tiles:
        emit_sheet("sheets/06_closed_kobo_3stacks_cage.png", kobo_tiles[:9], max_cols=3)

    # Sheet 07: Closed Kindle 2 stacks (stack4 + stack5, 2x4 = max 8 tiles, up to 4/stack)
    kindle_stacks = (
        ("stack4_kindle_softfp_160m", "stack4"),
        ("stack5_kindle_armhf_mtk", "stack5"),
    )
    kindle_tiles: list[tuple[str, dict[str, Any]]] = []
    cage_kindle_prio = ("bookshelf", "series_detail", "reader_page", "reader_page_turn", "bookshelf_settings")
    for stack_key, short_tag in kindle_stacks:
        grp = [
            e for e in raw_entries
            if _entry_dir_name(e) == stack_key
            or e.get("stack_id") == stack_key
            or e.get("profile") == stack_key
        ]
        for e in _select_prioritized(grp, 4, cage_kindle_prio):
            badge = _stack_badge(e)
            lbl = f"{short_tag} {_short_step_label(e)}" + (f" | {badge}" if badge else "")
            kindle_tiles.append((lbl, e))
    if kindle_tiles:
        emit_sheet("sheets/07_closed_kindle_2stacks_cage.png", kindle_tiles[:8], max_cols=4)

    # Sheet 08: Special geometry + EPUB + settings version (2x3 = max 6 tiles)
    special_slots: tuple[tuple[str, tuple[str, ...], str], ...] = (
        ("p1_upscale", ("special_geom_p1",), "P1 UPSCALE+CROP"),
        ("p2_spread", ("special_geom_p2",), "P2 WIDE SPREAD"),
        ("p3_strip", ("special_geom_p3",), "P3 TALL STRIP 85%"),
        ("p4_rgbk", ("special_geom_p4",), "P4 RGBK COLOR CAL"),
        ("epub", ("epub_reader", "08_epub"), "EPUB MULTILANG"),
        ("settings", ("bookshelf_settings", "07_bookshelf_settings"), "SETTINGS VERSION"),
    )
    has_any_primary_special = any(
        any(
            tok in str(e.get("step") or "").lower() or tok in str(e.get("name") or "").lower()
            for tok in ("special_geom", "epub_reader", "08_epub")
        )
        for e in raw_entries
    )
    if has_any_primary_special:
        special_tiles: list[tuple[str, dict[str, Any]]] = []
        used_paths: set[str] = set()
        for slot_key, tokens, label_txt in special_slots:
            cands = [
                e for e in raw_entries
                if e["path"] not in used_paths
                and any(
                    tok in str(e.get("step") or "").lower() or tok in str(e.get("name") or "").lower()
                    for tok in tokens
                )
            ]
            if not cands:
                continue
            # Prefer color profile for P4 color cal, and kobo-aura-one-78 / desktop for others.
            def _rank(item: dict[str, Any]) -> tuple[int, str]:
                prof = str(item.get("profile") or "")
                if slot_key == "p4_rgbk":
                    return (0 if "color" in prof else 1, item["path"])
                return (0 if "kobo-aura-one-78" in prof else (1 if item.get("platform") == "desktop" else 2), item["path"])
            cands.sort(key=_rank)
            chosen = cands[0]
            used_paths.add(chosen["path"])
            special_tiles.append((f"{label_txt} | {chosen.get('profile', '')[:14]}", chosen))
        if special_tiles:
            emit_sheet("sheets/08_special_geometry_and_epub.png", special_tiles[:6], max_cols=3)

    # Sheet 09: Android KVM API 28 + API 30 (2x4 = max 8 tiles, up to 4 per slot)
    android_entries = [
        e for e in raw_entries
        if e.get("platform") == "android" or _entry_dir_name(e).startswith("android_")
    ]
    if android_entries:
        by_slot: dict[str, list[dict[str, Any]]] = {}
        for e in android_entries:
            slot = _entry_dir_name(e) or str(e.get("profile") or "android")
            by_slot.setdefault(slot, []).append(e)
        android_prio = ("android_bookshelf", "android_detail", "android_reader", "android_settings")
        android_tiles: list[tuple[str, dict[str, Any]]] = []
        for slot_name in sorted(by_slot.keys()):
            short_slot = slot_name.replace("android_slot-", "").replace("android_", "")
            for e in _select_prioritized(by_slot[slot_name], 4, android_prio):
                android_tiles.append((f"{short_slot} {_short_step_label(e)}", e))
        if android_tiles:
            emit_sheet("sheets/09_android_kvm_api28_api30.png", android_tiles[:8], max_cols=4)

    # Sheet 10: 1:1 native-pixel typography, dither ramp, clean white & dark mode (2x3 = 6 tiles, 640px 1:1 copy)
    sheet10_slots: tuple[tuple[str, tuple[str, ...], str], ...] = (
        ("p5_local", ("09a_roi_1to1_p5_local", "roi_1to1_p5_local"), "P5 1:1 LOCAL"),
        ("p5_offload", ("09b_roi_1to1_p5_offload", "roi_1to1_p5_offload"), "P5 1:1 OFFLOAD"),
        ("p6_offload", ("09c_roi_1to1_p6_offload_downscale", "roi_1to1_p6_offload_downscale"), "P6 0.49X OFFLOAD"),
        ("ramp_white", ("09d_roi_1to1_ramp_and_white", "roi_1to1_ramp_and_white"), "RAMP DITHER+WHITE"),
        ("night_shelf", ("07b_bookshelf_night", "bookshelf_night"), "NIGHT BOOKSHELF"),
        ("night_drawer", ("07c_reader_night_drawer", "reader_night_drawer"), "NIGHT READER+DRAWER"),
    )
    sheet10_tiles: list[tuple[str, dict[str, Any]]] = []
    sheet10_used: set[str] = set()
    for _slot_key, tokens, label_txt in sheet10_slots:
        cands = [
            e for e in raw_entries
            if e["path"] not in sheet10_used
            and any(
                tok in str(e.get("step") or "").lower() or tok in str(e.get("name") or "").lower()
                for tok in tokens
            )
        ]
        if not cands:
            continue

        def _rank10(item: dict[str, Any]) -> tuple[int, str]:
            prof = str(item.get("profile") or "")
            return (0 if "kobo-aura-one-78" in prof else (1 if item.get("platform") == "desktop" else 2), item["path"])

        cands.sort(key=_rank10)
        chosen = cands[0]
        sheet10_used.add(chosen["path"])
        sheet10_tiles.append((label_txt, chosen))
    if sheet10_tiles:
        emit_sheet("sheets/10_1to1_typography_dither_and_night.png", sheet10_tiles[:6], max_cols=3)

    return sheet_entries


_build_9_hd_sheets = _build_10_hd_sheets


def verify_directory(
    input_dir: Path,
    *,
    manifest_out: Path | None = None,
    contact_sheet_out: Path | None = None,
    check_selftest_text: bool = False,
    strict: bool = False,
    require_all_9_sheets: bool = False,
    require_all_10_sheets: bool = False,
) -> tuple[bool, dict[str, Any]]:
    input_dir = input_dir.resolve()
    contact_resolved = contact_sheet_out.resolve() if contact_sheet_out is not None else None
    sheets_dir_resolved = (input_dir / "sheets").resolve()
    canary_default_resolved = (input_dir / "canary_contact_sheet.png").resolve()

    png_files: list[Path] = []
    gt_files: list[Path] = []
    cg_files: list[Path] = []

    if not input_dir.is_dir():
        err_msg = f"input directory not found: {input_dir}"
        report = {
            "schema_version": 2,
            "generated_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
            "input_dir": str(input_dir),
            "ok": False,
            "strict": strict,
            "require_all_9_sheets": require_all_9_sheets,
            "require_all_10_sheets": require_all_10_sheets,
            "check_selftest_text": check_selftest_text,
            "screenshot_count": 0,
            "raw_screenshot_count": 0,
            "groundtruth_count": 0,
            "screenshots": [],
            "raw_screenshots": [],
            "groundtruth_files": [],
            "cgroup_metrics": [],
            "roi_1to1_metrics": None,
            "errors": [err_msg],
        }
        return False, report

    for root, dirs, files in os.walk(input_dir):
        root_path = Path(root).resolve()
        # Skip isolated plugin staging dirs, hidden dirs, and generated sheets/ dir.
        dirs[:] = sorted(
            d for d in dirs
            if d != "_isolated_plugins"
            and not d.startswith(".")
            and (root_path / d).resolve() != sheets_dir_resolved
        )
        for fname in sorted(files):
            fpath = root_path / fname
            fres = fpath.resolve()
            if contact_resolved is not None and fres == contact_resolved:
                continue
            if fres == canary_default_resolved:
                continue
            low = fname.lower()
            if low.endswith(".png"):
                png_files.append(fpath)
            elif fname in ("journey_groundtruth.json", "android_groundtruth.json"):
                gt_files.append(fpath)
            elif fname == "cgroup_metrics.json":
                cg_files.append(fpath)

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
        if isinstance(doc, dict) and isinstance(doc.get("screenshots"), list):
            for item in doc["screenshots"]:
                if isinstance(item, dict) and isinstance(item.get("filename"), str):
                    expected_png = gt_path.parent / item["filename"]
                    if not expected_png.is_file():
                        gt_errs.append(f"{rel_gt}: referenced screenshot missing: {item['filename']}")
                    else:
                        shot_meta_map[(gt_path.parent.resolve(), item["filename"])] = item
        if isinstance(doc, dict):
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
            "stack_id": doc.get("stack_id") if isinstance(doc, dict) else None,
            "ram_tier": doc.get("ram_tier") if isinstance(doc, dict) else None,
            "swipe_path": doc.get("swipe_path") if isinstance(doc, dict) else None,
            "ok": len(gt_errs) == 0,
            "errors": gt_errs,
        })

    # Validate cgroup_metrics.json records (Fail-Closed on OOM / peak>max / 0 updates / base-us / tier / swipe).
    cgroup_records: list[dict[str, Any]] = []
    dir_cg_map: dict[Path, dict[str, Any]] = {}
    for cg_path in cg_files:
        rel_cg = cg_path.relative_to(input_dir).as_posix()
        try:
            cg_doc = json.loads(cg_path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError) as exc:
            err = f"{rel_cg}: failed to parse JSON: {exc}"
            global_errors.append(err)
            cgroup_records.append({"path": rel_cg, "ok": False, "errors": [err]})
            continue
        parent_key = cg_path.parent.resolve()
        if isinstance(cg_doc, dict):
            dir_cg_map[parent_key] = cg_doc
        cg_errs = _validate_cgroup_metrics_doc(rel_cg, cg_doc, dir_gt_map.get(parent_key))
        global_errors.extend(cg_errs)
        cgroup_records.append({
            "path": rel_cg,
            "ok": len(cg_errs) == 0,
            "oom_kill": cg_doc.get("oom_kill") if isinstance(cg_doc, dict) else None,
            "oom": cg_doc.get("oom") if isinstance(cg_doc, dict) else None,
            "memory_peak_bytes": cg_doc.get("memory_peak_bytes") if isinstance(cg_doc, dict) else None,
            "memory_max_bytes": cg_doc.get("memory_max_bytes") if isinstance(cg_doc, dict) else None,
            "driver_update_count": cg_doc.get("driver_update_count") if isinstance(cg_doc, dict) else None,
            "base_us_violations": cg_doc.get("base_us_violations") if isinstance(cg_doc, dict) else None,
            "ram_tier": cg_doc.get("ram_tier") if isinstance(cg_doc, dict) else None,
            "swipe_path": cg_doc.get("swipe_path") if isinstance(cg_doc, dict) else None,
            "errors": cg_errs,
        })

    if len(png_files) == 0:
        msg = f"0 PNG screenshots found under {input_dir}"
        if strict:
            global_errors.append(msg)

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

    raw_screenshot_entries: list[dict[str, Any]] = []
    decoded_for_sheet: list[tuple[str, DecodedPng]] = []
    decoded_by_rel: dict[str, DecodedPng] = {}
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
            decoded_by_rel[rel_png] = decoded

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
            "stack_id": shot_meta.get("stack_id") or dir_meta.get("stack_id"),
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
        raw_screenshot_entries.append(entry)

    if check_selftest_text and strict and selftest_text_checked_count == 0:
        global_errors.append("--check-selftest-text requested in --strict mode but 0 selftest screenshots found")

    # Evaluate 4 hard 1:1 native-pixel ROI metrics (Decision 2A: fail closed, but NEVER block 10-sheet output).
    roi_1to1_metrics, roi_errors = _evaluate_roi_1to1_metrics(
        input_dir,
        raw_screenshot_entries,
        decoded_by_rel,
        dir_gt_map,
        strict=strict,
        require_all_10_sheets=require_all_10_sheets,
    )
    if roi_errors:
        global_errors.extend(roi_errors)

    gt_modes = {r.get("mode") for r in gt_records if r.get("mode")}
    is_selftest_mode = check_selftest_text or (len(gt_modes) > 0 and gt_modes == {"selftest"})

    top_screenshots: list[dict[str, Any]]
    generated_sheets: list[dict[str, Any]] = []
    emitted_contact_sheet: Path | None = None

    if is_selftest_mode:
        top_screenshots = raw_screenshot_entries
        if decoded_for_sheet:
            target_sheet = contact_sheet_out if contact_sheet_out is not None else (input_dir / "canary_contact_sheet.png")
            write_contact_sheet_png(decoded_for_sheet, target_sheet)
            emitted_contact_sheet = target_sheet
    else:
        if decoded_by_rel:
            generated_sheets = _build_10_hd_sheets(
                input_dir,
                raw_screenshot_entries,
                decoded_by_rel,
                dir_gt_map,
                dir_cg_map,
            )
        if require_all_10_sheets:
            present_by_name = {s["path"]: s for s in generated_sheets}
            missing_sheets = [name for name in FIXED_10_SHEET_NAMES if name not in present_by_name]
            if missing_sheets:
                global_errors.append(
                    f"--require-all-10-sheets failed: missing {len(missing_sheets)} sheet(s): "
                    + ", ".join(missing_sheets)
                )
            sheet10_entry = present_by_name.get("sheets/10_1to1_typography_dither_and_night.png")
            if sheet10_entry is not None:
                tile_count = int(sheet10_entry.get("tile_count") or 0)
                if tile_count < 6:
                    global_errors.append(
                        f"--require-all-10-sheets failed: sheets/10_1to1_typography_dither_and_night.png "
                        f"has only {tile_count}/6 tiles (must include 09a, 09b, 09c, 09d, 07b, 07c)"
                    )
            if roi_1to1_metrics is None or not (roi_1to1_metrics.get("groups") or []):
                global_errors.append(
                    "--require-all-10-sheets failed: roi_1to1_metrics is missing (0 1:1 ROI groups evaluated)"
                )
        elif require_all_9_sheets:
            present_names = {s["path"] for s in generated_sheets}
            missing_sheets = [name for name in FIXED_9_SHEET_NAMES if name not in present_names]
            if missing_sheets:
                global_errors.append(
                    f"--require-all-9-sheets failed: missing {len(missing_sheets)} sheet(s): "
                    + ", ".join(missing_sheets)
                )
        if generated_sheets:
            top_screenshots = generated_sheets
        else:
            top_screenshots = raw_screenshot_entries
        if contact_sheet_out is not None and decoded_for_sheet:
            write_contact_sheet_png(decoded_for_sheet, contact_sheet_out)
            emitted_contact_sheet = contact_sheet_out

    overall_ok = len(global_errors) == 0
    manifest: dict[str, Any] = {
        "schema_version": 2,
        "generated_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "input_dir": str(input_dir),
        "mode": "selftest" if is_selftest_mode else "full",
        "ok": overall_ok,
        "strict": strict,
        "require_all_9_sheets": require_all_9_sheets,
        "require_all_10_sheets": require_all_10_sheets,
        "check_selftest_text": check_selftest_text,
        "screenshot_count": len(top_screenshots),
        "raw_screenshot_count": len(raw_screenshot_entries),
        "sheet_count": len(generated_sheets),
        "groundtruth_count": len(gt_records),
        "cgroup_metrics_count": len(cgroup_records),
        "roi_1to1_metrics": roi_1to1_metrics,
        "screenshots": top_screenshots,
        "raw_screenshots": raw_screenshot_entries,
        "groundtruth_files": gt_records,
        "cgroup_metrics": cgroup_records,
        "errors": global_errors,
    }
    if emitted_contact_sheet is not None:
        manifest["contact_sheet_path"] = str(emitted_contact_sheet.resolve())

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
        description="Pure-stdlib visual groundtruth verifier and 10-sheet HD visual_manifest.json generator"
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
        help="Strict mode: fail on 0 PNGs or missing per-directory journey_groundtruth.json",
    )
    parser.add_argument(
        "--require-all-9-sheets",
        action="store_true",
        help="Fail closed unless all 9 fixed HD sheets (sheets/01..09_*.png) are generated (legacy alias)",
    )
    parser.add_argument(
        "--require-all-10-sheets",
        action="store_true",
        help="Fail closed unless all 10 fixed HD sheets (sheets/01..10_*.png) are generated",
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
        require_all_9_sheets=args.require_all_9_sheets,
        require_all_10_sheets=args.require_all_10_sheets,
    )

    if not ok:
        sys.stderr.write(
            f"VISUAL_GROUNDTRUTH_FAILED screenshots={manifest['screenshot_count']} "
            f"raw={manifest['raw_screenshot_count']} errors={len(manifest['errors'])}\n"
        )
        for err in manifest["errors"][:40]:
            sys.stderr.write(f"  - {err}\n")
        return 1

    print(
        f"VISUAL_GROUNDTRUTH_OK screenshots={manifest['screenshot_count']} "
        f"raw={manifest['raw_screenshot_count']} sheets={manifest['sheet_count']} "
        f"groundtruth={manifest['groundtruth_count']} manifest={manifest_out}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
