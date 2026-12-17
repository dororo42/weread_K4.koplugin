local Content = require("weread.lib.content")
local WeRead = require("weread.lib.protocol")
local PluginUtil = require("weread.lib.plugin_util")
local ErrorCodes = require("weread.lib.error_codes")
local GlobalState = require("weread.lib.global_state")

local logger = require("weread.lib.logger").scoped("ReadReport")

-- TUNING is the single source for cadence, degrade thresholds, circuit
-- breaker limits and tick budgets. Historical audit IDs (P0-1/P0-2/S-12/
-- P1-C/P2-F) are kept in ChangeLog.md; rationale belongs here, not beside
-- every use site.
local TUNING = {
    DEFAULT_INTERVAL_SECONDS = 60,
    MIN_INTERVAL_SECONDS = 60,
    PAGE_DEFER_WINDOW_SECONDS = 2,
    PAGE_DEFER_DELAY_SECONDS = 5,
    PAGE_DEFER_LIMIT = 6,
    FAILURE_DEGRADE_THRESHOLD = 2,
    FAILURE_DEGRADE_TIMEOUT = 4,
    FAILURE_DEGRADE_DEEP_THRESHOLD = 5,
    FAILURE_DEGRADE_DEEP_TIMEOUT = 2,
    WEAK_NETWORK_FAILURE_THRESHOLD = 4,
    WEAK_NETWORK_TICK_SECONDS = 120,
    FAILURE_STREAK_LIMIT = 6,
    FAILURE_STREAK_PAUSE_KINDS = {
        transport = true, auth = true, authentication = true,
        renewal_network = true, renewal_expired = true,
    },
    FAILURE_STREAK_RECHECK_SECONDS = 300,
    CONTEXT_TTL_SECONDS = 15 * 60,
    RENEWAL_COOLDOWN_SECONDS = 10 * 60,
    SUSPEND_EXCLUDE_THRESHOLD_SECONDS = 30,
    WAITING_LIMIT = 12,
    MAX_SINGLE_REPORT_SECONDS = 60,
    TICK_BUDGET_SECONDS = 2,
    TICK_BUDGET_RECHECK_SECONDS = 5,
    BUDGET_SENTINEL = "weread tick budget exceeded",
}
local DEFAULT_INTERVAL_SECONDS = TUNING.DEFAULT_INTERVAL_SECONDS
local MIN_INTERVAL_SECONDS = TUNING.MIN_INTERVAL_SECONDS
local PAGE_DEFER_WINDOW_SECONDS = TUNING.PAGE_DEFER_WINDOW_SECONDS
local PAGE_DEFER_DELAY_SECONDS = TUNING.PAGE_DEFER_DELAY_SECONDS
local PAGE_DEFER_LIMIT = TUNING.PAGE_DEFER_LIMIT
local FAILURE_DEGRADE_THRESHOLD = TUNING.FAILURE_DEGRADE_THRESHOLD
local FAILURE_DEGRADE_TIMEOUT = TUNING.FAILURE_DEGRADE_TIMEOUT
local FAILURE_DEGRADE_DEEP_THRESHOLD = TUNING.FAILURE_DEGRADE_DEEP_THRESHOLD
local FAILURE_DEGRADE_DEEP_TIMEOUT = TUNING.FAILURE_DEGRADE_DEEP_TIMEOUT
local WEAK_NETWORK_FAILURE_THRESHOLD = TUNING.WEAK_NETWORK_FAILURE_THRESHOLD
local WEAK_NETWORK_TICK_SECONDS = TUNING.WEAK_NETWORK_TICK_SECONDS
local FAILURE_STREAK_LIMIT = TUNING.FAILURE_STREAK_LIMIT
local FAILURE_STREAK_PAUSE_KINDS = TUNING.FAILURE_STREAK_PAUSE_KINDS
local FAILURE_STREAK_RECHECK_SECONDS = TUNING.FAILURE_STREAK_RECHECK_SECONDS
local CONTEXT_TTL_SECONDS = TUNING.CONTEXT_TTL_SECONDS
local RENEWAL_COOLDOWN_SECONDS = TUNING.RENEWAL_COOLDOWN_SECONDS
local SUSPEND_EXCLUDE_THRESHOLD_SECONDS = TUNING.SUSPEND_EXCLUDE_THRESHOLD_SECONDS
local WAITING_LIMIT = TUNING.WAITING_LIMIT
local MAX_SINGLE_REPORT_SECONDS = TUNING.MAX_SINGLE_REPORT_SECONDS
local TICK_BUDGET_SECONDS = TUNING.TICK_BUDGET_SECONDS
local TICK_BUDGET_RECHECK_SECONDS = TUNING.TICK_BUDGET_RECHECK_SECONDS
local BUDGET_SENTINEL = TUNING.BUDGET_SENTINEL

local ok_time, time = pcall(require, "ui/time")
if not ok_time then
    time = nil
end

local CONTEXT_FIELDS = {
    "title", "reader_url", "app_id", "psvts", "pclts", "token",
    "chapter_uid", "chapter_idx", "chapter_offset", "progress", "summary",
    "read_context_updated_at", "read_session_entered_at", "read_session_id",
}

local ReadReport = {}
ReadReport.__index = ReadReport
-- Read-only view for tuning verification; production logic still uses the
-- local aliases above.
ReadReport._tuning = TUNING

local function log(level, ...)
    if type(logger[level]) == "function" then
        logger[level](...)
    end
end

local function book_record(books, book_id)
    if type(books) ~= "table" then
        return nil
    end
    return books[tostring(book_id)] or books[book_id]
end

local function response_body(result)
    if type(result) ~= "table" then
        return result
    end
    if result.succ ~= nil or result.synckey ~= nil then
        return result
    end
    if type(result.data) == "table" then
        return result.data
    end
    if type(result.result) == "table" then
        return result.result
    end
    return result
end

-- session-level server rejections.
-- WeRead answers with errCode -2012 ("登录超时") / -2013 when the web
-- session is gone; classifying them as "auth" (instead of the generic
-- "server") is what powers the failure-streak breaker and the
-- expired-session surfacing instead of an 84-minute silent retry blind
-- alley.
local AUTH_ERROR_CODES = {
    ["-2012"] = true,
    ["2012"] = true,
    ["-2013"] = true,
    ["2013"] = true,
}

local function is_auth_error_body(result)
    local body = response_body(result)
    if type(body) ~= "table" then
        return false
    end
    local code = body.errCode or body.errcode or body.errorCode
    return AUTH_ERROR_CODES[tostring(code)] == true
end

local function table_keys(value)
    if type(value) ~= "table" then
        return ""
    end
    local keys = {}
    for key in pairs(value) do
        keys[#keys + 1] = tostring(key)
    end
    table.sort(keys)
    return table.concat(keys, "|")
end

local function response_accepted(result, http_code)
    local body = response_body(result)
    if WeRead.is_success_response(body) then
        return true, body
    end
    if type(body) ~= "table" then
        return false, body
    end
    if body.synckey ~= nil then
        return true, body
    end
    local error_code = body.errCode or body.errcode or body.errorCode
        or result.errCode or result.errcode or result.errorCode
    if error_code ~= nil then
        return false, body
    end
    return false, body
end

local function full_response_body(client, result)
    if type(result) == "table" and client and type(client.json_encode) == "function" then
        local ok, encoded = pcall(function()
            return client:json_encode(result)
        end)
        if ok then
            return encoded
        end
    end
    return tostring(result)
end

local function response_summary(client, result, http_code)
    if type(result) ~= "table" then
        return "non_table_response, http=" .. tostring(http_code)
            .. ", response_body=" .. full_response_body(client, result)
    end
    local body = response_body(result)
    local parts = {
        "http=" .. tostring(http_code),
        "keys=" .. table_keys(result),
        "body_keys=" .. table_keys(body),
        "succ=" .. tostring(type(body) == "table" and body.succ or nil),
        "has_synckey=" .. tostring(type(body) == "table" and body.synckey ~= nil or false),
    }
    local code = type(body) == "table" and (body.errCode or body.errcode or body.code)
        or result.errCode or result.errcode or result.code
    local message = type(body) == "table" and (body.errMsg or body.errmsg or body.message or body.msg)
        or result.errMsg or result.errmsg or result.message or result.msg
    if code ~= nil then
        parts[#parts + 1] = "error_code=" .. tostring(code)
    end
    if message ~= nil then
        parts[#parts + 1] = "error_message="
            .. tostring(message):gsub("[%c]+", " "):sub(1, 160)
    end
    -- Only rejected reading reports call this function. Keep the complete
    -- decoded response in the failure log so unexpected server replies can be
    -- diagnosed without enabling verbose logging for successful reports.
    -- S-01 (2026-09-05): redact credential-looking values first.
    parts[#parts + 1] = "response_body="
        .. PluginUtil.redact_body(full_response_body(client, result))
    return table.concat(parts, ", ")
end

function ReadReport:new(options)
    options = options or {}
    assert(options.settings, "read report settings are required")
    assert(options.client, "read report client is required")
    assert(options.scheduler, "read report scheduler is required")
    assert(type(options.get_document) == "function", "get_document callback is required")
    assert(type(options.detect_book) == "function", "detect_book callback is required")

    local object = {
        settings = options.settings,
        client = options.client,
        library_db = options.library_db,
        scheduler = options.scheduler,
        get_document = options.get_document,
        detect_book = options.detect_book,
        -- BUG-09 (2026-12-13): main.lua injects this for page-turn
        -- deconfliction. The old constructor silently dropped it, so
        -- _recent_page_update() always saw nil and never deferred a tick.
        get_last_page_update = options.get_last_page_update,
        position_provider = options.position_provider,
        is_online = options.is_online or function() return true end,
        -- one-shot host callback, pcall-guarded at the call site,
        -- fired when the session turns expired (not on every failure).
        on_session_expired = options.on_session_expired,
        -- edge-triggered counterpart, fired when an
        -- accepted report clears a latched session_expired (drives the
        -- footer login-hint teardown in main.lua).
        on_session_restored = options.on_session_restored,
        -- 2026-12-17: host-provided check for a persisted footer hint that
        -- outlived a KOReader restart. A successful report must clear it even
        -- though the fresh in-memory session_expired latch starts false.
        is_session_hint_active = options.is_session_hint_active,
        now = options.now or os.time,
        session_id = tostring({}) .. ":" .. tostring((options.now or os.time)()),
        -- K4：禁用子进程 fork（fork 导致 UI 卡顿 0.5-3s），全部上传走
        -- inline（见 K4_v2.5_P0待改项_子进程fork卡顿.md）。S-13 (2026-09-05)
        -- 已删除永不启用的 make_subprocess_runner 死代码；若未来恢复 fork，
        -- 在此重新注入 runner。
        state = "stopped",
        generation = 0,
        count = 0,
        failure_count = 0,
        consecutive_failures = 0,
        -- Recovery starts a fresh window; paused time is never queued.
        failure_streak_paused = false,
        -- latched "needs login"
        -- state, surfaced via status()/Report status and a one-shot host
        -- callback instead of silent retries.
        session_expired = false,
        -- 2026-12-05: consecutive auth-shaped failure count; two are
        -- required before the UI latch (single -2012 can be transient).
        auth_strikes = 0,
        -- Heartbeat discipline: while the live position matches the last
        -- accepted report, ticks send a position-less heartbeat (time_only)
        -- — but only when the host enables it (read_report.time_only_enabled,
        -- default false for server-side compatibility). If the server refuses
        -- such a payload for a book, that book is remembered for the session
        -- and falls back to the web-reader-identical full payload.
        time_only_rejected_books = {},
        -- Position carried by the last accepted report (see time_only).
        last_accepted_position = nil,
        -- Latched per-book fatal rejection (weread/lib/error_codes.lua):
        -- the server persistently rejects this book, so its report loop is
        -- stopped and start() refuses it until a different book is opened.
        blocked_book_id = nil,
        blocked_code = nil,
        waiting_count = 0,
        started_at = nil,
        -- Session-only baseline; completed attempts discard the entire elapsed window.
        watermark = nil,
        -- P0-3: set when a report was server-rejected with renewal on
        -- cooldown; forces the next ensure_context() to rebuild (deferred
        -- refresh instead of an in-tick retry chain).
        _context_stale = false,
        _context_stale_book = nil,
    }
    return setmetatable(object, self)
end

function ReadReport:_config()
    return self.settings:get("read_report")
end

function ReadReport:_interval()
    local interval = tonumber(self:_config().interval_seconds) or DEFAULT_INTERVAL_SECONDS
    return math.max(MIN_INTERVAL_SECONDS, interval)
end

-- Floor fractional seconds so short rechecks never fabricate reading time.
function ReadReport:_next_report_seconds()
    local base = self.watermark or self.started_at or self.now()
    local elapsed = math.max(0, self.now() - base)
    return math.floor(math.min(MAX_SINGLE_REPORT_SECONDS, elapsed))
end

-- Exponential backoff for repeated report failures (2026-08-24 review R-C).
-- The pipeline already fires up to 4 requests per tick; without a backoff a
-- weak network would keep retrying into a request storm, and failed-request
-- bursts look more suspicious than success bursts.
-- Ramp: 30s -> 60s -> 120s -> ... capped at 300s. _record_success() resets
-- consecutive_failures, so the backoff clears as soon as a report is accepted.
-- P1-2 (2026-08-26 翻页卡滞修复): cap lowered 300s -> 60s. With the P0-3
-- retry-chain slimming, a failed tick now costs at most one request, so a
-- shorter ramp no longer risks a request storm; the old 120-300s gaps showed
-- up on-device as "stutter every 1-2 minutes" pacing that collided with page
-- turns.
local function backoff_delay(consecutive_failures)
    if consecutive_failures <= 0 then
        return nil
    end
    return math.min(60, 30 * math.floor(2 ^ (consecutive_failures - 1)))
end

-- Tick cadence: one report per interval; after failures the backoff (or the
-- Weak-network stretch) takes precedence, so repeated failures
-- never hammer the server or drain the battery in a request storm.
function ReadReport:_next_tick_delay()
    local consecutive = self.consecutive_failures or 0
    local interval = self:_interval()
    -- sustained failure streak — stretch the cadence before the
    -- backoff ramp so retries stop colliding with page turns.
    if consecutive >= WEAK_NETWORK_FAILURE_THRESHOLD then
        return WEAK_NETWORK_TICK_SECONDS
    end
    local backoff = backoff_delay(consecutive)
    if backoff then
        return backoff
    end
    return interval
end

function ReadReport:status()
    return {
        running = self.task ~= nil,
        state = self.state,
        count = self.count or 0,
        failure_count = self.failure_count or 0,
        consecutive_failures = self.consecutive_failures or 0,
        last_time = self.last_time,
        last_error = self.last_error,
        last_error_kind = self.last_error_kind,
        last_renewal_status = self.last_renewal_status,
        -- latched "needs login" flag for the status UI.
        session_expired = self.session_expired == true,
        -- circuit-breaker state for the status UI.
        failure_streak_paused = self.failure_streak_paused == true,
        -- Latched per-book fatal rejection code (see _apply_outcome).
        blocked_code = self.blocked_code,
        stop_reason = self.stop_reason,
        target_book_id = self.current_book_id,
        target_book_title = self.current_book_title,
        target_source = self.current_book_source,
    }
end

function ReadReport:resolve_target()
    local config = self:_config()
    local has_document = self.get_document() ~= nil
    if config.mode == "manual"
        and tostring(config.book_id or "") ~= ""
        and (has_document or config.report_on_open == false) then
        return tostring(config.book_id),
            tostring(config.book_title or "") ~= "" and config.book_title or tostring(config.book_id),
            "manual"
    end

    if not has_document then
        return nil, nil, "no_document"
    end

    local detected_id = self.detect_book()
    if detected_id then
        detected_id = tostring(detected_id)
        -- Avoid reloading every book record from disk on each tick just for
        -- the title; reuse the cached one while the target stays the same.
        if detected_id == self.current_book_id
            and tostring(self.current_book_title or "") ~= "" then
            return detected_id, self.current_book_title, "current_document"
        end
        local book = book_record(self.settings:get("books", {}), detected_id)
        return detected_id,
            type(book) == "table" and book.title or detected_id,
            "current_document"
    end
    return nil, nil, "document_not_weread"
end

function ReadReport:_set_error(err, kind, prefix, options)
    kind = kind or "error"
    options = options or {}
    local message = tostring(err)
    self.last_error = message
    self.last_error_kind = kind
    self.failure_count = (self.failure_count or 0) + 1
    self.consecutive_failures = (self.consecutive_failures or 0) + 1
    self.state = "error"
    -- N2 (2026-10-05 audit): dedup on kind + message prefix — the full
    -- message embeds response bodies/errLog ids, so exact comparison almost
    -- never hit and failure storms flooded the log.
    local dedup_key = (kind or "") .. "|" .. message:sub(1, 160)
    if self.logged_error ~= dedup_key then
        log("warn", prefix or "read report error:", message)
        self.logged_error = dedup_key
    end
    -- latch the "needs login" state only after
    -- TWO consecutive auth-shaped failures. One -2012 can be transient —
    -- the K4 at 17:59 fired twice, then succeeded ~1 min later with NO
    -- re-login; the old immediate latch showed a false "re-login required"
    -- hint. The failed window is still discarded, and real dead sessions
    -- still latch on the second consecutive tick (~60 s later). A success
    -- or any non-auth failure clears the confirmation streak.
    local auth_shaped = kind == "auth" or kind == "renewal_expired"
        or kind == "authentication"
    if auth_shaped and options.suppress_auth_strike then
        -- A successful renewal proves the credentials were recovered; the
        -- original rejected window is discarded but must not confirm expiry.
        self.auth_strikes = 0
    elseif auth_shaped then
        self.auth_strikes = (self.auth_strikes or 0) + 1
        if self.auth_strikes >= 2 and not self.session_expired then
            self.session_expired = true
            self.session_expired_at = self.now()
            if type(self.on_session_expired) == "function" then
                pcall(self.on_session_expired)
            end
        end
    else
        self.auth_strikes = 0
    end
    -- trip the circuit breaker once the failure streak is long enough.
    if FAILURE_STREAK_PAUSE_KINDS[kind]
        and (self.consecutive_failures or 0) >= FAILURE_STREAK_LIMIT
        and not self.failure_streak_paused then
        self.failure_streak_paused = true
        log("warn", "read report paused: failure streak limit reached:",
            "consecutive_failures=", tostring(self.consecutive_failures),
            "limit=", tostring(FAILURE_STREAK_LIMIT),
            "error_kind=", kind,
            "resume=", "network recovery / re-login / report restart")
    end
end

-- re-arm the pipeline after a failure-streak pause. Called by the
-- host on network recovery (onNetworkConnected), after a fresh QR login,
-- and by start() for a new session.
function ReadReport:reset_failure_streak(reason)
    -- F-06 (2026-10-05 audit): an auth-shaped pause is NOT cleared by
    -- network recovery — a dead session does not heal when Wi-Fi comes
    -- back, and the old unconditional reset re-queued up to 6 doomed
    -- requests per reconnect (doubled by the K4's double
    -- onNetworkConnected fires). Auth pauses clear on re-login
    -- (qr_login "relogin") or a fresh start() only.
    if reason == "network_connected"
        and (self.session_expired
            or self.last_error_kind == "auth"
            or self.last_error_kind == "renewal_expired"
            or self.last_error_kind == "authentication") then
        log("info", "read report failure streak reset skipped: auth-shaped pause waits for re-login",
            "reason=", tostring(reason),
            "last_error_kind=", tostring(self.last_error_kind),
            "session_expired=", tostring(self.session_expired == true))
        return
    end
    if self.watermark and (self.failure_streak_paused or self.session_expired or self.state == "offline") then
        self.watermark = math.max(self.watermark, self.now())
    end
    -- A re-login is the documented (re-login flow) way to clear the
    -- latched expired-session state; the old implementation never actually
    -- did it, leaving the status line stale until the first accepted report.
    if reason == "relogin" and self.session_expired then
        self.session_expired = false
        self.session_expired_at = nil
        -- 2026-11-10 (device K5): the relogin path clears the latch HERE, so
        -- the accepted-report edge in _record_success can never fire
        -- afterwards (was_session_expired is already false) — the persisted
        -- footer hint stayed stuck forever after a QR re-login. A re-login
        -- is a known recovery signal: fire the restore edge directly (same
        -- exactly-once semantics — only when the latch was actually set).
        if type(self.on_session_restored) == "function" then
            pcall(self.on_session_restored)
        end
    end
    local failures = self.consecutive_failures or 0
    if failures > 0 or self.failure_streak_paused then
        log("info", "read report failure streak reset:",
            "reason=", tostring(reason or "manual"),
            "previous_failures=", tostring(failures),
            "was_paused=", tostring(self.failure_streak_paused == true))
    end
    self.consecutive_failures = 0
    self.failure_streak_paused = false
    self.auth_strikes = 0
end

function ReadReport:_record_success(result)
    local recovered = self.last_error ~= nil
    self.count = (self.count or 0) + 1
    self.last_time = self.now()
    self.last_error = nil
    self.last_error_kind = nil
    self.logged_error = nil
    self.last_skip = nil
    self.consecutive_failures = 0
    self.auth_strikes = 0
    -- an accepted report proves session and link are healthy.
    self.failure_streak_paused = false
    local was_session_expired = self.session_expired == true
    local hint_active = type(self.is_session_hint_active) == "function"
        and self.is_session_hint_active() == true
    self.session_expired = false
    self.session_expired_at = nil
    if (was_session_expired or hint_active)
        and type(self.on_session_restored) == "function" then
        -- edge-triggered restore — only on the expired->healthy
        -- transition, so the footer hint teardown fires exactly once.
        pcall(self.on_session_restored)
    end
    self.state = "active"
    if recovered or self.count == 1 or self.count % 20 == 0 then
        log("info", "read report success:",
            "count=", self.count,
            "has_synckey=", type(result) == "table" and result.synckey ~= nil or false)
    end
end

function ReadReport:_log_skip(reason)
    if self.last_skip ~= reason then
        log("info", "read report skipped:", reason)
        self.last_skip = reason
    end
end

function ReadReport:maybe_start(reason)
    local config = self:_config()
    if not config.enabled then
        self:_log_skip("disabled")
        return false, nil, "disabled"
    end
    if self.suspended then
        self.state = "suspended"
        self:_log_skip("suspended")
        return false, nil, "suspended"
    end
    local book_id, title, source = self:resolve_target()
    if not book_id then
        self:stop(source)
        self:_log_skip(source)
        return false, nil, source
    end
    self.current_book_id = book_id
    self.current_book_title = title
    self.current_book_source = source
    if self.task then
        return true, title, source
    end
    return self:start(reason), title, source
end

function ReadReport:start(reason)
    if self.task then
        return true
    end
    local book_id, title, source = self:resolve_target()
    if not self:_config().enabled or self.suspended or not book_id then
        return false
    end
    -- A latched fatal rejection is per-book: the same book is refused
    -- (retrying repeats the server's rejection), while a different book
    -- clears the latch and starts normally.
    if self.blocked_book_id ~= nil then
        if tostring(book_id) == tostring(self.blocked_book_id) then
            self:_log_skip("book blocked by server code "
                .. tostring(self.blocked_code))
            return false
        end
        log("info", "read report blocked latch cleared on book change:",
            "previous_book_id=", tostring(self.blocked_book_id),
            "new_book_id=", tostring(book_id))
        self.blocked_book_id = nil
        self.blocked_code = nil
    end

    self.generation = self.generation + 1
    local generation = self.generation
    self.current_book_id = book_id
    self.current_book_title = title
    self.current_book_source = source
    self.state = "waiting"
    self.stop_reason = nil
    self.last_skip = nil
    -- New session: reset failure state so the R-C backoff does not carry a
    -- stale ramp from a previous session into the first ticks (e.g. a weak
    -- network that recovered overnight would otherwise still wait 300s).
    self.consecutive_failures = 0
    self.auth_strikes = 0
    -- a fresh session re-arms the circuit breaker (a user re-start is
    -- an explicit "try again" gesture).
    self.failure_streak_paused = false
    -- Start the in-session accumulation clock: the baseline begins at now.
    -- Nothing is carried over from a previous session — a fresh session
    -- reports only the time actually spent reading from here on, and any
    -- window a previous session could not confirm was discarded at its
    -- failure. last_time keeps meaning "last successful report at" for the
    -- status UI.
    self.last_time = nil
    local now = self.now()
    self.watermark = now
    self.started_at = now
    self.waiting_count = 0
    -- P0-3: a new session must not inherit a stale-context flag (the
    -- deferred refresh belongs to the previous session's book).
    self._context_stale = false
    self._context_stale_book = nil

    -- BUG-11 (2026-12-13): with is_doc_only=false, FM and Reader each create
    -- a plugin instance. Manual background mode used self.task only, so two
    -- instances could run two 60s timers for the same book. Claim a
    -- process-wide owner before scheduling; a new owner cancels the old one.
    local rr_config = self:_config() or {}
    local is_background = rr_config.mode == "manual"
        and rr_config.report_on_open == false
    if is_background then
        self:_claim_background_owner(book_id)
    end

    local task
    task = function()
        if self.generation ~= generation or self.task ~= task then
            return
        end
        self:_tick(generation, task)
    end
    self.task = task
    local interval = self:_interval()
    self.next_tick_expected = self.now() + interval
    self.scheduler:scheduleIn(interval, task)
    log("info", "reading time report started:",
        "reason=", reason or "unknown",
        "book_id=", book_id,
        "source=", source)
    return true
end

local BACKGROUND_OWNER_KEY = "read_report_background_owner"
-- Injectable seam for isolated specs; production uses the real module.
ReadReport._global_state = GlobalState

function ReadReport:_claim_background_owner(book_id)
    local state = self._global_state or ReadReport._global_state
    local previous = state.get(BACKGROUND_OWNER_KEY)
    if previous and previous.token ~= self.session_id
        and type(previous.cancel) == "function" then
        pcall(previous.cancel)
    end
    state.set(BACKGROUND_OWNER_KEY, {
        token = self.session_id,
        book_id = tostring(book_id or ""),
        cancel = function()
            self:stop("background_owner_replaced")
        end,
    })
end

function ReadReport:_release_background_owner()
    local state = self._global_state or ReadReport._global_state
    local owner = state.get(BACKGROUND_OWNER_KEY)
    if owner and owner.token == self.session_id then
        state.clear(BACKGROUND_OWNER_KEY)
    end
end

function ReadReport:stop(reason)
    reason = reason or "unspecified"
    local had_task = self.task ~= nil
    self.generation = self.generation + 1
    if self.task then
        self.scheduler:unschedule(self.task)
        self.task = nil
    end
    -- F-02 (2026-10-05 audit): the subprocess job bookkeeping died with the
    -- runner (S-13 removed the fork; no job can ever be in flight here).
    self.next_tick_expected = nil
    self:_release_background_owner()
    self.state = reason == "suspend" and "suspended"
        or "stopped"
    self.stop_reason = reason
    -- No offline persistence: the unsent window since the last accepted
    -- report is discarded here (never booked, replayed, or re-attached by
    -- a later session).
    -- force any deferred report-context flush before teardown so a
    -- stopped report never leaves the last position write on disk.
    if self._context_flush_pending then
        self._context_flush_pending = false
        pcall(function() self.settings:flush() end)
    end
    -- S-05 (2026-09-05): release the coalesced context-flush timer. stop()
    -- used to leave it scheduled, keeping this instance alive up to 30s
    -- after teardown; the forced flush above already persisted everything.
    if self._context_flush_fn then
        self.scheduler:unschedule(self._context_flush_fn)
        self._context_flush_scheduled = false
        self._context_flush_fn = nil
    end
    if had_task then
        log("info", "reading time report stopped:",
            "reason=", reason,
            "success_count=", self.count or 0,
            "failure_count=", self.failure_count or 0)
    end
end

function ReadReport:on_reader_ready()
    self.suspended = false
    return self:maybe_start("reader_ready")
end

function ReadReport:on_suspend()
    self.suspended = true
    self.suspended_at = self.now()
    self:stop("suspend")
end

function ReadReport:on_resume()
    self.suspended = false
    -- Sleep time is excluded automatically: on_suspend stopped the session
    -- and the next start() (via maybe_start below) re-bases the in-session
    -- clock at the resume moment, so the sleep window is never reported.
    self.suspended_at = nil
    return self:maybe_start("resume")
end

function ReadReport:on_close_document()
    local config = self:_config()
    if config.report_on_open ~= false or config.mode == "auto" then
        self:stop("document_closed")
        self.current_book_id = nil
        self.current_book_title = nil
        self.current_book_source = nil
        return
    end
    self:maybe_start("document_closed_background")
end

-- ------------------------------------------------------------------
-- Scheduled tick: local checks followed by the inline network pipeline.
-- ------------------------------------------------------------------

function ReadReport:_schedule_next(generation, task, delay)
    if self.generation == generation and self.task == task then
        delay = delay or self:_interval()
        -- 0-1s of additive millisecond jitter spreads every scheduled tick
        -- (interval, backoff, page-defer) so consecutive
        -- ticks never land on an exact fixed period; real reader sessions
        -- have natural wobble. Fractional seconds are honoured end to end
        -- (UIManager:scheduleIn works in the µs time domain).
        delay = delay + math.random(0, 999) / 1000
        self.next_tick_expected = self.now() + delay
        self.scheduler:scheduleIn(delay, task)
    end
end

function ReadReport:_tick(generation, task)
    -- Scheduler delays alone cannot distinguish reading from sleep; reports remain capped.
    if self.next_tick_expected then
        local delay = self.now() - self.next_tick_expected
        if delay > SUSPEND_EXCLUDE_THRESHOLD_SECONDS then
            log("info", "read report tick delayed beyond threshold:",
                "delay=", delay,
                "threshold=", SUSPEND_EXCLUDE_THRESHOLD_SECONDS,
                "note=", "no on_suspend event; watermark untouched")
        end
    end
    self.next_tick_expected = nil
    -- P2: wall-clock cost of this tick (ms) for on-device diagnosis of
    -- UI-loop freezes (failed ticks and slow ticks are logged below).
    local tick_started_us = time and time.now() or 0
    local ok, err = pcall(function()
        local proceed, book_id, position = self:_precheck()
        if not proceed then
            if self.watermark then
                self.watermark = math.max(self.watermark, self.now())
            end
            self:_schedule_next(generation, task)
            return
        end
        -- page-turn deconfliction. A report tick is pure UI-loop work
        -- (inline HTTP + book-record writes); firing it mid page-turn is what
        -- the user perceives as stutter. Postpone while pages are being
        -- turned, with a hard ceiling so continuous reading never starves
        -- the report.
        if self:_recent_page_update() then
            self:_schedule_next(generation, task, PAGE_DEFER_DELAY_SECONDS)
            return
        end
        -- S-03: never fabricate reading time after a wall-clock rollback
        -- (see _clock_rolled_back).
        if self:_clock_rolled_back() then
            log("warn", "clock rollback detected, skipping this report tick:",
                "now=", tostring(self.now()),
                "watermark=", tostring(self.watermark))
            self:_schedule_next(generation, task)
            return
        end
        -- Keep rechecking recovery without retaining paused reading time.
        if self.failure_streak_paused then
            log("info", "read report paused by failure streak, skipping send:",
                "consecutive_failures=", tostring(self.consecutive_failures or 0))
            self.watermark = self.now()
            self:_schedule_next(generation, task, FAILURE_STREAK_RECHECK_SECONDS)
            return
        end
        local allow_renewal = self:_renewal_allowed()
        local elapsed_seconds = self:_next_report_seconds()
        if elapsed_seconds == 0 then
            self:_schedule_next(generation, task)
            return
        end
        -- F-02 (2026-10-05 audit): the pipeline runs inline unconditionally —
        -- the K4 fork disabled subprocess support (S-13) and ~130 lines of
        -- unreachable job code are now gone with it. The inline freeze is
        -- bounded by the F-21 request deadlines plus the F-01 tick budget.
        -- F-01: the budget covers the pipeline only (precheck/page-defer are
        -- cheap); deadline is in the time.now() (µs) domain, nil when the
        -- time module is unavailable (tests).
        local tick_deadline
        if time and time.s then
            tick_deadline = time.now() + time.s(TICK_BUDGET_SECONDS)
        end
        local outcome = self:_run_pipeline(book_id, {
            allow_renewal = allow_renewal,
            position = position,
            elapsed_seconds = elapsed_seconds,
            deadline = tick_deadline,
        })
        -- P2: log every failed tick's cost (and slow successes >= 1s) so a
        -- crash.log session can quantify how long the UI loop froze and how
        -- many requests a failure actually burned (P0-3 validation).
        -- P0-B (2026-09-18, crash-report E5): time.now() runs at
        -- FTS_PRECISION=1e6, so the raw difference is MICROSECONDS. The old
        -- code labelled the raw difference "elapsed_ms" and compared it
        -- against 1000 (= 1 ms), marking every healthy ~170 ms tick as
        -- "slow" (105 INFO lines on 2026-09-17). Convert with time.to_ms()
        -- and compare in the SFT domain with time.s(1).
        -- F-09 (2026-10-05 audit): the variable is named tick_started_us —
        -- it holds the raw µs-domain timestamp (FTS_PRECISION=1e6); P0-B
        -- fixed the conversion but left the unit-in-name lying.
        if time then
            local duration = time.now() - tick_started_us
            local elapsed_ms = time.to_ms and time.to_ms(duration)
                or math.floor(duration / 1000 + 0.5)
            local slow_threshold = time.s and time.s(1) or 1000000
            if outcome and outcome.error_kind == "budget" then
                log("info", "read report tick budget exceeded, deferring remainder:",
                    "elapsed_ms=", tostring(elapsed_ms))
            elseif outcome and not outcome.accepted then
                log("warn", "read report tick failed:",
                    "elapsed_ms=", tostring(elapsed_ms),
                    "error_kind=", tostring(outcome.error_kind or "unknown"),
                    "error=", tostring(outcome.error or "unknown"))
            elseif duration >= slow_threshold then
                log("info", "read report tick slow:",
                    "elapsed_ms=", tostring(elapsed_ms))
            end
        end
        if outcome and (outcome.error_kind == "budget"
            or outcome.error_kind == "pacing") then
            -- No duration was sent; retry shortly, retaining the capped window.
            local delay = TICK_BUDGET_RECHECK_SECONDS
            if outcome.error_kind == "pacing" and PluginUtil
                and type(PluginUtil.pacing_wait_seconds) == "function" then
                delay = math.max(delay,
                    PluginUtil.pacing_wait_seconds(outcome.error) or 0)
            end
            self:_schedule_next(generation, task, delay)
            return
        end
        self:_apply_outcome(outcome)
        self:_schedule_next(generation, task, self:_next_tick_delay())
    end)
    if not ok then
        self.watermark = self.now()
        self:_set_error(err, "task", "read report task failed:")
        self:_schedule_next(generation, task)
    end
end

-- P0-3a helper: degraded per-request timeout while the report pipeline is
-- in a failure streak (see constants above). Returns nil (= client default
-- 8s) on healthy links. F-21: the client pairs a number timeout with
-- total = block * 2, so the degrade ladder is now bounded too.
function ReadReport:_request_timeout()
    local failures = self.consecutive_failures or 0
    if failures >= FAILURE_DEGRADE_DEEP_THRESHOLD then
        return FAILURE_DEGRADE_DEEP_TIMEOUT
    end
    if failures >= FAILURE_DEGRADE_THRESHOLD then
        return FAILURE_DEGRADE_TIMEOUT
    end
    return nil
end

-- F-01 (2026-10-05 audit): true when the tick's wall-clock budget is spent.
-- deadline is a time.now() (µs-domain) timestamp computed in _tick; nil
-- disables the check (upload path, non-KOReader test environments).
function ReadReport:_budget_exceeded(deadline)
    if not deadline or not time then
        return false
    end
    return time.now() >= deadline
end

-- S-03 (2026-09-05): wall-clock rollback guard. Domain math (the in-session
-- watermark) runs on os.time(); if the wall clock jumped backwards past the
-- watermark (NTP correction / manual adjust), reporting would fabricate
-- reading time — an anomaly the server can observe. The tick caller skips
-- sending; the watermark keeps the already-accumulated time.
function ReadReport:_clock_rolled_back()
    return self.watermark ~= nil and self.now() < self.watermark
end

-- Helper: true when the reader turned a page within the defer window.
-- The host injects get_last_page_update (main.lua -> reader_lifecycle's
-- onPageUpdate timestamp). Consecutive postponements are capped so a fast
-- continuous page-turner never starves the reading-time report.
function ReadReport:_recent_page_update()
    if type(self.get_last_page_update) ~= "function" then
        return false
    end
    local last = self.get_last_page_update()
    if not last or type(last) ~= "number" then
        return false
    end
    if self.now() - last < PAGE_DEFER_WINDOW_SECONDS then
        self._page_defers = (self._page_defers or 0) + 1
        if self._page_defers <= PAGE_DEFER_LIMIT then
            return true
        end
        self._page_defers = 0
    else
        self._page_defers = 0
    end
    return false
end

-- Parent-side gate before any network work. Returns true, book_id when a
-- report should be attempted. Must stay cheap: it runs on the UI loop.
function ReadReport:_precheck()
    local config = self:_config()
    if not config.enabled then
        self:stop("disabled")
        return false
    end
    if self.suspended then
        self:stop("suspend")
        return false
    end

    local book_id, title, source = self:resolve_target()
    if not book_id then
        self:stop(source)
        return false
    end
    if self.current_book_id and self.current_book_id ~= book_id then
        self:stop("document_changed")
        self:maybe_start("document_changed")
        return false
    end
    self.current_book_id = book_id
    self.current_book_title = title
    self.current_book_source = source

    if not self.settings:is_cookie_configured() then
        self:_set_error("cookie not configured", "authentication", "read report skipped:")
        return false
    end
    if not self.is_online() then
        self.state = "offline"
        self:_log_skip("offline")
        return false
    end
    if self.state == "offline" then
        self.watermark = math.max(self.watermark or self.now(), self.now())
        self.state = "waiting"
    end
    local position
    if type(self.position_provider) == "function" then
        local provided, reason, applies = self.position_provider(book_id)
        if applies and not provided then
            self.waiting_count = (self.waiting_count or 0) + 1
            if self.waiting_count < WAITING_LIMIT then
                self.state = "waiting_for_progress"
                self:_log_skip(reason or "progress_unverified")
                return false
            end
            -- Fall back to the context position instead of blocking real-time reports.
            self.waiting_count = 0
            log("warn", "progress verification unavailable for too long; "
                .. "reporting without a verified position")
        else
            self.waiting_count = 0
        end
        position = provided
    end
    return true, book_id, position
end

function ReadReport:_renewal_allowed()
    return self.now() - (self.last_renew_attempt or 0) >= RENEWAL_COOLDOWN_SECONDS
end

function ReadReport:_auth_fingerprint()
    local cookies = self.settings:get("cookies", {}) or {}
    local keys = {}
    for key in pairs(cookies) do
        keys[#keys + 1] = tostring(key)
    end
    table.sort(keys)
    local parts = {}
    for _i, key in ipairs(keys) do
        parts[#parts + 1] = key .. "=" .. tostring(cookies[key])
    end
    parts[#parts + 1] = "ticket=" .. tostring(self.settings:get("wr_ticket", ""))
    parts[#parts + 1] = "wrpa=" .. tostring(self.settings:get("wr_wrpa", ""))
    return table.concat(parts, ";")
end

function ReadReport:_context_fingerprint(book_id)
    local book = book_record(self.settings:get("books", {}), book_id) or {}
    local parts = {}
    for _i, field in ipairs(CONTEXT_FIELDS) do
        parts[#parts + 1] = field .. "=" .. tostring(book[field])
    end
    return table.concat(parts, ";")
end

-- ------------------------------------------------------------------
-- Outcome application (parent side)
-- ------------------------------------------------------------------

function ReadReport:_apply_outcome(outcome)
    if type(outcome) ~= "table" then
        self.watermark = self.now()
        self:_set_error("report job returned no result", "job", "read report job failed:")
        return false
    end
    if outcome.renew_attempted then
        self.last_renew_attempt = self.now()
    end
    -- B2: remember the last renewal classification (replaced on success;
    -- network/stale/expired on failure) so the UI can distinguish "link is
    -- down" from "scan QR to log in again" without re-deriving it.
    if outcome.renewal_status then
        self.last_renewal_status = outcome.renewal_status
    end
    if outcome.accepted then
        -- Drop overflow beyond the capped window instead of carrying an in-memory backlog.
        if self.watermark and (outcome.reported_seconds or 0) > 0 then
            self.watermark = self.now()
        end
        if outcome.position_used ~= nil then
            self.last_accepted_position = outcome.position_used
        end
        self:_record_success({ synckey = outcome.has_synckey and true or nil })
        return true
    end
    if outcome.error_kind == "budget" or outcome.error_kind == "pacing" then
        -- Pre-send context deferral / transport pacing is not a failed report;
        -- no HTTP request was made and the next window is still capped.
        return false
    end
    -- No offline persistence: a window whose outcome failed or stayed
    -- unconfirmed (transport failure) is discarded outright — the in-session
    -- baseline jumps to now, so the window is never replayed or re-sent by a
    -- later tick. A zero-second window (position-only uploads) leaves the
    -- baseline untouched: there is no window to drop, and the tick's
    -- accumulated time is still pending.
    if (outcome.reported_seconds or 0) > 0 then
        self.watermark = self.now()
    end
    -- A per-book fatal code stops this book's report loop immediately: the
    -- rejection is persistent, so every further tick would repeat it. The
    -- latch is cleared by start() when a different book is opened.
    if outcome.error_kind == "fatal_book" then
        local code = outcome.fatal_code or ErrorCodes.extract_code(outcome.error)
        self.blocked_book_id = self.current_book_id
        self.blocked_code = code
        self:_set_error(outcome.error or "unknown report failure",
            outcome.error_kind, outcome.error_prefix)
        log("warn", "read report stopped: server persistently rejected this book:",
            "book_id=", tostring(self.current_book_id),
            "code=", tostring(code))
        self:stop("server_code_" .. tostring(code))
        self.state = "blocked"
        return false
    end
    -- 2026-12-17: successful renewal is a recovery signal even when this
    -- window was rejected before the rotation. Reset the confirmation streak
    -- before _set_error counts the original auth-shaped failure; otherwise a
    -- transient -2012 followed by successful renewal can still latch.
    if outcome.renewal_status == "replaced" then
        self.auth_strikes = 0
        if self.session_expired then
            self.session_expired = false
            self.session_expired_at = nil
            if type(self.on_session_restored) == "function" then
                pcall(self.on_session_restored)
            end
        end
    end
    self:_set_error(outcome.error or "unknown report failure",
        outcome.error_kind or "error",
        outcome.error_prefix,
        { suppress_auth_strike = outcome.renewal_status == "replaced" })
    return false
end

function ReadReport:_context_snapshot(book)
    local snapshot = { book_id = book.book_id }
    for _i, field in ipairs(CONTEXT_FIELDS) do
        snapshot[field] = book[field]
    end
    return snapshot
end

function ReadReport:_persist_context(book_id, snapshot)
    local books = self.settings:get("books", {})
    local book = book_record(books, book_id) or { book_id = book_id }
    local changed = false
    -- Replace semantics, not merge: a refreshed context may legitimately
    -- clear session fields (notably pclts), and the old wholesale record
    -- overwrite dropped them too. JSON strips nils from the outcome, so a
    -- missing snapshot field means "cleared".
    for _i, field in ipairs(CONTEXT_FIELDS) do
        local value = snapshot[field]
        if book[field] ~= value then
            book[field] = value
            changed = true
        end
    end
    if not changed then
        return
    end
    book.book_id = book.book_id or book_id
    books[book_id] = book
    self.settings:set_book(book_id, book)
    self:_schedule_context_flush()
end

-- P0-3 helper: flag the reader context as stale so the next
-- ensure_context() rebuilds it via the normal TTL path (instead of firing
-- refresh+retry inside the current tick, which used to block the UI loop
-- with up to 5 extra requests). Implemented as an instance flag, not a
-- book-field write: mutating read_context_updated_at in the cached record
-- could be overwritten by _persist_context (upload path) before the next
-- tick rebuilds, silently cancelling the deferral.
function ReadReport:_mark_context_stale(book_id)
    self._context_stale = true
    self._context_stale_book = book_id
end

-- Coalesce context writes to avoid a full settings flush on every tick.
function ReadReport:_schedule_context_flush()
    self._context_flush_pending = true
    if self._context_flush_scheduled then return end
    self._context_flush_scheduled = true
    -- S-05 (2026-09-05): keep the closure reachable so stop() can unschedule.
    self._context_flush_fn = function()
        self._context_flush_scheduled = false
        self._context_flush_fn = nil
        if self._context_flush_pending then
            self._context_flush_pending = false
            pcall(function() self.settings:flush() end)
        end
    end
    self.scheduler:scheduleIn(30, self._context_flush_fn)
end

-- ------------------------------------------------------------------
-- Inline report pipeline
-- ------------------------------------------------------------------

-- Renewal prepares a later window; a rejected duration is never sent again.
function ReadReport:_run_pipeline(book_id, opts)
    opts = opts or {}
    -- F-01: tick budget (see constants). nil deadline = check disabled.
    local deadline = opts.deadline
    local outcome = { accepted = false, renew_attempted = false }
    outcome.reported_seconds = opts.elapsed_seconds or self:_interval()

    local context_ok, book = pcall(function()
        return self:ensure_context(book_id, false, deadline)
    end)
    if not context_ok then
        if tostring(book) == BUDGET_SENTINEL then
            -- Context work can be retried because no duration was sent.
            outcome.error = BUDGET_SENTINEL
            outcome.error_kind = "budget"
            return outcome
        end
        outcome.error = tostring(book)
        outcome.error_kind = "context"
        outcome.error_prefix = "read report context initialization failed:"
        return outcome
    end
    if self:_budget_exceeded(deadline) then
        outcome.error = BUDGET_SENTINEL
        outcome.error_kind = "budget"
        return outcome
    end
    local ok, result, http_code = pcall(function()
        return self:_send(
            book_id, book, opts.position, opts.elapsed_seconds, opts.force_position)
    end)
    outcome.book = self:_context_snapshot(book)
    local accepted, accepted_body = response_accepted(result, http_code)
    if ok and accepted then
        outcome.accepted = true
        outcome.has_synckey = type(accepted_body) == "table"
            and accepted_body.synckey ~= nil or false
        -- Remember the position the server just accepted: heartbeats stay
        -- position-less only while the live position matches this snapshot.
        outcome.position_used = {
            book_id = tostring(book_id),
            chapter_uid = book.chapter_uid,
            chapter_idx = book.chapter_idx,
            chapter_offset = book.chapter_offset,
            progress = book.progress,
        }
        return outcome
    end
    -- A pacing defer means NO HTTP request was sent. Treat it as a short
    -- scheduling signal, not a transport failure: do not advance the
    -- watermark, increment the failure streak, or reset link/session state.
    if not ok and PluginUtil and type(PluginUtil.is_pacing_wait_error) == "function"
        and PluginUtil.is_pacing_wait_error(result) then
        outcome.error = tostring(result)
        outcome.error_kind = "pacing"
        return outcome
    end
    local failure = ok and response_summary(self.client, result, http_code)
        or tostring(result)
    local failure_code = ErrorCodes.extract_code(failure)
    local failure_http_code
    if not ok then
        failure_http_code = tonumber(failure:match("HTTP (%d+)"))
        if failure_http_code then
            failure_code = failure_code or tonumber(failure:match("errcode=(-?%d+)"))
        end
        if not failure_http_code or (failure_code == nil
            and failure_http_code ~= 401 and failure_http_code ~= 403) then
            outcome.error = failure
            outcome.error_kind = "transport"
            outcome.error_prefix = "read report request failed:"
            return outcome
        end
    end

    -- A per-book fatal code (weread/lib/error_codes.lua) rejects the book
    -- itself: renewal and in-tick retries would repeat the same rejection.
    -- Short-circuit here; _apply_outcome stops this book's loop and latches
    -- the code for the status UI. Checked before the heartbeat latch — the
    -- rejection is about the book, not the payload shape.
    if failure_code ~= nil and ErrorCodes.is_fatal(failure_code) then
        outcome.error = failure
        outcome.error_kind = "fatal_book"
        outcome.fatal_code = failure_code
        outcome.error_prefix = "read report fatal book code:"
        return outcome
    end

    -- A position-less heartbeat the server refuses is latched off for THIS
    -- BOOK for the rest of the session (the next ticks for it send the
    -- web-reader-identical full payload; other books are unaffected). Skip
    -- renewal/retry for this tick — the window is not replayed in-tick.
    -- Auth-shaped rejections do NOT disable heartbeats: they say the session
    -- is broken, nothing about the payload shape.
    local auth_error = is_auth_error_body(result)
        or AUTH_ERROR_CODES[tostring(failure_code)] == true
        or failure_http_code == 401 or failure_http_code == 403
    if self._last_send_time_only and not auth_error then
        self.time_only_rejected_books[tostring(book_id)] = true
        outcome.error = failure
        outcome.error_kind = "server"
        outcome.error_prefix = "read report time_only heartbeat rejected:"
        return outcome
    end

    outcome.error = failure
    outcome.error_kind = auth_error and "auth" or "server"
    outcome.error_prefix = "read report server rejected:"
    if not opts.allow_renewal then
        self:_mark_context_stale(book_id)
        return outcome
    end
    if self:_budget_exceeded(deadline) then
        outcome.error = failure .. "; tick budget exceeded, deferring renewal"
        return outcome
    end

    local renew_ok, renew_result = pcall(function()
        outcome.renew_attempted = true
        return self.client:renew_cookie()
    end)
    if not renew_ok or not WeRead.is_success_response(renew_result) then
        -- B2 (2026-09-16, reMarkable official-client borrow): classify the
        -- renewal failure the way the official client's -2013 state machine
        -- does. Only the truly-expired class may demand a re-login; network
        -- and stale rejections keep the current credentials (the official
        -- STALE_SESSION_RESPONSE path stores whatever came back and backs
        -- off; a transport failure leaves credentials unknown-but-kept).
        -- renew_cookie raises on rejection, so the classified status rides
        -- in the error message ("Cookie renewal rejected (stale|expired):");
        -- a bare pcall failure (no such marker) is a transport failure.
        local renew_status = "network"
        if renew_ok and type(renew_result) == "table"
            and type(renew_result._renewal_outcome) == "table"
            and renew_result._renewal_outcome.status then
            renew_status = renew_result._renewal_outcome.status
        elseif not renew_ok then
            renew_status = tostring(renew_result):match(
                "Cookie renewal rejected %((%a+)%)") or "network"
        end
        outcome.renewal_status = renew_status
        outcome.error = failure .. "; renewal=" .. (renew_ok
            and response_summary(self.client, renew_result)
            or tostring(renew_result))
        if renew_status == "expired" then
            outcome.error_kind = "renewal_expired"
            outcome.error_prefix = "read report cookie renewal rejected (session expired, re-login required):"
        elseif renew_status == "stale" then
            outcome.error_kind = "renewal_stale"
            outcome.error_prefix = "read report cookie renewal rejected (kept current session):"
        else
            outcome.error_kind = "renewal_network"
            outcome.error_prefix = "read report cookie renewal failed (network, kept current session):"
        end
        return outcome
    end
    outcome.renewal_status = "replaced"
    -- 2026-12-17: a successful cookie replacement is a recovery signal.
    -- Do not let the ORIGINAL auth rejection count toward the expiry latch;
    -- the current window was discarded, but credentials are healthy again.
    self.auth_strikes = 0
    if self.session_expired then
        self.session_expired = false
        self.session_expired_at = nil
        if type(self.on_session_restored) == "function" then
            pcall(self.on_session_restored)
        end
    end
    self:_mark_context_stale(book_id)
    return outcome
end

-- Inline (blocking) report used when subprocess support is unavailable.
function ReadReport:report_once()
    local proceed, book_id, position = self:_precheck()
    if not proceed then
        return false
    end
    local outcome = self:_run_pipeline(book_id, {
        allow_renewal = self:_renewal_allowed(),
        position = position,
    })
    return self:_apply_outcome(outcome)
end

-- ------------------------------------------------------------------
-- Report context
-- ------------------------------------------------------------------

function ReadReport:_merge_remote_progress(book_id, book)
    local ok, result = pcall(function()
        return self.client:get_progress(book_id)
    end)
    if not ok or type(result) ~= "table" then
        return
    end
    local remote = type(result.book) == "table" and result.book or result
    book.progress = tonumber(remote.progress) or tonumber(book.progress) or 0
    book.chapter_uid = remote.chapterUid or remote.chapterId or remote.chapter_uid or book.chapter_uid
    book.chapter_idx = tonumber(remote.chapterIdx or remote.chapterIndex or remote.chapter_idx)
        or tonumber(book.chapter_idx)
    book.chapter_offset = tonumber(remote.chapterOffset or remote.chapterPos or remote.offset)
        or tonumber(book.chapter_offset) or 0
    book.summary = remote.summary or book.summary or ""
end

-- Build (and refresh when stale) the reader context on the given book
-- record. Performs network I/O; never persists settings.
function ReadReport:_build_context(book_id, force, book, deadline)
    book.book_id = book.book_id or book.bookId or book_id
    book.reader_url = WeRead.reader_url(book_id)

    -- BookStore never persists the chapter list, so a freshly loaded record
    -- has no chapters. Restore them from the on-disk catalog cache (and the
    -- SQLite library_db when available) first; otherwise the TTL check below
    -- can never pass and every report would refetch the whole reader page.
    if type(book.chapters) ~= "table" or #book.chapters == 0 then
        Content.load_catalog_cache(self.client, self.settings, book)
    end
    if type(book.chapters) ~= "table" or #book.chapters == 0 then
        -- v4.0 (2.5): SQLite double-storage fallback before hitting the
        -- network (upstream library_db integration).
        local db = self.library_db
        local db_chapters = db and db:getChapters(book_id) or nil
        if type(db_chapters) == "table" and #db_chapters > 0 then
            book.chapters = db_chapters
        end
    end

    local age = self.now() - (tonumber(book.read_context_updated_at) or 0)
    local ready = tostring(book.psvts or "") ~= ""
        and book.chapter_uid ~= nil
        and type(book.chapters) == "table" and #book.chapters > 0
        and book.read_session_id == self.session_id
        -- P0-3: a rejected report flagged the context stale; force a rebuild
        -- even inside the TTL window so the deferred refresh actually happens
        -- on the next tick.
        and not self._context_stale
    if not force and ready and age < CONTEXT_TTL_SECONDS then
        return book
    end

    Content.ensure_reader_state(self.client, book)
    if book.pclts == nil or book.pclts == "" or tonumber(book.pclts) == 0 then
        book.pclts = WeRead.e(self.now())
    end
    book.read_session_entered_at = nil
    book.read_session_id = self.session_id
    -- F-01: budget checks between the rebuild's network steps. Tripping
    -- raises the BUDGET_SENTINEL (never a plain error): _run_pipeline
    -- converts it into a "budget" outcome so the breaker never sees it.
    if self:_budget_exceeded(deadline) then
        error(BUDGET_SENTINEL, 0)
    end
    if force or type(book.chapters) ~= "table" or #book.chapters == 0 then
        local chapters = Content.fetch_catalog(self.client, book)
        local cache_ok, cache_err = Content.save_catalog_cache(
            self.client, self.settings, book, chapters)
        if not cache_ok then
            log("warn", "save chapter catalog cache failed:", tostring(cache_err))
        end
        -- v4.0 (2.5): mirror into the SQLite library_db so the offline
        -- fallback above can serve it on later sessions.
        -- P1-1 (2026-08-26 翻页卡滞修复): defer the SQLite mirror write out
        -- of the tick's critical path — putChapters opens the DB, runs schema
        -- PRAGMAs and inserts one row per chapter (hundreds of rows on large
        -- books), which blocked the UI loop for 0.5-2s. The on-disk catalog
        -- JSON written above is the authoritative cache; SQLite is only a
        -- secondary mirror, so a one-event-loop defer is safe.
        if self.library_db then
            self.scheduler:scheduleIn(0.1, function()
                pcall(function() self.library_db:putChapters(book_id, chapters) end)
            end)
        end
        book.chapters = chapters
    end
    if self:_budget_exceeded(deadline) then
        error(BUDGET_SENTINEL, 0)
    end
    self:_merge_remote_progress(book_id, book)

    local selected
    for _i, chapter in ipairs(book.chapters or {}) do
        if tostring(chapter.chapterUid or "") == tostring(book.chapter_uid or "") then
            selected = chapter
            break
        end
    end
    selected = selected or Content.first_readable_chapter(book.chapters)
    if not selected then
        error("no readable chapter found for report context")
    end
    book.chapter_uid = selected.chapterUid or book.chapter_uid
    book.chapter_idx = tonumber(selected.chapterIdx) or tonumber(book.chapter_idx) or 0
    book.app_id = book.app_id or WeRead.web_app_id()
    book.read_context_updated_at = self.now()
    if tostring(book.psvts or "") == "" or book.chapter_uid == nil then
        error("reader context is incomplete")
    end
    return book
end

function ReadReport:ensure_context(book_id, force, deadline)
    book_id = tostring(book_id or "")
    if book_id == "" then
        error("missing book id")
    end
    if not self.settings:is_cookie_configured() then
        error("cookie not configured")
    end

    local books = self.settings:get("books", {})
    local existing = book_record(books, book_id)
    local book = existing or {
        book_id = book_id,
        title = self.current_book_title or book_id,
    }
    -- snapshot the persisted fields before
    -- building so an unchanged context (the common case for a 30s tick
    -- inside the TTL window) skips the full book-record write + settings
    -- flush that used to run unconditionally on every tick.
    local before = existing and self:_context_snapshot(existing) or nil
    self:_build_context(book_id, force, book, deadline)
    -- P0-3: any rebuild (fresh or forced) clears the stale flag; the
    -- deferred refresh has now happened (whichever book it was for).
    self._context_stale = false
    self._context_stale_book = nil
    if self._no_persist then
        -- Forked child: the parent persists the context from the outcome.
        return book
    end
    books[book_id] = book
    if before then
        local changed = false
        for _i, field in ipairs(CONTEXT_FIELDS) do
            if before[field] ~= book[field] then
                changed = true
                break
            end
        end
        if not changed then
            return book
        end
    end
    -- single-record write instead of rewriting every book's JSONs.
    self.settings:set_book(book_id, book)
    self:_schedule_context_flush()
    return book
end

local function apply_position(book, position)
    if type(position) ~= "table" then return book end
    book.chapter_uid = position.chapter_uid or book.chapter_uid
    book.chapter_idx = tonumber(position.chapter_idx) or tonumber(book.chapter_idx) or 0
    book.chapter_offset = tonumber(position.chapter_offset)
        or tonumber(book.chapter_offset) or 0
    book.progress = tonumber(position.percent or position.progress)
        or tonumber(book.progress) or 0
    book.summary = position.summary or book.summary or ""
    return book
end

function ReadReport:build_payload(book_id, elapsed_seconds, book, position, time_only)
    book = book or self:ensure_context(book_id, false)
    apply_position(book, position)
    return WeRead.make_read_payload{
        book_id = book_id,
        chapter_uid = book.chapter_uid,
        chapter_idx = tonumber(book.chapter_idx) or 0,
        chapter_offset = tonumber(book.chapter_offset) or 0,
        progress = tonumber(book.progress) or 0,
        summary = book.summary or "",
        elapsed_seconds = elapsed_seconds,
        app_id = book.app_id or WeRead.web_app_id(),
        psvts = book.psvts,
        pclts = book.pclts,
        token = book.token,
        -- time_only heartbeat: omits c/ci/co/sm/pr (see _send).
        time_only = time_only == true,
    }
end

-- True when the live position is indistinguishable from the last accepted
-- report: same chapter, offset within a page-rounding step, progress within
-- display noise (font resizes move the percent without a page event).
function ReadReport:_position_unchanged(book)
    local last = self.last_accepted_position
    if type(last) ~= "table" or last.book_id == nil or book.book_id == nil then
        return false
    end
    return tostring(last.book_id) == tostring(book.book_id)
        and tostring(last.chapter_uid or "") == tostring(book.chapter_uid or "")
        and math.abs((tonumber(last.chapter_offset) or 0)
            - (tonumber(book.chapter_offset) or 0)) <= 1
        and math.abs((tonumber(last.progress) or 0)
            - (tonumber(book.progress) or 0)) <= 0.05
end

function ReadReport:_send(book_id, book, position, elapsed_seconds, force_position)
    self._last_send_time_only = false
    apply_position(book, position)
    if book.pclts == nil or book.pclts == "" or tonumber(book.pclts) == 0 then
        book.pclts = WeRead.e(self.now())
    end
    if book.read_session_id ~= self.session_id then
        book.read_session_id = self.session_id
        book.read_session_entered_at = nil
    end
    if not book.read_session_entered_at then
        local enter_payload = WeRead.make_enter_read_payload{
            book_id = book_id,
            chapter_uid = book.chapter_uid,
            chapter_idx = tonumber(book.chapter_idx) or 0,
            chapter_offset = tonumber(book.chapter_offset) or 0,
            progress = tonumber(book.progress) or 0,
            summary = book.summary or "",
            app_id = book.app_id or WeRead.web_app_id(),
            psvts = book.psvts,
            pclts = book.pclts,
        }
        local enter_result, enter_code = self.client:report_read(
            enter_payload,
            book.reader_url or WeRead.reader_url(book_id),
            self:_request_opts()
        )
        if not response_accepted(enter_result, enter_code) then
            return enter_result, enter_code
        end
        book.read_session_entered_at = self.now()
        book.read_session_id = self.session_id
    end
    -- Heartbeat discipline: when the host enables it
    -- (read_report.time_only_enabled, default false for server-side
    -- compatibility) and the live position matches the last accepted
    -- report, the tick sends a position-less heartbeat (time_only) instead
    -- of re-reporting an unchanged position; a changed position reports in
    -- full. A book whose heartbeat the server once refused keeps the full
    -- payload for the rest of the session.
    local time_only = force_position ~= true
        and self:_config().time_only_enabled == true
        and not self.time_only_rejected_books[tostring(book_id)]
        and self:_position_unchanged(book) == true
    self._last_send_time_only = time_only
    local payload = self:build_payload(
        book_id,
        elapsed_seconds == nil and self:_interval() or elapsed_seconds,
        book,
        position,
        time_only
    )
    -- P0-3a: pass the degraded timeout (nil on healthy links = client 8s).
    return self.client:report_read(payload,
        book.reader_url or WeRead.reader_url(book_id),
        self:_request_opts())
end

-- P0-3a helper: request options carrying the degraded timeout when the
-- report pipeline is in a failure streak.
function ReadReport:_request_opts()
    local timeout = self:_request_timeout()
    if timeout then
        return { timeout = timeout }
    end
    return nil
end

-- Despite its name, this API completes inline and leaves duration accounting untouched.
function ReadReport:upload_position_async(book_id, position, elapsed_seconds, on_complete)
    local outcome = self:_run_pipeline(tostring(book_id), {
        allow_renewal = self:_renewal_allowed(),
        position = position,
        elapsed_seconds = elapsed_seconds or 0,
        force_position = true,
    })
    if outcome.renew_attempted then
        self.last_renew_attempt = self.now()
    end
    if outcome.accepted and outcome.position_used ~= nil then
        self.last_accepted_position = outcome.position_used
    end
    if type(outcome.book) == "table" then
        pcall(function() self:_persist_context(tostring(book_id), outcome.book) end)
    end
    if type(on_complete) == "function" then
        pcall(on_complete, outcome.accepted == true, outcome)
    end
    return outcome.accepted == true, outcome
end

return ReadReport
