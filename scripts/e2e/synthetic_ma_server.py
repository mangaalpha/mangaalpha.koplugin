#!/usr/bin/env python3
"""Zero-dependency Python 3 stdlib synthetic MangaAlpha protocol test server.

Provides deterministic multi-language manga & EPUB fixtures, real PNG/JPEG/WebP(VP8L)
image generation (pure stdlib), strict X-API-Key authentication, Go-compatible
DisallowUnknownFields validation on read-progress and eink/probe endpoints,
configurable client-settings legacy400/v200 mode, and optional chaos injection.
"""

from __future__ import annotations

import argparse
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import io
import json
import os
import random
import re
import signal
import struct
import sys
import threading
import time
from typing import Any
import urllib.parse
import zipfile
import zlib


# ---------------------------------------------------------------------------
# Pure stdlib image & EPUB generators (zero external dependencies)
# ---------------------------------------------------------------------------

def _png_chunk(chunk_type: bytes, data: bytes) -> bytes:
    crc = zlib.crc32(chunk_type + data) & 0xFFFFFFFF
    return struct.pack(">I", len(data)) + chunk_type + data + struct.pack(">I", crc)


def build_png_rgb(width: int, height: int, row_builder) -> bytes:
    """Build a valid 8-bit RGB PNG using pure stdlib zlib."""
    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    comp = zlib.compressobj(level=6)
    idat_parts: list[bytes] = []
    for y in range(height):
        row = row_builder(y, width, height)
        if len(row) != width * 3:
            raise ValueError(f"row length mismatch: got {len(row)}, want {width * 3}")
        chunk = comp.compress(b"\x00" + row)
        if chunk:
            idat_parts.append(chunk)
    tail = comp.flush()
    if tail:
        idat_parts.append(tail)
    return (
        b"\x89PNG\r\n\x1a\n"
        + _png_chunk(b"IHDR", ihdr)
        + _png_chunk(b"IDAT", b"".join(idat_parts))
        + _png_chunk(b"IEND", b"")
    )


def _solid_row(width: int, rgb: tuple[int, int, int]) -> bytes:
    return bytes(rgb) * width


def _segmented_row(segments: list[tuple[int, tuple[int, int, int]]]) -> bytes:
    return b"".join(bytes(rgb) * count for count, rgb in segments if count > 0)


def build_cover_png(width: int, height: int, accent: tuple[int, int, int]) -> bytes:
    """High-contrast e-ink-friendly cover PNG with bold border and accent stripes."""
    black = (18, 18, 18)
    white = (245, 245, 245)
    gray = (128, 128, 128)
    border = max(6, min(width, height) // 24)
    inner = width - 2 * border

    row_black = _solid_row(width, black)
    row_white = _segmented_row([(border, black), (inner, white), (border, black)])
    row_accent = _segmented_row([(border, black), (inner, accent), (border, black)])
    bar_w = max(8, inner // 2)
    pad_l = (inner - bar_w) // 2
    pad_r = inner - bar_w - pad_l
    row_bar = _segmented_row([
        (border, black),
        (pad_l, white),
        (bar_w, gray),
        (pad_r, white),
        (border, black),
    ])

    def row_fn(y: int, _w: int, h: int) -> bytes:
        if y < border or y >= h - border:
            return row_black
        rel = y / float(h)
        if 0.14 <= rel <= 0.34:
            return row_accent
        if 0.48 <= rel <= 0.54 or 0.62 <= rel <= 0.68 or 0.76 <= rel <= 0.80:
            return row_bar
        return row_white

    return build_png_rgb(width, height, row_fn)


def build_png_gray(width: int, height: int, row_builder, *, compress_level: int = 4) -> bytes:
    """Build a valid 8-bit non-interlaced grayscale PNG using pure stdlib zlib."""
    ihdr = struct.pack(">IIBBBBB", width, height, 8, 0, 0, 0, 0)
    comp = zlib.compressobj(level=compress_level)
    idat_parts: list[bytes] = []
    for y in range(height):
        row = row_builder(y, width, height)
        if len(row) != width:
            raise ValueError(f"gray row length mismatch: got {len(row)}, want {width}")
        chunk = comp.compress(b"\x00" + row)
        if chunk:
            idat_parts.append(chunk)
    tail = comp.flush()
    if tail:
        idat_parts.append(tail)
    return (
        b"\x89PNG\r\n\x1a\n"
        + _png_chunk(b"IHDR", ihdr)
        + _png_chunk(b"IDAT", b"".join(idat_parts))
        + _png_chunk(b"IEND", b"")
    )


def build_bw_manga_page_gray_png(width: int, height: int, page_idx: int) -> bytes:
    """Crisp 8-bit grayscale manga panel layout for arbitrary offloaded (w, h)."""
    black, white, dark = 12, 248, 64
    margin = max(4, min(36, width // 24, height // 24))
    border = max(2, min(6, width // 120))
    inner = max(1, width - 2 * margin)
    gutter = max(4, min(20, inner // 12))
    half_l = max(1, (inner - gutter) // 2)
    half_r = max(1, inner - gutter - half_l)

    row_margin = bytes([white]) * width
    row_frame = bytes([white]) * margin + bytes([black]) * inner + bytes([white]) * (width - margin - inner)
    inner_mid = max(0, inner - 2 * border)
    row_box = (
        bytes([white]) * margin
        + bytes([black]) * min(border, inner)
        + bytes([white]) * inner_mid
        + bytes([black]) * max(0, inner - min(border, inner) - inner_mid)
        + bytes([white]) * (width - margin - inner)
    )
    left_fill = dark if (page_idx % 2 == 1) else white
    right_fill = white if (page_idx % 2 == 1) else dark
    l_in = max(0, half_l - 2 * border)
    r_in = max(0, half_r - 2 * border)
    split_parts = (
        bytes([white]) * margin
        + bytes([black]) * min(border, half_l)
        + bytes([left_fill]) * l_in
        + bytes([black]) * max(0, half_l - min(border, half_l) - l_in)
        + bytes([white]) * gutter
        + bytes([black]) * min(border, half_r)
        + bytes([right_fill]) * r_in
        + bytes([black]) * max(0, half_r - min(border, half_r) - r_in)
    )
    if len(split_parts) < width:
        split_parts += bytes([white]) * (width - len(split_parts))
    row_split = split_parts[:width]

    mid = height // 2
    band1_lo = margin + max(8, (mid - margin) // 6)
    band1_hi = mid - max(8, (mid - margin) // 6)
    band2_lo = mid + max(8, (height - margin - mid) // 6)
    band2_hi = height - margin - max(8, (height - margin - mid) // 6)

    def row_fn(y: int, _w: int, h: int) -> bytes:
        if y < margin or y >= h - margin:
            return row_margin
        if y < margin + border or y >= h - margin - border or abs(y - mid) <= max(2, border // 2):
            return row_frame
        if band1_lo <= y <= band1_hi:
            return row_split
        if band2_lo <= y <= band2_hi and (y // 24) % 2 == 0:
            return row_split
        return row_box

    return build_png_gray(width, height, row_fn)


def _build_ramp_band_rows(rw: int, rh: int, *, dither: str = "none") -> list[bytes]:
    """Build linear 0..255 horizontal ramp rows; applies real 16-level Floyd-Steinberg when dither != 'none'."""
    if rw <= 0 or rh <= 0:
        return []
    denom = float(max(1, rw - 1))
    base_vals = [int(round((dx * 255.0) / denom)) for dx in range(rw)]
    if dither == "none":
        row = bytes(base_vals)
        return [row] * rh

    cur_err = [0.0] * rw
    rows: list[bytes] = []
    for _y in range(rh):
        nxt_err = [0.0] * rw
        out_row = bytearray(rw)
        for x in range(rw):
            v = base_vals[x] + cur_err[x]
            clamped = 0.0 if v < 0.0 else (255.0 if v > 255.0 else v)
            q = int(round(clamped / 17.0)) * 17
            out_row[x] = q
            err = v - q
            if x + 1 < rw:
                cur_err[x + 1] += err * (7.0 / 16.0)
            if x > 0:
                nxt_err[x - 1] += err * (3.0 / 16.0)
            nxt_err[x] += err * (5.0 / 16.0)
            if x + 1 < rw:
                nxt_err[x + 1] += err * (1.0 / 16.0)
        rows.append(bytes(out_row))
        cur_err = nxt_err
    return rows


def _build_roi_text_rows(qw: int, qh: int, s_unit: int) -> list[bytes]:
    """Build top-left ROI-Text quadrant with 3 crisp horizontal stroke-weight sub-bands (1x/2x/3x s_unit)."""
    s = max(1, s_unit)
    white_row = b"\xff" * qw
    rows: list[bytes] = [white_row] * qh

    bands = (
        (0.10, 0.36, 1 * s, 14 * s, 14 * s, 4 * s, 4 * s),
        (0.40, 0.65, 2 * s, 18 * s, 18 * s, 5 * s, 5 * s),
        (0.69, 0.92, 3 * s, 22 * s, 22 * s, 6 * s, 6 * s),
    )
    x_pad = min(qw // 8, max(6, 12 * s))
    usable_w = max(0, qw - 2 * x_pad)

    for rel_y0, rel_y1, stroke, cell_w, cell_h, gap_x, gap_y in bands:
        by0 = int(round(qh * rel_y0))
        by1 = min(qh, int(round(qh * rel_y1)))
        if by1 - by0 < cell_h or usable_w < cell_w:
            continue
        step_x = cell_w + gap_x
        n_cols = (usable_w + gap_x) // step_x
        if n_cols <= 0:
            continue
        used_w = n_cols * cell_w + (n_cols - 1) * gap_x
        start_x = (qw - used_w) // 2

        hbar = bytearray(white_row)
        vstem = bytearray(white_row)
        mid_x = max(stroke, (cell_w - stroke) // 2)
        for ci in range(n_cols):
            cx0 = start_x + ci * step_x
            cx1 = cx0 + cell_w
            hbar[cx0:cx1] = b"\x00" * cell_w
            vstem[cx0 : cx0 + stroke] = b"\x00" * stroke
            vstem[cx0 + mid_x : cx0 + mid_x + stroke] = b"\x00" * stroke
            vstem[cx1 - stroke : cx1] = b"\x00" * stroke
        hbar_b = bytes(hbar)
        vstem_b = bytes(vstem)

        mid_y = max(stroke, (cell_h - stroke) // 2)
        step_y = cell_h + gap_y
        ry = by0
        while ry + cell_h <= by1:
            for gy in range(cell_h):
                if gy < stroke or gy >= cell_h - stroke or (mid_y <= gy < mid_y + stroke):
                    rows[ry + gy] = hbar_b
                else:
                    rows[ry + gy] = vstem_b
            ry += step_y
    return rows


def _build_roi_halftone_rows(qw: int, qh: int, s_unit: int) -> list[bytes]:
    """Build bottom-right ROI-Halftone: upper period 3*s_unit dot/checker, lower period 4*s_unit diagonal screen."""
    s = max(1, s_unit)
    white_row = b"\xff" * qw
    rows: list[bytes] = [white_row] * qh

    pad_x = min(qw // 8, max(4, 8 * s))
    pad_y = min(qh // 8, max(4, 8 * s))
    x0, x1 = pad_x, qw - pad_x
    y0, y1 = pad_y, qh - pad_y
    if x1 <= x0 or y1 <= y0:
        return rows
    span_w = x1 - x0
    ymid = (y0 + y1) // 2
    left_pad = b"\xff" * x0
    right_pad = b"\xff" * (qw - x1)

    p3 = 3 * s
    upper_templates: list[bytes] = []
    for phase_y in range(p3):
        vy = (phase_y // s) % 3
        line = bytearray(span_w)
        for dx in range(span_w):
            ux = (dx // s) % 3
            line[dx] = 0 if ((ux == 0) != (vy == 0)) else 255
        upper_templates.append(left_pad + bytes(line) + right_pad)
    for y in range(y0, ymid):
        rows[y] = upper_templates[(y - y0) % p3]

    p4 = 4 * s
    lower_templates: list[bytes] = []
    for phase_y in range(p4):
        vy = (phase_y // s) % 4
        line = bytearray(span_w)
        for dx in range(span_w):
            line[dx] = 0 if (((dx // s) + vy) % 4 < 2) else 255
        lower_templates.append(left_pad + bytes(line) + right_pad)
    for y in range(ymid, y1):
        rows[y] = lower_templates[(y - ymid) % p4]
    return rows


def build_typography_target_png(
    width: int,
    height: int,
    *,
    s_unit: int,
    bw: int,
    bh: int,
    bx: int,
    by: int,
    by2: int,
    dither: str = "none",
    compress_level: int = 9,
) -> bytes:
    """Build deterministic 8-bit grayscale P5/P6 target PNG with 2px black outer frame,
    4-quadrant center calibration block (ROI-Text, ROI-CleanWhite, ROI-Ramp, ROI-Halftone),
    and standalone lower Ramp + CleanWhite wide band.
    """
    s = max(1, s_unit)
    bw = max(32, min(width - 4, bw - (bw % 2)))
    bh = max(32, min(height - 4, bh - (bh % 2)))
    bx = max(2, min(width - 2 - bw, bx))
    by = max(2, min(height - 2 - bh, by))
    qw = bw // 2
    qh = bh // 2

    border_row = b"\x00" * width
    blank_inner_row = b"\x00\x00" + (b"\xff" * max(0, width - 4)) + b"\x00\x00"
    left_margin_b = b"\x00\x00" + (b"\xff" * max(0, bx - 2))
    right_margin_b = (b"\xff" * max(0, width - 2 - (bx + bw))) + b"\x00\x00"
    right_after_q1_b = (b"\xff" * max(0, width - 2 - (bx + qw))) + b"\x00\x00"

    # Center block: Q1 (ROI-Text) + Q2 (ROI-CleanWhite)
    q1_rows = _build_roi_text_rows(qw, qh, s)
    center_top_rows = [left_margin_b + q1_rows[dy] + right_after_q1_b for dy in range(qh)]

    # Center block: Q3 (ROI-Ramp) + Q4 (ROI-Halftone)
    q3_pad_x = min(qw // 6, max(2, 10 * s))
    q3_pad_y = min(qh // 6, max(2, 8 * s))
    q3_rw = max(2, qw - 2 * q3_pad_x)
    q3_rh = max(2, qh - 2 * q3_pad_y)
    q3_ramp_rows = _build_ramp_band_rows(q3_rw, q3_rh, dither=dither)
    q3_white = b"\xff" * qw
    q3_lpad = b"\xff" * q3_pad_x
    q3_rpad = b"\xff" * (qw - q3_pad_x - q3_rw)
    q4_rows = _build_roi_halftone_rows(qw, qh, s)
    center_bot_rows: list[bytes] = []
    for dy in range(qh):
        if q3_pad_y <= dy < q3_pad_y + q3_rh:
            q3_row = q3_lpad + q3_ramp_rows[dy - q3_pad_y] + q3_rpad
        else:
            q3_row = q3_white
        center_bot_rows.append(left_margin_b + q3_row + q4_rows[dy] + right_margin_b)

    # Standalone lower Ramp + CleanWhite wide band at [bx..bx+bw) x [by2..by2+bh)
    has_lower_band = (by2 >= by + bh) and (by2 + bh <= height - 2)
    lower_ramp_rows: list[bytes] = []
    lower_y0 = by2
    lower_y1 = by2
    if has_lower_band:
        w_pad_x = min(bw // 8, max(2, 10 * s))
        w_pad_y = min(qh // 6, max(2, 8 * s))
        w_rw = max(2, bw - 2 * w_pad_x)
        w_rh = max(2, qh - 2 * w_pad_y)
        wide_ramp = _build_ramp_band_rows(w_rw, w_rh, dither=dither)
        wl_pad = b"\xff" * w_pad_x
        wr_pad = b"\xff" * (bw - w_pad_x - w_rw)
        lower_y0 = by2 + w_pad_y
        lower_y1 = lower_y0 + w_rh
        lower_ramp_rows = [left_margin_b + wl_pad + r + wr_pad + right_margin_b for r in wide_ramp]

    by_mid = by + qh
    by_end = by + bh

    def row_fn(y: int, _w: int, h: int) -> bytes:
        if y < 2 or y >= h - 2:
            return border_row
        if by <= y < by_mid:
            return center_top_rows[y - by]
        if by_mid <= y < by_end:
            return center_bot_rows[y - by_mid]
        if has_lower_band and lower_y0 <= y < lower_y1:
            return lower_ramp_rows[y - lower_y0]
        return blank_inner_row

    return build_png_gray(width, height, row_fn, compress_level=compress_level)


def build_p5_1to1_target_png() -> bytes:
    """Page 7 (P5): 1360x1814 near-1:1 typography/dither/clean-white target PNG (zlib level=9)."""
    return build_typography_target_png(
        1360,
        1814,
        s_unit=1,
        bw=620,
        bh=466,
        bx=370,
        by=674,
        by2=1200,
        dither="none",
        compress_level=9,
    )


def build_p6_downscale_target_png() -> bytes:
    """Page 8 (P6): 2880x3840 high-ratio downscale anti-moire target PNG (zlib level=9)."""
    return build_typography_target_png(
        2880,
        3840,
        s_unit=2,
        bw=1312,
        bh=984,
        bx=784,
        by=1428,
        by2=2532,
        dither="none",
        compress_level=9,
    )


def build_offload_p5_p6_target_png(
    out_w: int,
    out_h: int,
    orig_w: int,
    orig_h: int,
    *,
    is_p6: bool,
    dither: str,
) -> bytes:
    """Synthesize crisp proportional offloaded reference output for P5/P6 at (out_w, out_h)."""
    if is_p6:
        src_bw, src_bh, src_by2, src_s = 1312, 984, 2532, 2
    else:
        src_bw, src_bh, src_by2, src_s = 620, 466, 1200, 1
    sx = out_w / float(max(1, orig_w))
    sy = out_h / float(max(1, orig_h))
    bw = max(64, int(round(src_bw * sx)))
    bw -= bw % 2
    bh = max(48, int(round(src_bh * sy)))
    bh -= bh % 2
    bx = (out_w - bw) // 2
    by = (out_h - bh) // 2
    by2 = int(round(src_by2 * sy))
    s_out = max(1, int(round(src_s * sx)))
    return build_typography_target_png(
        out_w,
        out_h,
        s_unit=s_out,
        bw=bw,
        bh=bh,
        bx=bx,
        by=by,
        by2=by2,
        dither=dither,
        compress_level=6,
    )


def build_bw_manga_page_png(width: int, height: int, page_idx: int) -> bytes:
    """Page 1: crisp high-contrast black & white manga panel layout."""
    black = (10, 10, 10)
    white = (250, 250, 250)
    dark = (60, 60, 60)
    margin = 40
    inner = width - 2 * margin
    gutter = 24
    half_l = (inner - gutter) // 2
    half_r = inner - gutter - half_l

    row_margin = _solid_row(width, white)
    pg_w = 18
    pg_l = (width - pg_w) // 2
    pg_r = width - pg_l - pg_w
    row_printed_page_num = _segmented_row([(pg_l, white), (pg_w, black), (pg_r, white)])
    row_frame = _segmented_row([(margin, white), (inner, black), (margin, white)])
    row_box = _segmented_row([
        (margin, white),
        (6, black),
        (inner - 12, white),
        (6, black),
        (margin, white),
    ])
    row_split = _segmented_row([
        (margin, white),
        (6, black),
        (half_l - 6, dark if (page_idx % 2 == 1) else white),
        (6, black),
        (gutter - 12, white),
        (6, black),
        (half_r - 6, white if (page_idx % 2 == 1) else dark),
        (6, black),
        (margin, white),
    ])

    def row_fn(y: int, _w: int, h: int) -> bytes:
        # Place a small printed page-number mark inside the bottom margin (y = h-22..h-14)
        # so conservative edge-hugging auto-crop must preserve printed page numbers without clipping.
        if h - 22 <= y <= h - 14:
            return row_printed_page_num
        if y < margin or y >= h - margin:
            return row_margin
        if y < margin + 6 or y >= h - margin - 6:
            return row_frame
        mid = h // 2
        if abs(y - mid) <= 4:
            return row_frame
        if margin + 40 <= y <= mid - 40:
            return row_split
        if mid + 50 <= y <= h - margin - 50 and (y // 24) % 2 == 0:
            return row_split
        return row_box

    return build_png_rgb(width, height, row_fn)


def build_spread_page_png(width: int = 1600, height: int = 1000) -> bytes:
    """Page 2: wide spread (>= 1.15 aspect) with distinct left/right markers & center gutter."""
    white = (248, 248, 248)
    black = (16, 16, 16)
    left_color = (220, 40, 40)
    right_color = (40, 80, 220)
    half = width // 2
    gutter = 12
    g_l = half - gutter // 2
    g_r = width - g_l - gutter

    row_border = _solid_row(width, black)
    row_bg = _segmented_row([
        (16, black),
        (g_l - 16, white),
        (gutter, black),
        (g_r - 16, white),
        (16, black),
    ])
    row_markers = _segmented_row([
        (16, black),
        (100, white),
        (g_l - 216, left_color),
        (100, white),
        (gutter, black),
        (100, white),
        (g_r - 216, right_color),
        (100, white),
        (16, black),
    ])

    def row_fn(y: int, _w: int, h: int) -> bytes:
        if y < 16 or y >= h - 16:
            return row_border
        if int(h * 0.20) <= y <= int(h * 0.80):
            return row_markers
        return row_bg

    return build_png_rgb(width, height, row_fn)


def build_tall_strip_png(width: int = 600, height: int = 2400) -> bytes:
    """Page 3: tall vertical strip with 3 distinct vertical bands (for 85% segmentation)."""
    black = (15, 15, 15)
    white = (245, 245, 245)
    bands = [
        (210, 50, 50),   # top third
        (45, 185, 65),   # middle third
        (50, 75, 215),   # bottom third
    ]
    border = 16
    inner = width - 2 * border
    row_border = _solid_row(width, black)
    row_band = [
        _segmented_row([(border, black), (40, white), (inner - 80, rgb), (40, white), (border, black)])
        for rgb in bands
    ]
    row_sep = _segmented_row([(border, black), (inner, black), (border, black)])

    t1 = height // 3
    t2 = (2 * height) // 3

    def row_fn(y: int, _w: int, h: int) -> bytes:
        if y < border or y >= h - border:
            return row_border
        if abs(y - t1) < 8 or abs(y - t2) < 8:
            return row_sep
        if y < t1:
            return row_band[0]
        if y < t2:
            return row_band[1]
        return row_band[2]

    return build_png_rgb(width, height, row_fn)


def build_color_calibration_png(width: int = 800, height: int = 1200) -> bytes:
    """Page 4: vivid R/G/B/Black quadrants to verify color fidelity and guard against R/B swap."""
    red = (235, 20, 20)
    green = (20, 215, 20)
    blue = (20, 20, 235)
    black = (18, 18, 18)
    white = (248, 248, 248)
    border = 24
    mid_x = width // 2
    mid_y = height // 2
    left_w = mid_x - border - 8
    right_w = width - mid_x - border - 8

    row_white = _solid_row(width, white)
    row_top = _segmented_row([
        (border, white),
        (left_w, red),
        (16, white),
        (right_w, green),
        (border, white),
    ])
    row_bot = _segmented_row([
        (border, white),
        (left_w, blue),
        (16, white),
        (right_w, black),
        (border, white),
    ])

    def row_fn(y: int, _w: int, h: int) -> bytes:
        if y < border or y >= h - border or abs(y - mid_y) < 8:
            return row_white
        return row_top if y < mid_y else row_bot

    return build_png_rgb(width, height, row_fn)


class _LsbBitWriter:
    """LSB-first bitstream writer for RFC 9649 WebP VP8L lossless images."""

    def __init__(self) -> None:
        self._buf = bytearray()
        self._acc = 0
        self._bits = 0

    def write(self, value: int, nbits: int) -> None:
        self._acc |= (value & ((1 << nbits) - 1)) << self._bits
        self._bits += nbits
        while self._bits >= 8:
            self._buf.append(self._acc & 0xFF)
            self._acc >>= 8
            self._bits -= 8

    def finish(self) -> bytes:
        if self._bits > 0:
            self._buf.append(self._acc & 0xFF)
            self._acc = 0
            self._bits = 0
        return bytes(self._buf)


def _pack_vp8l_8px_tile(g_bit: int, r_bit: int, b_bit: int) -> bytes:
    """Pack 8 identical 3-bit pixels (G, R, B) LSB-first into exactly 3 bytes."""
    bw = _LsbBitWriter()
    for _ in range(8):
        bw.write(g_bit, 1)
        bw.write(r_bit, 1)
        bw.write(b_bit, 1)
    return bw.finish()


def build_webp_vp8l(width: int = 800, height: int = 1200) -> bytes:
    """Page 5: genuine lossless WebP (RIFF....WEBP VP8L) generated with pure stdlib.

    Uses 2-symbol simple Huffman prefix codes for G/R/B and 1-symbol codes for A/Dist,
    producing a crisp 32x32 checkerboard decoded natively by libwebp & MuPDF.
    """
    if width % 32 != 0:
        raise ValueError("width must be a multiple of 32")

    header = _LsbBitWriter()
    # VP8L signature 0x2f
    header.write(0x2F, 8)
    # width - 1 (14b), height - 1 (14b), alpha_is_used (1b=0), version (3b=0)
    header.write(width - 1, 14)
    header.write(height - 1, 14)
    header.write(0, 1)
    header.write(0, 3)
    # No transforms (0), no color cache (0), no meta prefix codes (0)
    header.write(0, 1)
    header.write(0, 1)
    header.write(0, 1)

    # 5 simple prefix codes: Green, Red, Blue, Alpha, Distance
    # Green: 2 symbols (35, 225)
    header.write(1, 1)
    header.write(1, 1)
    header.write(1, 1)
    header.write(35, 8)
    header.write(225, 8)
    # Red: 2 symbols (225, 35)
    header.write(1, 1)
    header.write(1, 1)
    header.write(1, 1)
    header.write(225, 8)
    header.write(35, 8)
    # Blue: 2 symbols (40, 220)
    header.write(1, 1)
    header.write(1, 1)
    header.write(1, 1)
    header.write(40, 8)
    header.write(220, 8)
    # Alpha: 1 symbol (255)
    header.write(1, 1)
    header.write(0, 1)
    header.write(1, 1)
    header.write(255, 8)
    # Distance: 1 symbol (0, 1-bit symbol)
    header.write(1, 1)
    header.write(0, 1)
    header.write(0, 1)
    header.write(0, 1)

    # Build fast pre-packed row bitstreams. Note header might not be byte-aligned,
    # so we stitch the remaining header bits with the pixel stream cleanly.
    rem_bits = header._bits
    rem_acc = header._acc
    header_bytes = bytes(header._buf)

    # Tile A: dark/reddish (g=0->35, r=0->225, b=0->40)
    # Tile B: light/cyan   (g=1->225, r=1->35, b=1->220)
    tile_a = _pack_vp8l_8px_tile(0, 0, 0) * 4  # 32 px = 12 bytes
    tile_b = _pack_vp8l_8px_tile(1, 1, 1) * 4  # 32 px = 12 bytes
    blocks_per_row = width // 32
    row_even = b"".join(tile_a if (i % 2 == 0) else tile_b for i in range(blocks_per_row))
    row_odd = b"".join(tile_b if (i % 2 == 0) else tile_a for i in range(blocks_per_row))

    pixel_stream = b"".join(
        row_even if ((y // 32) % 2 == 0) else row_odd
        for y in range(height)
    )

    if rem_bits == 0:
        vp8l_payload = header_bytes + pixel_stream
    else:
        shifted = bytearray(len(header_bytes) + len(pixel_stream) + 1)
        shifted[:len(header_bytes)] = header_bytes
        idx = len(header_bytes)
        carry = rem_acc
        shift = rem_bits
        inv_shift = 8 - shift
        for b in pixel_stream:
            shifted[idx] = carry | ((b << shift) & 0xFF)
            carry = b >> inv_shift
            idx += 1
        shifted[idx] = carry
        vp8l_payload = bytes(shifted)

    padded = vp8l_payload + (b"\x00" if (len(vp8l_payload) % 2 == 1) else b"")
    riff_size = 4 + 8 + len(padded)
    return b"RIFF" + struct.pack("<I", riff_size) + b"WEBP" + b"VP8L" + struct.pack("<I", len(vp8l_payload)) + padded


class _JpegBitWriter:
    """MSB-first JPEG entropy coder with 0xFF -> 0xFF 0x00 byte stuffing."""

    def __init__(self) -> None:
        self._buf = bytearray()
        self._acc = 0
        self._bits = 0

    def write_bits(self, code: int, length: int) -> None:
        for i in range(length - 1, -1, -1):
            self._acc = (self._acc << 1) | ((code >> i) & 1)
            self._bits += 1
            if self._bits == 8:
                b = self._acc & 0xFF
                self._buf.append(b)
                if b == 0xFF:
                    self._buf.append(0x00)
                self._acc = 0
                self._bits = 0

    def finish(self) -> bytes:
        if self._bits > 0:
            pad = 8 - self._bits
            b = ((self._acc << pad) | ((1 << pad) - 1)) & 0xFF
            self._buf.append(b)
            if b == 0xFF:
                self._buf.append(0x00)
            self._acc = 0
            self._bits = 0
        return bytes(self._buf)


def build_baseline_jpeg(width: int = 800, height: int = 1200) -> bytes:
    """Page 6: genuine baseline grayscale JPEG (FF D8 ... FF D9) decoded by libturbojpeg."""
    blocks_x = (width + 7) // 8
    blocks_y = (height + 7) // 8

    # Standard Annex K.3.1 luminance DC Huffman table (12 symbols: categories 0..11)
    dc_bits = bytes([0, 1, 5, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0])
    dc_vals = bytes([0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11])
    # Codewords for categories 0..11 from Annex K.3.1:
    dc_codes = {
        0: (0b00, 2),
        1: (0b010, 3),
        2: (0b011, 3),
        3: (0b100, 3),
        4: (0b101, 3),
        5: (0b110, 3),
        6: (0b1110, 4),
        7: (0b11110, 5),
        8: (0b111110, 6),
        9: (0b1111110, 7),
        10: (0b11111110, 8),
        11: (0b111111110, 9),
    }

    # Minimal valid AC Huffman table: '0' -> EOB (0x00), '10' -> ZRL (0xF0)
    ac_bits = bytes([1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])
    ac_vals = bytes([0x00, 0xF0])

    # Flat quantization table (all 8s -> DC step = 1 pixel level per unit)
    qtable = bytes([8] * 64)

    def encode_dc(writer: _JpegBitWriter, diff: int) -> None:
        if diff == 0:
            code, length = dc_codes[0]
            writer.write_bits(code, length)
            return
        abs_d = abs(diff)
        cat = abs_d.bit_length()
        code, length = dc_codes[cat]
        writer.write_bits(code, length)
        if diff > 0:
            writer.write_bits(diff, cat)
        else:
            writer.write_bits((1 << cat) - 1 + diff, cat)

    writer = _JpegBitWriter()
    prev_dc = 0
    for by in range(blocks_y):
        is_border_y = (by < 4 or by >= blocks_y - 4)
        for bx in range(blocks_x):
            is_border_x = (bx < 4 or bx >= blocks_x - 4)
            if is_border_x or is_border_y:
                dc = -96  # dark border
            elif ((bx // 8) + (by // 8)) % 3 == 0:
                dc = -40  # mid-dark panel block
            else:
                dc = 104  # bright page paper
            encode_dc(writer, dc - prev_dc)
            prev_dc = dc
            # AC EOB (code 0, length 1)
            writer.write_bits(0, 1)

    scan_data = writer.finish()

    out = bytearray()
    out += b"\xFF\xD8"  # SOI
    # APP0 JFIF
    out += b"\xFF\xE0" + struct.pack(">H", 16) + b"JFIF\x00\x01\x01\x00\x00\x01\x00\x01\x00\x00"
    # DQT (table 0, 8-bit)
    out += b"\xFF\xDB" + struct.pack(">HB", 67, 0) + qtable
    # SOF0 (8-bit, height, width, 1 component)
    out += b"\xFF\xC0" + struct.pack(">HBHHBBBB", 11, 8, height, width, 1, 1, 0x11, 0)
    # DHT DC 0
    out += b"\xFF\xC4" + struct.pack(">HB", 3 + len(dc_bits) + len(dc_vals), 0x00) + dc_bits + dc_vals
    # DHT AC 0
    out += b"\xFF\xC4" + struct.pack(">HB", 3 + len(ac_bits) + len(ac_vals), 0x10) + ac_bits + ac_vals
    # SOS
    out += b"\xFF\xDA" + struct.pack(">HBBBBBB", 8, 1, 1, 0x00, 0, 63, 0)
    out += scan_data
    out += b"\xFF\xD9"  # EOI
    return bytes(out)


def build_valid_epub_bytes() -> bytes:
    """Generate a spec-compliant reflowable EPUB with two CJK + English chapters."""
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w") as zf:
        # Per EPUB OCF spec, mimetype MUST be first and stored uncompressed.
        mi = zipfile.ZipInfo("mimetype", date_time=(2026, 12, 21, 0, 0, 0))
        mi.compress_type = zipfile.ZIP_STORED
        zf.writestr(mi, b"application/epub+zip")

        def add_xml(path: str, text: str) -> None:
            zi = zipfile.ZipInfo(path, date_time=(2026, 12, 21, 0, 0, 0))
            zi.compress_type = zipfile.ZIP_DEFLATED
            zf.writestr(zi, text.encode("utf-8"))

        add_xml(
            "META-INF/container.xml",
            """<?xml version="1.0" encoding="UTF-8"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles>
    <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
  </rootfiles>
</container>
""",
        )

        add_xml(
            "OEBPS/content.opf",
            """<?xml version="1.0" encoding="UTF-8"?>
<package xmlns="http://www.idpf.org/2007/opf" unique-identifier="BookId" version="2.0">
  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
    <dc:title>测试轻小说 EPUB — Beta Novel</dc:title>
    <dc:creator>Synthetic Author</dc:creator>
    <dc:language>zh</dc:language>
    <dc:identifier id="BookId">urn:uuid:11111111-2222-3333-4444-555555555555</dc:identifier>
  </metadata>
  <manifest>
    <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
    <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
    <item id="ch2" href="ch2.xhtml" media-type="application/xhtml+xml"/>
  </manifest>
  <spine toc="ncx">
    <itemref idref="ch1"/>
    <itemref idref="ch2"/>
  </spine>
</package>
""",
        )

        add_xml(
            "OEBPS/toc.ncx",
            """<?xml version="1.0" encoding="UTF-8"?>
<ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1">
  <head>
    <meta name="dtb:uid" content="urn:uuid:11111111-2222-3333-4444-555555555555"/>
  </head>
  <docTitle><text>测试轻小说 EPUB — Beta Novel</text></docTitle>
  <navMap>
    <navPoint id="nav1" playOrder="1">
      <navLabel><text>第一章 起点 / Chapter 1</text></navLabel>
      <content src="ch1.xhtml"/>
    </navPoint>
    <navPoint id="nav2" playOrder="2">
      <navLabel><text>第二章 旅程 / Chapter 2</text></navLabel>
      <content src="ch2.xhtml"/>
    </navPoint>
  </navMap>
</ncx>
""",
        )

        add_xml(
            "OEBPS/ch1.xhtml",
            """<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE html PUBLIC "-//W3C//DTD XHTML 1.1//EN" "http://www.w3.org/TR/xhtml11/DTD/xhtml11.dtd">
<html xmlns="http://www.w3.org/1999/xhtml" xml:lang="zh">
<head><title>第一章 起点</title></head>
<body>
  <h1>第一章 起点 — Chapter 1: Beginning</h1>
  <p>这是用于 MangaAlpha KOReader 在线 EPUB 移交与进度同步验证的合成正文第一段。English words, 12345 &amp; 日本語テスト。</p>
  <p>The e-ink reader should hand off this reflowable EPUB cleanly to KOReader ReaderUI without altering local book libraries.</p>
  <p>第二段继续校验中文排版、标点符号与多段翻页渲染的完整性。</p>
</body>
</html>
""",
        )

        add_xml(
            "OEBPS/ch2.xhtml",
            """<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE html PUBLIC "-//W3C//DTD XHTML 1.1//EN" "http://www.w3.org/TR/xhtml11/DTD/xhtml11.dtd">
<html xmlns="http://www.w3.org/1999/xhtml" xml:lang="zh">
<head><title>第二章 旅程</title></head>
<body>
  <h1>第二章 旅程 — Chapter 2: Journey</h1>
  <p>第二章验证章节切换、阅读进度百分位回传以及书末返回书架触发。</p>
  <p>End of synthetic light novel fixture. All characters preserved verbatim.</p>
</body>
</html>
""",
        )

    return buf.getvalue()


# ---------------------------------------------------------------------------
# Deterministic catalog & runtime state
# ---------------------------------------------------------------------------

MULTILANG_SUMMARY = (
    "Alpha Beta Gamma — 测试多行作品简介，含 English words, 12345 & 日本語テスト。\n"
    "第二行：检验零吞字、零乱码与逐字保真。\t制表符与标点：《测试》【OK】!"
)

FORBIDDEN_HEADERS = frozenset({"origin", "referer", "sec-fetch-site"})
VALID_OFFLOAD_PRESETS = frozenset({"balanced", "crisp_bw", "fast", "custom"})
VALID_OFFLOAD_DITHERS = frozenset({"none", "floyd16", "bayer16"})

EINK_OFFLOAD_V1_CAPABILITIES: dict[str, Any] = {
    "koreader_settings": True,
    "eink_offload_v1": {
        "enabled": True,
        "version": 1,
        "presets": ["balanced", "crisp_bw", "fast", "custom"],
        "ops": [
            "crop",
            "part",
            "subrect",
            "rotate",
            "descreen",
            "resample",
            "usm",
            "levels",
            "gamma",
            "invert",
            "grayscale",
            "anti_rainbow",
            "dither",
        ],
        "dithers": ["none", "floyd16", "bayer16"],
        "resamplers": ["catmullrom", "mitchell", "lanczos3", "area"],
        "formats": ["auto", "png", "jpeg"],
        "endpoints": [
            "/api/v1/books/{bookId}/pages/{pageNumber}",
            "/opds/v1.2/books/{bookId}/pages/{pageNumber}",
        ],
        "applied_ops_tokens": [
            "cropped",
            "rotated",
            "filtered",
            "fitted",
            "dithered",
        ],
        "max_edge": 3200,
        "max_pixels": 40000000,
    },
}


class SyntheticCatalog:
    """In-memory deterministic MangaAlpha dataset + mutable test state."""

    def __init__(
        self,
        *,
        api_key: str,
        client_settings_mode: str = "legacy400",
        offload_mode: str = "disabled",
        chaos: bool = False,
        chaos_seed: int = 20261221,
        chaos_rate: float = 0.18,
    ) -> None:
        self.api_key = api_key
        self.client_settings_mode = client_settings_mode
        self.offload_mode = offload_mode
        self.chaos = chaos
        self.chaos_rate = max(0.0, min(0.9, chaos_rate))
        self._rng = random.Random(chaos_seed)
        self._lock = threading.Lock()
        self._offload_cache: dict[tuple[Any, ...], tuple[bytes, str]] = {}

        # Pre-generate binary fixtures once at startup (< 150ms total)
        self.cover_manga = build_cover_png(300, 420, (40, 40, 40))
        self.cover_manga_alt = build_cover_png(300, 420, (190, 50, 50))
        self.cover_epub = build_cover_png(300, 420, (40, 90, 180))

        self.manga_pages: dict[int, tuple[bytes, str, int, int, str]] = {
            1: (build_bw_manga_page_png(800, 1200, 1), "image/png", 800, 1200, "001_bw.png"),
            2: (build_spread_page_png(1600, 1000), "image/png", 1600, 1000, "002_spread.png"),
            3: (build_tall_strip_png(600, 2400), "image/png", 600, 2400, "003_tall.png"),
            4: (build_color_calibration_png(800, 1200), "image/png", 800, 1200, "004_color.png"),
            5: (build_webp_vp8l(800, 1200), "image/webp", 800, 1200, "005_magic_webp.webp"),
            6: (build_baseline_jpeg(800, 1200), "image/jpeg", 800, 1200, "006_baseline.jpg"),
            7: (build_p5_1to1_target_png(), "image/png", 1360, 1814, "007_p5_1to1.png"),
            8: (build_p6_downscale_target_png(), "image/png", 2880, 3840, "008_p6_downscale.png"),
        }
        self.vol2_pages: dict[int, tuple[bytes, str, int, int, str]] = {
            1: (build_bw_manga_page_png(800, 1200, 1), "image/png", 800, 1200, "v2_001.png"),
            2: (build_bw_manga_page_png(800, 1200, 2), "image/png", 800, 1200, "v2_002.png"),
            3: (build_color_calibration_png(800, 1200), "image/png", 800, 1200, "v2_003.png"),
        }
        self.epub_bytes = build_valid_epub_bytes()

        self.libraries = [
            {"id": "lib-main", "name": "主书库"},
            {"id": "lib-alt", "name": "高清书库"},
        ]

        self.series: dict[str, dict[str, Any]] = {
            "series-manga-01": {
                "id": "series-manga-01",
                "libraryId": "lib-main",
                "name": "测试漫画 Alpha — 多版本样本",
                "title": "测试漫画 Alpha — 多版本样本",
                "booksCount": 2,
                "booksReadCount": 0,
                "booksUnreadCount": 2,
                "booksInProgressCount": 1,
                "summary": MULTILANG_SUMMARY,
                "metadata": {
                    "title": "测试漫画 Alpha — 多版本样本",
                    "summary": MULTILANG_SUMMARY,
                    "status": "ONGOING",
                    "publisher": "Synthetic Press",
                    "language": "zh",
                    "tags": ["manga", "eink", "multilang"],
                },
                "booksMetadata": {
                    "summary": MULTILANG_SUMMARY,
                    "authors": [{"name": "Synth Author", "role": "writer"}],
                },
                "lastModified": "2026-12-21T00:00:00Z",
            },
            "series-manga-01-hd": {
                "id": "series-manga-01-hd",
                "libraryId": "lib-alt",
                "name": "测试漫画 Alpha [高清精校版]",
                "title": "测试漫画 Alpha [高清精校版]",
                "booksCount": 1,
                "booksReadCount": 0,
                "booksUnreadCount": 1,
                "booksInProgressCount": 0,
                "summary": MULTILANG_SUMMARY,
                "metadata": {
                    "title": "测试漫画 Alpha [高清精校版]",
                    "summary": MULTILANG_SUMMARY,
                    "status": "ONGOING",
                    "publisher": "Synthetic HD",
                    "language": "zh",
                    "tags": ["manga", "hd"],
                },
                "booksMetadata": {"summary": MULTILANG_SUMMARY},
                "lastModified": "2026-12-21T00:00:00Z",
            },
            "series-epub-01": {
                "id": "series-epub-01",
                "libraryId": "lib-main",
                "name": "测试轻小说 EPUB — Beta Novel",
                "title": "测试轻小说 EPUB — Beta Novel",
                "booksCount": 1,
                "booksReadCount": 0,
                "booksUnreadCount": 1,
                "booksInProgressCount": 0,
                "summary": "Online EPUB fixture: English + 中文轻小说测试样本。",
                "metadata": {
                    "title": "测试轻小说 EPUB — Beta Novel",
                    "summary": "Online EPUB fixture: English + 中文轻小说测试样本。",
                    "status": "ENDED",
                    "publisher": "Synthetic Novels",
                    "language": "zh",
                    "tags": ["epub", "novel"],
                },
                "booksMetadata": {"summary": "Online EPUB fixture: English + 中文轻小说测试样本。"},
                "lastModified": "2026-12-21T00:00:00Z",
            },
        }

        self.books: dict[str, dict[str, Any]] = {
            "book-manga-01": {
                "id": "book-manga-01",
                "seriesId": "series-manga-01",
                "seriesTitle": "测试漫画 Alpha — 多版本样本",
                "libraryId": "lib-main",
                "name": "第 01 卷 — 多格式核验卷",
                "number": 1,
                "sizeBytes": sum(len(v[0]) for v in self.manga_pages.values()),
                "media": {
                    "status": "READY",
                    "mediaType": "application/zip",
                    "mediaProfile": "DIVINA",
                    "pagesCount": len(self.manga_pages),
                },
                "metadata": {
                    "title": "第 01 卷 — 多格式核验卷",
                    "number": "1",
                    "numberSort": 1.0,
                    "summary": "含黑白单页、1600x1000 跨页、600x2400 长条、RGB 彩页、WebP 魔数页与 JPEG 页。",
                },
                "readProgress": {
                    "page": 1,
                    "completed": False,
                    "readDate": "2026-12-21T00:00:00Z",
                },
            },
            "book-manga-02": {
                "id": "book-manga-02",
                "seriesId": "series-manga-01",
                "seriesTitle": "测试漫画 Alpha — 多版本样本",
                "libraryId": "lib-main",
                "name": "第 02 卷 — 续卷样本",
                "number": 2,
                "sizeBytes": sum(len(v[0]) for v in self.vol2_pages.values()),
                "media": {
                    "status": "READY",
                    "mediaType": "application/zip",
                    "mediaProfile": "DIVINA",
                    "pagesCount": len(self.vol2_pages),
                },
                "metadata": {
                    "title": "第 02 卷 — 续卷样本",
                    "number": "2",
                    "numberSort": 2.0,
                    "summary": "第二卷常规样本。",
                },
                "readProgress": None,
            },
            "book-manga-hd-01": {
                "id": "book-manga-hd-01",
                "seriesId": "series-manga-01-hd",
                "seriesTitle": "测试漫画 Alpha [高清精校版]",
                "libraryId": "lib-alt",
                "name": "高清第 01 卷",
                "number": 1,
                "sizeBytes": sum(len(v[0]) for v in self.manga_pages.values()),
                "media": {
                    "status": "READY",
                    "mediaType": "application/zip",
                    "mediaProfile": "DIVINA",
                    "pagesCount": len(self.manga_pages),
                },
                "metadata": {
                    "title": "高清第 01 卷",
                    "number": "1",
                    "numberSort": 1.0,
                },
                "readProgress": None,
            },
            "book-epub-01": {
                "id": "book-epub-01",
                "seriesId": "series-epub-01",
                "seriesTitle": "测试轻小说 EPUB — Beta Novel",
                "libraryId": "lib-main",
                "name": "测试轻小说 EPUB 第 1 卷",
                "number": 1,
                "sizeBytes": len(self.epub_bytes),
                "media": {
                    "status": "READY",
                    "mediaType": "application/epub+zip",
                    "mediaProfile": "EPUB",
                    "pagesCount": 0,
                },
                "metadata": {
                    "title": "测试轻小说 EPUB 第 1 卷",
                    "number": "1",
                    "numberSort": 1.0,
                    "summary": "流式中文+英文 EPUB 样本。",
                },
                "readProgress": None,
            },
        }

        self.collections = [
            {
                "id": "col-synth-01",
                "name": "测试收藏夹 Alpha",
                "ordered": False,
                "seriesIds": ["series-manga-01", "series-epub-01"],
            }
        ]
        self.readlists = [
            {
                "id": "rl-synth-01",
                "name": "测试阅读列表 Beta",
                "ordered": True,
                "bookIds": ["book-manga-01", "book-epub-01"],
            }
        ]

        # Mutable observation state (queried via GET /_test/state)
        self.request_count = 0
        self.auth_rejected_count = 0
        self.chaos_injected_count = 0
        self.routes_hit: dict[str, int] = {}
        self.read_progress: dict[str, dict[str, Any]] = {}
        self.eink_probes: list[dict[str, Any]] = []
        self.client_settings: dict[str, Any] = {}
        self.offload_requests: list[dict[str, Any]] = []
        self.forbidden_header_violations: list[dict[str, str]] = []
        self.session_cookie_value = "synth_sess_01"

    def record_request(self, method: str, path: str, headers) -> None:
        with self._lock:
            self.request_count += 1
            key = f"{method} {path}"
            self.routes_hit[key] = self.routes_hit.get(key, 0) + 1
            for hname in headers.keys():
                if hname.lower() in FORBIDDEN_HEADERS:
                    self.forbidden_header_violations.append({
                        "method": method,
                        "path": path,
                        "header": hname,
                    })

    def record_auth_rejected(self) -> None:
        with self._lock:
            self.auth_rejected_count += 1

    def decide_chaos(self) -> tuple[str, int]:
        """Return (action, delay_ms): action in {'none', 'delay', 'drop', 'status'}."""
        if not self.chaos:
            return ("none", 0)
        with self._lock:
            r = self._rng.random()
            if r >= self.chaos_rate:
                # Still apply mild chunk delay on half of normal chaos requests
                if self._rng.random() < 0.35:
                    return ("delay", self._rng.randint(50, 220))
                return ("none", 0)
            self.chaos_injected_count += 1
            sub = self._rng.random()
            if sub < 0.25:
                return ("drop", self._rng.randint(50, 180))
            if sub < 0.65:
                status = self._rng.choice([400, 413, 500, 502])
                return ("status", status)
            return ("delay", self._rng.randint(150, 400))

    def get_book_pages_map(self, book_id: str) -> dict[int, tuple[bytes, str, int, int, str]] | None:
        if book_id in ("book-manga-01", "book-manga-hd-01"):
            return self.manga_pages
        if book_id == "book-manga-02":
            return self.vol2_pages
        return None

    def build_offload_page_response(
        self,
        book_id: str,
        pnum: int,
        orig_w: int,
        orig_h: int,
        query: dict[str, list[str]],
    ) -> tuple[bytes, str, dict[str, str]]:
        """Synthesize contract-v1.2 offloaded page bytes and X-MA-* headers for eink=1."""
        raw_preset = (query.get("eink_preset") or ["balanced"])[0].strip()
        preset = raw_preset if raw_preset in VALID_OFFLOAD_PRESETS else "balanced"

        crop_raw = (query.get("crop") or [""])[0].strip()
        crop_enabled = (crop_raw == "1") if crop_raw != "" else (preset != "custom")
        part = (query.get("part") or [""])[0].strip().lower()
        subrect_raw = (query.get("subrect") or [""])[0].strip()

        rot_raw = (query.get("rotate") or ["0"])[0].strip()
        try:
            rot_deg = int(rot_raw) % 360
        except ValueError:
            rot_deg = 0
        if rot_deg not in (90, 180, 270):
            rot_deg = 0

        gray_raw = (query.get("gray") or [""])[0].strip()
        want_gray = (gray_raw == "1") if gray_raw != "" else (preset == "crisp_bw")

        dither_raw = (query.get("dither") or [""])[0].strip().lower()
        if dither_raw in VALID_OFFLOAD_DITHERS:
            dither = dither_raw
        else:
            dither = "floyd16" if preset == "crisp_bw" else "none"

        fit = (query.get("fit") or ["contain"])[0].strip().lower()
        try:
            req_w = int((query.get("w") or ["0"])[0].strip() or "0")
        except ValueError:
            req_w = 0
        try:
            req_h = int((query.get("h") or ["0"])[0].strip() or "0")
        except ValueError:
            req_h = 0
        if req_w > 0:
            req_w = max(64, min(3200, req_w))
        if req_h > 0:
            req_h = max(64, min(3200, req_h))

        # Crop / subrect / half-split geometry in original coordinates.
        cx, cy, cw, ch = 0, 0, orig_w, orig_h
        did_crop = False
        subrect_parsed = None
        if subrect_raw:
            parts = subrect_raw.split(",")
            if len(parts) == 4:
                try:
                    rx, ry, rw, rh = (float(p.strip()) for p in parts)
                    if 0.0 <= rx < 1.0 and 0.0 <= ry < 1.0 and rw > 0.0 and rh > 0.0:
                        subrect_parsed = (rx, ry, min(rw, 1.0 - rx), min(rh, 1.0 - ry))
                except ValueError:
                    subrect_parsed = None

        if subrect_parsed is not None:
            rx, ry, rw, rh = subrect_parsed
            cx = max(0, min(orig_w - 1, int(round(orig_w * rx))))
            cy = max(0, min(orig_h - 1, int(round(orig_h * ry))))
            cw = max(1, min(orig_w - cx, int(round(orig_w * rw))))
            ch = max(1, min(orig_h - cy, int(round(orig_h * rh))))
            did_crop = True
        elif part == "left":
            cx, cy, cw, ch = 0, 0, max(1, orig_w // 2), orig_h
            did_crop = True
        elif part == "right":
            cx = orig_w // 2
            cy, cw, ch = 0, max(1, orig_w - cx), orig_h
            did_crop = True
        elif crop_enabled:
            if book_id in ("book-manga-01", "book-manga-hd-01") and pnum in (7, 8):
                # P5/P6 include a 2px pure-black outer frame so auto-crop preserves full bounds (0px trim).
                cx, cy, cw, ch = 0, 0, orig_w, orig_h
            else:
                mx = min(10, orig_w // 40)
                my = min(10, orig_h // 40)
                cx, cy = mx, my
                cw, ch = max(1, orig_w - 2 * mx), max(1, orig_h - 2 * my)
            did_crop = True

        src_w, src_h = (ch, cw) if rot_deg in (90, 270) else (cw, ch)
        did_rotate = rot_deg != 0

        if req_w > 0 and req_h > 0 and fit != "original":
            if fit == "width":
                scale = req_w / float(max(1, src_w))
            elif fit == "height":
                scale = req_h / float(max(1, src_h))
            else:
                scale = min(req_w / float(max(1, src_w)), req_h / float(max(1, src_h)))
            out_w = max(64, min(3200, int(round(src_w * scale))))
            out_h = max(64, min(3200, int(round(src_h * scale))))
            did_fit = True
        else:
            out_w, out_h = max(64, min(3200, src_w)), max(64, min(3200, src_h))
            did_fit = False

        did_filter = (
            preset != "custom"
            or want_gray
            or bool((query.get("levels") or [""])[0].strip())
            or ((query.get("invert") or [""])[0].strip() == "1")
        )
        ops: list[str] = []
        if did_crop:
            ops.append("cropped")
        if did_rotate:
            ops.append("rotated")
        if did_filter:
            ops.append("filtered")
        if did_fit:
            ops.append("fitted")
        if dither != "none":
            ops.append("dithered")

        cache_key = (book_id, pnum, out_w, out_h, want_gray, part, bool(subrect_parsed), dither, preset)
        with self._lock:
            cached = self._offload_cache.get(cache_key)
        if cached is not None:
            img_bytes, img_mime = cached
        else:
            if book_id in ("book-manga-01", "book-manga-hd-01") and pnum in (7, 8):
                img_bytes = build_offload_p5_p6_target_png(
                    out_w,
                    out_h,
                    orig_w,
                    orig_h,
                    is_p6=(pnum == 8),
                    dither=dither,
                )
            elif pnum == 4 and not want_gray:
                img_bytes = build_color_calibration_png(out_w, out_h)
            elif want_gray or out_w < 160 or out_h < 200:
                img_bytes = build_bw_manga_page_gray_png(out_w, out_h, pnum)
            else:
                img_bytes = build_bw_manga_page_png(out_w, out_h, pnum)
            img_mime = "image/png"
            with self._lock:
                self._offload_cache[cache_key] = (img_bytes, img_mime)

        headers = {
            "X-MA-Applied-Ops": ",".join(ops) if ops else "none",
            "X-MA-Orig-Size": f"{orig_w}x{orig_h}",
            "X-MA-Out-Size": f"{out_w}x{out_h}",
            "X-MA-Offload-Preset": preset,
        }
        if did_crop:
            headers["X-MA-Crop-Rect"] = f"{cx},{cy},{cw},{ch}"

        with self._lock:
            self.offload_requests.append({
                "book_id": book_id,
                "page": pnum,
                "preset": preset,
                "applied_ops": headers["X-MA-Applied-Ops"],
                "orig_size": headers["X-MA-Orig-Size"],
                "out_size": headers["X-MA-Out-Size"],
            })
        return img_bytes, img_mime, headers

    def snapshot_state(self) -> dict[str, Any]:
        with self._lock:
            return {
                "request_count": self.request_count,
                "auth_rejected_count": self.auth_rejected_count,
                "chaos_injected_count": self.chaos_injected_count,
                "routes_hit": dict(self.routes_hit),
                "read_progress": dict(self.read_progress),
                "eink_probes": list(self.eink_probes),
                "client_settings": dict(self.client_settings),
                "client_settings_mode": self.client_settings_mode,
                "offload_mode": self.offload_mode,
                "offload_requests": list(self.offload_requests),
                "chaos": self.chaos,
                "forbidden_header_violations": list(self.forbidden_header_violations),
            }


# ---------------------------------------------------------------------------
# HTTP request handler
# ---------------------------------------------------------------------------

def _paginate(items: list[Any], query: dict[str, list[str]]) -> dict[str, Any]:
    try:
        page = max(0, int((query.get("page") or ["0"])[0]))
    except ValueError:
        page = 0
    try:
        size = max(1, min(100, int((query.get("size") or ["20"])[0])))
    except ValueError:
        size = 20
    total = len(items)
    total_pages = max(1, (total + size - 1) // size)
    start = page * size
    chunk = items[start : start + size]
    return {
        "content": chunk,
        "totalElements": total,
        "totalPages": total_pages,
        "number": page,
        "size": size,
        "first": page == 0,
        "last": page >= total_pages - 1,
    }


class SyntheticRequestHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    catalog: SyntheticCatalog
    quiet: bool = False

    def log_message(self, fmt: str, *args: Any) -> None:
        if not self.quiet:
            sys.stderr.write(f"[synth-ma] {self.address_string()} - {fmt % args}\n")

    def _send_bytes(
        self,
        status: int,
        body: bytes,
        content_type: str = "application/octet-stream",
        extra_headers: dict[str, str] | None = None,
        delay_ms: int = 0,
        drop_midstream: bool = False,
    ) -> None:
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        if extra_headers:
            for k, v in extra_headers.items():
                self.send_header(k, v)
        self.end_headers()
        if not body:
            return
        if drop_midstream:
            cut = max(1, len(body) // 3)
            try:
                self.wfile.write(body[:cut])
                self.wfile.flush()
            except OSError:
                pass
            self.close_connection = True
            return
        if delay_ms > 0 and len(body) > 128:
            slices = 4
            step = max(1, len(body) // slices)
            per_sleep = (delay_ms / 1000.0) / slices
            pos = 0
            while pos < len(body):
                chunk = body[pos : pos + step]
                self.wfile.write(chunk)
                self.wfile.flush()
                pos += step
                if pos < len(body):
                    time.sleep(per_sleep)
            return
        if delay_ms > 0:
            time.sleep(delay_ms / 1000.0)
        self.wfile.write(body)
        self.wfile.flush()

    def _send_json(
        self,
        status: int,
        obj: Any,
        extra_headers: dict[str, str] | None = None,
        delay_ms: int = 0,
        drop_midstream: bool = False,
    ) -> None:
        raw = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self._send_bytes(
            status,
            raw,
            content_type="application/json; charset=utf-8",
            extra_headers=extra_headers,
            delay_ms=delay_ms,
            drop_midstream=drop_midstream,
        )

    def _read_body(self) -> bytes:
        cl = self.headers.get("Content-Length")
        if cl is None:
            return b""
        try:
            length = max(0, int(cl))
        except ValueError:
            return b""
        return self.rfile.read(length)

    def _has_valid_api_key(self) -> bool:
        key = self.headers.get("X-API-Key")
        return key is not None and key == self.catalog.api_key

    def _has_valid_session_cookie(self) -> bool:
        cookie = self.headers.get("Cookie", "")
        return f"ma_session={self.catalog.session_cookie_value}" in cookie

    def _require_auth(self, *, allow_cookie: bool = False) -> bool:
        if self._has_valid_api_key():
            return True
        if allow_cookie and self._has_valid_session_cookie():
            return True
        self.catalog.record_auth_rejected()
        self._send_json(401, {"error": "UNAUTHORIZED", "message": "missing or invalid X-API-Key"})
        return False

    def _maybe_inject_chaos(self, path: str) -> tuple[bool, int, bool]:
        """Return (handled_with_error, delay_ms, drop_midstream)."""
        if path in ("/health", "/_test/state", "/_test/reset"):
            return (False, 0, False)
        action, param = self.catalog.decide_chaos()
        if action == "status":
            self._send_json(param, {"error": f"CHAOS_INJECTED_{param}", "synthetic": True})
            return (True, 0, False)
        if action == "drop":
            return (False, param, True)
        if action == "delay":
            return (False, param, False)
        return (False, 0, False)

    def _handle_all(self, method: str) -> None:
        parsed = urllib.parse.urlsplit(self.path)
        path = urllib.parse.unquote(parsed.path)
        query = urllib.parse.parse_qs(parsed.query, keep_blank_values=True)
        self.catalog.record_request(method, path, self.headers)

        # Unauthenticated health & test inspection endpoints
        if method == "GET" and path == "/health":
            self._send_json(
                200,
                {"status": "ok", "service": "mangaalpha", "upgrading": False, "synthetic": True},
            )
            return

        if method == "GET" and path == "/_test/state":
            self._send_json(200, self.catalog.snapshot_state())
            return

        if method == "POST" and path == "/_test/reset":
            with self.catalog._lock:
                self.catalog.read_progress.clear()
                self.catalog.eink_probes.clear()
                self.catalog.client_settings.clear()
                self.catalog.offload_requests.clear()
                self.catalog.forbidden_header_violations.clear()
            self._send_json(200, {"ok": True})
            return

        # Password login & session key minting flow
        if method == "POST" and path == "/admin/api/auth/login":
            raw = self._read_body()
            try:
                body = json.loads(raw.decode("utf-8")) if raw else {}
            except ValueError:
                self._send_json(400, {"error": "INVALID_JSON"})
                return
            if not body.get("username") or not body.get("password"):
                self._send_json(401, {"error": "INVALID_CREDENTIALS"})
                return
            self._send_json(
                200,
                {"authenticated": True, "username": body.get("username")},
                extra_headers={
                    "Set-Cookie": f"ma_session={self.catalog.session_cookie_value}; Path=/; HttpOnly"
                },
            )
            return

        if method == "POST" and path == "/admin/api/auth/logout":
            self._send_bytes(204, b"")
            return

        if method == "POST" and path == "/admin/api/auth/api-keys":
            if not self._require_auth(allow_cookie=True):
                return
            raw = self._read_body()
            try:
                body = json.loads(raw.decode("utf-8")) if raw else {}
            except ValueError:
                body = {}
            self._send_json(
                200,
                {
                    "key": self.catalog.api_key,
                    "record": {
                        "id": "synth-key-1",
                        "name": body.get("name", "KOReader"),
                    },
                },
            )
            return

        # Everything else strictly requires X-API-Key
        if not self._require_auth():
            return

        errored, delay_ms, drop_mid = self._maybe_inject_chaos(path)
        if errored:
            return

        # --- Auth status ---
        if method == "GET" and path == "/admin/api/auth/status":
            caps = EINK_OFFLOAD_V1_CAPABILITIES if self.catalog.offload_mode == "enabled" else {}
            self._send_json(
                200,
                {
                    "claimed": True,
                    "authenticated": True,
                    "username": "synth-tester",
                    "isAdmin": True,
                    "capabilities": caps,
                },
                delay_ms=delay_ms,
                drop_midstream=drop_mid,
            )
            return

        # --- Libraries ---
        if method == "GET" and path == "/api/v1/libraries":
            self._send_json(200, self.catalog.libraries, delay_ms=delay_ms, drop_midstream=drop_mid)
            return

        # --- Series listings ---
        if method == "GET" and path in ("/admin/api/bookshelf/series", "/api/v1/series"):
            items = list(self.catalog.series.values())
            lib_filter = (query.get("library_id") or [""])[0].strip()
            if lib_filter:
                items = [s for s in items if s.get("libraryId") == lib_filter]
            search = (query.get("search") or [""])[0].strip().lower()
            if search:
                items = [
                    s for s in items
                    if search in s.get("name", "").lower()
                    or search in s.get("summary", "").lower()
                ]
            self._send_json(200, _paginate(items, query), delay_ms=delay_ms, drop_midstream=drop_mid)
            return

        # --- Series versions ---
        m = re.fullmatch(r"/admin/api/bookshelf/versions/([^/]+)", path)
        if method == "GET" and m:
            sid = m.group(1)
            if sid in ("series-manga-01", "series-manga-01-hd"):
                versions = [
                    {
                        "seriesId": "series-manga-01",
                        "libraryId": "lib-main",
                        "libraryName": "主书库",
                        "label": "标准版 (主书库)",
                        "booksCount": 2,
                    },
                    {
                        "seriesId": "series-manga-01-hd",
                        "libraryId": "lib-alt",
                        "libraryName": "高清书库",
                        "label": "高清精校版 (高清书库)",
                        "booksCount": 1,
                    },
                ]
            elif sid in self.catalog.series:
                s = self.catalog.series[sid]
                versions = [
                    {
                        "seriesId": sid,
                        "libraryId": s["libraryId"],
                        "libraryName": "主书库",
                        "label": "默认版本",
                        "booksCount": s["booksCount"],
                    }
                ]
            else:
                self._send_json(404, {"error": "SERIES_NOT_FOUND"})
                return
            self._send_json(200, {"versions": versions}, delay_ms=delay_ms, drop_midstream=drop_mid)
            return

        # --- Series thumbnail ---
        m = re.fullmatch(r"/api/v1/series/([^/]+)/thumbnail", path)
        if method == "GET" and m:
            sid = m.group(1)
            if sid not in self.catalog.series:
                self._send_json(404, {"error": "SERIES_NOT_FOUND"})
                return
            if sid == "series-epub-01":
                img = self.catalog.cover_epub
            elif sid == "series-manga-01-hd":
                img = self.catalog.cover_manga_alt
            else:
                img = self.catalog.cover_manga
            self._send_bytes(200, img, content_type="image/png", delay_ms=delay_ms, drop_midstream=drop_mid)
            return

        # --- Series books ---
        m = re.fullmatch(r"/api/v1/series/([^/]+)/books", path)
        if method == "GET" and m:
            sid = m.group(1)
            if sid not in self.catalog.series:
                self._send_json(404, {"error": "SERIES_NOT_FOUND"})
                return
            bks = [b for b in self.catalog.books.values() if b["seriesId"] == sid]
            bks.sort(key=lambda b: b.get("number", 0))
            self._send_json(200, _paginate(bks, query), delay_ms=delay_ms, drop_midstream=drop_mid)
            return

        # --- Series detail ---
        m = re.fullmatch(r"/api/v1/series/([^/]+)", path)
        if method == "GET" and m:
            sid = m.group(1)
            series = self.catalog.series.get(sid)
            if not series:
                self._send_json(404, {"error": "SERIES_NOT_FOUND"})
                return
            self._send_json(200, series, delay_ms=delay_ms, drop_midstream=drop_mid)
            return

        # --- Books list ---
        if method == "GET" and path == "/api/v1/books":
            bks = list(self.catalog.books.values())
            statuses = query.get("read_status") or []
            if statuses:
                wanted = {s.upper() for s in statuses}
                filtered = []
                for b in bks:
                    rp = b.get("readProgress")
                    if rp and rp.get("completed") and "READ" in wanted:
                        filtered.append(b)
                    elif rp and not rp.get("completed") and "IN_PROGRESS" in wanted:
                        filtered.append(b)
                    elif not rp and "UNREAD" in wanted:
                        filtered.append(b)
                bks = filtered
            self._send_json(200, _paginate(bks, query), delay_ms=delay_ms, drop_midstream=drop_mid)
            return

        # --- Book thumbnail ---
        m = re.fullmatch(r"/api/v1/books/([^/]+)/thumbnail", path)
        if method == "GET" and m:
            bid = m.group(1)
            if bid not in self.catalog.books:
                self._send_json(404, {"error": "BOOK_NOT_FOUND"})
                return
            img = self.catalog.cover_epub if bid == "book-epub-01" else self.catalog.cover_manga
            self._send_bytes(200, img, content_type="image/png", delay_ms=delay_ms, drop_midstream=drop_mid)
            return

        # --- Book pages manifest ---
        m = re.fullmatch(r"/api/v1/books/([^/]+)/pages", path)
        if method == "GET" and m:
            bid = m.group(1)
            pmap = self.catalog.get_book_pages_map(bid)
            if pmap is None:
                if bid in self.catalog.books:
                    self._send_json(200, [], delay_ms=delay_ms, drop_midstream=drop_mid)
                    return
                self._send_json(404, {"error": "BOOK_NOT_FOUND"})
                return
            manifest = [
                {
                    "number": pnum,
                    "fileName": fname,
                    "mediaType": mime,
                    "width": w,
                    "height": h,
                    "sizeBytes": len(raw),
                }
                for pnum, (raw, mime, w, h, fname) in sorted(pmap.items())
            ]
            self._send_json(200, manifest, delay_ms=delay_ms, drop_midstream=drop_mid)
            return

        # --- Book page bytes (OPDS, v1 page, & raw) ---
        m_opds = re.fullmatch(r"/opds/v1\.2/books/([^/]+)/pages/(\d+)", path)
        m_v1_page = re.fullmatch(r"/api/v1/books/([^/]+)/pages/(\d+)", path)
        m_raw = re.fullmatch(r"/api/v1/books/([^/]+)/pages/(\d+)/raw", path)
        m_page = m_opds or m_v1_page or m_raw
        if method == "GET" and m_page:
            bid = m_page.group(1)
            pnum = int(m_page.group(2))
            pmap = self.catalog.get_book_pages_map(bid)
            if pmap is None or pnum not in pmap:
                self._send_json(404, {"error": "PAGE_NOT_FOUND"})
                return
            raw, mime, orig_w, orig_h, _fname = pmap[pnum]
            eink_flag = (query.get("eink") or [""])[0].strip()
            if (m_opds or m_v1_page) and self.catalog.offload_mode == "enabled" and eink_flag == "1":
                off_bytes, off_mime, off_headers = self.catalog.build_offload_page_response(
                    bid, pnum, orig_w, orig_h, query
                )
                self._send_bytes(
                    200,
                    off_bytes,
                    content_type=off_mime,
                    extra_headers=off_headers,
                    delay_ms=delay_ms,
                    drop_midstream=drop_mid,
                )
                return
            # Page 5 intentionally returns genuine WebP magic bytes even when ?convert=jpeg is passed
            self._send_bytes(200, raw, content_type=mime, delay_ms=delay_ms, drop_midstream=drop_mid)
            return

        # --- Book load status ---
        m = re.fullmatch(r"/api/v1/books/([^/]+)/load-status", path)
        if method == "GET" and m:
            bid = m.group(1)
            if bid not in self.catalog.books:
                self._send_json(404, {"error": "BOOK_NOT_FOUND"})
                return
            self._send_json(
                200,
                {"bookId": bid, "status": "READY", "ready": True},
                delay_ms=delay_ms,
                drop_midstream=drop_mid,
            )
            return

        # --- Book file (EPUB streaming with Range support) ---
        m = re.fullmatch(r"/api/v1/books/([^/]+)/file", path)
        if method == "GET" and m:
            bid = m.group(1)
            if bid != "book-epub-01":
                self._send_json(404, {"error": "FILE_NOT_FOUND"})
                return
            data = self.catalog.epub_bytes
            total = len(data)
            range_hdr = self.headers.get("Range")
            if range_hdr and range_hdr.startswith("bytes="):
                spec = range_hdr[6:].split(",", 1)[0].strip()
                start_s, _, end_s = spec.partition("-")
                try:
                    start = int(start_s) if start_s else 0
                    end = int(end_s) if end_s else total - 1
                except ValueError:
                    self._send_json(416, {"error": "INVALID_RANGE"})
                    return
                if start >= total or start > end:
                    self._send_json(416, {"error": "RANGE_NOT_SATISFIABLE"})
                    return
                end = min(end, total - 1)
                slice_bytes = data[start : end + 1]
                self._send_bytes(
                    206,
                    slice_bytes,
                    content_type="application/epub+zip",
                    extra_headers={
                        "Accept-Ranges": "bytes",
                        "Content-Range": f"bytes {start}-{end}/{total}",
                    },
                    delay_ms=delay_ms,
                    drop_midstream=drop_mid,
                )
                return
            self._send_bytes(
                200,
                data,
                content_type="application/epub+zip",
                extra_headers={"Accept-Ranges": "bytes"},
                delay_ms=delay_ms,
                drop_midstream=drop_mid,
            )
            return

        # --- Read progress PATCH (strict Go DisallowUnknownFields simulation) ---
        m = re.fullmatch(r"/api/v1/books/([^/]+)/read-progress", path)
        if method == "PATCH" and m:
            bid = m.group(1)
            if bid not in self.catalog.books:
                self._send_json(404, {"error": "BOOK_NOT_FOUND"})
                return
            raw = self._read_body()
            try:
                payload = json.loads(raw.decode("utf-8"))
            except ValueError:
                self._send_json(400, {"error": "INVALID_JSON"})
                return
            if not isinstance(payload, dict):
                self._send_json(400, {"error": "INVALID_PAYLOAD"})
                return
            unknown = set(payload.keys()) - {"page", "completed"}
            if unknown:
                self._send_json(400, {"error": "UNKNOWN_FIELD", "fields": sorted(unknown)})
                return
            page = payload.get("page")
            if isinstance(page, bool) or not isinstance(page, int) or page < 1:
                self._send_json(400, {"error": "INVALID_PAGE", "message": "page must be integer >= 1"})
                return
            completed = payload.get("completed", False)
            if not isinstance(completed, bool):
                self._send_json(400, {"error": "INVALID_COMPLETED"})
                return
            record = {
                "page": page,
                "completed": completed,
                "readDate": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
            }
            with self.catalog._lock:
                self.catalog.read_progress[bid] = record
                self.catalog.books[bid]["readProgress"] = record
            self._send_bytes(204, b"", delay_ms=delay_ms)
            return

        # --- Single book detail ---
        m = re.fullmatch(r"/api/v1/books/([^/]+)", path)
        if method == "GET" and m:
            bid = m.group(1)
            book = self.catalog.books.get(bid)
            if not book:
                self._send_json(404, {"error": "BOOK_NOT_FOUND"})
                return
            self._send_json(200, book, delay_ms=delay_ms, drop_midstream=drop_mid)
            return

        # --- Collections & ReadLists ---
        if method == "GET" and path == "/api/v1/collections":
            self._send_json(200, _paginate(self.catalog.collections, query), delay_ms=delay_ms, drop_midstream=drop_mid)
            return

        m = re.fullmatch(r"/api/v1/collections/([^/]+)/series", path)
        if method == "GET" and m:
            cid = m.group(1)
            col = next((c for c in self.catalog.collections if c["id"] == cid), None)
            if not col:
                self._send_json(404, {"error": "COLLECTION_NOT_FOUND"})
                return
            items = [self.catalog.series[sid] for sid in col["seriesIds"] if sid in self.catalog.series]
            self._send_json(200, _paginate(items, query), delay_ms=delay_ms, drop_midstream=drop_mid)
            return

        if method == "GET" and path == "/api/v1/readlists":
            self._send_json(200, _paginate(self.catalog.readlists, query), delay_ms=delay_ms, drop_midstream=drop_mid)
            return

        m = re.fullmatch(r"/api/v1/readlists/([^/]+)/books", path)
        if method == "GET" and m:
            rid = m.group(1)
            rl = next((r for r in self.catalog.readlists if r["id"] == rid), None)
            if not rl:
                self._send_json(404, {"error": "READLIST_NOT_FOUND"})
                return
            items = [self.catalog.books[bid] for bid in rl["bookIds"] if bid in self.catalog.books]
            self._send_json(200, _paginate(items, query), delay_ms=delay_ms, drop_midstream=drop_mid)
            return

        # --- Client settings (legacy400 vs v200) ---
        if path in ("/api/v1/client-settings/user/list", "/api/v1/client-settings/user"):
            if method == "GET":
                with self.catalog._lock:
                    data = dict(self.catalog.client_settings)
                self._send_json(200, data, delay_ms=delay_ms, drop_midstream=drop_mid)
                return
            raw = self._read_body()
            try:
                payload = json.loads(raw.decode("utf-8")) if raw else ({} if method == "PATCH" else [])
            except ValueError:
                self._send_json(400, {"error": "INVALID_JSON"})
                return
            if self.catalog.client_settings_mode == "legacy400":
                keys = list(payload.keys()) if isinstance(payload, dict) else (payload if isinstance(payload, list) else [])
                if any(isinstance(k, str) and k.startswith("koreader.") for k in keys):
                    self._send_json(
                        400,
                        {"error": "INVALID_CLIENT_SETTING", "message": "koreader.* namespace disabled in legacy400 mode"},
                        delay_ms=delay_ms,
                    )
                    return
            else:
                keys = list(payload.keys()) if isinstance(payload, dict) else (payload if isinstance(payload, list) else [])
                if any(isinstance(k, str) and ".." in k for k in keys):
                    self._send_json(
                        400,
                        {"error": "INVALID_CLIENT_SETTING", "message": "path traversal segment rejected"},
                        delay_ms=delay_ms,
                    )
                    return
            if method == "PATCH":
                if not isinstance(payload, dict):
                    self._send_json(400, {"error": "INVALID_PAYLOAD"})
                    return
                with self.catalog._lock:
                    for k, v in payload.items():
                        self.catalog.client_settings[k] = v
                self._send_json(200, {"ok": True, "updated": sorted(payload.keys())}, delay_ms=delay_ms)
                return
            if method == "DELETE":
                if not isinstance(payload, list):
                    self._send_json(400, {"error": "INVALID_PAYLOAD"})
                    return
                with self.catalog._lock:
                    for k in payload:
                        if isinstance(k, str):
                            self.catalog.client_settings.pop(k, None)
                self._send_json(200, {"ok": True, "deleted": payload}, delay_ms=delay_ms)
                return

        # --- E-Ink diagnostic probe upload (strict <= 65536 B & 3-field schema) ---
        if method == "POST" and path == "/api/v1/eink/probe":
            raw = self._read_body()
            if len(raw) > 65536:
                self._send_json(413, {"error": "PAYLOAD_TOO_LARGE", "limit": 65536, "got": len(raw)})
                return
            try:
                payload = json.loads(raw.decode("utf-8"))
            except ValueError:
                self._send_json(400, {"error": "INVALID_JSON"})
                return
            if not isinstance(payload, dict):
                self._send_json(400, {"error": "INVALID_PAYLOAD"})
                return
            allowed = {"deviceId", "label", "report"}
            if set(payload.keys()) != allowed:
                extra = sorted(set(payload.keys()) - allowed)
                missing = sorted(allowed - set(payload.keys()))
                self._send_json(400, {"error": "INVALID_PROBE_SCHEMA", "extra": extra, "missing": missing})
                return
            if not all(isinstance(payload[k], str) for k in allowed):
                self._send_json(400, {"error": "INVALID_PROBE_FIELD_TYPE"})
                return
            entry = {
                "deviceId": payload["deviceId"],
                "label": payload["label"],
                "report": payload["report"],
                "bytes": len(raw),
                "receivedAt": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
            }
            with self.catalog._lock:
                self.catalog.eink_probes.append(entry)
                count = len(self.catalog.eink_probes)
            self._send_json(200, {"ok": True, "accepted": True, "count": count}, delay_ms=delay_ms)
            return

        self._send_json(404, {"error": "NOT_FOUND", "method": method, "path": path})

    def do_GET(self) -> None:
        self._handle_all("GET")

    def do_POST(self) -> None:
        self._handle_all("POST")

    def do_PATCH(self) -> None:
        self._handle_all("PATCH")

    def do_DELETE(self) -> None:
        self._handle_all("DELETE")


class SyntheticServer(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True


def write_ready_file(path: str, payload: dict[str, Any]) -> None:
    parent = os.path.dirname(os.path.abspath(path))
    if parent:
        os.makedirs(parent, exist_ok=True)
    tmp = f"{path}.tmp.{os.getpid()}"
    with open(tmp, "w", encoding="utf-8") as fh:
        json.dump(payload, fh, ensure_ascii=False, indent=2)
        fh.flush()
        os.fsync(fh.fileno())
    os.replace(tmp, path)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Synthetic MangaAlpha protocol server (stdlib only)")
    parser.add_argument("--host", default="127.0.0.1", help="Bind host (default: 127.0.0.1)")
    parser.add_argument("--port", type=int, default=0, help="Bind port (0 = ephemeral auto port)")
    parser.add_argument("--ready-file", default="", help="Write JSON readiness metadata once listening")
    parser.add_argument("--api-key", default="fk115_synth_01", help="Required X-API-Key (default: fk115_synth_01)")
    parser.add_argument(
        "--client-settings-mode",
        choices=("legacy400", "v200"),
        default="legacy400",
        help="Client settings response mode for koreader.* keys",
    )
    parser.add_argument(
        "--offload-mode",
        choices=("disabled", "enabled"),
        default="disabled",
        help="E-Ink server-side offload v1 capability & eink=1 header simulation mode",
    )
    parser.add_argument("--chaos", action="store_true", help="Enable delay/drop/5xx chaos injection")
    parser.add_argument("--chaos-seed", type=int, default=20261221, help="PRNG seed for chaos mode")
    parser.add_argument("--chaos-rate", type=float, default=0.18, help="Fault injection rate in chaos mode")
    parser.add_argument("--quiet", action="store_true", help="Suppress per-request stderr logging")
    args = parser.parse_args(argv)

    catalog = SyntheticCatalog(
        api_key=args.api_key,
        client_settings_mode=args.client_settings_mode,
        offload_mode=args.offload_mode,
        chaos=args.chaos,
        chaos_seed=args.chaos_seed,
        chaos_rate=args.chaos_rate,
    )

    class _BoundHandler(SyntheticRequestHandler):
        pass

    _BoundHandler.catalog = catalog
    _BoundHandler.quiet = args.quiet

    server = SyntheticServer((args.host, args.port), _BoundHandler)
    actual_host, actual_port = server.server_address[:2]
    url = f"http://{actual_host}:{actual_port}"

    def _shutdown_handler(_signum: int, _frame: Any) -> None:
        threading.Thread(target=server.shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, _shutdown_handler)
    signal.signal(signal.SIGINT, _shutdown_handler)

    ready_info = {
        "host": actual_host,
        "port": actual_port,
        "url": url,
        "api_key": args.api_key,
        "client_settings_mode": args.client_settings_mode,
        "offload_mode": args.offload_mode,
        "chaos": args.chaos,
        "pid": os.getpid(),
    }
    if args.ready_file:
        write_ready_file(args.ready_file, ready_info)

    print(json.dumps(ready_info, ensure_ascii=False), flush=True)
    try:
        server.serve_forever(poll_interval=0.1)
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
