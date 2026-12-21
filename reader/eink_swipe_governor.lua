-- MangaAlpha KOReader Plugin (AGPL-3.0)
-- Dual-path flashless swipe & 24x32 Smart Ghosting Governor skeleton (Wave K-0 Day-0 anchor).
-- Full implementation lands in Wave K-3.

local EinkSwipeGovernor = {}

-- Locked by docs/DECISIONS.md (AT-10): 24x32 ghosting model & non-MTK strip parameters.
EinkSwipeGovernor.GHOSTING_GRID_W = 24
EinkSwipeGovernor.GHOSTING_GRID_H = 32
EinkSwipeGovernor.GHOSTING_DECAY_GAMMA = 0.62
EinkSwipeGovernor.GHOSTING_DRIFT_EPSILON = 0.014
EinkSwipeGovernor.GHOSTING_MASKING_BETA = 9.0
EinkSwipeGovernor.GHOSTING_PEAK_THRESHOLD = 0.34
EinkSwipeGovernor.GHOSTING_GLOBAL_THRESHOLD = 0.14
EinkSwipeGovernor.GHOSTING_HARD_MAX_PAGES = 36
EinkSwipeGovernor.SWIPE_STRIPS_NON_MTK = 8
EinkSwipeGovernor.SWIPE_STRIP_INTERVAL_US = 24000

return EinkSwipeGovernor
