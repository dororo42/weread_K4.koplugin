-- KOReader event lifecycle and reader-state orchestration.
local Content = require("weread.lib.content")
local ForegroundBarrier = require("weread.lib.foreground_barrier")
local logger = require("weread.lib.logger").scoped("Prefetch")
local UIManager = require("ui/uimanager")
local Event = require("ui/event")
local PluginUtil = require("weread.lib.plugin_util")
local GlobalState = require("weread.lib.global_state")
-- v9.1 (K4weread): last-read WeRead book tracking (weread-only autostart).
local LastRead = require("weread.lib.last_read")
local WeRead = require("weread.lib.protocol")
local _ = PluginUtil.tr
local T = PluginUtil.T
local display_error = PluginUtil.display_error
local file_exists = PluginUtil.file_exists
local log_error = PluginUtil.log_error

local M = {}

-- Wrap a KOReader event handler so a Lua error can never propagate into
-- KOReader's core event loop. KOReader's event propagation
-- (WidgetContainer:propagateEvent) is NOT pcall-protected: an exception
-- inside onCloseDocument aborts the teardown (document stays open, reader
-- stays on screen). Guarding every on* entry point keeps the plugin
-- failure-isolated: log the traceback and return nil so the chain runs.
local function guarded(label, fn)
    return function(self, ...)
        local args = { ... }
        local ok, err = xpcall(function()
            return fn(self, unpack(args))
        end, debug.traceback)
        if not ok then
            logger.err("event handler failed:", label, log_error(err))
            return nil
        end
    end
end

M.onShowWeRead = guarded("onShowWeRead", function(self)
    self:showAccountStatus()
end)

-- B8 (upstream 9caeb0f borrow): Dispatcher action for the report status —
-- bindable to keys/profiles, which matters on a non-touch device. Only the
-- status action is new; weread_sync_progress already exists in the fork with
-- the same event name (re-registering would collide).
M.onShowWeReadReportStatus = guarded("onShowWeReadReportStatus", function(self)
    self:showReportStatus()
end)

function M:onWeReadSyncProgress()
    local book_id = self:detectWeReadBook()
    if not book_id or WeRead.is_mp_book(book_id) then
        self:showTransientInfo(
            _("This action requires an open WeRead book."), 1)
        return false
    end
    if not self:requireLogin(true, false) then
        return false
    end
    self.progress_sync:sync_now()
    return true
end

function M:handleEndOfBook(status_self)
    local action = G_reader_settings and G_reader_settings:readSetting("end_document_action") or "pop-up"
    local book_id = self:detectWeReadBook()
    if not book_id then
        return self._orig_onEndOfBook(status_self)
    end

    local books = self.settings:get("books", {})
    local book = books[book_id]
    self:ensureChaptersLoaded(book)
    local file = self.ui.document and self.ui.document.file
    local current_idx, _, is_full_book = self:getChapterInfoFromFile(book, file)
    local next_ch = (not is_full_book) and current_idx and book.chapters[current_idx + 1]

    if action == "next_file" then
        if next_ch then
            self:openChapter(book, next_ch)
        else
            self:showInfo(_("You have reached the last chapter."))
        end
        return true
    end

    -- For every other end-of-document action, prefer our WeRead navigation
    -- dialog. This intentionally overrides the global end_document_action
    -- (pop-up, book_status, …) for WeRead books; fall back to the native
    -- handler only when the dialog cannot be built.
    if self:showEndOfBookDialog(book_id) then
        return true
    end

    return self._orig_onEndOfBook(status_self)
end

function M:onReaderReady()
    -- B4: open-speed instrumentation (entry / after progress sync / end).
    local perf_started = PluginUtil.reader_open_perf("reader_ready:start", nil)
    self._reader_session_gen = (self._reader_session_gen or 0) + 1

    -- v9.1 (K4weread): remember the last opened WeRead book so the
    -- weread-only launch mode can reopen it directly (main.lua). Only books
    -- detectWeReadBook recognizes count; non-WeRead documents never touch
    -- the record. Best-effort: record() is pcall-guarded inside.
    if self.ui.document and self.ui.document.file
        and self:detectWeReadBook() then
        LastRead.record(self.settings, self.ui.document.file)
    end

    -- v5.0: apply a pending whole-book chapter jump now that the document has
    -- finished loading. jumpToChapter/openChapter record the chapter's
    -- catalog index + title. Locating works through the document TOC
    -- (generated at download time from the same chapter list, so TOC entries
    -- map 1:1 in order to catalog chapters): GotoXPointer / GotoPage, with a
    -- title match and a percent approximation as fallbacks. KOReader's
    -- onGotoLink cannot be used for this: its crengine branch is
    -- xpointer-only and a nil xpointer jumps to page 1 (wrong position).
    -- v5.0 fix (no-jump): KOReader restores the last reading position AFTER
    -- ReaderReady, so a jump issued synchronously here gets overwritten.
    -- Defer the jump ~1s (past restore) and log every branch so crash.log
    -- can pinpoint a failure on device.
    -- 原#2 收口 (2026-09-05): the jump intent lives in the shared
    -- global_state slot instead of its own rawget(_G, ...) key.
    local pending_shared = GlobalState.get("pending_chapter_goto")
    local pending_goto = pending_shared and pending_shared.data or nil
    if pending_shared then pending_shared.data = nil end
    if pending_goto and self.ui and self.ui.document then
        local goto_generation = self._reader_session_gen
        logger.info("chapter jump scheduled:",
            "index=", tostring(pending_goto.index),
            "title=", tostring(pending_goto.title),
            "total=", tostring(pending_goto.total))
        self.scheduler:scheduleIn(1.0, function()
            if goto_generation ~= self._reader_session_gen then
                logger.warn("chapter jump cancelled: session changed")
                return
            end
            if not (self.ui and self.ui.document) then
                logger.warn("chapter jump cancelled: no document")
                return
            end
            -- v5.0 fix: the pending jump is consumed by whatever book opens
            -- next; verify it still belongs to the current document.
            local jumped_book_id = tostring(self:detectWeReadBook() or "")
            if pending_goto.book_id and pending_goto.book_id ~= ""
                and jumped_book_id ~= pending_goto.book_id then
                logger.warn("chapter jump cancelled: book mismatch",
                    "pending=", pending_goto.book_id,
                    "current=", jumped_book_id)
                return
            end
            local ok, goto_err = pcall(function()
            local toc = self.ui.toc and self.ui.toc.toc
            if (type(toc) ~= "table" or #toc == 0) and self.ui.toc then
                pcall(function() self.ui.toc:fillToc() end)
                toc = self.ui.toc.toc
            end
            if type(toc) ~= "table" or #toc == 0 then
                logger.warn("chapter jump: TOC unavailable")
                return
            end
            logger.info("chapter jump: TOC loaded, entries=", tostring(#toc))
            -- Direct index hit, guarded by a TOC/catalog count check.
            local entry = toc[pending_goto.index]
            if entry and pending_goto.total and #toc ~= pending_goto.total then
                entry = nil
            end
            -- Fallback: normalized title match.
            if not entry and pending_goto.title then
                local function norm(s)
                    return tostring(s or ""):gsub("%s+", "")
                end
                for _, e in ipairs(toc) do
                    if norm(e.title) == norm(pending_goto.title) then
                        entry = e
                        break
                    end
                end
            end
            if entry then
                logger.info("chapter jump: entry resolved via",
                    pending_goto.total and #toc == pending_goto.total
                        and "index" or "title",
                    "xpointer=", tostring(entry.xpointer ~= nil),
                    "page=", tostring(entry.page))
                if entry.xpointer then
                    self.ui:handleEvent(Event:new("GotoXPointer", entry.xpointer))
                    return
                elseif entry.page then
                    self.ui:handleEvent(Event:new("GotoPage", entry.page))
                    return
                end
            end
            -- Last resort: approximate percent from the chapter index.
            if pending_goto.index and pending_goto.total and self.ui.rolling
                and self.ui.rolling.onGotoPercent then
                local percent = math.floor(
                    (pending_goto.index - 1) / pending_goto.total * 100 + 0.5)
                logger.info("chapter jump fallback: percent=", tostring(percent))
                self.ui.rolling:onGotoPercent(percent)
                return
            end
            logger.warn("chapter jump: no target resolved",
                "index=", tostring(pending_goto.index),
                "title=", tostring(pending_goto.title))
        end)
        if not ok then
            logger.err("pending chapter goto failed:", log_error(goto_err))
        end
        end)
    end

    local weread_book_id = self:detectWeReadBook()
    self._current_weread_book_id = weread_book_id
    if weread_book_id then
        if not self._orig_onEndOfBook and self.ui.status and type(self.ui.status.onEndOfBook) == "function" then
            self._orig_onEndOfBook = self.ui.status.onEndOfBook
            self.ui.status.onEndOfBook = function(status_self)
                return self:handleEndOfBook(status_self)
            end
        end
    else
        if self._orig_onEndOfBook and self.ui.status then
            self.ui.status.onEndOfBook = self._orig_onEndOfBook
            self._orig_onEndOfBook = nil
        end
    end

    self.progress_sync:on_reader_ready()
    PluginUtil.reader_open_perf("reader_ready:progress_sync_done", perf_started)
    local prefetch_session_gen = self._reader_session_gen
    UIManager:scheduleIn(0.2, function()
        if prefetch_session_gen ~= self._reader_session_gen then return end
        self:maybePrefetchNextChapter(weread_book_id)
    end)
    local reason = select(3, self.read_report:on_reader_ready())
    PluginUtil.reader_open_perf("reader_ready:done", perf_started)
    local rr = self.settings:get("read_report")
    if rr.enabled and rr.mode == "auto" and reason == "document_not_weread" then
        self:showTransientInfo(_("Current book is not from WeRead, reading time not reported"), 1)
    end
end

M.onPageUpdate = guarded("onPageUpdate", function(self)
    -- P0-2 (2026-08-26 翻页卡滞修复): stamp every page turn so read_report
    -- can postpone its 30s report tick while the user is turning pages
    -- (inline HTTP + disk writes on the UI loop are what read as stutter).
    self._last_page_update_at = os.time()
    -- v4.5 (barrier): page turns also raise the foreground barrier so ALL
    -- background tasks (download steps, prefetch, ...) defer for a short
    -- window, not just the report tick.
    ForegroundBarrier.set("page_turn")
    self.progress_sync:on_page_update()
end)

M.onCloseDocument = guarded("onCloseDocument", function(self)
    -- Capture the immutable local position while the document is still alive.
    -- The network upload is scheduled; stopping ReadReport below also frees any
    -- in-flight report slot before that scheduled upload begins.
    self.progress_sync:on_close_document()
    self._reader_session_gen = (self._reader_session_gen or 0) + 1
    self.downloader:cancelPrefetch("document_closed")
    self._current_weread_book_id = nil

    if self._orig_onEndOfBook and self.ui.status then
        self.ui.status.onEndOfBook = self._orig_onEndOfBook
        self._orig_onEndOfBook = nil
    end

    self.read_report:on_close_document()
end)

function M:showPrefetchNotice(text, timeout)
    if self.settings:get("cache").show_prefetch_notifications == false then
        return
    end
    self:showTransientInfo(text, timeout or 1)
end

function M:maybePrefetchNextChapter(book_id)
    local cache = self.settings:get("cache")
    if cache.auto_prefetch_next_chapter ~= true
        or (self.settings:get("safe_mode") or {}).enabled == true
        or not book_id then
        self.downloader:cancelPrefetch("prefetch_not_applicable")
        return false
    end

    local books = self.settings:get("books", {})
    local book = books[tostring(book_id)] or books[book_id]
    local chapters = self:ensureChaptersLoaded(book)
    local file = self.ui.document and self.ui.document.file
    if not book or not chapters or not file then
        self.downloader:cancelPrefetch("prefetch_context_missing")
        return false
    end
    local chapter_info = { self:getChapterInfoFromFile(book, file) }
    local current_index, is_full_book = chapter_info[1], chapter_info[3]
    local next_chapter = not is_full_book and current_index
        and chapters[current_index + 1] or nil
    if not next_chapter then
        self.downloader:cancelPrefetch("no_next_chapter")
        return false
    end

    local next_uid = tostring(next_chapter.chapterUid or next_chapter.chapterId or "")
    local cached = book.cached_chapters and book.cached_chapters[next_uid]
    if file_exists(cached) then
        if not self.downloader:isPrefetching(book, next_chapter) then
            self.downloader:cancelPrefetch("next_chapter_cached")
        end
        return true
    end
    if self.downloader:isPrefetching(book, next_chapter) then
        return true
    end

    local title = next_chapter.title or T(_("Chapter %1"), next_uid)
    return self.downloader:start(book, { next_chapter }, "chapter", {
        single_chapter = true,
        prefetch = true,
        start_delay = cache.show_prefetch_notifications == false and 0.1 or 0.7,
        silent_completion = true,
        offer_read = false,
        on_start = function()
            logger.info("started:",
                "book_id=", tostring(book_id),
                "chapter_uid=", next_uid,
                "title=", title)
            self:showPrefetchNotice(
                T(_("Prefetching next chapter: %1"), title), 0.5)
        end,
        on_complete = function(ok, value)
            if ok then
                logger.info("succeeded:",
                    "book_id=", tostring(book_id),
                    "chapter_uid=", next_uid,
                    "title=", title)
                self:showPrefetchNotice(T(_("Next chapter prefetched: %1"), title))
                return
            end
            local retry_requested = self.downloader:isPromotedPrefetch(
                book, next_chapter)
            if value == "cancelled" or value == "document_closed"
                or value == "replaced" or value == "manual_download"
                or value == "setting_disabled" or value == "prefetch_not_applicable"
                or value == "prefetch_context_missing" or value == "no_next_chapter"
                or value == "next_chapter_cached"
                -- B13 (2026-09-16): suppressed during the consecutive-failure
                -- cooldown is a deliberate skip, not a failure to surface.
                or value == "prefetch_cooling_down" then
                logger.info("ended without completion:",
                    "book_id=", tostring(book_id),
                    "chapter_uid=", next_uid,
                    "title=", title,
                    "reason=", tostring(value))
                return
            end
            local reason = value == "offline" and _("Network is not connected")
                or display_error(value)
            logger.warn("failed:",
                "book_id=", tostring(book_id),
                "chapter_uid=", next_uid,
                "title=", title,
                "reason=", log_error(value))
            self:showPrefetchNotice(T(_("Next chapter prefetch failed: %1"), reason))
            if retry_requested then
                local source_file = file
                local retry_cache = self.settings:get("cache")
                local retry_delay = retry_cache.show_prefetch_notifications == false
                    and 0.1 or 1.1
                UIManager:scheduleIn(retry_delay, function()
                    if self.ui.document and self.ui.document.file == source_file then
                        self:downloadChapterAndRead(book, next_chapter)
                    end
                end)
            end
        end,
    })
end

function M:maybeStartReadReport()
    return self.read_report:maybe_start("menu")
end

function M:stopReadReport(reason)
    self.read_report:stop(reason or "explicit_stop")
end

M.onSuspend = guarded("onSuspend", function(self)
    self.progress_sync:on_suspend()
    self.read_report:on_suspend()
end)

M.onResume = guarded("onResume", function(self)
    self.progress_sync:on_resume()
    self.read_report:on_resume()
end)

function M:detectWeReadBook()
    if not self.ui.document then
        return nil
    end
    local file = self.ui.document.file
    if not file then
        return nil
    end
    local books = self.settings:get("books", {})
    for book_id, book in pairs(books) do
        if type(book) == "table" then
            local dir = Content.book_resolved_dir(
                self.settings, book_id, book):gsub("/+$", "") .. "/"
            if file == book.cached_file or file:sub(1, #dir) == dir then
                return book_id
            end
        end
    end

    -- Require a path boundary after the cache directory.
    local prefix = self.settings.cache_dir:gsub("/+$", "") .. "/"
    if file:sub(1, #prefix) == prefix then
        local rest = file:sub(#prefix + 1)
        return rest:match("^([^/]+)")
    end
    return nil
end

function M:ensureChaptersLoaded(book)
    if not book then return nil end
    if not (type(book.chapters) == "table" and #book.chapters > 0) then
        local cached = Content.load_catalog_cache(self.client, self.settings, book)
        if type(cached) ~= "table" or #cached == 0 then
            -- v4.5 fix: same fallback chain as loadChapters (SQLite mirror),
            -- so progress sync survives a missing file catalog cache
            -- (e.g. after cache cleanup) as long as the SQLite copy exists.
            if self.library_db then
                local db_ok, db_chapters = pcall(function()
                    return self.library_db:getChapters(
                        book.book_id or book.bookId)
                end)
                if db_ok and type(db_chapters) == "table"
                    and #db_chapters > 0 then
                    book.chapters = db_chapters
                end
            end
        end
    end
    return book.chapters
end

-- cached_file historically pointed at either a full-book EPUB or the most
-- recently downloaded single chapter. Treat it as a legacy full-book path only
-- when it does not map to exactly one chapter; new downloads use the explicit
-- cached_full_book field.
function M:getFullBookCachePath(book)
    if type(book) ~= "table" then return nil end
    if type(book.cached_full_book) == "string"
        and book.cached_full_book ~= "" and file_exists(book.cached_full_book) then
        return book.cached_full_book
    end
    local legacy = book.cached_file
    if type(legacy) ~= "string" or legacy == "" then return nil end
    local mapped_count = 0
    for _uid, path in pairs(book.cached_chapters or {}) do
        if path == legacy then mapped_count = mapped_count + 1 end
    end
    if mapped_count == 1 then return nil end
    return legacy
end

-- Retrieves chapter information for the given file path.
--
-- Parameters:
--   book: The book object from settings containing chapters and cached_chapters.
--   file_path: The absolute path of the currently open document.
--
-- Returns:
--   current_idx (number or nil): The index of the current chapter within book.chapters, if it's a single chapter file.
--   current_ch (table or nil): The chapter object of the current chapter, if it's a single chapter file.
--   is_full_book (boolean): True if the file maps to multiple chapters (e.g. a combined EPUB), false otherwise.
function M:getChapterInfoFromFile(book, file_path)
    if not book or not file_path or not book.chapters then
        return nil, nil, false
    end

    local mapped_count = 0
    local current_uid = nil
    for uid, path in pairs(book.cached_chapters or {}) do
        if path == file_path then
            mapped_count = mapped_count + 1
            current_uid = uid
        end
    end

    local full_book_path = self:getFullBookCachePath(book)
    if full_book_path == file_path then
        return nil, nil, true
    end

    local is_full_book = (mapped_count > 1)

    if mapped_count == 1 and current_uid then
        for i, ch in ipairs(book.chapters) do
            if tostring(ch.chapterUid) == tostring(current_uid) then
                return i, ch, is_full_book
            end
        end
    end

    return nil, nil, is_full_book
end

-- R-1 (2026-09-19, review): guard with the same failure-isolation wrapper as
-- every other on* entry. OnFlushSettings fires at reader exit/periodic flush
-- time — exactly when a settings flush is most likely to fail (disk full,
-- power loss) — and since B11 the flush raises after a failed write to keep
-- the failure observable. Unguarded, that error would propagate into
-- KOReader's event chain and could abort the teardown.
M.onFlushSettings = guarded("onFlushSettings", function(self)
    if self.settings then
        self.settings:flush()
    end
end)

return M
