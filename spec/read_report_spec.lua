-- Unit tests for the pure scheduling/state logic in
-- weread/lib/read_report.lua. KOReader modules (ui/time, ffi/util) and the
-- heavy lib modules are stubbed via package.preload; only the state machine
-- (backoff, tick pacing, in-session window accounting, rollback guard,
-- discard-on-failure) is exercised.
package.preload["weread.lib.content"] = function()
    return {}
end
package.preload["weread.lib.protocol"] = function()
    return {}
end
package.preload["weread.lib.i18n"] = function()
    return { tr = function(text) return text end }
end
package.preload["ffi/util"] = function()
    return { template = function(text) return text end }
end

local ReadReport = require("weread.lib.read_report")

-- Builds a ReadReport wired to an in-memory scheduler + settings stub.
-- Returns the instance and a harness for inspecting/stepping state.
local function new_report(config_overrides)
    local scheduled = {}
    local scheduler = {
        scheduleIn = function(_self, delay, fn)
            table.insert(scheduled, { delay = delay, fn = fn })
        end,
        unschedule = function(_self, fn)
            for i, item in ipairs(scheduled) do
                if item.fn == fn then
                    table.remove(scheduled, i)
                    return
                end
            end
        end,
    }
    local now = 1000000
    local online = true
    local config = {
        enabled = true,
        mode = "manual",
        book_id = "B1",
        interval_seconds = 60,
    }
    if config_overrides then
        for key, value in pairs(config_overrides) do config[key] = value end
    end
    local settings = {
        get = function(_self, key, default)
            if key == "read_report" then return config end
            return default
        end,
        set = function() end,
        flush = function() end,
        is_cookie_configured = function() return true end,
    }
    local report = ReadReport:new{
        settings = settings,
        client = {},
        scheduler = scheduler,
        get_document = function() return {} end,
        detect_book = function() return "B1" end,
        is_online = function() return online end,
        now = function() return now end,
    }
    return report, {
        scheduled = scheduled,
        config = config,
        set_now = function(value) now = value end,
        get_now = function() return now end,
        set_online = function(value) online = value end,
    }
end

describe("ReadReport backoff pacing (R-C / S-12)", function()
    it("uses the normal interval when healthy", function()
        local report = new_report()
        assert.equals(60, report:_interval())
        assert.equals(60, report:_next_tick_delay())
    end)

    it("ramps 30s then 60s on the first failures (backoff cap 60s)", function()
        local report = new_report()
        report.consecutive_failures = 1
        assert.equals(30, report:_next_tick_delay())
        report.consecutive_failures = 2
        assert.equals(60, report:_next_tick_delay())
        report.consecutive_failures = 3
        assert.equals(60, report:_next_tick_delay())
    end)

    it("stretches to 120s once the failure streak is sustained (S-12)", function()
        local report = new_report()
        report.consecutive_failures = 4
        assert.equals(120, report:_next_tick_delay())
        report.consecutive_failures = 9
        assert.equals(120, report:_next_tick_delay())
    end)

    it("keeps the steady interval regardless of an unreported gap", function()
        -- No backlog-drain cadence exists any more: a healthy tick always
        -- waits the full interval, whatever the in-session clock says.
        local report, harness = new_report()
        report:start("test")
        harness.set_now(harness.get_now() + 3600)
        assert.equals(60, report:_next_tick_delay())
        report:stop("test")
    end)
end)

describe("ReadReport._next_report_seconds", function()
    it("caps a single report at the 60s window", function()
        local report, harness = new_report()
        report:start("test")
        harness.set_now(harness.get_now() + 3600)
        assert.equals(60, report:_next_report_seconds())
        report:stop("test")
    end)

    it("shrinks the window when the tick fires early (page-defer recheck)", function()
        local report, harness = new_report()
        report:start("test")
        harness.set_now(harness.get_now() + 5)
        assert.equals(5, report:_next_report_seconds())
        report:stop("test")
    end)

    it("never reports a negative or over-long rt", function()
        local report, harness = new_report()
        report:start("test")
        harness.set_now(harness.get_now() - 500) -- clock in the "past"
        local seconds = report:_next_report_seconds()
        assert.is_true(seconds >= 0 and seconds <= 60)
        report:stop("test")
    end)
end)

describe("ReadReport clock rollback guard (S-03)", function()
    it("trips only when the clock moved behind the watermark", function()
        local report, harness = new_report()
        report:start("test")
        assert.is_false(report:_clock_rolled_back())
        report.watermark = harness.get_now() + 10
        assert.is_true(report:_clock_rolled_back())
        report.watermark = harness.get_now() - 10
        assert.is_false(report:_clock_rolled_back())
        report.watermark = nil
        assert.is_false(report:_clock_rolled_back())
        report:stop("test")
    end)
end)

describe("ReadReport teardown (S-05)", function()
    it("unschedules the coalesced context-flush timer on stop()", function()
        local report, harness = new_report()
        report:start("test")
        local scheduled_before = #harness.scheduled
        report:_schedule_context_flush()
        assert.is_true(#harness.scheduled > scheduled_before) -- flush timer live
        local flush_fn = report._context_flush_fn
        assert.is_not_nil(flush_fn)
        report:stop("test")
        assert.is_nil(report._context_flush_fn)
        for _, item in ipairs(harness.scheduled) do
            assert.not_equal(flush_fn, item.fn) -- no flush timer left behind
        end
    end)
end)

-- P1-C (2026-09-18, crash-report E1/E2): expired-session surfacing.
describe("ReadReport session-expiry surfacing (P1-C)", function()
    it("latches session_expired once and fires the host callback once", function()
        local report = new_report()
        local fired = 0
        report.on_session_expired = function() fired = fired + 1 end
        report:_set_error("errCode=-2012 (登录超时)", "auth", "rejected:")
        report:_set_error("errCode=-2012 (登录超时)", "auth", "rejected:")
        assert.is_true(report.session_expired)
        assert.equals(1, fired) -- one-shot per expiry episode
        assert.equals("auth", report.last_error_kind)
    end)

    it("treats renewal_expired and authentication as session-shaped", function()
        local report = new_report()
        report:_set_error("renewal rejected", "renewal_expired", "x:")
        report:_set_error("renewal rejected", "renewal_expired", "x:")
        assert.is_true(report.session_expired)
        report.session_expired = false
        report.auth_strikes = 0
        report:_set_error("cookie not configured", "authentication", "x:")
        report:_set_error("cookie not configured", "authentication", "x:")
        assert.is_true(report.session_expired)
    end)

    it("does not latch session_expired on transport failures", function()
        local report = new_report()
        report:_set_error("timeout", "transport", "x:")
        assert.is_false(report.session_expired)
        assert.is_false(report:status().session_expired)
    end)

    -- 2026-12-05 hardening: a single -2012 can be transient (the K4 fired
    -- twice, then succeeded ~1 minute later with no re-login). Do not show
    -- the "re-login required" footer hint until a SECOND consecutive
    -- auth-shaped failure confirms it. The failed window is still discarded.
    it("waits for a second consecutive auth failure before latching", function()
        local report = new_report()
        local fired = 0
        report.on_session_expired = function() fired = fired + 1 end
        report:_set_error("errCode=-2012 (登录超时)", "auth", "x:")
        assert.is_false(report.session_expired, "first failure must not latch")
        assert.equals(0, fired)
        assert.equals(1, report.auth_strikes or 0)
        report:_set_error("errCode=-2012 (登录超时)", "renewal_expired", "x:")
        assert.is_true(report.session_expired, "second consecutive failure latches")
        assert.equals(1, fired)
    end)

    it("resets the auth confirmation streak on success or a non-auth failure", function()
        local report = new_report()
        report:_set_error("errCode=-2012", "auth", "x:")
        assert.equals(1, report.auth_strikes or 0)
        report:_record_success({ synckey = true })
        assert.equals(0, report.auth_strikes or 0)
        report:_set_error("errCode=-2012", "auth", "x:")
        report:_set_error("closed", "transport", "x:")
        assert.equals(0, report.auth_strikes or 0)
        assert.is_false(report.session_expired)
    end)

    it("clears session_expired on an accepted report", function()
        local report = new_report()
        report:_set_error("errCode=-2012", "auth", "x:")
        report:_set_error("errCode=-2012", "renewal_expired", "x:")
        assert.is_true(report.session_expired)
        report:_record_success({ synckey = true })
        assert.is_false(report.session_expired)
    end)

    it("exposes the breaker and session state via status()", function()
        local report = new_report()
        report:_set_error("reset by peer", "transport", "x:")
        local st = report:status()
        assert.is_false(st.session_expired)
        assert.is_false(st.failure_streak_paused)
    end)
end)

-- P1-C §六·3 (2026-09-18): edge-triggered session-restore callback that
-- drives the footer login-hint teardown (main.lua on_session_restored).
describe("ReadReport session-restore callback (P1-C §六·3)", function()
    it("fires exactly once on the expired -> healthy transition", function()
        local report = new_report()
        local fired = 0
        report.on_session_restored = function() fired = fired + 1 end
        report:_set_error("errCode=-2012", "auth", "x:")
        report:_set_error("errCode=-2012", "renewal_expired", "x:")
        assert.is_true(report.session_expired)
        report:_record_success({ synckey = true })
        assert.equals(1, fired)
        assert.is_false(report.session_expired)
    end)

    it("does not fire when the session was never expired", function()
        local report = new_report()
        local fired = 0
        report.on_session_restored = function() fired = fired + 1 end
        report:_record_success({ synckey = true })
        assert.equals(0, fired)
    end)

    it("does not fire again on subsequent successes within one episode", function()
        local report = new_report()
        local fired = 0
        report.on_session_restored = function() fired = fired + 1 end
        report:_set_error("errCode=-2012", "auth", "x:")
        report:_set_error("errCode=-2012", "renewal_expired", "x:")
        report:_record_success({ synckey = true })
        report:_record_success({ synckey = true })
        assert.equals(1, fired)
    end)

    it("survives a callback error (pcall-guarded at the call site)", function()
        local report = new_report()
        report.on_session_restored = function() error("host teardown boom") end
        report:_set_error("errCode=-2012", "auth", "x:")
        assert.has_no_errors(function()
            report:_record_success({ synckey = true })
        end)
        assert.is_false(report.session_expired)
    end)
end)

-- P2-F (2026-09-18, crash-report E1): failure-streak circuit breaker.
describe("ReadReport failure-streak breaker (P2-F)", function()
    it("pauses after 6 consecutive transport/auth failures", function()
        local report = new_report()
        for _i = 1, 5 do
            report:_set_error("timeout", "transport", "x:")
        end
        assert.is_false(report.failure_streak_paused) -- limit is 6
        report:_set_error("Address family not supported by protocol",
            "transport", "x:")
        assert.is_true(report.failure_streak_paused)
        assert.is_true(report:status().failure_streak_paused)
    end)

    it("pauses on auth-shaped streaks as well", function()
        local report = new_report()
        for _i = 1, 6 do
            report:_set_error("errCode=-2012", "auth", "x:")
        end
        assert.is_true(report.failure_streak_paused)
    end)

    it("does not pause on plain server rejections", function()
        local report = new_report()
        for _i = 1, 10 do
            report:_set_error("succ=0", "server", "x:")
        end
        assert.is_false(report.failure_streak_paused)
    end)

    it("re-arms via reset_failure_streak (network recovery / re-login)", function()
        local report = new_report()
        for _i = 1, 6 do
            report:_set_error("timeout", "transport", "x:")
        end
        assert.is_true(report.failure_streak_paused)
        report:reset_failure_streak("network_connected")
        assert.equals(0, report.consecutive_failures)
        assert.is_false(report.failure_streak_paused)
        assert.is_false(report:status().failure_streak_paused)
    end)

    it("a fresh start() re-arms the breaker", function()
        local report = new_report()
        for _i = 1, 6 do
            report:_set_error("timeout", "transport", "x:")
        end
        assert.is_true(report.failure_streak_paused)
        report:start("test")
        assert.is_false(report.failure_streak_paused)
        report:stop("test")
    end)
end)

-- F-06 (2026-10-05 audit): auth-shaped failure pauses survive a
-- network-connected reset (a dead session does not heal with Wi-Fi); only
-- re-login or a fresh start clears them.
describe("ReadReport auth pause survives network recovery (F-06)", function()
    local NOW = 1000000

    local function make_report()
        local config = {
            enabled = true, mode = "auto", book_id = "", book_title = "",
            interval_seconds = 30, report_on_open = true,
        }
        return ReadReport:new{
            settings = {
                get = function(_self, key, default)
                    if key == "read_report" then return config end
                    return default
                end,
                set = function() end,
                flush = function() end,
                is_cookie_configured = function() return true end,
            },
            client = {},
            scheduler = { scheduleIn = function() end, unschedule = function() end },
            get_document = function() return {} end,
            detect_book = function() return "B1" end,
            now = function() return NOW end,
        }
    end

    it("keeps an auth pause on network_connected, clears on relogin", function()
        local report = make_report()
        report:_set_error("errCode=-2012 登录超时", "auth", "test:")
        report:_set_error("errCode=-2012 登录超时", "auth", "test:")
        assert.is_true(report.session_expired)
        report:reset_failure_streak("network_connected")
        assert.equals(2, report.consecutive_failures) -- kept
        assert.is_true(report.session_expired)
        report:reset_failure_streak("relogin")
        assert.equals(0, report.consecutive_failures)
        assert.is_false(report.session_expired)
    end)

    it("still clears a transport pause on network_connected", function()
        local report = make_report()
        report:_set_error("timeout", "transport", "test:")
        assert.equals(1, report.consecutive_failures)
        report:reset_failure_streak("network_connected")
        assert.equals(0, report.consecutive_failures)
    end)
end)

-- 2026-11-10 (device K5): a QR re-login clears the expired-session latch in
-- reset_failure_streak, so the accepted-report edge in _record_success can
-- never fire afterwards (was_session_expired is already false) — the
-- persisted footer hint stayed stuck forever. A re-login is a known recovery
-- signal and must fire the restore edge itself.
describe("ReadReport relogin restore edge (2026-11-10 footer-stuck fix)", function()
    it("reset_failure_streak('relogin') clears the latch AND fires on_session_restored once", function()
        local report = new_report()
        local restored = 0
        report.on_session_restored = function() restored = restored + 1 end
        report:_set_error("errCode=-2012", "auth", "x:")
        report:_set_error("errCode=-2012", "renewal_expired", "x:")
        assert.is_true(report.session_expired)
        report:reset_failure_streak("relogin")
        assert.is_false(report.session_expired)
        assert.equals(1, restored)
    end)

    it("a relogin with no latched expired-state fires nothing", function()
        local report = new_report()
        local restored = 0
        report.on_session_restored = function() restored = restored + 1 end
        report:reset_failure_streak("relogin")
        assert.is_false(report.session_expired)
        assert.equals(0, restored)
    end)
end)

-- Window accounting: the in-session baseline advances only on accepted
-- reports. A window whose outcome failed or stayed unconfirmed (transport
-- failure — the request may have committed even though no response arrived)
-- is discarded outright: never persisted, replayed, or re-sent. A budget
-- outcome (nothing was sent) and a zero-second window (position-only
-- uploads) leave the baseline untouched.
describe("ReadReport window discard on failure", function()
    it("advances the baseline by the accepted amount", function()
        local report, harness = new_report()
        report:start("test")
        harness.set_now(harness.get_now() + 60)
        report:_apply_outcome({
            accepted = true,
            reported_seconds = 60,
            has_synckey = true,
        })
        assert.equals(harness.get_now(), report.watermark)
        report:stop("test")
    end)

    it("discards the window on a transport failure", function()
        local report, harness = new_report()
        report:start("test")
        harness.set_now(harness.get_now() + 60)
        report:_apply_outcome({
            accepted = false,
            error_kind = "transport",
            error = "closed",
            reported_seconds = 60,
        })
        -- The unconfirmed window is dropped: the baseline jumps to now, so
        -- no later tick can replay or re-send it.
        assert.equals(harness.get_now(), report.watermark)
        assert.equals(1, report.consecutive_failures) -- breaker/backoff honest
        report:stop("test")
    end)

    it("discards the window on a server rejection", function()
        local report, harness = new_report()
        report:start("test")
        harness.set_now(harness.get_now() + 60)
        report:_apply_outcome({
            accepted = false,
            error_kind = "server",
            error = "rejected",
            reported_seconds = 60,
        })
        assert.equals(harness.get_now(), report.watermark)
        report:stop("test")
    end)

    it("keeps the baseline on a budget outcome (nothing was sent)", function()
        local report, harness = new_report()
        report:start("test")
        harness.set_now(harness.get_now() + 60)
        report:_apply_outcome({
            accepted = false,
            error_kind = "budget",
            error = "weread tick budget exceeded",
            reported_seconds = 60,
        })
        assert.equals(harness.get_now() - 60, report.watermark)
        assert.equals(0, report.consecutive_failures)
        report:stop("test")
    end)

    it("keeps the baseline when a zero-second upload fails", function()
        local report, harness = new_report()
        report:start("test")
        harness.set_now(harness.get_now() + 60)
        report:_apply_outcome({
            accepted = false,
            error_kind = "server",
            error = "rejected",
            reported_seconds = 0, -- position-only upload carries no window
        })
        assert.equals(harness.get_now() - 60, report.watermark)
        report:stop("test")
    end)

    it("keeps the baseline when a zero-second upload succeeds", function()
        local report, harness = new_report()
        report:start("test")
        harness.set_now(harness.get_now() + 60)
        report:_apply_outcome({ accepted = true, reported_seconds = 0 })
        assert.equals(harness.get_now() - 60, report.watermark)
        report:stop("test")
    end)

    it("no longer exposes backlog/uncertain fields in status()", function()
        local report, harness = new_report()
        report:start("test")
        harness.set_now(harness.get_now() + 60)
        report:_apply_outcome({
            accepted = false,
            error_kind = "transport",
            error = "closed",
            reported_seconds = 60,
        })
        local st = report:status()
        assert.is_nil(st.backlog_seconds)
        assert.is_nil(st.uncertain_count)
        assert.is_nil(st.residual_backlog_seconds)
        report:stop("test")
    end)
end)

describe("ReadReport real-time window boundaries", function()
    local function recording_report()
        local report, harness = new_report()
        local sends = {}
        report._run_pipeline = function(_self, _book_id, options)
            sends[#sends + 1] = options.elapsed_seconds
            return { accepted = true, reported_seconds = options.elapsed_seconds }
        end
        report:start("test")
        return report, harness, sends
    end

    it("reports zero when no time elapsed or the clock moved backwards", function()
        local report, harness = new_report()
        report:start("test")
        assert.equals(0, report:_next_report_seconds())
        harness.set_now(harness.get_now() - 1)
        assert.equals(0, report:_next_report_seconds())
        report:stop("test")
    end)

    it("does not send an empty or duplicate tick", function()
        local report, harness, sends = recording_report()
        report.task()
        assert.equals(0, #sends)
        harness.set_now(harness.get_now() + 60)
        report.task()
        report.task()
        assert.same({ 60 }, sends)
        report:stop("test")
    end)

    it("drops overflow after a capped report instead of draining it on a short tick", function()
        local report, harness, sends = recording_report()
        harness.set_now(harness.get_now() + 3600)
        report.task()
        harness.set_now(harness.get_now() + 5)
        report.task()
        assert.same({ 60, 5 }, sends)
        report:stop("test")
    end)

    it("starts a fresh window on recovery from an offline tick", function()
        local report, harness, sends = recording_report()
        harness.set_online(false)
        harness.set_now(harness.get_now() + 300)
        report.task()
        harness.set_online(true)
        harness.set_now(harness.get_now() + 60)
        report.task()
        assert.equals(0, #sends)
        harness.set_now(harness.get_now() + 5)
        report.task()
        assert.same({ 5 }, sends)
        report:stop("test")
    end)

    it("discards paused time when the failure breaker is reset", function()
        local report, harness, sends = recording_report()
        for _i = 1, 6 do report:_set_error("timeout", "transport", "test:") end
        harness.set_now(harness.get_now() + 300)
        report.task()
        harness.set_now(harness.get_now() + 20)
        report:reset_failure_streak("network_connected")
        harness.set_now(harness.get_now() + 5)
        report.task()
        assert.same({ 5 }, sends)
        report:stop("test")
    end)

    it("discards a window if the pipeline raises after attempting the report", function()
        local report, harness = new_report()
        report._run_pipeline = function() error("outcome unavailable") end
        report:start("test")
        harness.set_now(harness.get_now() + 60)
        report.task()
        harness.set_now(harness.get_now() + 5)
        assert.equals(5, report:_next_report_seconds())
        report:stop("test")
    end)

    it("discards a window if the pipeline returns no outcome", function()
        local report, harness = new_report()
        report._run_pipeline = function() return nil end
        report:start("test")
        harness.set_now(harness.get_now() + 60)
        report.task()
        harness.set_now(harness.get_now() + 5)
        assert.equals(5, report:_next_report_seconds())
        report:stop("test")
    end)

    it("does not reuse time from a stopped or suspended session", function()
        local report, harness = new_report()
        report:start("test")
        harness.set_now(harness.get_now() + 45)
        report:on_suspend()
        harness.set_now(harness.get_now() + 3600)
        report:on_resume()
        harness.set_now(harness.get_now() + 5)
        assert.equals(5, report:_next_report_seconds())
        report:stop("test")
    end)
end)

-- BUG-09 (2026-12-13): host-injected callbacks must survive construction.
describe("ReadReport constructor host callbacks (BUG-09)", function()
    it("stores get_last_page_update for page-turn deconfliction", function()
        local called = 0
        local report = ReadReport:new{
            settings = { get = function() return {} end, set = function() end,
                flush = function() end },
            client = {}, scheduler = { scheduleIn = function() end,
                unschedule = function() end },
            get_document = function() return {} end,
            detect_book = function() return "B1" end,
            get_last_page_update = function() called = called + 1; return 42 end,
        }
        assert.is_function(report.get_last_page_update)
        assert.equals(42, report:get_last_page_update())
        assert.equals(1, called)
    end)
end)

-- BUG-11 (2026-12-13): process-wide owner must hand over cleanly.
describe("ReadReport background owner handover (BUG-11)", function()
    it("cancels the previous instance before the replacement takes ownership", function()
        local store = {}
        local fake_state = {
            get = function(key) return store[key] end,
            set = function(key, value) store[key] = value end,
            clear = function(key) store[key] = nil end,
        }
        local saved = ReadReport._global_state
        ReadReport._global_state = fake_state
        local stopped = 0
        local first = { session_id = "first", stop = function() stopped = stopped + 1 end }
        local second = { session_id = "second", stop = function() stopped = stopped + 1 end }
        setmetatable(first, { __index = ReadReport })
        setmetatable(second, { __index = ReadReport })
        first:_claim_background_owner("B1")
        second:_claim_background_owner("B1")
        assert.equals(1, stopped, "old owner must be cancelled exactly once")
        assert.equals("second", store.read_report_background_owner.token)
        second:_release_background_owner()
        ReadReport._global_state = saved
    end)
end)

describe("ReadReport TUNING table (2026-12-14 review)", function()
    it("exposes cadence/degrade/breaker values from one source", function()
        local t = ReadReport._tuning
        assert.equals(60, t.DEFAULT_INTERVAL_SECONDS)
        assert.equals(60, t.MIN_INTERVAL_SECONDS)
        assert.equals(120, t.WEAK_NETWORK_TICK_SECONDS)
        assert.equals(6, t.FAILURE_STREAK_LIMIT)
        assert.equals(300, t.FAILURE_STREAK_RECHECK_SECONDS)
        assert.equals(2, t.TICK_BUDGET_SECONDS)
        assert.is_true(t.FAILURE_STREAK_PAUSE_KINDS.auth)
        assert.is_nil(t.FAILURE_STREAK_PAUSE_KINDS.server)
    end)
end)

describe("ReadReport pacing defer (2026-12-15 review)", function()
    local PluginUtil = require("weread.lib.plugin_util")

    it("recognizes both decimal and integer pacing tokens", function()
        assert.equals(15, PluginUtil.pacing_wait_seconds("weread_pacing_wait:15.000:report"))
        assert.equals(15, PluginUtil.pacing_wait_seconds("weread_pacing_wait:15:report"))
        assert.is_nil(PluginUtil.pacing_wait_seconds("closed"))
    end)

    it("does not count a pacing defer as a failed report window", function()
        local report = new_report()
        local outcome = {
            accepted = false,
            reported_seconds = 60,
            error = "weread_pacing_wait:15.000:report",
            error_kind = "pacing",
        }
        assert.is_false(report:_apply_outcome(outcome))
        assert.equals(0, report.consecutive_failures)
        assert.is_false(report.session_expired)
    end)
end)

describe("ReadReport renewal recovery and persisted hint (2026-12-17)", function()
    it("clears auth strikes when renewal actually replaces credentials", function()
        local report = new_report()
        report.auth_strikes = 1
        report.session_expired = true
        local restored = 0
        report.on_session_restored = function() restored = restored + 1 end
        report:_apply_outcome({
            accepted = false,
            reported_seconds = 30,
            error = "temporary rejection; renewal=replaced",
            error_kind = "auth",
            renewal_status = "replaced",
        })
        assert.equals(0, report.auth_strikes,
            "successful renewal must fully suppress the original auth strike")
        assert.is_false(report.session_expired)
        assert.equals(1, restored)
    end)

    it("fires restore when a persisted hint is active after restart", function()
        local report = new_report()
        local restored = 0
        report.on_session_restored = function() restored = restored + 1 end
        report.is_session_hint_active = function() return true end
        report:_record_success({ synckey = true })
        assert.equals(1, restored)
    end)
end)

describe("Transient -2012 does not latch after stale renewal (2026-12-17)", function()
    it("needs two real auth failures after a stale renewal", function()
        local report = new_report()
        local fired = 0
        report.on_session_expired = function() fired = fired + 1 end
        report:_apply_outcome({
            accepted = false, reported_seconds = 30,
            error = "temporary -2012; renewal=stale",
            error_kind = "renewal_stale", renewal_status = "stale",
        })
        assert.equals(0, report.auth_strikes)
        assert.is_false(report.session_expired)
        report:_apply_outcome({
            accepted = false, reported_seconds = 30,
            error = "errCode=-2012", error_kind = "auth",
        })
        assert.equals(1, report.auth_strikes)
        assert.is_false(report.session_expired)
        assert.equals(0, fired)
    end)
end)
