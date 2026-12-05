-- Unit tests for the read-report heartbeat/cadence layer (60s interval with
-- 0-1s additive jitter, floored report windows, and the time_only heartbeat:
-- position-less payload while the position matches the last accepted report,
-- full payload on any change, rejection latch fallback).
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
    it("sends a position-less heartbeat while the position is unchanged", function()
        local report, harness = new_report()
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
        local report, harness = new_report()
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
        local report, harness = new_report()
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
        local report, harness = new_report()
        local book = make_book(report.session_id)
        report:_send("B1", book, nil, 60)
        assert.equals(false, harness.sent[1].time_only)
    end)

    it("latches heartbeat mode off when the server refuses it", function()
        local responses = {
            { succ = false, errCode = -3022, errMsg = "rejected" },
            { succ = true },
        }
        local report, harness = new_report(nil, responses)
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
        assert.equals(true, report.time_only_rejected)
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

    it("keeps heartbeat mode on auth-shaped rejections", function()
        local responses = {
            { succ = false, errCode = -2012, errMsg = "login timeout" },
        }
        local report, harness = new_report(nil, responses)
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
        assert.equals(false, report.time_only_rejected)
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
