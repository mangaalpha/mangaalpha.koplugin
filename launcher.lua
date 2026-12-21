-- MangaAlpha KOReader Plugin (AGPL-3.0)
-- Cross-platform direct-launch trigger (Kobo NickelMenu / Kindle KUAL) skeleton (Wave K-0 Day-0 anchor).
-- Full implementation lands in Wave K-1.

local Launcher = {}

-- Locked by docs/DECISIONS.md (AT-08): one-shot autolaunch freshness ceiling.
Launcher.AUTOLAUNCH_MAX_AGE_SEC = 120

return Launcher
