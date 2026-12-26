local DataStorage = require("datastorage")
local BookStore = require("weread.lib.book_store")
local Cookie = require("weread.lib.cookie")
local LuaSettings = require("luasettings")
local lfs = require("libs/libkoreader-lfs")

local logger_ok, logger = pcall(require, "weread.lib.logger")
local CredentialStore = require("weread.lib.credential_store")

local Settings = {}
Settings.__index = Settings
Settings.AUTH_SCHEMA_VERSION = 1

-- N-3 (2026-10-20 audit): these keys live in the dedicated 0600 credential
-- file (weread.credentials.lua), NOT in weread.lua. Keep in sync with
-- CredentialStore's sanitize(). device_fingerprint deliberately stays here:
-- it is a per-device identifier, not an account secret, and must survive
-- logout.
local CREDENTIAL_KEYS = {
    api_key = true,
    cookies = true,
    wr_ticket = true,
    wr_wrpa = true,
    account = true,
}

local defaults = {
    auth_schema_version = Settings.AUTH_SCHEMA_VERSION,
    -- B5 (upstream 317ade4 borrow): stable per-device fingerprint sent as the
    -- wr_fp cookie during QR login so two devices on one account keep
    -- independent web sessions (K4+K5 dual-device scenario).
    device_fingerprint = "",
    api_key = "",
    cookies = {},
    wr_ticket = "",
    wr_wrpa = "",
    account = {
        name = "",
        user_vid = "",
        login_method = "",
        login_time = 0,
    },
    books = {},
    sync = {
        -- S-18 (2026-09-05): flipped to true for the K4+K5 dual-device
        -- scenario — with two devices on one account the old false default
        -- let progress silently fall back or get overwritten. Explicitly
        -- saved false values are respected; Settings:new backfills only
        -- missing keys on configs saved by older versions.
        pull_on_open = true,
        upload_on_close = true,
        ask_on_conflict = true,
    },
    safe_mode = {
        -- Default-on: whole-book downloads and automatic chapter prefetch
        -- stay off until explicitly re-enabled under Settings → Download settings → Safe mode.
        -- get() serves this default for configs saved before the key existed.
        enabled = true,
    },
    pacing = {
        -- Default-on: same-scope requests keep a small minimum gap, and a
        -- scope that receives server pushback (429/499) cools down on a
        -- 15/30/60/90s ladder before requests resume. Toggle under
        -- Settings → Request pacing.
        enabled = true,
    },
    cache = {
        download_book_images = true,
        download_mp_images = false,
        auto_prefetch_next_chapter = false,
        show_prefetch_notifications = true,
        -- v4.5: footnote display mode: "chapter" (default) = plain visible
        -- blocks at the end of each chapter (guaranteed single display);
        -- "page" = bottom of the referencing page (experimental: CREngine
        -- in-page footnotes also keep the in-flow copy on some builds, and
        -- long notes flow to the next page).
        footnotes_mode = "chapter",
        -- K4 fork: underlines/thoughts feature removed; the corresponding
        -- config keys (download_underlines_and_thoughts, show_annotations,
        -- ignore_edge_thought_taps, edge_tap_ratio) are no longer used.
        max_size_mb = 1024,
    },
    read_report = {
        -- v0.6.0-k4-v2.x: enabled and auto-associate are the defaults for
        -- fresh installs (existing saved configs are untouched — LuaSettings
        -- returns the stored table, not these defaults).
        enabled = true,
        mode = "auto",
        book_id = "",
        book_title = "",
        -- 60s reporting cadence (read_report.lua clamps stored values below
        -- this up to MIN_INTERVAL_SECONDS, so legacy 30s values are raised
        -- automatically; no migration code needed).
        interval_seconds = 60,
        report_on_open = true,
        -- Position-less heartbeat (time_only) payloads: off by default for
        -- server-side compatibility (some deployments refuse the shape);
        -- the default always sends the full web-reader-identical payload.
        time_only_enabled = false,
    },
    shelf = {
        sort_order = "time_desc",
    },
    download_dir = "",
}

local function deepcopy(value)
    if type(value) ~= "table" then
        return value
    end
    local out = {}
    for key, item in pairs(value) do
        out[key] = deepcopy(item)
    end
    return out
end

local function ensure_dir(path)
    if not lfs.attributes(path, "mode") then
        lfs.mkdir(path)
    end
end

local function clear_auth_store(store)
    store:saveSetting("api_key", "")
    store:saveSetting("cookies", {})
    store:saveSetting("wr_ticket", "")
    store:saveSetting("wr_wrpa", "")
    store:saveSetting("account", deepcopy(defaults.account))
end

-- N-3: the 0600-file counterpart of clear_auth_store. Clears the in-memory
-- table and persists the empty state atomically (the file stays in place so
-- the next launch does not re-trigger the legacy migration).
local function clear_credentials(obj)
    if type(obj.credentials) == "table" then
        obj.credentials.api_key = ""
        obj.credentials.cookies = {}
        obj.credentials.wr_ticket = ""
        obj.credentials.wr_wrpa = ""
        obj.credentials.account = deepcopy(defaults.account)
    end
    if obj.use_cred_file and obj.cred_store then
        local ok, err = obj.cred_store:save(obj.credentials)
        if not ok then
            -- BUG-08: in-memory credentials are cleared, but the on-disk
            -- copy survived. Callers must not claim a complete logout.
            obj.credential_clear_error = err or "credential file save failed"
            return false, obj.credential_clear_error
        end
    end
    obj.credential_clear_error = nil
    return true
end

local function log_warn(...)
    if logger_ok and logger and type(logger.warn) == "function" then
        logger.warn(...)
    end
end

function Settings:new()
    local data_dir = DataStorage:getFullDataDir() .. "/weread"
    ensure_dir(data_dir)
    local obj = {
        data_dir = data_dir,
        default_cache_dir = data_dir .. "/cache",
        settings_file = DataStorage:getSettingsDir() .. "/weread.lua",
    }
    obj.store = LuaSettings:open(obj.settings_file)
    -- cache_dir is the download root; defaults to <data_dir>/cache unless overridden.
    local download_dir = obj.store:readSetting("download_dir", "")
    obj.cache_dir = (type(download_dir) == "string" and download_dir ~= "") and download_dir or obj.default_cache_dir
    ensure_dir(obj.cache_dir)
    -- N-3 (2026-10-20 audit): credentials move to a dedicated 0600 file.
    -- Migration: a pre-v8.0 config keeps them in LuaSettings — import them
    -- into the file and strip the LuaSettings copies. A failed write keeps
    -- the legacy copy authoritative (use_cred_file stays false) and the
    -- import retries on the next launch, so no state is ever lost. Fresh
    -- installs have neither and go straight to the file.
    obj.credentials_file = DataStorage:getSettingsDir() .. "/weread.credentials.lua"
    obj.cred_store = CredentialStore.new(obj.credentials_file)
    obj.credentials = obj.cred_store and obj.cred_store:load() or {}
    obj.use_cred_file = obj.cred_store ~= nil
    if obj.cred_store and not obj.cred_store:exists() then
        local legacy = {}
        local has_legacy = false
        for key in pairs(CREDENTIAL_KEYS) do
            local value = obj.store:readSetting(key, nil)
            if value ~= nil then
                legacy[key] = value
                has_legacy = true
            end
        end
        if has_legacy then
            if obj.cred_store:save(legacy) then
                obj.credentials = legacy
                for key in pairs(CREDENTIAL_KEYS) do
                    if type(obj.store.delSetting) == "function" then
                        obj.store:delSetting(key)
                    else
                        obj.store:saveSetting(key, nil)
                    end
                end
                obj.store:flush()
            else
                log_warn("credential migration deferred: 0600 file write failed;",
                    "keeping the legacy settings copy until the next launch")
                obj.credentials = legacy
                obj.use_cred_file = false
            end
        end
    end
    local cache = obj.store:readSetting("cache", deepcopy(defaults.cache))
    local cache_changed = false
    if cache.download_book_images == nil then
        cache.download_book_images = cache.download_images ~= false
        cache_changed = true
    end
    if cache.download_mp_images == nil then
        cache.download_mp_images = false
        cache_changed = true
    end
    if cache.auto_prefetch_next_chapter == nil then
        cache.auto_prefetch_next_chapter = false
        cache_changed = true
    end
    if cache.show_prefetch_notifications == nil then
        cache.show_prefetch_notifications = true
        cache_changed = true
    end
    -- K4 fork: drop legacy underlines/thoughts cache keys from old configs so
    -- they do not linger forever. Safe: no code reads them anymore.
    for _, legacy_key in ipairs({
        "download_underlines_and_thoughts",
        "show_annotations",
        "ignore_edge_thought_taps",
        "edge_tap_ratio",
    }) do
        if cache[legacy_key] ~= nil then
            cache[legacy_key] = nil
            cache_changed = true
        end
    end
    if cache.download_images ~= nil then
        cache.download_images = nil
        cache_changed = true
    end
    if cache_changed then
        obj.store:saveSetting("cache", cache)
        obj.store:flush()
    end
    -- S-18 (2026-09-05): backfill sync keys so the new pull/upload defaults
    -- also apply to configs saved by older versions. Keys the user explicitly
    -- set (including false) are preserved. A config with NO stored sync table
    -- gets the full defaults persisted, because callers read the table with
    -- get("sync", {}) — an empty default — and would otherwise never see the
    -- defaults at all (pre-existing gap the flip surfaced).
    local stored_sync = obj.store:readSetting("sync", nil)
    local sync = type(stored_sync) == "table" and stored_sync or deepcopy(defaults.sync)
    local sync_changed = stored_sync == nil
    for _, key in ipairs({ "pull_on_open", "upload_on_close", "ask_on_conflict" }) do
        if sync[key] == nil then
            sync[key] = defaults.sync[key]
            sync_changed = true
        end
    end
    if sync_changed then
        obj.store:saveSetting("sync", sync)
    end
    local legacy_changed = false
    for _, key in ipairs({
        "config_auth_fingerprint",
        "config_preferences_fingerprint",
        "config_loaded",
        "curl_payload",
    }) do
        if obj.store:readSetting(key, nil) ~= nil then
            if type(obj.store.delSetting) == "function" then
                obj.store:delSetting(key)
            else
                obj.store:saveSetting(key, nil)
            end
            legacy_changed = true
        end
    end
    -- Legacy offline-reporting state (per-book watermark/pending backlog
    -- snapshots and the local reading-time ledger) is no longer used by the
    -- plugin; strip it once so configs saved by older versions load cleanly.
    local stored_rr = obj.store:readSetting("read_report", nil)
    if type(stored_rr) == "table"
        and (stored_rr.watermarks ~= nil or stored_rr.ledgers ~= nil
            or stored_rr.watermark ~= nil) then
        stored_rr.watermarks = nil
        stored_rr.ledgers = nil
        stored_rr.watermark = nil
        obj.store:saveSetting("read_report", stored_rr)
        legacy_changed = true
    end
    local stored_auth_version = tonumber(obj.store:readSetting("auth_schema_version", 0)) or 0
    if stored_auth_version < Settings.AUTH_SCHEMA_VERSION then
        -- Authentication before schema v1 may have come from legacy manual
        -- flows and has no reliable QR account provenance.
        -- Invalidate only credentials; books, downloads and user preferences
        -- remain intact and the UI will guide the user through a fresh QR login.
        if obj.use_cred_file then
            clear_credentials(obj)
        else
            clear_auth_store(obj.store)
        end
        obj.store:saveSetting("auth_schema_version", Settings.AUTH_SCHEMA_VERSION)
        legacy_changed = true
    end
    if legacy_changed or sync_changed then
        obj.store:flush()
    end
    -- H-8 fix: in-memory cache for the books table so get("books") does not
    -- do an O(N) disk read/merge on every call.
    obj._books_cache = nil
    obj._books_cache_dirty = true
    return setmetatable(obj, self)
end

function Settings:get(key, default)
    if default == nil then
        default = defaults[key]
    end
    -- N-3: credential keys are served from the 0600 file's in-memory table
    -- (never from weread.lua) once the credential backend is active.
    if CREDENTIAL_KEYS[key] and self.use_cred_file then
        local value = self.credentials[key]
        if value ~= nil then
            -- Hand out copies so callers cannot mutate the in-memory state
            -- without going through set() (the S-02 books-cache contract,
            -- applied to credentials).
            return type(value) == "table" and deepcopy(value) or value
        end
        return deepcopy(default)
    end
    if key ~= "books" then
        local value = self.store:readSetting(key, deepcopy(default))
        -- Type guard for known table keys: corrupted config (power loss during
        -- write) can leave a scalar instead of a table, which would crash the
        -- plugin on init. Fall back to defaults (P2-A fix).
        if defaults[key] ~= nil and type(defaults[key]) == "table" and type(value) ~= "table" then
            return deepcopy(defaults[key])
        end
        return value
    end
    -- Return cached books table if available (H-8 fix: avoid O(N) disk reads
    -- on every get("books") call).
    --
    -- CONTRACT (S-02, 2026-09-05): the returned table is the SHARED in-memory
    -- cache, handed out by reference on purpose (H-8 / P0-1C). Mutating a
    -- record in place changes the cache but does NOT persist it — only
    -- set("books") / set_book() write through, and a later cache invalidation
    -- rebuilds records from disk, silently discarding uncommitted changes.
    -- New code must mutate through Settings:mutate_book(), which applies a
    -- change and persists it atomically.
    if self._books_cache and not self._books_cache_dirty then
        return self._books_cache
    end
    local indexes = self.store:readSetting("books", {})
    local books = {}
    -- Guard against a corrupted books table: pairs() raises on non-table
    -- values, and this path runs during document close via detect_book.
    if type(indexes) == "table" then
        for book_id, index in pairs(indexes) do
            if type(index) == "table" then
                books[book_id] = BookStore.load(self, book_id, index)
            end
        end
    end
    self._books_cache = books
    self._books_cache_dirty = false
    return books
end

function Settings:set(key, value)
    -- N-3: credential writes go to the 0600 file, persisted immediately —
    -- credential changes are rare (login / logout / cookie rotation) and a
    -- lost rotation forces a re-login. A failed write keeps the in-memory
    -- value for this session only; the next launch falls back to the last
    -- persisted state (or re-runs the migration if the file never landed).
    if CREDENTIAL_KEYS[key] and self.use_cred_file then
        self.credentials[key] = type(value) == "table" and deepcopy(value) or value
        local ok, err = self.cred_store:save(self.credentials)
        if not ok then
            log_warn("credential write failed; session value kept in memory only:",
                "key=", tostring(key), "error=", tostring(err))
        end
        return
    end
    if key == "books" and type(value) == "table" then
        local indexes = {}
        for book_id, book in pairs(value) do
            local ok, index_or_err = BookStore.save(self, book_id, book)
            if not ok then
                error("Could not save book data: " .. tostring(index_or_err))
            end
            indexes[book_id] = index_or_err
        end
        value = indexes
        -- Invalidate cache (H-8 fix): next get("books") rebuilds from disk.
        self._books_cache = nil
        self._books_cache_dirty = true
    end
    self.store:saveSetting(key, value)
end

-- P0-1C (2026-08-26 翻页卡滞修复): persist a single book record instead of
-- the whole books table. set("books") walks every book and writes up to 3
-- JSON files each (BookStore.save) — on a slow K4 flash with dozens of books
-- that is 0.5-2s of blocking I/O per call, and read_report called it on every
-- 30s report tick. This writes only the changed book and updates the stored
-- index (a tiny table of cache_dir entries) plus the in-memory books cache,
-- so callers that hold a reference to the cached record stay consistent.
-- Semantics are identical to set("books") for the single record: fields are
-- split into metadata/reading_state/articles JSONs exactly as before.
function Settings:set_book(book_id, book)
    book_id = tostring(book_id or "")
    if book_id == "" then
        return false
    end
    local indexes = self.store:readSetting("books", {})
    if type(indexes) ~= "table" then
        indexes = {}
    end
    local ok, index_or_err = BookStore.save(self, book_id, book)
    if not ok then
        error("Could not save book data: " .. tostring(index_or_err))
    end
    indexes[book_id] = index_or_err
    self.store:saveSetting("books", indexes)
    -- Keep the in-memory books cache consistent: the record the caller just
    -- persisted is the live record; store the reference so later get("books")
    -- does not trigger a full O(N) disk rebuild on the next tick.
    if self._books_cache then
        self._books_cache[book_id] = book
        self._books_cache_dirty = false
    else
        self._books_cache_dirty = true
    end
    return true
end

function Settings:has_legacy_book_records()
    local books = self.store:readSetting("books", {})
    return not BookStore.is_minimal_index(books)
end

-- S-02 (2026-09-05): transactional single-book mutation. See the contract
-- comment on get("books"): in-place edits on the shared cache do not
-- persist. This applies fn to the cached record and writes the result
-- through immediately. Returns false when the book does not exist.
function Settings:mutate_book(book_id, fn)
    book_id = tostring(book_id or "")
    if book_id == "" or type(fn) ~= "function" then
        return false
    end
    local book = self:get("books", {})[book_id]
    if type(book) ~= "table" then
        return false
    end
    fn(book)
    return self:set_book(book_id, book)
end

-- S-02 (2026-09-05): removal counterpart of set_book. set("books", books)
-- used to be called just to drop one entry, rewriting every book's JSONs in
-- the process; this edits the index and the in-memory cache in place.
-- Caller is responsible for settings:flush().
function Settings:remove_book(book_id)
    book_id = tostring(book_id or "")
    if book_id == "" then
        return false
    end
    local indexes = self.store:readSetting("books", {})
    if type(indexes) ~= "table" or indexes[book_id] == nil then
        return false
    end
    indexes[book_id] = nil
    self.store:saveSetting("books", indexes)
    if self._books_cache then
        self._books_cache[book_id] = nil
    end
    return true
end

-- B11 (2026-09-16, reMarkable official-client borrow): persist the settings
-- file loss-resistant. KOReader's LuaSettings writes the file in place; a
-- power loss mid-write leaves a truncated weread.lua = login state gone, and
-- possibly a config the loader refuses to parse. The official reMarkable
-- client solves the same problem on the same flash class with temp+rename
-- ("atomically persist auth session"). We cannot rename from inside
-- LuaSettings, so we do the next best thing: snapshot the file before the
-- framework write, verify it survived (present + non-empty) after, and
-- restore the snapshot when the write failed. On KOReader builds whose
-- LuaSettings already swaps files internally this degrades to two
-- lfs.attributes checks. Restores never resurrect a file that did not exist
-- before (first-run case). Every historical call site already wraps flush()
-- in pcall, so re-raising after a restore keeps the failure observable
-- without changing call-site behavior.
function Settings:flush()
    local file = self.settings_file
    local backup, backup_exists
    if type(file) == "string" and file ~= "" and lfs.attributes(file, "mode") then
        local fh = io.open(file, "rb")
        if fh then
            backup = fh:read("*a")
            fh:close()
            backup_exists = true
        end
    end
    -- F-16 (2026-10-05 audit): redirect the framework write to a .tmp file,
    -- verify it, then atomically rename it over the real file. The old B11
    -- flow let LuaSettings write IN PLACE (a power loss mid-write still
    -- truncated the live file) and the recovery path was a plain,
    -- non-atomic rewrite. The tmp+rename discipline matches BookStore.
    local tmp_path = type(file) == "string" and (file .. ".tmp") or nil
    local path_field
    if type(self.store) == "table" then
        for _, name in ipairs({ "path", "_path" }) do
            if rawget(self.store, name) ~= nil then
                path_field = name
                break
            end
        end
    end
    local ok, err
    if tmp_path and path_field then
        local original_path = rawget(self.store, path_field)
        rawset(self.store, path_field, tmp_path)
        ok, err = pcall(function() self.store:flush() end)
        rawset(self.store, path_field, original_path)
        if ok then
            local mode = lfs.attributes(tmp_path, "mode")
            if not mode then
                ok, err = false, "settings tmp file missing after flush"
            end
        end
        if ok then
            -- os.rename signals failure by returning nil (F-11 lesson).
            local renamed = os.rename(tmp_path, file)
            if not renamed then
                ok, err = false, "settings tmp rename failed"
            end
        end
        if not ok then
            pcall(os.remove, tmp_path)
        end
    else
        -- Unknown LuaSettings surface (exotic hosts): legacy in-place write
        -- with the post-verify below still guarding the result.
        ok, err = pcall(function() self.store:flush() end)
    end
    if ok then
        local mode = type(file) == "string" and lfs.attributes(file, "mode") or nil
        if not mode then
            ok = false
            err = "settings file vanished after flush"
        elseif backup_exists then
            local fh = io.open(file, "rb")
            local content = fh and fh:read("*a") or nil
            if fh then fh:close() end
            if content == nil or content == "" then
                ok = false
                err = "settings file empty after flush"
            end
        end
    end
    if not ok then
        if logger_ok and logger and logger.warn then
            logger.warn("settings flush failed, restoring previous state:", tostring(err))
        end
        if backup_exists and backup then
            local wfh = io.open(file, "wb")
            if wfh then
                wfh:write(backup)
                wfh:close()
            end
        end
        error("weread settings flush failed: " .. tostring(err), 2)
    end
end

function Settings:update_auth(credentials, options)
    credentials = credentials or {}
    options = options or {}
    local changed = false

    if type(credentials.cookies) == "table" then
        local cookies = credentials.cookies
        if options.replace_cookies ~= true then
            cookies = Cookie.merge(self:get("cookies", {}), cookies)
        else
            cookies = deepcopy(cookies)
        end
        self:set("cookies", cookies)
        changed = true
    end

    for _, key in ipairs({ "api_key", "wr_ticket", "wr_wrpa" }) do
        local value = credentials[key]
        if type(value) == "string" then
            self:set(key, value)
            changed = true
        end
    end
    if type(credentials.account) == "table" then
        self:set("account", deepcopy(credentials.account))
        changed = true
    end

    if changed and options.flush ~= false then
        self:flush()
    end
    return changed
end

function Settings:merge_set_cookie(set_cookie, options)
    if not set_cookie or set_cookie == "" then
        return false
    end
    local cookies = Cookie.merge_set_cookie(self:get("cookies", {}), set_cookie)
    return self:update_auth({ cookies = cookies }, {
        replace_cookies = true,
        flush = not options or options.flush ~= false,
    })
end

function Settings:get_download_dir()
    return self.cache_dir
end

-- Pass nil or "" to reset to the default download directory.
function Settings:set_download_dir(path)
    if type(path) ~= "string" or path == "" then
        self:set("download_dir", "")
        self.cache_dir = self.default_cache_dir
    else
        self:set("download_dir", path)
        self.cache_dir = path
    end
    self:flush()
    ensure_dir(self.cache_dir)
    return self.cache_dir
end

function Settings:reset_account()
    local ok, err = true, nil
    if self.use_cred_file then
        ok, err = clear_credentials(self)
    else
        clear_auth_store(self.store)
    end
    self:flush()
    if not ok then
        log_warn("account cleared in memory but credential file save failed:", err)
    end
    return ok, err
end

-- B5 (upstream 317ade4 borrow): persist a device fingerprint once — 4 bytes
-- from /dev/urandom formatted as an exact decimal (%.0f keeps the 32-bit
-- value intact through double). Sent as the wr_fp cookie at QR-login time.
function Settings:get_device_fingerprint()
    local stored = self:get("device_fingerprint", "")
    if type(stored) == "string" and stored ~= "" then
        return stored
    end
    local value
    local fh = io.open("/dev/urandom", "rb")
    if fh then
        local data = fh:read(4)
        fh:close()
        if data and #data == 4 then
            local b1, b2, b3, b4 = data:byte(1, 4)
            value = string.format("%.0f",
                b1 * 16777216 + b2 * 65536 + b3 * 256 + b4)
        end
    end
    if not value then
        value = tostring(os.time())
    end
    self:set("device_fingerprint", value)
    self:flush()
    return value
end

function Settings:is_cookie_configured()
    return Cookie.has_login_cookie(self:get("cookies", {})) == true
end

function Settings:is_api_configured()
    return self:get("api_key", "") ~= ""
end

-- Path to the manual login template file in the KOReader settings directory.
-- Users edit this file via USB; the plugin imports and deletes it on next launch.
function Settings:get_manual_login_path()
    return DataStorage:getSettingsDir() .. "/weread_manual_login.lua"
end

-- Check for a filled-in manual login template and import its credentials.
-- Returns true on success, or (false, reason) otherwise.
--   "not_found"      – no template file present
--   "invalid_format" – Lua syntax error or non-table result
--   "not_filled"     – required fields missing or still placeholders
function Settings:import_manual_login()
    local path = self:get_manual_login_path()
    if not lfs.attributes(path, "mode") then
        return false, "not_found"
    end

    -- Sandbox: restrict the environment so the loaded file cannot access
    -- os, io, require, ffi, etc. (M-S1 fix). S-17 (2026-09-05): math and a
    -- minimal os (time/date/clock only) were added so a legitimately filled
    -- template can use them; io/require/dofile stay out on purpose.
    local sandbox_env = {
        table = table,
        string = string,
        math = math,
        os = { time = os.time, date = os.date, clock = os.clock },
        tonumber = tonumber,
        tostring = tostring,
        pairs = pairs,
        ipairs = ipairs,
        type = type,
        next = next,
        select = select,
    }
    -- P0 (2026-09-29 audit Y-2): the old code loaded the chunk with
    -- loadfile() and only restricted the environment via setfenv, which
    -- exists on LuaJIT/Lua 5.1 but is nil on Lua 5.2+ — there the sandbox
    -- silently vanished and the template ran with full _G. Two branches:
    --   * LuaJIT/5.1: loadfile + setfenv (the long-proven on-device path);
    --   * Lua 5.2+: load(source, name, "t", sandbox_env).
    -- A runtime with NEITHER mechanism refuses the import instead of
    -- executing the template unsandboxed.
    local chunk
    if setfenv then
        local ok_load, loaded = pcall(loadfile, path)
        if not ok_load or type(loaded) ~= "function" then
            return false, "invalid_format"
        end
        setfenv(loaded, sandbox_env)
        chunk = loaded
    elseif load then
        local source_fh = io.open(path, "r")
        if not source_fh then
            return false, "invalid_format"
        end
        local source = source_fh:read("*a")
        source_fh:close()
        local ok_load, loaded = pcall(load, source, path, "t", sandbox_env)
        if not ok_load or type(loaded) ~= "function" then
            return false, "invalid_format"
        end
        chunk = loaded
    else
        logger.warn("manual login import refused: no sandboxing mechanism on this runtime")
        return false, "sandbox_unavailable"
    end
    local ok_run, data = pcall(chunk)
    if not ok_run or type(data) ~= "table" then
        return false, "invalid_format"
    end

    local api_key = type(data.api_key) == "string" and data.api_key or ""
    local cookies = type(data.cookies) == "table" and data.cookies or {}
    local wr_skey = type(cookies.wr_skey) == "string" and cookies.wr_skey or ""
    local wr_vid  = type(cookies.wr_vid)  == "string" and cookies.wr_vid  or ""

    -- Reject empty values and unfilled placeholders.
    if api_key == "" or api_key:find("YOUR_")
        or wr_skey == "" or wr_skey:find("YOUR_")
        or wr_vid  == "" or wr_vid:find("YOUR_") then
        return false, "not_filled"
    end

    local account = type(data.account) == "table" and data.account or {}
    account.login_method = "manual"
    account.login_time   = os.time()
    account.user_vid     = wr_vid
    if not account.name or account.name == "" or account.name:find("YOUR_") then
        account.name = ""
    end

    self:update_auth({
        cookies    = cookies,
        api_key    = api_key,
        wr_ticket  = "",
        wr_wrpa    = "",
        account    = account,
    }, { replace_cookies = true })

    -- Clean up the template so it is not imported again.
    os.remove(path)
    return true
end

-- Write a commented template file to the settings directory so the user can
-- fill in credentials via USB without touching weread.lua directly.
function Settings:generate_manual_login_template()
    local path = self:get_manual_login_path()
    local lines = {
        "-- weread_manual_login.lua",
        "-- 微信读书手动登录配置文件 / WeRead manual login template",
        "--",
        "-- 使用方法 / Usage:",
        "-- 1. 填写以下字段（替换 YOUR_xxx 占位符）",
        "--    Fill in the fields below (replace YOUR_xxx placeholders)",
        "-- 2. 保存文件 / Save the file",
        "-- 3. 重启 KOReader，插件会自动导入并删除本文件",
        "--    Restart KOReader; the plugin will auto-import and delete this file",
        "--",
        "-- 获取凭证方法 / How to get credentials:",
        "-- 1. 在电脑浏览器打开 https://weread.qq.com 并微信扫码登录",
        "--    Open https://weread.qq.com in a browser and login with WeChat",
        "-- 2. 按 F12 打开开发者工具 → Application → Cookies → weread.qq.com",
        "--    Press F12 → Application → Cookies → weread.qq.com",
        "-- 3. 复制 wr_skey、wr_vid、wr_rt 的值",
        "--    Copy wr_skey, wr_vid, wr_rt values",
        "-- 4. API Key：微信读书 App → 我 → 设置 → 微信读书 Skill → 获取 API Key",
        "--    API Key: WeRead App → Me → Settings → WeRead Skill → Get API Key",
        "",
        "return {",
        '    api_key = "wrk-YOUR_API_KEY",',
        "    cookies = {",
        '        wr_skey = "YOUR_WR_SKEY",',
        '        wr_vid  = "YOUR_WR_VID",',
        '        wr_rt   = "YOUR_WR_RT",',
        "    },",
        "    account = {",
        '        name = "你的昵称 / Your nickname",',
        "    },",
        "}",
    }
    local file = io.open(path, "w")
    if not file then
        return false, "cannot_write"
    end
    file:write(table.concat(lines, "\n") .. "\n")
    file:close()
    return true
end

return Settings
