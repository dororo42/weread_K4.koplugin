-- Unit tests for the read-report heartbeat/cadence layer (60s interval with
-- 0-1s additive jitter, floored report windows, and the time_only heartbeat:
-- a position-less payload while the position matches the last accepted
-- report, OFF by default (read_report.time_only_enabled, server-side
-- compatibility), full payload on any change or when the server refuses the
-- shape — refusal is remembered per book for the session).
--
-- weread.lib.read_report is loaded fresh against a capture-style protocol
-- stub (make_read_payload/make_enter_read_payload record their options);
-- content/logger/i18n/ffi are inert stubs, matching read_report_spec's
-- harness. The saved package state is restored on teardown so other specs
-- are unaffected regardless of file load order.

local SAVED = {}
local STUB_NAMES = {
    "weread.lib.content", "weread.lib.protocol", "weread.lib.i18n",
    "ffi/util", "weread.lib.read_report",
}
local function restore_package_state()
    for _, name in ipairs(STUB_NAMES) do
        package.preload[name] = SAVED[name] and SAVED[name].preload or nil
        package.loaded[name] = SAVED[name] and SAVED[name].loaded or nil
    end
end

local protocol_calls
-- Clears stale entries first: earlier specs (read_report_spec's empty
-- protocol stub, error_codes_spec's real-protocol load) may already have
-- populated package.preload/package.loaded; a cached read_report would
-- otherwise bind to whatever loaded first instead of this file's stubs.
local function install_stubs()
    for _, name in ipairs(STUB_NAMES) do
        SAVED[name] = {
            preload = package.preload[name],
            loaded = package.loaded[name],
        }
        package.preload[name] = nil
        package.loaded[name] = nil
    end
    protocol_calls = { read_payloads = {}, enter_payloads = {} }
    package.preload["weread.lib.content"] = function() return {} end
    package.preload["weread.lib.i18n"] = function()
        return { tr = function(text) return text end }
    end
    package.preload["ffi/util"] = function()
        return { template = function(text) return text end }
    end
    package.preload["weread.lib.protocol"] = function()
        return {
            make_read_payload = function(opts)
                table.insert(protocol_calls.read_payloads, opts)
                return {
                    rt = math.floor(tonumber(opts.elapsed_seconds) or 0),
                    time_only = opts.time_only == true,
                }
            end,
            make_enter_read_payload = function(opts)
                table.insert(protocol_calls.enter_payloads, opts)
                return { _kind = "enter" }
            end,
            e = function(value) return "e" .. tostring(value) end,
            web_app_id = function() return "wbtest" end,
            is_success_response = function(result)
                return type(result) == "table" and result.succ == true
            end,
            reader_url = function(_book_id, _chapter_uid)
                return "https://weread.qq.com/web/reader/x"
            end,
        }
    end
end

install_stubs()
teardown(restore_package_state)

local ReadReport = require("weread.lib.read_report")

local function make_book(session_id)
    return {
        book_id = "B1",
        chapter_uid = "c1",
        chapter_idx = 2,
        chapter_offset = 100,
        progress = 22,
        summary = "S",
        app_id = "wbtest",
        psvts = "ps",
        pclts = "1700000000",
        read_session_id = session_id,
        read_session_entered_at = 1,
    }
end

local function new_report(config_overrides, responses)
    local scheduled = {}
    local scheduler = {
        scheduleIn = function(_self, delay, fn)
            table.insert(scheduled, { delay = delay, fn = fn })
        end,
        unschedule = function() end,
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
    local sent = {}
    local settings = {
        get = function(_self, key, default)
            if key == "read_report" then return config end
            return default
        end,
        set = function() end,
        flush = function() end,
        is_cookie_configured = function() return true end,
    }
    local client = {
        report_read = function(_self, payload, _referer, _opts)
            table.insert(sent, payload)
            return responses and responses[#sent] or { succ = true }
        end,
    }
    local report = ReadReport:new{
        settings = settings,
        client = client,
        scheduler = scheduler,
        get_document = function() return {} end,
        detect_book = function() return "B1" end,
        is_online = function() return true end,
        now = function() return now end,
    }
    return report, {
        scheduled = scheduled,
        config = config,
        sent = sent,
        set_now = function(value) now = value end,
        get_now = function() return now end,
    }
end

describe("ReadReport heartbeat cadence (60s + millisecond jitter)", function()
    it("clamps stored intervals below 60s up to the floor", function()
        local report = new_report({ interval_seconds = 10 })
        assert.equals(60, report:_interval())
        assert.equals(60, report:_next_tick_delay())
    end)

    it("keeps the 60s default when no interval is configured", function()
        local report = new_report({ interval_seconds = nil })
        assert.equals(60, report:_interval())
    end)

    it("caps the report window at 60s and floors fractional backlogs", function()
        local report, harness = new_report()
        report.watermark = harness.get_now() - 90
        assert.equals(60, report:_next_report_seconds())
        report.watermark = harness.get_now() - 45
        assert.equals(45, report:_next_report_seconds())
        report.watermark = harness.get_now() - 45.9
        assert.equals(45, report:_next_report_seconds())
    end)

    it("adds 0-1s additive jitter to scheduled ticks", function()
        local report, harness = new_report()
        report.generation = 5
        local task = function() end
        report.task = task
        local saved_random = math.random
        local forced = 0
        math.random = function(a, b)  -- luacheck: ignore
            if a == 0 and b == 999 then return forced end
            return saved_random(a, b)
        end
        local ok, err = pcall(function()
            report:_schedule_next(5, task, 60)
            assert.equals(60.0, harness.scheduled[#harness.scheduled].delay)
            forced = 999
            report:_schedule_next(5, task, 60)
            assert.equals(60.999, harness.scheduled[#harness.scheduled].delay)
            forced = 500
            report:_schedule_next(5, task)
            local delay = harness.scheduled[#harness.scheduled].delay
            assert.equals(60.5, delay)
            assert.equals(harness.get_now() + delay, report.next_tick_expected)
        end)
        math.random = saved_random  -- luacheck: ignore
        assert.is_true(ok, tostring(err))
    end)
end)

describe("ReadReport time_only heartbeat", function()
    it("sends the full payload by default (heartbeat disabled)", function()
        local report, harness = new_report()
        local book = make_book(report.session_id)
        report.last_accepted_position = {
            chapter_uid = "c1", chapter_idx = 2,
            chapter_offset = 100, progress = 22,
        }
        report:_send("B1", book, nil, 60)
        assert.equals(1, #harness.sent)
        assert.equals(false, harness.sent[1].time_only)
        assert.equals(false, report._last_send_time_only)
    end)

    it("sends a position-less heartbeat while the position is unchanged", function()
        local report, harness = new_report({ time_only_enabled = true })
        report.last_accepted_position = {
            chapter_uid = "c1", chapter_idx = 2,
            chapter_offset = 100, progress = 22,
        }
        local book = make_book(report.session_id)
        report:_send("B1", book, nil, 60)
        assert.equals(1, #harness.sent)
        assert.equals(true, harness.sent[1].time_only)
        assert.equals(60, harness.sent[1].rt)
        assert.equals(true, report._last_send_time_only)
    end)

    it("tolerates page-rounding drift on offset and progress", function()
        local report, harness = new_report({ time_only_enabled = true })
        report.last_accepted_position = {
            chapter_uid = "c1", chapter_idx = 2,
            chapter_offset = 100, progress = 22,
        }
        local book = make_book(report.session_id)
        book.chapter_offset = 101
        book.progress = 22.04
        report:_send("B1", book, nil, 60)
        assert.equals(true, harness.sent[1].time_only)
    end)

    it("sends a full payload when the position changes", function()
        local report, harness = new_report({ time_only_enabled = true })
        report.last_accepted_position = {
            chapter_uid = "c1", chapter_idx = 2,
            chapter_offset = 100, progress = 22,
        }
        local book = make_book(report.session_id)
        book.chapter_uid = "c2"
        report:_send("B1", book, nil, 60)
        assert.equals(false, harness.sent[1].time_only)
        assert.equals(false, report._last_send_time_only)
    end)

    it("sends a full payload before any accepted report exists", function()
        local report, harness = new_report({ time_only_enabled = true })
        local book = make_book(report.session_id)
        report:_send("B1", book, nil, 60)
        assert.equals(false, harness.sent[1].time_only)
    end)

    it("latches the refusal per book when the server refuses the shape", function()
        local responses = {
            { succ = false, errCode = -3022, errMsg = "rejected" },
            { succ = true },
        }
        local report, harness = new_report({ time_only_enabled = true }, responses)
        local book = make_book(report.session_id)
        report.ensure_context = function(_s, _book_id, _force, _deadline)
            return book
        end
        report.last_accepted_position = {
            chapter_uid = "c1", chapter_idx = 2,
            chapter_offset = 100, progress = 22,
        }
        local outcome = report:_run_pipeline("B1", {
            allow_renewal = true,
            position = nil,
            elapsed_seconds = 60,
        })
        assert.equals(false, outcome.accepted)
        assert.equals("server", outcome.error_kind)
        assert.equals(true, report.time_only_rejected_books["B1"])
        -- No renewal or in-tick retry: the refused window is not replayed.
        assert.equals(1, #harness.sent)
        assert.is_false(outcome.renew_attempted)
        -- Next tick falls back to the full payload and is accepted.
        outcome = report:_run_pipeline("B1", {
            allow_renewal = true,
            position = nil,
            elapsed_seconds = 60,
        })
        assert.equals(true, outcome.accepted)
        assert.is_not_nil(outcome.position_used)
        assert.equals(2, #harness.sent)
        assert.equals(false, harness.sent[2].time_only)
        assert.equals(100, outcome.position_used.chapter_offset)
    end)

    it("keeps other books on the heartbeat after one book is refused", function()
        local report, harness = new_report({ time_only_enabled = true })
        report.last_accepted_position = {
            chapter_uid = "c1", chapter_idx = 2,
            chapter_offset = 100, progress = 22,
        }
        local book_b1 = make_book(report.session_id)
        report:_send("B1", book_b1, nil, 60)
        assert.equals(true, harness.sent[1].time_only)
        -- The server refuses B1's heartbeat: B1 is latched for the session…
        report.time_only_rejected_books["B1"] = true
        report:_send("B1", book_b1, nil, 60)
        assert.equals(false, harness.sent[2].time_only)
        -- …but a different book keeps the position-less heartbeat.
        local book_b2 = make_book(report.session_id)
        book_b2.chapter_uid = "c1"
        report:_send("B2", book_b2, nil, 60)
        assert.equals(true, harness.sent[3].time_only)
    end)

    it("keeps heartbeat mode on auth-shaped rejections", function()
        local responses = {
            { succ = false, errCode = -2012, errMsg = "login timeout" },
        }
        local report, harness = new_report({ time_only_enabled = true }, responses)
        local book = make_book(report.session_id)
        report.ensure_context = function(_s, _book_id, _force, _deadline)
            return book
        end
        report.last_accepted_position = {
            chapter_uid = "c1", chapter_idx = 2,
            chapter_offset = 100, progress = 22,
        }
        local outcome = report:_run_pipeline("B1", {
            allow_renewal = false,
            position = nil,
            elapsed_seconds = 60,
        })
        assert.equals("auth", outcome.error_kind)
        assert.equals(nil, report.time_only_rejected_books["B1"])
        assert.equals(1, #harness.sent)
        assert.equals(true, harness.sent[1].time_only)
    end)

    it("records the accepted position for the next heartbeat decision", function()
        local report = new_report()
        report:_apply_outcome({
            accepted = true,
            reported_seconds = 60,
            has_synckey = true,
            position_used = {
                chapter_uid = "c9", chapter_idx = 7,
                chapter_offset = 3210, progress = 44.4,
            },
        })
        assert.equals("c9", report.last_accepted_position.chapter_uid)
        assert.equals(3210, report.last_accepted_position.chapter_offset)
        assert.equals(true, report:_position_unchanged({
            chapter_uid = "c9", chapter_offset = 3211, progress = 44.42,
        }))
        assert.equals(false, report:_position_unchanged({
            chapter_uid = "c9", chapter_offset = 3210, progress = 45.0,
        }))
    end)
end)

-- C (per-book fatal codes): a fatal error_code rejects the book itself, so
-- the pipeline short-circuits (no renewal, no in-tick retry), the tick stops
-- the book's loop with state "blocked", and start() refuses the same book
-- until a different one is opened.
describe("ReadReport per-book fatal codes (C)", function()
    it("short-circuits the pipeline on a fatal first-send code", function()
        local responses = {
            { succ = false, errCode = -2003, errMsg = "rejected" },
        }
        local report, harness = new_report(nil, responses)
        local book = make_book(report.session_id)
        report.ensure_context = function(_s, _book_id, _force, _deadline)
            return book
        end
        local outcome = report:_run_pipeline("B1", {
            allow_renewal = true, position = nil, elapsed_seconds = 60 })
        assert.equals("fatal_book", outcome.error_kind)
        assert.equals(-2003, outcome.fatal_code)
        assert.is_false(outcome.renew_attempted)
        assert.equals(1, #harness.sent)
        assert.truthy(tostring(outcome.error):find("error_code=-2003", 1, true))
    end)

    it("classifies a fatal code on the final retry after renewal", function()
        local responses = {
            { succ = false, errCode = -9999, errMsg = "transient" },
            { succ = false, errCode = -2040, errMsg = "blocked" },
        }
        local report, harness = new_report(nil, responses)
        report.client.renew_cookie = function(_self) return { succ = true } end
        local book = make_book(report.session_id)
        report.ensure_context = function(_s, _book_id, _force, _deadline)
            return book
        end
        local outcome = report:_run_pipeline("B1", {
            allow_renewal = true, position = nil, elapsed_seconds = 60 })
        assert.equals("fatal_book", outcome.error_kind)
        -- the FIRST send's -9999 must not mask the final -2040
        assert.equals(-2040, outcome.fatal_code)
        assert.equals(true, outcome.renew_attempted)
        assert.equals(2, #harness.sent)
    end)

    it("stops the loop and latches the book on the fatal outcome", function()
        local responses = {
            { succ = false, errCode = -2003, errMsg = "rejected" },
        }
        local report, harness = new_report(nil, responses)
        local book = make_book(report.session_id)
        report.ensure_context = function() return book end
        assert.is_true(report:start("spec"))
        harness.set_now(harness.get_now() + 120)
        local scheduled_after_start = #harness.scheduled
        local outcome = report:_run_pipeline("B1", {
            allow_renewal = false, position = nil, elapsed_seconds = 60 })
        report:_apply_outcome(outcome)
        assert.equals("blocked", report.state)
        assert.equals("server_code_-2003", report.stop_reason)
        assert.equals("B1", report.blocked_book_id)
        assert.equals(-2003, report.blocked_code)
        assert.is_nil(report.task)
        -- the stopped loop schedules no further ticks: nothing is scheduled
        -- by stop() either (no offline flush timers exist any more)
        assert.equals(scheduled_after_start, #harness.scheduled)
        assert.is_nil(report.next_tick_expected)
    end)

    it("refuses the blocked book in start() and recovers on book change", function()
        local report, harness = new_report()
        report.state = "blocked"
        report.blocked_book_id = "B1"
        report.blocked_code = -2003
        assert.is_false(report:start("spec"))
        assert.is_nil(report.task)
        assert.equals(-2003, report.blocked_code) -- latch kept
        -- opening a different book clears the latch and starts normally
        harness.config.book_id = "B2"
        assert.is_true(report:start("spec"))
        assert.is_nil(report.blocked_book_id)
        assert.is_nil(report.blocked_code)
        report:stop("spec")
    end)

    it("surfaces the blocked code via status()", function()
        local report = new_report()
        assert.is_nil(report:status().blocked_code)
        report.blocked_code = -2040
        assert.equals(-2040, report:status().blocked_code)
    end)
end)
