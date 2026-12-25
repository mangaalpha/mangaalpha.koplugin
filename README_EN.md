English | [简体中文](README.md)

# MangaAlpha KOReader Plugin (`mangaalpha.koplugin`)

Official universal **KOReader** plugin for [MangaAlpha](https://github.com/xJogger/MangaAlpha) (backward-compatible with `v4.8.0+`, unlocking scale-adaptive anti-moiré and server-side 16-level e-ink dithering on `v4.10.0+`). Shares a unified 1-bit pure black-and-white visual language and settings layout with MangaAlpha's native Android E-Ink bookshelf.

## Quick Install (3 Steps)

1. Download `mangaalpha.koplugin.zip` from [Releases](https://github.com/mangaalpha/mangaalpha.koplugin/releases/latest) (stable permalink: `https://github.com/mangaalpha/mangaalpha.koplugin/releases/latest/download/mangaalpha.koplugin.zip`), optionally verifying integrity with `SHA256SUMS`.
2. Extract the `mangaalpha.koplugin/` folder into your device's `koreader/plugins/` directory (`.adds/koreader/plugins/` on Kobo, `extensions/koreader/plugins/` or `koreader/plugins/` on Kindle, `/sdcard/koreader/plugins/` on Android).
3. **Zero-Typing USB Pairing (Recommended)**: Create `mangaalpha.txt` in your device root with 2 lines (Line 1: server URL, Line 2: personal `X-API-Key`; optionally append `insecure_tls=1` or `proxy_mode`/`proxy_url`/`proxy_username`/`proxy_password`), then open KOReader's top menu **Tools → MangaAlpha** to import atomically and shred the plaintext file.

## Key Features

- **Universal E-Ink Device Support**: Adapts via physical screen metrics, real RAM probing, driver-aware refresh governance, and `FocusManager` D-pad focus across 6" entry Kindles, 7–8" monochrome & Kaleido color Kobos, 10.3" Scribe/Elipsa, PocketBook, Android e-ink readers, and button-only devices.
- **Pure-Plugin English / Simplified Chinese UI (Zero Host Pollution)**: Built-in `i18n` engine with autonym switching under **Settings → Display → `语言 / Language`** (`Auto / 简体中文 / English`). Applies instantaneously with a clean full refresh without ever modifying KOReader's global language setting, verified overflow-free on `600×800` at `1.30x` text scale.
- **Full Light / Dark Theme (Anti-Double-Invert + Zero-Copy Positive Media)**: Supports `Auto / Light / Dark` modes with XOR polarity protection against KOReader host night mode and zero-copy in-place positive cover/comic compensation (decoupled from the reader's manual Invert Colors toggle).
- **Scale-Adaptive Anti-Moiré & Server-Side 16-Level Dithering (`eink_offload_v1`, `pipeline_rev = 2`)**:
  - Works with MangaAlpha `v4.10.0+` to expose 4D image controls: **Offload Preset** (`Auto / Crisp / Bal. / Fast / Off`), **Anti-Moiré** (`Adaptive / Pure / Strong / Off`), **Server Dither** (`Floyd / Atkinson / Bayer / Off`, defaulting to lossless 16-level error-diffusion PNG on monochrome screens), and **Line Sharpen** (`Std / Soft / Strong / Off`).
  - **Bidirectional Version Protection & Hardware Dither Exclusion**: Automatically disables legacy `v4.9.0` server over-blur when connecting to `pipeline_rev < 2`, falls back seamlessly to local low-memory decoding on `v4.8.0`, disables Mk7/MTK hardware dithering on server-dithered frames to eliminate double-dithering, and enables hardware dithering automatically on local/JPEG frames when supported.
- **Pure-Lua HTTP / SOCKS5 Proxy with Auto-Fallback**: Zero native binary dependencies for HTTP proxy, HTTP `CONNECT` + TLS, and `SOCKS5`/`SOCKS5H` (RFC 1929 auth + zero-credential `/health` fingerprint probe). Proxy credentials stay strictly local and are redacted in all logs.
- **Optional External Remote Page-Turner Support**: Compatible with KOReader HTTP Inspector and community page-turn remotes (disabled by default; never auto-starts `:8080` or mutates host autostart settings), supporting `GotoViewRel` / `GotoView` / `GotoPage` / `FullRefresh` / rotation events with modal passthrough protection.
- **Unified 6-Tab E-Ink Bookshelf & Low-Memory Manga Reader**:
  - Pure 1-bit 0dp zero-animation, zero-scroll auto-paginated 6-Tab bookshelf and 3-Tab reader settings drawer (`Mode / General / Filter`) aligned with MangaAlpha's native Android E-Ink app, backed by three-tier `koreader.*` cloud settings sync;
  - Single page, wide spread auto-split, 10" landscape dual-page (`Cover First`), 85% tall-strip stepping, 4-quadrant `/raw` HD zoom, 256-byte LUT clean contrast levels, `24×32` spatial ghosting refresh & segmented swipe, non-polluting manga cover lockscreen (never mutates host `lastfile`), awake Wi-Fi keepalive, and online EPUB handoff to KOReader's native `ReaderUI`;
  - One-tap launch via **Kobo NickelMenu** or `MangaAlpha.mangaalpha` shortcut file, plus one-tap redacted diagnostics upload.

## License & Repository Isolation

- Released independently under **`AGPL-3.0`** (see [LICENSE](LICENSE) and [NOTICE](NOTICE)), aligned with the KOReader plugin ecosystem.
- Distributed as a pure-Lua plugin package strictly decoupled from the `MIT`-licensed [xJogger/MangaAlpha](https://github.com/xJogger/MangaAlpha) server repository, communicating solely over standard HTTP APIs.

## Local Development & Verification

```bash
bash scripts/verify-fast-ci.sh --no-receipt
python3 scripts/verify-dist-package.py --no-receipt
```

## Links

- Server Repository: [xJogger/MangaAlpha](https://github.com/xJogger/MangaAlpha)
- Official Documentation: [malpha.cc](https://malpha.cc) ([xJogger/MangaAlpha-docs](https://github.com/xJogger/MangaAlpha-docs))
