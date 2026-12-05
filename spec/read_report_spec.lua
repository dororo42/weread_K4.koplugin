-- Unit tests for the pure scheduling/watermark logic in
-- weread/lib/read_report.lua. KOReader modules (ui/time, ffi/util) and the
-- heavy lib modules are stubbed via package.preload; only the state machine
-- (backoff, tick pacing, watermark re-attach, rollback guard, flush
-- unschedule) is exercised.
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
        is_online = function() return true end,
        now = function() return now end,
    }
    return report, {
        scheduled = scheduled,
        config = config,
        set_now = function(value) now = value end,
        get_now = function() return now end,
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

    it("drains a backlog at heartbeat pace when healthy", function()
        local report, harness = new_report()
        report:start("test")
        report.watermark = harness.get_now() - 600 -- 10min unsent backlog
        assert.equals(30, report:_next_tick_delay()) -- BACKLOG_TICK_SECONDS
        report:stop("test")
    end)
end)

describe("ReadReport._next_report_seconds", function()
    it("caps a single report at the 60s window", function()
        local report, harness = new_report()
        report:start("test")
        report.watermark = harness.get_now() - 3600
        assert.equals(60, report:_next_report_seconds())
        report:stop("test")
    end)

    it("never reports a negative or over-long rt", function()
        local report, harness = new_report()
        report:start("test")
        report.watermark = harness.get_now() + 500 -- clock in the "future"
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

describe("ReadReport cross-session backlog (pending_backlog fix)", function()
    it("re-attaches pending offline reading time in front of now", function()
        local report, harness = new_report({
            watermarks = { B1 = { pending_backlog = 600 } },
        })
        report:start("test")
        assert.equals(harness.get_now() - 600, report.watermark)
        assert.equals(600, report.pending_backlog_seconds)
        report:stop("test")
    end)

    it("caps re-attached backlog at 3h (R-A risk-control line)", function()
        local report, harness = new_report({
            watermarks = { B1 = { pending_backlog = 24 * 3600 } },
        })
        report:start("test")
        assert.equals(harness.get_now() - 3 * 3600, report.watermark)
        assert.equals(3 * 3600, report.pending_backlog_seconds)
        report:stop("test")
    end)
end)

describe("ReadReport teardown (S-05)", function()
    it("unschedules the coalesced flush timers on stop()", function()
        local report, harness = new_report()
        report:start("test")
        report.watermark = harness.get_now() - 30
        local scheduled_before = #harness.scheduled
        report:_persist_watermark()
        assert.is_true(#harness.scheduled > scheduled_before) -- flush timer live
        local flush_fn = report._watermark_flush_fn
        assert.is_not_nil(flush_fn)
        report:stop("test")
        assert.is_nil(report._watermark_flush_fn)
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
        assert.is_true(report.session_expired)
        report.session_expired = false
        report:_set_error("cookie not configured", "authentication", "x:")
        assert.is_true(report.session_expired)
    end)

    it("does not latch session_expired on transport failures", function()
        local report = new_report()
        report:_set_error("timeout", "transport", "x:")
        assert.is_false(report.session_expired)
        assert.is_false(report:status().session_expired)
    end)

    it("clears session_expired on an accepted report", function()
        local report = new_report()
        report:_set_error("errCode=-2012", "auth", "x:")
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

-- F-03 (2026-10-05 audit): backlog beyond the per-session re-attach cap is
-- preserved as a persisted residual instead of being dropped (10 drop
-- events / peak 2,522s of real reading lost on device), and stop() folds
-- the residual back into the pending snapshot.
describe("ReadReport backlog residual conservation (F-03)", function()
    local NOW = 1000000

    local function make_report(watermarks)
        local config = {
            enabled = true,
            mode = "auto",
            book_id = "",
            book_title = "",
            interval_seconds = 30,
            report_on_open = true,
            watermarks = watermarks or {},
        }
        local settings = {
            get = function(_self, key, default)
                if key == "read_report" then return config end
                if key == "cookies" then return {} end
                return default
            end,
            set = function() end,
            flush = function() end,
            is_cookie_configured = function() return true end,
        }
        local scheduler = {
            scheduleIn = function() end,
            unschedule = function() end,
        }
        local report = ReadReport:new{
            settings = settings,
            client = {},
            scheduler = scheduler,
            get_document = function() return {} end,
            detect_book = function() return "B1" end,
            now = function() return NOW end,
        }
        return report, config
    end

    it("splits an oversized backlog into cap + persisted residual at start", function()
        local report, config = make_report({
            B1 = { pending_backlog = 14000 },
        })
        assert.is_true(report:start("spec"))
        assert.equals(NOW - 10800, report.watermark) -- cap re-attached only
        assert.equals(3200, config.watermarks.B1.residual_backlog)
        assert.equals(3200, report.residual_backlog_seconds)
        report:stop("spec")
    end)

    it("folds the residual back into the pending snapshot at stop", function()
        local report, config = make_report({
            B1 = { pending_backlog = 14000 },
        })
        report:start("spec")
        -- simulate 100s of session reading after the re-attach
        report.last_active_at = NOW + 100
        report:stop("spec")
        local entry = config.watermarks.B1
        -- pending = session gap (100 + 10800 re-attached) + residual 3200
        assert.equals(14100, entry.pending_backlog)
        assert.is_nil(entry.residual_backlog) -- folded, not duplicated
    end)

    it("keeps a backlog within the cap untouched", function()
        local report, config = make_report({
            B1 = { pending_backlog = 3600 },
        })
        assert.is_true(report:start("spec"))
        assert.equals(NOW - 3600, report.watermark)
        assert.is_nil(config.watermarks.B1.residual_backlog)
        report:stop("spec")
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
            interval_seconds = 30, report_on_open = true, watermarks = {},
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
        assert.is_true(report.session_expired)
        report:reset_failure_streak("network_connected")
        assert.equals(1, report.consecutive_failures) -- kept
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

-- E (write-request discipline): a transport failure on the report write
-- leaves the window unconfirmed — the server may have accepted it. One
-- replay is allowed; after two consecutive unconfirmed sends of the same
-- window the watermark advances WITHOUT booking the seconds locally, and
-- definite outcomes reset the tracking.
describe("ReadReport uncertain windows (E)", function()
    local function new_uncertain_report()
        local report, harness = new_report()
        local booked = {}
        report.ledger = {
            add = function(_self, book_id, seconds)
                booked[#booked + 1] = { book_id = book_id, seconds = seconds }
            end,
        }
        report.current_book_id = "B1"
        report.watermark = harness.get_now() - 60
        return report, harness, booked
    end

    local function uncertain_outcome(seconds)
        return {
            accepted = false,
            error_kind = "transport",
            error = "closed",
            reported_seconds = seconds,
        }
    end

    it("keeps the watermark on a single unconfirmed window", function()
        local report, harness, booked = new_uncertain_report()
        report:_apply_outcome(uncertain_outcome(60))
        assert.equals(harness.get_now() - 60, report.watermark)
        assert.equals(1, report._uncertain_window.count)
        assert.equals(60, report._uncertain_window.seconds)
        assert.equals(0, #booked)
        -- Failure accounting still increments (breaker/backoff stay honest).
        assert.equals(1, report.consecutive_failures)
    end)

    it("drops the window without ledger after two unconfirmed sends", function()
        local report, harness, booked = new_uncertain_report()
        report:_apply_outcome(uncertain_outcome(60))
        report:_apply_outcome(uncertain_outcome(60))
        assert.equals(harness.get_now() - 60 + 60, report.watermark)
        assert.is_nil(report._uncertain_window)
        assert.equals(0, #booked)
        assert.equals(2, report.consecutive_failures)
    end)

    it("starts a fresh window after a drop", function()
        local report, harness = new_uncertain_report()
        report:_apply_outcome(uncertain_outcome(60))
        report:_apply_outcome(uncertain_outcome(60))
        -- The dropped window is never replayed; the next slice starts clean.
        report:_apply_outcome(uncertain_outcome(60))
        assert.equals(1, report._uncertain_window.count)
        assert.equals(harness.get_now() - 60 + 60, report._uncertain_window.base)
    end)

    it("resets tracking when a definite outcome arrives", function()
        local report = new_uncertain_report()
        report:_apply_outcome(uncertain_outcome(60))
        report:_apply_outcome({
            accepted = false,
            error_kind = "server",
            error = "rejected",
            reported_seconds = 60,
        })
        assert.is_nil(report._uncertain_window)
        -- The window was never confirmed for a server rejection; it stays
        -- replayable, so the tracking starts over on the next uncertainty.
        report:_apply_outcome(uncertain_outcome(60))
        assert.equals(1, report._uncertain_window.count)
    end)

    it("resets tracking on acceptance", function()
        local report, _, booked = new_uncertain_report()
        report:_apply_outcome(uncertain_outcome(60))
        report:_apply_outcome({
            accepted = true,
            reported_seconds = 60,
            has_synckey = true,
        })
        assert.is_nil(report._uncertain_window)
        assert.equals(1, #booked)
        assert.equals(60, booked[1].seconds)
    end)

    it("does not match windows with a different reported slice", function()
        local report, harness = new_uncertain_report()
        report:_apply_outcome(uncertain_outcome(60))
        report:_apply_outcome(uncertain_outcome(30))
        -- Different slice = different window: no drop, fresh tracking.
        assert.equals(harness.get_now() - 60, report.watermark)
        assert.equals(1, report._uncertain_window.count)
        assert.equals(30, report._uncertain_window.seconds)
    end)

    it("surfaces the unconfirmed window in status()", function()
        local report = new_uncertain_report()
        assert.equals(0, report:status().uncertain_count)
        report:_apply_outcome(uncertain_outcome(60))
        assert.equals(1, report:status().uncertain_count)
        report:_apply_outcome(uncertain_outcome(60))
        assert.equals(0, report:status().uncertain_count)
    end)
end)
