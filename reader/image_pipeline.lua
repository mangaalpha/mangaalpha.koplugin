-- MangaAlpha KOReader Plugin (AGPL-3.0)
-- Low-memory image decode & 256-byte LUT transform pipeline skeleton (Wave K-0 Day-0 anchor).
-- Full implementation lands in Wave K-3.

local ImagePipeline = {}

-- Locked by docs/DECISIONS.md (AT-03): output byte budgets & decode workspace cap.
ImagePipeline.LOWMEM_OUTPUT_BYTES_LOW_RAM = 8388608
ImagePipeline.LOWMEM_OUTPUT_BYTES_HIGH_RAM = 16777216
ImagePipeline.LOWMEM_WORK_MAX_BYTES = 67108864

return ImagePipeline
