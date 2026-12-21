-- MangaAlpha KOReader Plugin (AGPL-3.0)
-- E-ink bookshelf widgets & dirty-rect refresh coalescing skeleton (Wave K-0 Day-0 anchor).
-- Full implementation lands in Wave K-2.

local Widgets = {}

-- Locked by docs/DECISIONS.md (AT-06): cover dirty-rect refresh coalescing window & max-wait ceiling.
Widgets.COVER_REFRESH_COALESCE_SEC = 0.20
Widgets.COVER_REFRESH_MAX_WAIT_SEC = 0.45

return Widgets
