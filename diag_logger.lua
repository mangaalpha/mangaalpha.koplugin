-- MangaAlpha KOReader Plugin (AGPL-3.0)
-- Diagnostic ring logger & /api/v1/eink/probe uploader skeleton (Wave K-0 Day-0 anchor).
-- Full implementation lands in Wave K-1.

local DiagLogger = {}

-- Locked by docs/DECISIONS.md (AT-07): ring report ceiling, post-JSON payload cap, crash tail & cooldown.
DiagLogger.DIAG_MAX_REPORT_BYTES = 49152
DiagLogger.DIAG_MAX_JSON_PAYLOAD_BYTES = 63488
DiagLogger.DIAG_CRASH_LOG_TAIL_BYTES = 16384
DiagLogger.DIAG_AUTO_REPORT_COOLDOWN_SEC = 60

return DiagLogger
