-- MangaAlpha KOReader Plugin (AGPL-3.0)
-- Subprocess HTTP worker pool with 3-tier priority lanes & streaming disk sink skeleton (Wave K-0 Day-0 anchor).
-- Full implementation lands in Wave K-1.

local HttpWorker = {}

-- Locked by docs/DECISIONS.md (AT-01, AT-02): concurrency, download lane cap, pipe drain budget & streaming chunk.
HttpWorker.MAX_WORKERS_LOW_RAM = 2
HttpWorker.MAX_WORKERS_HIGH_RAM = 3
HttpWorker.MAX_DOWNLOAD_WORKERS = 1
HttpWorker.PIPE_POLL_BUDGET_SEC = 0.002
HttpWorker.STREAM_SINK_CHUNK_BYTES = 65536

return HttpWorker
