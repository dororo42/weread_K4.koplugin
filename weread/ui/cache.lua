-- Cache settings, directory selection, scanning, and cleanup UI.
local ButtonDialog = require("ui/widget/buttondialog")
local ConfirmBox = require("ui/widget/confirmbox")
local Content = require("weread.lib.content")
local logger = require("weread.lib.logger")
local PathChooser = require("ui/widget/pathchooser")
local Scan = require("weread.lib.scan")
local UIManager = require("ui/uimanager")
local WeRead = require("weread.lib.protocol")

local PluginUtil = require("weread.lib.plugin_util")
local _ = PluginUtil.tr
local T = PluginUtil.T
local log_error = PluginUtil.log_error
local display_error = PluginUtil.display_error
local file_exists = PluginUtil.file_exists

local M = {}

-- Recursively delete a directory tree without using shell commands.
local function rmdir_recursive(path)
    local lfs = require("libs/libkoreader-lfs")
    local ok, iter, dir_obj = pcall(lfs.dir, path)
    if not ok then return false end
    for entry in iter, dir_obj do
        if entry ~= "." and entry ~= ".." then
            local child = path .. "/" .. entry
            local attr = lfs.attributes(child)
            if attr and attr.mode == "directory" then
                rmdir_recursive(child)
            else
                os.remove(child)
            end
        end
    end
    return lfs.rmdir(path)
end

-- Move a directory across filesystems without shell commands.
-- F-11 (2026-10-05 audit): os.rename signals failure by RETURNING (nil, msg),
-- it does not raise — so `pcall`'s first return is true even when the rename
-- failed, and the old `if ok_rename then return true end` reported success
-- unconditionally. The cross-filesystem copy+delete fallback was dead code:
-- a failed move was reported as success while the caller rewrote every
-- cached_file/cache_dir to a path that does not exist (verified by
-- experiment: pcall(os.rename, missing, x) → (true, nil, "No such file or
-- directory")). Check os.rename's own return value instead.
local MOVE_CHUNK_SIZE = 64 * 1024

-- BUG-14 / OPT-03: recursive copy with chunked reads (no whole-EPUB Lua
-- string), full error propagation and no silent success. Sources are kept
-- until every destination file has been verified; only then are they
-- removed. The caller changes the cache index ONLY on true.
local function copy_tree(src, dst, lfs)
    local ok, iter, dir_obj = pcall(lfs.dir, src)
    if not ok or type(iter) ~= "function" then
        return false, "cannot enumerate " .. tostring(src)
    end
    if not PluginUtil.mkdirs(dst) then
        return false, "cannot create " .. tostring(dst)
    end
    local copied = {}
    for entry in iter, dir_obj do
        if entry ~= "." and entry ~= ".." then
            local child_src = src .. "/" .. entry
            local child_dst = dst .. "/" .. entry
            local attr = lfs.attributes(child_src)
            if attr and attr.mode == "directory" then
                local ok_child, err_child = copy_tree(child_src, child_dst, lfs)
                if not ok_child then
                    return false, err_child
                end
                copied[#copied + 1] = child_src
            else
                local fin = io.open(child_src, "rb")
                if not fin then
                    return false, "cannot read " .. tostring(child_src)
                end
                local src_size = lfs.attributes(child_src, "size") or 0
                local fout = io.open(child_dst, "wb")
                if not fout then
                    fin:close()
                    return false, "cannot write " .. tostring(child_dst)
                end
                local written = 0
                while true do
                    local chunk = fin:read(MOVE_CHUNK_SIZE)
                    if not chunk then break end
                    written = written + #chunk
                    if not fout:write(chunk) then
                        fin:close()
                        fout:close()
                        os.remove(child_dst)
                        return false, "write failed for " .. tostring(child_dst)
                    end
                end
                local flush_ok = fout:flush()
                local close_ok = fout:close()
                fin:close()
                local dst_attr = lfs.attributes(child_dst)
                if not flush_ok or not close_ok or not dst_attr
                    or (dst_attr.size or 0) ~= src_size or written ~= src_size then
                    os.remove(child_dst)
                    return false, "size mismatch for " .. tostring(child_dst)
                end
                copied[#copied + 1] = child_src
            end
        end
    end
    return true, nil, copied
end

local function move_dir(src, dst)
    local ok_call, renamed, rename_err = pcall(os.rename, src, dst)
    if ok_call and renamed then return true end
    local lfs = require("libs/libkoreader-lfs")
    local ok_copy, copy_err, copied = copy_tree(src, dst, lfs)
    if not ok_copy then
        -- Keep the original rename diagnostic when the fallback could not
        -- even enumerate the source (F-11 spec asserts "cross-device link").
        if rename_err and copy_err == "cannot enumerate " .. tostring(src) then
            return false, rename_err
        end
        return false, copy_err or rename_err or "rename failed"
    end
    -- Source removal happens only after ALL destinations verified.
    for i = #copied, 1, -1 do
        if not os.remove(copied[i]) then
            return false, "cannot remove source " .. tostring(copied[i])
        end
    end
    if not lfs.rmdir(src) then
        return false, "cannot remove source directory " .. tostring(src)
    end
    return true
end
-- Test-visible exports (F-11 + BUG-14 regression).
M.move_dir = move_dir
M._copy_tree = copy_tree

function M:setMPImageDownload(enabled)
    local cache = self.settings:get("cache")
    cache.download_mp_images = enabled == true
    self.settings:set("cache", cache)
    self.settings:flush()
    logger.info(
        "image download setting changed:",
        "target=mp",
        "enabled=", tostring(cache.download_mp_images)
    )
end

-- Returns true if the directory is usable (creatable and writable), else false + message.
function M:validateDownloadDir(path)
    local lfs = require("libs/libkoreader-lfs")
    if type(path) ~= "string" or path == "" then
        return false, _("Invalid path.")
    end
    if not lfs.attributes(path, "mode") then
        local ok_dir = PluginUtil.mkdirs(path)
        if not ok_dir and not lfs.attributes(path, "mode") then
            return false, _("Directory does not exist and could not be created.")
        end
    end
    local test_file = path .. "/.weread_write_test"
    local f = io.open(test_file, "w")
    if not f then
        return false, _("Directory is not writable.")
    end
    f:close()
    os.remove(test_file)
    return true
end

function M:showDownloadDirPicker(touchmenu_instance)
    local current = self.settings:get_download_dir()
    local path_chooser = PathChooser:new{
        select_directory = true,
        select_file = false,
        path = current,
        onConfirm = function(path)
            local ok, err = self:validateDownloadDir(path)
            if not ok then
                self:showInfo(T(_("Cannot use this directory: %1"), err))
                return
            end
            local old_dir = self.settings:get_download_dir()
            self.settings:set_download_dir(path)
            logger.info("download directory changed:", path)
            if touchmenu_instance then
                touchmenu_instance:updateItems()
            end
            self:offerMoveBooksToNewDir(old_dir, path)
        end,
    }
    UIManager:show(path_chooser)
end

-- After the download directory changes, offer to move already-cached books from
-- their old locations into the new directory. Without this, old files stay behind
-- as orphans (still reachable via the stored paths, but not under the new root).
function M:offerMoveBooksToNewDir(old_dir, new_dir)
    if old_dir == new_dir then
        self:offerScanNewDir(new_dir, T(_("Download directory set to:\n%1"), new_dir))
        return
    end
    local lfs = require("libs/libkoreader-lfs")
    local books = self.settings:get("books", {})
    local movable = {}
    for book_id, book in pairs(books) do
        local src = Content.book_resolved_dir(self.settings, book_id, book)
        local dst = Content.book_cache_dir(self.settings, book_id)
        if src ~= dst then
            local attr = lfs.attributes(src)
            if attr and attr.mode == "directory" then
                table.insert(movable, { book_id = book_id, src = src, dst = dst })
            end
        end
    end
    if #movable == 0 then
        self:offerScanNewDir(new_dir, T(_("Download directory set to:\n%1"), new_dir))
        return
    end
    UIManager:show(ConfirmBox:new{
        text = T(_("Download directory changed. Move %1 cached book(s) to the new location?"), tostring(#movable)),
        ok_text = _("Move"),
        ok_callback = function()
            self:moveBooksToNewDir(movable, new_dir)
        end,
        cancel_text = _("Keep"),
        cancel_callback = function()
            self:offerScanNewDir(new_dir, T(_("Download directory set to:\n%1\nExisting downloads stay in the old location."), new_dir))
        end,
    })
end

function M:moveBooksToNewDir(movable, new_dir)
    self:showBusy(_("Moving cached books..."))
    UIManager:scheduleIn(0.1, function()
        local books = self.settings:get("books", {})
        local moved, skipped, failed = 0, 0, 0
        -- W-1 (2026-10-05 audit): track which records actually changed and
        -- persist them individually (set_book). The old tail call
        -- set("books", books) rewrote EVERY book's 2-3 JSON files — with a
        -- 789-book shelf that was ~2,000 flash writes in one synchronous
        -- UI-loop pass.
        local changed_ids = {}
        for _i, m in ipairs(movable) do
            local ok, reason = self:moveBookDir(m.src, m.dst)
            if ok then
                local book = books[m.book_id]
                if book then
                    book.cache_dir = m.dst
                    book.cached_file = self:remapCachedPath(book.cached_file, m.dst)
                    book.cached_full_book = self:remapCachedPath(
                        book.cached_full_book, m.dst)
                    if type(book.cached_chapters) == "table" then
                        for uid, path in pairs(book.cached_chapters) do
                            book.cached_chapters[uid] = self:remapCachedPath(path, m.dst)
                        end
                    end
                end
                changed_ids[m.book_id] = true
                moved = moved + 1
            elseif reason == "target_exists" then
                skipped = skipped + 1
                logger.warn("skip move, target exists:", m.dst)
            else
                failed = failed + 1
                logger.err("move book cache failed:", m.src, "->", m.dst)
            end
        end
        for book_id in pairs(changed_ids) do
            self.settings:set_book(book_id, books[book_id])
        end
        self.settings:flush()
        self:closeBusy()
        local message
        if skipped == 0 and failed == 0 then
            message = T(_("Moved %1 book(s) to:\n%2"), tostring(moved), new_dir)
        else
            message = T(_("Moved %1 book(s). %2 skipped (target already exists), %3 failed. These stay in the old location."), tostring(moved), tostring(skipped), tostring(failed))
        end
        self:offerScanNewDir(new_dir, message)
    end)
end

-- Move one book directory to dst. Uses `mv`, which (unlike os.rename) handles
-- moves across filesystems, e.g. internal storage to an SD card. Returns
-- true on success, or false plus a reason ("target_exists" / "move_failed").
function M:moveBookDir(src, dst)
    if src == dst then
        return true
    end
    local lfs = require("libs/libkoreader-lfs")
    if lfs.attributes(dst) then
        -- The target already exists. Since the new directory is user-selected, it
        -- may be unrelated user data that only happens to share the sanitized name.
        -- Never delete it; leave the book in its old location instead.
        return false, "target_exists"
    end
    local parent = dst:match("^(.*)/[^/]+$")
    if parent then
        PluginUtil.mkdirs(parent)
    end
    -- os.rename handles same-filesystem moves; move_dir falls back to a
    -- copy+delete when the target is on a different partition.
    return move_dir(src, dst)
end

-- Rewrite a stored absolute file path to sit under the new book directory,
-- keeping the original filename.
function M:remapCachedPath(path, dst)
    if type(path) ~= "string" then
        return path
    end
    local name = path:match("[^/]+$")
    if not name then
        return path
    end
    return dst .. "/" .. name
end

local SHELF_SORT_OPTIONS = {
    { key = "time_desc", label = _("Last read time (newest first)") },
    { key = "time_asc",  label = _("Last read time (oldest first)") },
    { key = "default",   label = _("Default order") },
    { key = "name_asc",  label = _("Title A-Z") },
    { key = "name_desc", label = _("Title Z-A") },
}

local function shelfSortLabel(sort_key)
    for _i, opt in ipairs(SHELF_SORT_OPTIONS) do
        if opt.key == sort_key then
            return opt.label
        end
    end
    return SHELF_SORT_OPTIONS[1].label
end

local SHELF_FILTER_OPTIONS = {
    { dim = "reading",  value = "finished",       label = _("Only show finished books"),       short = _("Finished") },
    { dim = "reading",  value = "unfinished",     label = _("Only show unfinished books"),     short = _("Unfinished") },
    { dim = "download", value = "downloaded",     label = _("Only show downloaded books"),     short = _("Downloaded") },
    { dim = "download", value = "not_downloaded", label = _("Only show not-downloaded books"), short = _("Not downloaded") },
}

function M:shelfFilterSummary()
    local filters = self.shelf_filters
    local parts = {}
    for _i, opt in ipairs(SHELF_FILTER_OPTIONS) do
        if filters[opt.dim] == opt.value then
            table.insert(parts, opt.short)
        end
    end
    if #parts == 0 then
        return _("All")
    end
    return table.concat(parts, " / ")
end

function M:saveShelfFilters()
    local shelf = self.settings:get("shelf")
    shelf.filter_reading = self.shelf_filters.reading
    shelf.filter_download = self.shelf_filters.download
    self.settings:set("shelf", shelf)
    self.settings:flush()
end

function M:bookMatchesFilters(book, saved_books, downloaded_cache)
    local filters = self.shelf_filters or {}
    if filters.reading == "finished" and book.finishReading ~= 1 then return false end
    if filters.reading == "unfinished" and book.finishReading == 1 then return false end
    if filters.download then
        local is_downloaded = self:isBookDownloaded(book, saved_books, downloaded_cache)
        if filters.download == "downloaded" and not is_downloaded then return false end
        if filters.download == "not_downloaded" and is_downloaded then return false end
    end
    return true
end

function M:showShelfSortOptions(on_sorted)
    local dialog
    local current_sort = self.settings:get("shelf").sort_order or "default"
    local buttons = {}
    for _i, opt in ipairs(SHELF_SORT_OPTIONS) do
        table.insert(buttons, {
            {
                text = opt.label,
                checked_func = function()
                    return opt.key == current_sort
                end,
                -- Defer close+refresh so Button's post-tap checkmark repaint runs
                -- against the still-shown dialog (avoids a ghost label on close).
                callback = function()
                    UIManager:nextTick(function()
                        UIManager:close(dialog)
                        local shelf = self.settings:get("shelf")
                        shelf.sort_order = opt.key
                        self.settings:set("shelf", shelf)
                        self.settings:flush()
                        on_sorted()
                    end)
                end,
            },
        })
    end
    dialog = ButtonDialog:new{
        title = _("Sort by"),
        title_align = "center",
        buttons = buttons,
    }
    UIManager:show(dialog)
end

function M:showShelfFilterOptions(on_changed)
    local dialog
    local filters = self.shelf_filters
    local buttons = {
        {
            {
                text = _("All"),
                checked_func = function()
                    return filters.reading == nil and filters.download == nil
                end,
                callback = function()
                    UIManager:nextTick(function()
                        UIManager:close(dialog)
                        filters.reading = nil
                        filters.download = nil
                        self:saveShelfFilters()
                        on_changed()
                    end)
                end,
            },
        },
    }
    for _i, opt in ipairs(SHELF_FILTER_OPTIONS) do
        table.insert(buttons, {
            {
                text = opt.label,
                checked_func = function()
                    return filters[opt.dim] == opt.value
                end,
                callback = function()
                    UIManager:nextTick(function()
                        UIManager:close(dialog)
                        -- Toggle within the dimension: re-tapping clears it, else select.
                        filters[opt.dim] = (filters[opt.dim] == opt.value) and nil or opt.value
                        self:saveShelfFilters()
                        on_changed()
                    end)
                end,
            },
        })
    end
    dialog = ButtonDialog:new{
        title = _("Filter by"),
        title_align = "center",
        buttons = buttons,
    }
    UIManager:show(dialog)
end

function M:bookRecordHasDownload(record)
    if type(record) ~= "table" then return false end
    if file_exists(record.cached_full_book) or file_exists(record.cached_file) then
        return true
    end
    for _uid, path in pairs(record.cached_chapters or {}) do
        if file_exists(path) then return true end
    end
    return false
end

function M:isBookDownloaded(book, saved_books, downloaded_cache)
    local book_id = book.book_id or book.bookId
    if not book_id then
        return false
    end
    if downloaded_cache and downloaded_cache[book_id] ~= nil then
        return downloaded_cache[book_id]
    end
    local record = (saved_books or self.settings:get("books", {}))[book_id]
    local is_downloaded = self:bookRecordHasDownload(record)
    if downloaded_cache then
        downloaded_cache[book_id] = is_downloaded
    end
    return is_downloaded
end

function M:shelfToolbarItems(with_filters, refresh)
    local sort_order = self.settings:get("shelf").sort_order
    local items = {
        {
            text = _("Sort"),
            mandatory = T(_("%1 \u{25BE}"), shelfSortLabel(sort_order)),
            callback = self:safeCallback(_("Sort"), function()
                self:showShelfSortOptions(refresh)
            end),
        },
    }
    if with_filters then
        table.insert(items, {
            text = _("Filter"),
            mandatory = T(_("%1 \u{25BE}"), self:shelfFilterSummary()),
            callback = self:safeCallback(_("Filter"), function()
                self:showShelfFilterOptions(refresh)
            end),
        })
    end
    items[#items].separator = true -- divide the toolbar rows from the book list
    return items
end

-- Recursively sum the size and file count of a directory (book/article cache).
function M:dirStats(path)
    local lfs = require("libs/libkoreader-lfs")
    local size = 0
    local file_count = 0
    local ok, iter, dir_obj = pcall(lfs.dir, path)
    if not ok then
        return size, file_count
    end
    for entry in iter, dir_obj do
        if entry ~= "." and entry ~= ".." then
            local child = path .. "/" .. entry
            local attr = lfs.attributes(child)
            if attr and attr.mode == "file" then
                size = size + (attr.size or 0)
                file_count = file_count + 1
            elseif attr and attr.mode == "directory" then
                local child_size, child_count = M:dirStats(child)
                size = size + child_size
                file_count = file_count + child_count
            end
        end
    end
    return size, file_count
end

function M:showCacheManagement()
    local books = self.settings:get("books", {})
    local items = {}
    local entries = {}
    local seen_dirs = {}
    local total_size = 0
    local mp_total_size = 0

    local function add_cache_entry(book_id, title, book_dir)
        if seen_dirs[book_dir] then
            return
        end
        seen_dirs[book_dir] = true
        local size, file_count = self:dirStats(book_dir)
        if file_count == 0 then
            return
        end
        local is_mp = WeRead.is_mp_book(book_id)
        total_size = total_size + size
        if is_mp then
            mp_total_size = mp_total_size + size
        end
        table.insert(entries, {
            book_id = book_id,
            title = title or book_id,
            size = size,
            file_count = file_count,
            is_mp = is_mp,
        })
    end

    -- Only list plugin-owned entries tracked in the books table. Scanning the
    -- filesystem would list unrelated subfolders when cache_dir is a user-selected
    -- library directory, and deleting one would rm -rf a non-WeRead folder.
    for book_id, book in pairs(books) do
        add_cache_entry(book_id, book.title, Content.book_resolved_dir(self.settings, book_id, book))
    end

    table.sort(entries, function(a, b)
        if a.is_mp ~= b.is_mp then
            return a.is_mp
        end
        return tostring(a.title):lower() < tostring(b.title):lower()
    end)

    local total_str = total_size < 1024 * 1024
        and string.format("%.0f KB", total_size / 1024)
        or string.format("%.1f MB", total_size / 1024 / 1024)
    local mp_total_str = mp_total_size < 1024 * 1024
        and string.format("%.0f KB", mp_total_size / 1024)
        or string.format("%.1f MB", mp_total_size / 1024 / 1024)
    table.insert(items, {
        text = T(_("[Cleanup] Clear all public account cache (%1)"), mp_total_str),
        callback = self:safeCallback(_("Clear all public account cache"), function()
            UIManager:show(ConfirmBox:new{
                text = _("Clear all public account cache? Downloaded articles and cached article lists will be deleted."),
                ok_text = _("Clear"),
                ok_callback = function()
                    self:clearAllMPCache()
                    self:refreshCacheManagement(_("Public account cache cleared"))
                end,
            })
        end),
    })
    table.insert(items, {
        text = T(_("[Cleanup] Clear all cache (%1)"), total_str),
        separator = true,
        callback = self:safeCallback(_("Clear all cache"), function()
            UIManager:show(ConfirmBox:new{
                text = _("Clear all cache? Downloaded books and articles will be deleted."),
                ok_text = _("Clear"),
                ok_callback = function()
                    self:clearAllCache()
                    self:refreshCacheManagement(_("Cache cleared"))
                end,
            })
        end),
    })

    for entry_index, entry in ipairs(entries) do
        local size_str = entry.size < 1024 * 1024
            and string.format("%.0f KB", entry.size / 1024)
            or string.format("%.1f MB", entry.size / 1024 / 1024)
        table.insert(items, {
            text = entry.title,
            post_text = T(_("%1 files, %2"), tostring(entry.file_count), size_str),
            mandatory = entry.is_mp and _("Public Account") or "",
            callback = self:safeCallback(entry.title, function()
                self:confirmClearBookCache(entry.book_id, entry.title)
            end),
        })
    end

    -- M-6 fix: close any existing cache menu before creating a new one.
    -- Without this, repeated entry into cache management leaves the old
    -- menu widget on the UIManager stack as an unreachable orphan that
    -- wastes K4 memory and can intercept key events.
    if self.cache_menu then
        UIManager:close(self.cache_menu)
        self.cache_menu = nil
    end
    self.cache_menu = self:showList(_("Cache management"), items, _("No cached items"))
end

function M:refreshCacheManagement(message)
    if self.cache_menu then
        UIManager:close(self.cache_menu)
        self.cache_menu = nil
    end
    self:showCacheManagement()
    if message then
        self:showTransientInfo(message)
    end
end

-- Register manually copied content under a download root into the books table.
-- Only directories whose name matches a shelf book id in `allowed` are imported
-- (see weread/lib/scan.lua), so unrelated folders in a user-selected download dir can
-- never be registered and later removed by cache cleanup.
function M:scanLocalCache(root, allowed, dry_run)
    local lfs = require("libs/libkoreader-lfs")
    local books = self.settings:get("books", {})
    local added, updated, changed_ids = Scan.scan_root({
        root = root,
        fs = lfs,
        books = books,
        allowed = allowed,
        is_mp = WeRead.is_mp_book,
        dry_run = dry_run,
        now = os.time(),
    })
    if not dry_run then
        -- W-1 (2026-10-05 audit): persist only the records the scan changed
        -- (single-record writes) instead of rewriting every book's JSONs.
        for book_id in pairs(changed_ids or {}) do
            self.settings:set_book(book_id, books[book_id])
        end
        self.settings:flush()
    end
    return added, updated
end

-- Build the set of importable directory names from the user's WeRead shelf.
-- Must be called from an online context; raises on API failure.
function M:fetchShelfAllowedMap()
    local result = self.client:get_shelf()
    local allowed = {}
    local books = type(result) == "table"
        and type(result.books) == "table"
        and result.books
        or {}
    for _i, book in ipairs(books) do
        if book.bookId then
            allowed[Content.book_dir_name(book.bookId)] = {
                book_id = book.bookId,
                title = book.title,
                author = book.author,
            }
        end
    end
    return allowed
end

function M:confirmScanLocalCache()
    if not self.settings:is_api_configured() then
        self:showInfo(_("Scanning requires the official API key to match folders against your WeRead shelf."))
        return
    end
    self:runOnlineTask(_("Scan and match local books"), function()
        self:showBusy(_("Scanning local cache..."))
        local ok, allowed = pcall(function()
            return self:fetchShelfAllowedMap()
        end)
        if not ok then
            self:closeBusy()
            logger.err("scan shelf fetch failed:", log_error(allowed))
            self:showInfo(T(_("%1 failed:\n%2"), _("Scan and match local books"), display_error(allowed)))
            return
        end
        local added, updated = self:scanLocalCache(self.settings.cache_dir, allowed)
        self:closeBusy()
        self:refreshCacheManagement(T(_("Scan complete. %1 added, %2 updated."),
            tostring(added), tostring(updated)))
    end)
end

-- After the download directory changes, offer to register untracked items
-- already sitting in the new directory (e.g. manually copied in), as well as
-- known books whose stored paths became stale and need rebinding to the files
-- found here. base_message is shown when there is nothing to import or the user
-- skips. Importing requires matching against the shelf, so without an API key
-- or network the scan is silently skipped; it can be run later from Cache
-- management.
function M:offerScanNewDir(new_dir, base_message)
    if not self.settings:is_api_configured() or not self:isNetworkOnline() then
        self:showInfo(base_message)
        return
    end
    self:runOnlineTask(_("Scan and match local books"), function()
        local ok, allowed = pcall(function()
            return self:fetchShelfAllowedMap()
        end)
        if not ok then
            logger.warn("skip scan, shelf fetch failed:", log_error(allowed))
            self:showInfo(base_message)
            return
        end
        local pending_added, pending_updated = self:scanLocalCache(new_dir, allowed, true)
        if pending_added + pending_updated == 0 then
            self:showInfo(base_message)
            return
        end
        UIManager:show(ConfirmBox:new{
            text = T(_("Found %1 new and %2 outdated item(s) in the new directory. Import them?"),
                tostring(pending_added), tostring(pending_updated)),
            ok_text = _("Import"),
            ok_callback = function()
                local added, updated = self:scanLocalCache(new_dir, allowed)
                self:showInfo(T(_("Imported %1 new and %2 updated item(s)."), tostring(added), tostring(updated)))
            end,
            cancel_text = _("Skip"),
            cancel_callback = function()
                self:showInfo(base_message)
            end,
        })
    end)
end

function M:confirmClearBookCache(book_id, title, on_cleared)
    UIManager:show(ConfirmBox:new{
        text = T(_("Clear cache for \"%1\"?"), title),
        ok_text = _("Clear"),
        ok_callback = function()
            self:clearBookCache(book_id)
            if on_cleared then
                on_cleared()
                self:showTransientInfo(_("Cache cleared"))
            else
                self:refreshCacheManagement(_("Cache cleared"))
            end
        end,
    })
end

-- Refuse to delete anything that does not sit under the configured cache
-- root (defense in depth: book_resolved_dir always falls back to a
-- sanitized path under cache_dir, but a corrupted setting must never be
-- able to turn `rm -rf` into a filesystem-destroying command).
-- P0 (2026-09-29 audit Y-1): the path is lexically normalized FIRST and the
-- NORMALIZED path is returned for deletion. The previous version validated
-- the collapsed shape while the callers deleted the raw string — a
-- corrupted book.cache_dir like "<root>/../evil" or "<root>/.." passed the
-- check but the OS resolved ".." at deletion time (verified exploitable).
-- Returns the normalized path to delete, or nil when the path must not be
-- touched; callers must delete the RETURNED path, never the raw input.
function M:isSafeCachePath(path)
    if type(path) ~= "string" or path == "" or path:match("^/+$") then
        return nil
    end
    local root = self.settings and self.settings.cache_dir
    local root_normalized = PluginUtil.lexical_normalize(root)
    local normalized = PluginUtil.lexical_normalize(path)
    if not root_normalized or not normalized then
        return nil -- ".." climbed above the filesystem root, or bad root
    end
    if normalized == root_normalized then
        return nil -- never delete the cache root itself
    end
    if normalized:sub(1, #root_normalized + 1) ~= root_normalized .. "/" then
        return nil
    end
    return normalized
end

-- 2026-12-16: a book can hold BOTH a full-book EPUB and safe-mode chapter
-- EPUBs. rmdir_recursive(book_dir) misses chapter files whose recorded paths
-- were remapped outside that directory. Delete every explicitly recorded cache
-- file first, still gated by isSafeCachePath, then remove the book directory.
local function remove_recorded_cache_files(self, record)
    if type(record) ~= "table" then return end
    local seen, candidates = {}, {}
    for _, key in ipairs({ "cached_full_book", "cached_file" }) do
        local path = record[key]
        if type(path) == "string" and path ~= "" and not seen[path] then
            seen[path] = true
            candidates[#candidates + 1] = path
        end
    end
    for _uid, path in pairs(record.cached_chapters or {}) do
        if type(path) == "string" and path ~= "" and not seen[path] then
            seen[path] = true
            candidates[#candidates + 1] = path
        end
    end
    for _i, path in ipairs(candidates) do
        local target = self:isSafeCachePath(path)
        if target then
            pcall(os.remove, target)
        else
            logger.warn("refusing to delete unsafe cached file path:",
                tostring(path))
        end
    end
end

function M:clearBookCache(book_id)
    local books = self.settings:get("books", {})
    remove_recorded_cache_files(self, books[book_id])
    local cache_dir = Content.book_resolved_dir(self.settings, book_id, books[book_id])
    local target = self:isSafeCachePath(cache_dir)
    if target then
        rmdir_recursive(target)
    else
        logger.warn("refusing to delete unsafe cache path:",
            tostring(cache_dir))
    end
    if books[book_id] then
        -- S-20 (2026-09-05): index-level removal instead of set("books")
        -- (which rewrote every book's JSONs just to drop one entry).
        books[book_id] = nil
        self.settings:remove_book(book_id)
        self.settings:flush()
    end
    self:refreshShelfCacheIndicators()
end

function M:clearAllMPCache()
    -- Delete each MP book's real directory (which may sit under an old download
    -- root) rather than scanning only the current cache_dir, and only touch
    -- plugin-owned entries tracked in the books table.
    local books = self.settings:get("books", {})
    local removed = false
    for book_id, book in pairs(books) do
        if WeRead.is_mp_book(book_id) then
            remove_recorded_cache_files(self, book)
            local candidate = Content.book_resolved_dir(self.settings, book_id, book)
            local target = self:isSafeCachePath(candidate)
            if target then
                rmdir_recursive(target)
            else
                logger.warn("refusing to delete unsafe cache path:",
                    tostring(candidate))
            end
            -- S-20 (2026-09-05): index-level removal per entry.
            books[book_id] = nil
            self.settings:remove_book(book_id)
            removed = true
        end
    end
    if removed then
        self.settings:flush()
    end
    self:refreshShelfCacheIndicators()
end

function M:clearAllCache()
    local books = self.settings:get("books", {})
    for book_id, book in pairs(books) do
        remove_recorded_cache_files(self, book)
        local candidate = Content.book_resolved_dir(self.settings, book_id, book)
        local target = self:isSafeCachePath(candidate)
        if target then
            rmdir_recursive(target)
        else
            logger.warn("refusing to delete unsafe cache path:",
                tostring(candidate))
        end
    end
    self.settings:set("books", {})
    self.settings:flush()
    self:refreshShelfCacheIndicators()
end

-- Resolve the first available cached file for a book: full-book EPUB, then a
-- single-chapter file, then the first mapped chapter.
function M:resolveCachedPath(book)
    if type(book) ~= "table" then
        return nil
    end
    for _i, key in ipairs({ "cached_full_book", "cached_file" }) do
        local path = book[key]
        if type(path) == "string" and path ~= "" and file_exists(path) then
            return path
        end
    end
    for _uid, path in pairs(book.cached_chapters or {}) do
        if type(path) == "string" and file_exists(path) then
            return path
        end
    end
    return nil
end

-- "WeRead cached": list locally cached books and public-account articles as an
-- offline view of what is on the device (based on the local books table — no
-- login or network needed, unlike the bookshelf). Each entry shows its size
-- and opens the cached content on select; a shortcut to the full cache
-- management page is offered at the top.
function M:showCachedBooks()
    local books = self.settings:get("books", {})
    local entries = {}
    local total_size = 0
    for book_id, book in pairs(books) do
        if self:bookRecordHasDownload(book) then
            local book_dir = Content.book_resolved_dir(self.settings, book_id, book)
            local size = self:dirStats(book_dir)
            total_size = total_size + size
            table.insert(entries, {
                book_id = book_id,
                title = book.title or book_id,
                size = size,
                is_mp = WeRead.is_mp_book(book_id),
                path = self:resolveCachedPath(book),
            })
        end
    end

    table.sort(entries, function(a, b)
        if a.is_mp ~= b.is_mp then
            return a.is_mp
        end
        return tostring(a.title):lower() < tostring(b.title):lower()
    end)

    local total_str = total_size < 1024 * 1024
        and string.format("%.0f KB", total_size / 1024)
        or string.format("%.1f MB", total_size / 1024 / 1024)

    local items = {
        {
            text = _("Cache management"),
            mandatory = "→",
            callback = self:safeCallback(_("Cache management"), function()
                self:showCacheManagement()
            end),
            separator = true,
        },
    }
    for _i, entry in ipairs(entries) do
        local size_str = entry.size < 1024 * 1024
            and string.format("%.0f KB", entry.size / 1024)
            or string.format("%.1f MB", entry.size / 1024 / 1024)
        table.insert(items, {
            text = entry.title,
            post_text = size_str,
            mandatory = entry.is_mp and _("Public Account") or "",
            callback = self:safeCallback(entry.title, function()
                if entry.path then
                    self:openFile(entry.path)
                else
                    self:showTransientInfo(_("No cached file."), 1)
                end
            end),
        })
    end

    self:showList(_("WeRead cached"), items,
        _("No cached WeRead content"),
        { subtitle = T(_("Total cache: %1"), total_str) })
end

return M
