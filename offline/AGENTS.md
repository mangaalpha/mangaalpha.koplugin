# `offline/` Module Map (`mangaalpha.koplugin` `#33` Offline Cache)

- `offline/offline_store.lua`: Private isolated storage (`<DataStorage:getDataDir()>/mangaalpha_offline/<sha256(origin|user_id)>/<book_id>/`), atomic `manifest.json`, `cover.jpg`, `pages/NNNN.img`, `book.epub`, `>= 32 MiB` free disk margin guard (`AT-17`), orphan `.part` sweep (`AT-16`). NEVER scans KOReader local book directories (`UD-05`).
- `offline/offline_downloader.lua`: Single-concurrency streaming downloader strictly via `HttpWorker.LANE_DOWNLOAD` (`AT-01/AT-02`, `64 KiB` chunk sink, `< 2 MiB` RAM delta), page-level resume, `<= 10 Hz` throttled progress (`AT-17`, first+final frames), and `3.2A` batch download presets (`all`, `unread`, `next_5`, `custom`).
- `offline/offline_page_source.lua`: Zero-network `PageDataSource` reading cached pages directly from `<book_dir>/pages/NNNN.img` with optional online fallback for partial downloads.
