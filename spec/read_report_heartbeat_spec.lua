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

local function make_book(session_id, book_id)
    return {
        book_id = book_id or "B1",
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
    protocol_calls = { read_payloads = {}, enter_payloads = {} }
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
            local response = responses and responses[#sent] or { succ = true }
            if type(response) == "string" then error(response, 0) end
            return response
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
            book_id = "B1", chapter_uid = "c1", chapter_idx = 2,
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
            book_id = "B1", chapter_uid = "c1", chapter_idx = 2,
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
            book_id = "B1", chapter_uid = "c1", chapter_idx = 2,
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
            book_id = "B1", chapter_uid = "c1", chapter_idx = 2,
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
            book_id = "B1", chapter_uid = "c1", chapter_idx = 2,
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
            book_id = "B1", chapter_uid = "c1", chapter_idx = 2,
            chapter_offset = 100, progress = 22,
        }
        local book_b1 = make_book(report.session_id)
        report:_send("B1", book_b1, nil, 60)
        assert.equals(true, harness.sent[1].time_only)
        -- The server refuses B1's heartbeat: B1 is latched for the session…
        report.time_only_rejected_books["B1"] = true
        report:_send("B1", book_b1, nil, 60)
        assert.equals(false, harness.sent[2].time_only)
        local book_b2 = make_book(report.session_id, "B2")
        report.ensure_context = function() return book_b2 end
        local outcome = report:_run_pipeline("B2", { elapsed_seconds = 60 })
        assert.is_true(outcome.accepted)
        assert.is_false(harness.sent[3].time_only)
        assert.is_true(report:_apply_outcome(outcome))
        assert.equals("B2", report.last_accepted_position.book_id)
        report:_send("B2", book_b2, nil, 60)
        assert.equals(true, harness.sent[4].time_only)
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
            book_id = "B1", chapter_uid = "c1", chapter_idx = 2,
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
                book_id = "B1", chapter_uid = "c9", chapter_idx = 7,
                chapter_offset = 3210, progress = 44.4,
            },
        })
        assert.equals("c9", report.last_accepted_position.chapter_uid)
        assert.equals(3210, report.last_accepted_position.chapter_offset)
        assert.equals(true, report:_position_unchanged({
            book_id = "B1", chapter_uid = "c9", chapter_offset = 3211, progress = 44.42,
        }))
        assert.equals(false, report:_position_unchanged({
            book_id = "B1", chapter_uid = "c9", chapter_offset = 3210, progress = 45.0,
        }))
    end)
end)

local function new_pipeline_report(config, responses, book_id)
    local report, harness = new_report(config, responses)
    harness.book = make_book(report.session_id, book_id)
    harness.context_calls = {}
    harness.renew_calls = 0
    report.ensure_context = function(_self, id, force)
        table.insert(harness.context_calls, { book_id = id, force = force })
        return harness.book
    end
    report.client.renew_cookie = function()
        harness.renew_calls = harness.renew_calls + 1
        return { succ = true }
    end
    report.last_accepted_position = {
        book_id = "B1", chapter_uid = "c1", chapter_idx = 2,
        chapter_offset = 100, progress = 22,
    }
    return report, harness
end

describe("ReadReport failed windows are never replayed", function()
    it("refreshes the next window after rejection while renewal is on cooldown", function()
        local report, harness = new_pipeline_report(nil, { { succ = false, errCode = -9999 } })
        local book = harness.book
        book.chapters = { { chapterUid = "c1", chapterIdx = 2 } }
        book.read_context_updated_at = harness.get_now()
        local get = report.settings.get
        report.settings.get = function(self, key, default)
            if key == "books" then return { B1 = book } end
            return get(self, key, default)
        end
        report.settings.set_book = function() end
        local content = require("weread.lib.content")
        local refreshes = 0
        content.ensure_reader_state = function() refreshes = refreshes + 1 end
        report.ensure_context = nil
        local outcome = report:_run_pipeline("B1", { allow_renewal = false, elapsed_seconds = 60 })
        assert.is_false(outcome.accepted)
        assert.equals(0, refreshes)
        assert.equals(1, #harness.sent)
        outcome = report:_run_pipeline("B1", { allow_renewal = false, elapsed_seconds = 60 })
        assert.is_true(outcome.accepted)
        assert.equals(1, refreshes)
        assert.equals(3, #harness.sent)
        assert.equals("enter", harness.sent[2]._kind)
        assert.equals(0, harness.renew_calls)
    end)

    for _, case in ipairs({
        { response = { succ = false, errCode = -9999 }, kind = "server" },
        { response = { succ = false, errCode = -2012 }, kind = "auth" },
        { response = "HTTP 401, content_type=application/json, error_code=-2012", kind = "auth" },
    }) do
        it("keeps the first " .. type(case.response) .. "/" .. case.kind .. " failure after renewal", function()
            local report, harness = new_pipeline_report(nil, { case.response })
            local previous = report.last_accepted_position
            report.watermark = harness.get_now() - 60
            local outcome = report:_run_pipeline("B1", {
                allow_renewal = true, elapsed_seconds = 60,
            })
            assert.is_false(outcome.accepted)
            assert.equals(case.kind, outcome.error_kind)
            assert.is_true(outcome.renew_attempted)
            assert.equals("replaced", outcome.renewal_status)
            assert.equals(1, harness.renew_calls)
            assert.equals(1, #harness.sent)
            assert.equals(1, #harness.context_calls)
            assert.is_false(harness.context_calls[1].force)
            assert.equals("B1", report._context_stale_book)
            assert.is_true(report._context_stale)
            assert.is_nil(outcome.position_used)
            assert.is_false(report:_apply_outcome(outcome))
            assert.equals(harness.get_now(), report.watermark)
            assert.equals(previous, report.last_accepted_position)
        end)
    end

    for _, kind in ipairs({ "server", "auth" }) do
        it("does not turn a " .. kind .. " failure into budget after renewal", function()
            local report, harness = new_pipeline_report(nil, {
                { succ = false, errCode = kind == "auth" and -2013 or -9999 },
            })
            report._budget_exceeded = function() return harness.renew_calls > 0 end
            report.watermark = harness.get_now() - 60
            local outcome = report:_run_pipeline("B1", {
                allow_renewal = true, elapsed_seconds = 60, deadline = 1,
            })
            assert.is_false(outcome.accepted)
            assert.equals(kind, outcome.error_kind)
            assert.equals("replaced", outcome.renewal_status)
            assert.is_true(outcome.renew_attempted)
            assert.equals(1, harness.renew_calls)
            assert.equals(1, #harness.sent)
            assert.equals(1, #harness.context_calls)
            assert.equals("B1", report._context_stale_book)
            assert.is_false(report:_apply_outcome(outcome))
            assert.equals(harness.get_now(), report.watermark)
        end)

        it("does not claim renewal when budget stops a " .. kind .. " failure", function()
            local report, harness = new_pipeline_report(nil, {
                { succ = false, errCode = kind == "auth" and -2013 or -9999 },
            })
            report._budget_exceeded = function() return #harness.sent > 0 end
            local previous_attempt = report.last_renew_attempt
            local outcome = report:_run_pipeline("B1", {
                allow_renewal = true, elapsed_seconds = 60, deadline = 1,
            })
            assert.is_false(outcome.accepted)
            assert.equals(kind, outcome.error_kind)
            assert.is_false(outcome.renew_attempted)
            assert.is_nil(outcome.renewal_status)
            assert.equals(0, harness.renew_calls)
            assert.equals(1, #harness.sent)
            assert.is_false(report:_apply_outcome(outcome))
            assert.equals(previous_attempt, report.last_renew_attempt)
        end)
    end
end)

describe("ReadReport raised HTTP responses", function()
    for _, token in ipairs({ "error_code", "errcode" }) do
        it("latches HTTP 400/-3022 carried in " .. token, function()
            local message = "client.lua:990: HTTP 400, content_type=application/json, "
                .. token .. "=-3022, error_message=rejected"
            local report, harness = new_pipeline_report({ time_only_enabled = true }, { message })
            local outcome = report:_run_pipeline("B1", {
                allow_renewal = true, elapsed_seconds = 60,
            })
            assert.is_false(outcome.accepted)
            assert.equals("server", outcome.error_kind)
            assert.equals(message, outcome.error)
            assert.is_true(report.time_only_rejected_books.B1)
            assert.is_false(outcome.renew_attempted)
            assert.equals(0, harness.renew_calls)
            assert.equals(1, #harness.sent)
            assert.is_true(harness.sent[1].time_only)
            outcome = report:_run_pipeline("B1", { elapsed_seconds = 60 })
            assert.is_true(outcome.accepted)
            assert.is_false(harness.sent[2].time_only)
        end)

        it("treats HTTP 403/-2003 in " .. token .. " as fatal before auth or shape", function()
            local report, harness = new_pipeline_report({ time_only_enabled = true }, {
                "HTTP 403, content_type=application/json, " .. token .. "=-2003",
            })
            local outcome = report:_run_pipeline("B1", {
                allow_renewal = true, elapsed_seconds = 60,
            })
            assert.is_false(outcome.accepted)
            assert.equals("fatal_book", outcome.error_kind)
            assert.equals(-2003, outcome.fatal_code)
            assert.is_false(outcome.renew_attempted)
            assert.equals(0, harness.renew_calls)
            assert.equals(1, #harness.sent)
            assert.is_nil(report.time_only_rejected_books.B1)
        end)
    end

    for _, message in ipairs({
        "HTTP 400, content_type=application/json, error_code=-2012",
        "HTTP 401, content_type=application/json, error_code=-2013",
        "HTTP 403, content_type=application/json, errcode=-2012",
        "HTTP 401, content_type=text/html",
        "HTTP 403, content_type=text/html",
    }) do
        it("does not latch authentication rejection " .. message, function()
            local report, harness = new_pipeline_report({ time_only_enabled = true }, { message })
            local outcome = report:_run_pipeline("B1", {
                allow_renewal = false, elapsed_seconds = 60,
            })
            assert.is_false(outcome.accepted)
            assert.equals("auth", outcome.error_kind)
            assert.is_false(outcome.renew_attempted)
            assert.equals(0, harness.renew_calls)
            assert.is_nil(report.time_only_rejected_books.B1)
            assert.equals(1, #harness.sent)
            assert.is_true(harness.sent[1].time_only)
            outcome = report:_run_pipeline("B1", { elapsed_seconds = 60 })
            assert.is_true(outcome.accepted)
            assert.is_true(harness.sent[2].time_only)
        end)
    end

    it("keeps socket timeout as transport without disabling future heartbeats", function()
        local report, harness = new_pipeline_report({ time_only_enabled = true }, { "socket timeout" })
        local outcome = report:_run_pipeline("B1", {
            allow_renewal = true, elapsed_seconds = 60,
        })
        assert.is_false(outcome.accepted)
        assert.equals("transport", outcome.error_kind)
        assert.is_false(outcome.renew_attempted)
        assert.equals(0, harness.renew_calls)
        assert.is_nil(report.time_only_rejected_books.B1)
        assert.equals(1, #harness.sent)
        assert.is_true(harness.sent[1].time_only)
        outcome = report:_run_pipeline("B1", { elapsed_seconds = 60 })
        assert.is_true(outcome.accepted)
        assert.is_true(harness.sent[2].time_only)
    end)
end)

describe("ReadReport enter rejection", function()
    for _, case in ipairs({
        { response = { succ = false, errCode = -2003 }, kind = "fatal_book" },
        { response = { succ = false, errcode = -3022 }, kind = "server" },
        { response = { succ = false, errCode = -2012 }, kind = "auth" },
        { response = "HTTP 400, content_type=application/json, error_code=-3022", kind = "server" },
        { response = "socket timeout", kind = "transport" },
    }) do
        it("stops before rt on enter " .. type(case.response) .. "/" .. case.kind, function()
            local report, harness = new_pipeline_report({ time_only_enabled = true }, { case.response })
            harness.book.read_session_entered_at = nil
            report._last_send_time_only = true
            local outcome = report:_run_pipeline("B1", {
                allow_renewal = false, elapsed_seconds = 60,
            })
            assert.is_false(outcome.accepted)
            assert.equals(case.kind, outcome.error_kind)
            assert.equals(1, #harness.sent)
            assert.equals("enter", harness.sent[1]._kind)
            assert.equals(0, #protocol_calls.read_payloads)
            assert.is_nil(harness.book.read_session_entered_at)
            assert.is_nil(outcome.book.read_session_entered_at)
            assert.is_false(report._last_send_time_only)
            assert.is_nil(report.time_only_rejected_books.B1)
        end)
    end

    it("sends rt and marks entered only after an accepted enter", function()
        local report, harness = new_pipeline_report({ time_only_enabled = true })
        harness.book.read_session_entered_at = nil
        local outcome = report:_run_pipeline("B1", { elapsed_seconds = 60 })
        assert.is_true(outcome.accepted)
        assert.equals(2, #harness.sent)
        assert.equals("enter", harness.sent[1]._kind)
        assert.equals(60, harness.sent[2].rt)
        assert.equals(harness.get_now(), harness.book.read_session_entered_at)
    end)
end)

describe("ReadReport book-scoped position snapshots", function()
    it("sends a full position for another book with identical chapter and progress", function()
        local report, harness = new_pipeline_report({ time_only_enabled = true }, nil, "B2")
        assert.is_false(report:_position_unchanged(harness.book))
        local outcome = report:_run_pipeline("B2", { elapsed_seconds = 60 })
        assert.is_true(outcome.accepted)
        assert.is_false(harness.sent[1].time_only)
        assert.equals("B2", outcome.position_used.book_id)
        assert.is_true(report:_apply_outcome(outcome))
        assert.is_true(report:_position_unchanged(harness.book))
        assert.is_false(report:_position_unchanged(make_book(report.session_id, "B1")))
        report:_send("B2", harness.book, nil, 60)
        assert.is_true(harness.sent[2].time_only)
    end)

    it("does not treat a snapshot without book identity as unchanged", function()
        local report, harness = new_pipeline_report({ time_only_enabled = true })
        report.last_accepted_position.book_id = nil
        assert.is_false(report:_position_unchanged(harness.book))
        report:_send("B1", harness.book, nil, 60)
        assert.is_false(harness.sent[1].time_only)
    end)
end)

describe("ReadReport explicit position uploads", function()
    for _, elapsed in ipairs({ 0, 45 }) do
        it("forces a full upload with " .. elapsed .. " seconds and updates only the snapshot", function()
            local report, harness = new_pipeline_report({ time_only_enabled = true })
            local previous = report.last_accepted_position
            local watermark = harness.get_now() - 60
            report.watermark = watermark
            local completed
            local accepted, outcome = report:upload_position_async("B1", {
                chapter_uid = "c1", chapter_idx = 2, chapter_offset = 100, percent = 22,
            }, elapsed, function(ok, result)
                completed = { accepted = ok, outcome = result, snapshot = report.last_accepted_position }
            end)
            assert.is_true(accepted)
            assert.equals(1, #harness.sent)
            assert.equals(elapsed, harness.sent[1].rt)
            assert.is_false(harness.sent[1].time_only)
            assert.equals("B1", outcome.position_used.book_id)
            assert.equals("c1", outcome.position_used.chapter_uid)
            assert.equals(100, outcome.position_used.chapter_offset)
            assert.equals(22, outcome.position_used.progress)
            assert.equals(outcome.position_used, report.last_accepted_position)
            assert.is_false(previous == report.last_accepted_position)
            assert.equals(watermark, report.watermark)
            assert.is_true(completed.accepted)
            assert.equals(outcome, completed.outcome)
            assert.equals(outcome.position_used, completed.snapshot)
        end)
    end

    it("records an accepted upload for its own book rather than the active book", function()
        local report, harness = new_pipeline_report({ time_only_enabled = true }, nil, "B2")
        report.current_book_id = "B1"
        report.watermark = harness.get_now() - 60
        local watermark = report.watermark
        local accepted, outcome = report:upload_position_async("B2", {
            chapter_uid = "c9", chapter_idx = 7, chapter_offset = 3210, percent = 44.4,
        }, 45)
        assert.is_true(accepted)
        assert.is_false(harness.sent[1].time_only)
        assert.equals("B2", outcome.position_used.book_id)
        assert.equals("B2", report.last_accepted_position.book_id)
        assert.equals("c9", report.last_accepted_position.chapter_uid)
        assert.equals(3210, report.last_accepted_position.chapter_offset)
        assert.equals(watermark, report.watermark)
        report:_send("B2", harness.book, nil, 60)
        assert.is_true(harness.sent[2].time_only)
    end)

    it("keeps the previous snapshot and watermark when the forced upload fails", function()
        local report, harness = new_pipeline_report({ time_only_enabled = true }, {
            { succ = false, errCode = -3022 },
        })
        local previous = report.last_accepted_position
        local watermark = harness.get_now() - 60
        report.watermark = watermark
        report.last_renew_attempt = harness.get_now()
        local completed
        local accepted, outcome = report:upload_position_async("B1", {
            chapter_uid = "c1", chapter_offset = 100, percent = 22,
        }, 45, function(ok) completed = ok end)
        assert.is_false(accepted)
        assert.is_false(completed)
        assert.is_false(harness.sent[1].time_only)
        assert.is_nil(outcome.position_used)
        assert.equals(previous, report.last_accepted_position)
        assert.equals(watermark, report.watermark)
        assert.is_nil(report.time_only_rejected_books.B1)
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

    it("classifies a fatal response only in the next window after renewal", function()
        local responses = {
            { succ = false, errCode = -9999, errMsg = "transient" },
            { succ = false, errCode = -2040, errMsg = "blocked" },
        }
        local report, harness = new_report(nil, responses)
        report.client.renew_cookie = function() return { succ = true } end
        local book = make_book(report.session_id)
        report.ensure_context = function() return book end
        local outcome = report:_run_pipeline("B1", {
            allow_renewal = true, elapsed_seconds = 60 })
        assert.is_false(outcome.accepted)
        assert.equals("server", outcome.error_kind)
        assert.is_nil(outcome.fatal_code)
        assert.is_true(outcome.renew_attempted)
        assert.equals(1, #harness.sent)
        outcome = report:_run_pipeline("B1", {
            allow_renewal = false, elapsed_seconds = 60 })
        assert.equals("fatal_book", outcome.error_kind)
        assert.equals(-2040, outcome.fatal_code)
        assert.is_false(outcome.renew_attempted)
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
