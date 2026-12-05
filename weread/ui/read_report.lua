-- Reading-report settings, target selection, and statistics UI.
local logger = require("weread.lib.logger")
local Menu = require("ui/widget/menu")
local ReadStats = require("weread.lib.read_stats")
local ReadStatsView = require("weread.ui.read_stats_view")
local UIManager = require("ui/uimanager")
local WeRead = require("weread.lib.protocol")

local PluginUtil = require("weread.lib.plugin_util")
local _ = PluginUtil.tr
local T = PluginUtil.T
local log_error = PluginUtil.log_error
local display_error = PluginUtil.display_error

local M = {}

function M:getReadReportMenuItems()
    local rr = self.settings:get("read_report")
    return {
        {
            text = _("Enable reading time report"),
            checked_func = function()
                return self.settings:get("read_report").enabled
            end,
            callback = self:safeCallback(_("Enable reading time report"), function()
                local cur = self.settings:get("read_report")
                cur.enabled = not cur.enabled
                self.settings:set("read_report", cur)
                self.settings:flush()
                if cur.enabled then
                    if cur.mode == "auto" then
                        self:maybeStartReadReport()
                    elseif cur.book_id == "" then
                        self:showTransientInfo(_("Please select a target book"), 2)
                        self:showReadReportBookPicker()
                    else
                        self:maybeStartReadReport()
                    end
                else
                    self:stopReadReport()
                end
            end),
        },
        {
            text = _("Only report when reading"),
            checked_func = function()
                return self.settings:get("read_report").report_on_open ~= false
            end,
            callback = self:safeCallback(_("Only report when reading"), function()
                local cur = self.settings:get("read_report")
                cur.report_on_open = cur.report_on_open == false
                self.settings:set("read_report", cur)
                self.settings:flush()
                self:stopReadReport("trigger_mode_changed")
                if cur.enabled then
                    self:maybeStartReadReport()
                end
            end),
        },
        {
            text_func = function()
                local current = self.settings:get("read_report")
                if current.mode == "manual" and current.book_title ~= "" then
                    return _("Select target book") .. " · " .. current.book_title
                end
                return _("Select target book")
            end,
            post_text = rr.mode == "auto" and _("Auto-associate") or nil,
            sub_item_table_func = function()
                return self:getReportTargetMenuItems()
            end,
        },
        {
            text = _("Report status"),
            keep_menu_open = true,
            callback = self:safeCallback(_("Report status"), function()
                self:showReportStatus()
            end),
        },
    }
end

-- Build and show the reading-time report status message. Shared by the
-- "Report status" menu item and the quick-menu "Report status" button.
function M:showReportStatus()
    local cur = self.settings:get("read_report")
    local report_status = self.read_report:status()
    -- Real-time connectivity check: the stored state may be stale
    -- (updated only during scheduled ticks). If the device went
    -- offline between ticks, override to "offline".
    if report_status.running and not self:isNetworkConnected() then
        self.read_report.state = "offline"
        report_status = self.read_report:status()
    end
    local target
    if cur.mode == "auto" then
        local auto_title = report_status.target_book_title
        target = auto_title and T(_("Auto: %1"), auto_title) or _("Auto-associate")
    else
        target = cur.book_title ~= "" and cur.book_title or _("Not configured")
    end
    local state = report_status.state
    local status
    if state == "offline" then
        status = _("Offline")
    elseif state == "blocked" then
        status = _("Blocked by server")
    elseif state == "suspended" then
        status = _("Suspended")
    elseif state == "waiting_for_progress" then
        status = _("Waiting for progress")
    elseif state == "error" then
        status = _("Error")
    elseif state == "waiting" then
        status = _("Waiting")
    elseif report_status.running then
        status = _("Running")
    else
        status = _("Stopped")
    end
    local count = report_status.count
    local last = report_status.last_time
        and os.date("%H:%M:%S", report_status.last_time) or "--"
    local err = report_status.last_error or ""
    local msg = T(_("Report book: %1\nStatus: %2"), target, status)
        .. "\n" .. T(_("Reported: %1 times, last: %2"), tostring(count), last)
    local backlog = report_status.backlog_seconds
    if backlog and backlog > 30 then
        -- Distinguish "actively draining" (online + running) from
        -- "merely accumulated" (offline). The former means small
        -- per-report increments are being sent right now; the latter
        -- means the time is piling up and will drain once online.
        local draining = report_status.running and state ~= "offline"
        local backlog_min = tostring(math.floor(backlog / 60 + 0.5))
        if draining then
            msg = msg .. "\n" .. T(_("Draining offline backlog: %1 min"), backlog_min)
        else
            msg = msg .. "\n" .. T(_("Pending (offline): %1 min"), backlog_min)
        end
    end
    if report_status.blocked_code ~= nil then
        -- Per-book fatal rejection: the most actionable headline — the fix
        -- is switching books, not re-login or waiting.
        msg = T(_("The server rejected this book (code %1); reporting for it has stopped. Open another book to continue."),
            tostring(report_status.blocked_code)) .. "\n" .. msg
    elseif report_status.session_expired then
        -- P1-C (2026-09-18): make "needs login" the headline instead of a
        -- generic error, so an expired session is actionable at a glance.
        msg = _("Session expired: please re-login (scan the QR code)") .. "\n"
            .. msg
    elseif report_status.failure_streak_paused then
        -- P2-F: paused by the failure-streak breaker; say so explicitly.
        msg = _("Reporting paused after repeated failures; it resumes on network recovery or re-login.") .. "\n"
            .. msg
    elseif (report_status.uncertain_count or 0) > 0 then
        -- The last send's outcome is unknown (no confirmation arrived);
        -- the window is dropped after a second unconfirmed attempt.
        msg = _("Last report not confirmed; it will not be replayed.") .. "\n" .. msg
    end
    if err ~= "" then
        msg = msg .. "\n" .. T(_("Last error: %1"), err)
    end
    self:showInfo(msg)
end

function M:getReportTargetMenuItems()
    local rr = self.settings:get("read_report")
    return {
        {
            text = _("Auto-associate with WeRead book"),
            checked_func = function()
                return self.settings:get("read_report").mode == "auto"
            end,
            callback = self:safeCallback(_("Auto-associate with WeRead book"), function()
                local cur = self.settings:get("read_report")
                cur.mode = "auto"
                cur.book_id = ""
                cur.book_title = ""
                self.settings:set("read_report", cur)
                self.settings:flush()
                self:stopReadReport("target_changed")
                if cur.enabled then
                    self:maybeStartReadReport()
                end
            end),
        },
        {
            text = _("Manually set report book"),
            checked_func = function()
                return self.settings:get("read_report").mode == "manual"
            end,
            post_text = rr.mode == "manual" and rr.book_title ~= "" and rr.book_title or "",
            callback = self:safeCallback(_("Manually set report book"), function()
                local cur = self.settings:get("read_report")
                cur.mode = "manual"
                self.settings:set("read_report", cur)
                self.settings:flush()
                self:stopReadReport("target_changed")
                self:showReadReportBookPicker()
            end),
        },
    }
end

function M:showReadReportBookPicker()
    if not self:requireLogin(true, true) then
        return
    end
    self:showBusy(_("Loading bookshelf..."))
    self:runOnlineTask(_("Bookshelf"), function()
        local ok, result = pcall(function()
            return self.client:get_shelf()
        end)
        if not ok then
            self:closeBusy()
            logger.err("load report bookshelf failed:", log_error(result))
            self:showInfo(T(_("Load bookshelf failed:\n%1"), display_error(result)))
            return
        end
        self:closeBusy()
        local all_books = type(result) == "table"
            and type(result.books) == "table"
            and result.books
            or {}
        local picker_books = {}
        for i, book in ipairs(all_books) do
            if not WeRead.is_mp_book(book.bookId) then
                table.insert(picker_books, book)
            end
        end
        if not picker_books or #picker_books == 0 then
            self:showInfo(_("Your WeRead shelf is empty."))
            return
        end
        local buildItems
        local function refresh()
            -- v5.6 lint fix: the picker widget lives on the instance (M-6);
            -- the old local `menu` was never assigned, so a refresh callback
            -- would have crashed on nil.
            if self._picker_menu then
                self._picker_menu:switchItemTable(nil, buildItems())
            end
        end
        buildItems = function()
            local items = self:shelfToolbarItems(false, refresh)
            local sorted = self.sortBooks(picker_books, self.settings:get("shelf").sort_order)
            for i, book in ipairs(sorted) do
                table.insert(items, {
                    text = book.title or book.bookId or _("Untitled"),
                    post_text = book.author or "",
                    callback = self:safeCallback(book.title or _("Select target book"), function()
                        local rr = self.settings:get("read_report")
                        rr.book_id = book.bookId
                        rr.book_title = book.title or book.bookId
                        self.settings:set("read_report", rr)
                        self.settings:flush()
                        self:stopReadReport("target_changed")
                        if self._picker_menu then
                            UIManager:close(self._picker_menu)
                            self._picker_menu = nil
                        end
                        self:showTransientInfo(T(_("Target book set: %1"), rr.book_title))
                        self:maybeStartReadReport()
                    end),
                })
            end
            return items
        end
        -- M-6 fix: close any existing picker menu before creating a new one
        -- to avoid orphan widgets on the UIManager stack.
        if self._picker_menu then
            UIManager:close(self._picker_menu)
            self._picker_menu = nil
        end
        self._picker_menu = Menu:new{
            title = _("Select a book to report reading time"),
            item_table = buildItems(),
            is_borderless = true,
            title_bar_fm_style = true,
        }
        UIManager:show(self._picker_menu)
    end)
end

function M:showReadStats()
    if not self:requireLogin(false, true) then
        return
    end
    -- Open on the monthly tab by default.
    self:loadReadStats("monthly", nil, nil)
end

-- Fetch reading statistics for a period and (re)show the visualization page.
-- old_view, when provided, is closed once the new data is ready (tab switch or
-- period navigation).
function M:loadReadStats(mode, base_time, old_view)
    self:showBusy(_("Loading reading statistics..."))
    self:runOnlineTask(_("Reading statistics"), function()
        local ok, data = pcall(function()
            -- B1: pass the host's stats ledger (may be nil in early boot)
            -- so the view can show the device-side booked total next to the
            -- server's period total.
            local ledger = self.read_report and self.read_report.ledger or nil
            return ReadStats.fetch(self.client, mode, base_time, ledger)
        end)
        self:closeBusy()
        if not ok then
            logger.err("load reading statistics failed:", log_error(data))
            self:showInfo(T(_("%1 failed:\n%2"), _("Reading statistics"), display_error(data)))
            return
        end
        if old_view then
            UIManager:close(old_view)
        end
        local view
        view = ReadStatsView.show(data, {
            on_prev = function()
                self:loadReadStats(mode, data.prev_base_time, view)
            end,
            on_next = function()
                self:loadReadStats(mode, data.next_base_time, view)
            end,
            on_switch = function(new_mode)
                self:loadReadStats(new_mode, nil, view)
            end,
        })
    end)
end

return M
