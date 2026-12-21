-- MangaAlpha KOReader Plugin (AGPL-3.0)
-- Zero-copy Blitbuffer:viewport quadrant zoom & /raw HD zoom skeleton (Wave K-0 Day-0 anchor).
-- Full implementation lands in Wave K-3.

local QuadrantZoom = {}

-- Locked by docs/DECISIONS.md (AT-09): quadrant overlap band.
QuadrantZoom.QUAD_ZOOM_OVERLAP_RATIO = 0.12

return QuadrantZoom
