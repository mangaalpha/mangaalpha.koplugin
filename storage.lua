-- MangaAlpha KOReader Plugin (AGPL-3.0)
-- Atomic persistence, hidden 3-zone storage root & progress outbox skeleton (Wave K-0 Day-0 anchor).
-- Full implementation lands in Wave K-1.

local Storage = {}

-- Locked by docs/DECISIONS.md (AT-06): bounded disk cover LRU cache ceiling.
Storage.COVER_DISK_CACHE_MAX_BYTES = 33554432

return Storage
