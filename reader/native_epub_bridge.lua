-- MangaAlpha KOReader Plugin (AGPL-3.0)
-- Online EPUB native KOReader ReaderUI handoff & progress bridge skeleton (Wave K-0 Day-0 anchor).
-- Full implementation lands in Wave K-3.

local NativeEpubBridge = {}

-- Locked by docs/DECISIONS.md (AT-11): EPUB temp-cache disk margin & progress push debounce.
NativeEpubBridge.EPUB_CACHE_MIN_FREE_MARGIN_BYTES = 33554432
NativeEpubBridge.READER_PROGRESS_DEBOUNCE_SEC = 10

return NativeEpubBridge
