local Event = require("ui/event")
local logger = require("weread.lib.logger")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")

local Client = require("weread.lib.client")
local Downloader = require("weread.lib.downloader")
local LibraryDB = require("weread.lib.library_db")
local Mixin = require("weread.lib.mixin")
local Migrations = require("weread.lib.migrations")
-- v9.0 (K4weread): weread-only launch mode (marker flag consume + autostart).
local OnlyMode = require("weread.lib.only_mode")
-- v9.1 (K4weread): default entry reopens the last-read WeRead book.
local LastRead = require("weread.lib.last_read")
local Pacing = require("weread.lib.pacing")
local PluginUtil = require("weread.lib.plugin_util")
local PositionMapper = require("weread.lib.position_mapper")
local ProgressSync = require("weread.lib.progress_sync")
local ProgressSyncDialog = require("weread.ui.progress_sync_dialog")
local QRLogin = require("weread.lib.qr_login")
local ReadReport = require("weread.lib.read_report")
local Settings = require("weread.lib.settings")
local LoginHint = require("weread/ui/login_hint")

local _ = PluginUtil.tr

local WeReadPlugin = WidgetContainer:extend{
    name = "weread_K4",
    is_doc_only = false,
    -- P0-a (2026-10-26 unified review v2): keep in sync with _meta.lua —
    -- tools/check_version_sync.py (CI gate) fails on drift. The v7.6/v8.1
    -- window drifted because batch bumps only touched _meta.lua; the About
    -- dialog then advertised v7.6 on a v8.1 device (welite report finding
    -- #1 / v2 report §3.2). self.version is what the in-plugin "About"
    -- dialog displays.
    version = "0.6.0-k4-v9.15",
    -- F-07: short hash of the commit the current release batch is BASED ON
    -- (updated at every release bump; purely diagnostic). This is NOT the
    -- current source HEAD — engineering commits after a release leave it
    -- pointing at the previous batch (v9.9 -> ebe8f0f baseline) on purpose.
    build_commit = "a0d7f5f",
}

function WeReadPlugin:onNetworkConnected()
    -- F-06 (2026-10-05 audit): KOReader fires onNetworkConnected twice per
    -- reconnect (09/16 12:07:23 + :24 in the crash log). Debounce to one
    -- handling per 5 seconds.
    local now = os.time()
    if self._last_network_connected_at
        and (now - self._last_network_connected_at) < 5 then
        return
    end
    self._last_network_connected_at = now
    -- P2-F (2026-09-18, crash-report E1): network recovery re-arms the
    -- reading-time report after a failure-streak pause. F-06: auth-shaped
    -- pauses are kept (see reset_failure_streak) — only the re-login path
    -- clears those; transport-shaped pauses clear here.
    if self.read_report and self.read_report.reset_failure_streak then
        pcall(self.read_report.reset_failure_streak, self.read_report,
            "network_connected")
    end
    -- F-06: reconnect-driven progress pull replaces the old fixed-delay
    -- retry chain that kept firing 3x15s while the device was known-offline
    -- (50 scheduled / 11 exhausted retries in the 4 days after v7.0).
    if self.progress_sync and self.progress_sync.on_network_connected then
        pcall(self.progress_sync.on_network_connected, self.progress_sync)
    end
end

function WeReadPlugin:init()
    local function init_settings_and_import()
    self.settings = Settings:new()
    -- Auto-import manual login template if the user filled one in via USB.
    local manual_imported, manual_err = self.settings:import_manual_login()
    if manual_imported then
        logger.info("manual login credentials imported from template")
    elseif manual_err ~= "not_found" then
        logger.warn("manual login import skipped:", tostring(manual_err))
    end
    end
    local function restore_runtime_state()
    -- Mainline is LuaSec-only (2026-12-14 cleanup). The archived TLS
    -- experiment remains on origin/k4tls-archived; no backend setting is
    -- restored here.
    -- 2026-11-12: clear preventScreenSaver residue left by a crashed
    -- previous session (downloader sets it during downloads; a crash skips
    -- the cleanup, arming the KOReader AutoSuspend freeze koreader#16194).
    -- pcall must wrap the require itself: `pcall(require("x").y)` evaluates
    -- require("x") BEFORE pcall runs, so a missing module still throws out of
    -- init and the whole plugin fails to load (K4 2026-11-15 incident).
    pcall(function()
        require("weread.lib.standby_guard").clearPreventScreenSaverResidue()
    end)
    -- Restore the pacing master switch before any request can fire
    -- (transport consults weread.lib.pacing on every dispatch).
    local pacing_cfg = self.settings:get("pacing")
    Pacing.set_enabled((pacing_cfg or {}).enabled ~= false)
    end
    local function build_services()
    self.client = Client:new(self.settings)
    -- v4.0 (2.5): SQLite-backed offline index (shelf / book detail / catalog).
    -- Gracefully degrades to the existing file caches when lua-ljsqlite3 is
    -- unavailable (open() returns nil and every caller falls back).
    self.library_db = LibraryDB:new(self.settings)
    self.downloader = Downloader:new{
        client = self.client,
        settings = self.settings,
        show_info       = function(text) self:showInfo(text) end,
        show_transient  = function(text, timeout) self:showTransientInfo(text, timeout) end,
        refresh_ui      = function() self:refreshUI() end,
        refresh_shelf   = function() self:refreshShelfCacheIndicators() end,
        open_file       = function(path) self:openFile(path) end,
        safe_callback   = function(label, fn) return self:safeCallback(label, fn) end,
        require_login   = function(cookie, api_key) return self:requireLogin(cookie, api_key) end,
        run_online_task = function(label, fn)
            return self:runOnlineTask(label, fn)
        end,
        run_background_task = function(fn)
            UIManager:scheduleIn(0.1, fn)
            return true
        end,
        is_connected = function()
            return self:isNetworkConnected()
        end,
    }
    Migrations.run(self.settings, self.client)
    self.qr_login = QRLogin:new(self, self.client, self.settings)
    self.read_report = ReadReport:new{
        settings = self.settings,
        client = self.client,
        library_db = self.library_db,
        scheduler = UIManager,
        get_document = function()
            return self.ui and self.ui.document
        end,
        detect_book = function()
            return self:detectWeReadBook()
        end,
        position_provider = function(book_id)
            if not self.progress_sync then
                return nil, "progress_sync_initializing", true
            end
            return self.progress_sync:position_for_report(book_id)
        end,
        -- P0-2 (2026-08-26 翻页卡滞修复): expose the last page-turn time so
        -- the report tick can deconflict with page turns (see
        -- reader_lifecycle onPageUpdate). Nil-safe: read_report falls back
        -- to no deconfliction when this callback is absent.
        get_last_page_update = function()
            return self._last_page_update_at
        end,
        -- P1-C (2026-09-18, crash-report E1): surface a session expiry the
        -- moment it is detected instead of letting the pipeline blind-retry
        -- (84 silent minutes on 2026-09-17). One-shot per expiry episode;
        -- the K4 footer glyph is KOReader-native and cannot carry plugin
        -- state, so a transient toast + the Report status dialog are the
        -- user-visible signals.
        on_session_expired = function()
            self:showTransientInfo(
                _("WeRead session expired: please re-login (scan the QR code)"),
                4)
            -- P1-C §六·3: persistent footer hint ("常显"形态) while the
            -- session stays expired. Degrades to a no-op outside a live
            -- all_at_once footer (single-mode K4 footer would hide page
            -- progress; toast + status line still cover that case).
            pcall(LoginHint.show, self.ui,
                _("WeRead login expired"))
        end,
        -- P1-C §六·3 counterpart: an accepted report proves the session is
        -- healthy again — tear the footer hint down exactly once.
        on_session_restored = function()
            pcall(LoginHint.hide, self.ui)
        end,
        is_session_hint_active = function()
            return LoginHint.is_active()
        end,
        -- The report tick runs on the UI loop; use the link-state check here
        -- because NetworkMgr:isOnline() does a blocking DNS lookup.
        is_online = function()
            return self:isNetworkConnected()
        end,
    }
    self.progress_sync = ProgressSync:new{
        settings = self.settings,
        client = self.client,
        scheduler = UIManager,
        read_report = self.read_report,
        get_document = function()
            return self.ui and self.ui.document
        end,
        get_footer = function()
            return self.ui and self.ui.view and self.ui.view.footer
        end,
        detect_book = function()
            return self:detectWeReadBook()
        end,
        get_book = function(book_id)
            return self.settings:get("books", {})[tostring(book_id)]
        end,
        get_chapters = function(book)
            return self:ensureChaptersLoaded(book)
        end,
        -- v4.5 fix: forced online catalog refetch used by ProgressSync when
        -- capture_local reports catalog_unavailable (e.g. after a
        -- delete-and-redownload). loadChapters already persists the fetched
        -- catalog to book.chapters + cache file + SQLite mirror.
        refresh_chapters = function(book, callback)
            return self:loadChapters(book, callback, true)
        end,
        get_file_context = function(book, path)
            return self:getChapterInfoFromFile(book, path)
        end,
        run_online = function(_kind, callback)
            return self:runOnlineTask(_("Sync progress"), callback)
        end,
        goto_fraction = function(fraction)
            -- W-3 (2026-10-26 unified review v2): percent stays fractional —
            -- the old floor(x*100+0.5) integer rounding could cross a page
            -- boundary (target page 29 landed on 28, welite quality-audit
            -- #12). Math lives in PositionMapper for spec coverage.
            local percent = PositionMapper.fraction_to_percent(fraction)
            return pcall(function()
                if self.ui and self.ui.rolling
                    and self.ui.rolling.onGotoPercent then
                    self.ui.rolling:onGotoPercent(percent)
                elseif self.ui then
                    self.ui:handleEvent(Event:new("GotoPercent", percent))
                else
                    error("reader unavailable")
                end
            end)
        end,
        open_chapter = function(book, chapter)
            return self:openProgressTargetChapter(book, chapter)
        end,
        is_online = function()
            return self:isNetworkConnected()
        end,
        on_choice = function(context)
            ProgressSyncDialog.show_choice(context)
        end,
        notify = function(code, data)
            ProgressSyncDialog.notify(code, data)
        end,
    }
    end
    local function register_and_autostart()
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)
    -- Guard config access during init: corrupted settings (power loss during
    -- write) can leave a non-table value, which would crash the entire plugin
    -- load. Fall back to defaults and log a warning (P2-A fix).
    local rr_ok, read_report = pcall(function() return self.settings:get("read_report") end)
    if rr_ok and type(read_report) == "table" and read_report.enabled
        and read_report.mode == "manual"
        and read_report.book_id ~= ""
        and read_report.report_on_open == false then
        self.read_report:maybe_start("plugin_start")
    end
    if not rr_ok or type(read_report) ~= "table" then
        logger.warn("read_report config corrupted, using defaults")
    end
    end
    local function install_runtime_extras()
    self._reader_session_gen = 0
    -- v5.0 fix: expose UIManager to mixins (reader_lifecycle's deferred
    -- chapter jump uses self.scheduler; without this it errors with
    -- 'attempt to index field scheduler (a nil value)' on ReaderReady).
    self.scheduler = UIManager
    -- K4: wrap hotkeys.koplugin's ScreenKB+Down so it opens the WeRead quick
    -- menu while a WeRead book is open (book map is kept for other books).
    -- Deferred one UI tick: self.ui.hotkeys only exists after ReaderUI has
    -- registered every plugin child.
    UIManager:scheduleIn(0, function()
        self:initHotkeyOverride()
    end)
    -- v9.0 (K4weread): weread-only launch mode. The K4weread KUAL extension
    -- touches /mnt/us/k4weread/launch.flag before starting KOReader; the
    -- first plugin instance to init consumes it (OneShot: FM instance runs
    -- first, Reader instances re-init per document open and must see the
    -- armed state without the file).
    -- v9.1: the default entry is the LAST-READ WeRead book (recorded on
    -- ReaderReady, see reader_lifecycle); the bookshelf is the fallback and
    -- the Home destination. 0.2s lands just past the first UI loop tick so
    -- the document open replaces the freshly painted file manager instead
    -- of stacking a modal on half-built UI. The guard skips the autostart
    -- when a document is already open (direct koreader.sh <file> launches
    -- never carry the K4weread handshake). Reader-side extras (Home ->
    -- bookshelf) live in initHotkeyOverride, keyed off OnlyMode.is_active().
    if OnlyMode.detect_and_consume() and not (self.ui and self.ui.document) then
        UIManager:scheduleIn(0.2, function()
            local ok, result = xpcall(function()
                -- v9.4: entry decision — book / QR login / bookshelf. The
                -- login branch mirrors requireLogin(true, true): a fresh
                -- (never-logged-in) device gets the QR code as its explicit
                -- first-run landing instead of a bookshelf attempt that the
                -- login gate would silently swallow.
                local logged_in = self.settings:is_cookie_configured()
                    and self.settings:is_api_configured()
                local entry, path = LastRead.pick_entry(self.settings, nil, logged_in)
                if entry == "book" then
                    return self:openFile(path)
                elseif entry == "login" then
                    logger.info("weread-only first run: not logged in, opening QR login")
                    return self.qr_login:start()
                end
                return self:showBookshelf()
            end, debug.traceback)
            if not ok then
                logger.warn("weread-only autostart failed:", tostring(result))
            end
        end)
    end
    -- F-07 (2026-10-05 audit): device crash logs had no way to map log line
    -- numbers back to a source revision (79-line drift between the v7.0
    -- device build and HEAD). Log the release-base commit alongside the
    -- version; update build_commit at every release bump.
    -- R-1 (2026-10-26 unified review v2): strict the native wifi icon's
    -- semantics (radio + operational + address) at the NetworkMgr layer.
    -- Probe-guarded: any unexpected surface keeps stock behavior.
    do
        local ok_net, NetworkMgr = pcall(require, "ui/network/manager")
        if ok_net and type(NetworkMgr) == "table" then
            local StrictWifi = require("weread.lib.strict_wifi")
            if not StrictWifi.install(NetworkMgr) then
                logger.warn("strict wifi install skipped: "
                    .. "unexpected NetworkMgr surface")
            end
        end
    end
    end

    init_settings_and_import()
    restore_runtime_state()
    build_services()
    register_and_autostart()
    install_runtime_extras()

    logger.info("initialized:", "version=", self.version,
        "release_base=", tostring(self.build_commit or "unknown"))
end

Mixin.apply(WeReadPlugin, {
    (require("weread.ui.common")),
    (require("weread.ui.menu")),
    (require("weread.ui.cache")),
    (require("weread.ui.read_report")),
    (require("weread.ui.library")),
    (require("weread.ui.reader_navigation")),
    (require("weread.lib.reader_lifecycle")),
})

return WeReadPlugin
