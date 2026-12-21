-- MangaAlpha KOReader Plugin (AGPL-3.0)
-- Streaming comic reader cache, RAM tiering & spread/strip thresholds skeleton (Wave K-0 Day-0 anchor).
-- Full implementation lands in Wave K-3.

local StreamReader = {}

-- Locked by docs/DECISIONS.md (AT-04, AT-05): RAM-only prefetch budgets, tiering & spread/tall-strip ratios.
StreamReader.RAW_CACHE_MB_LOW_RAM = 8
StreamReader.RAW_CACHE_MB_HIGH_RAM = 24
StreamReader.RAM_TIER_THRESHOLD_MB = 768
StreamReader.SPREAD_ASPECT_THRESHOLD = 1.15
StreamReader.SPREAD_MAX_ASPECT = 2.1
StreamReader.TALL_STRIP_STEP_RATIO = 0.85

return StreamReader
