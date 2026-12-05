-- Unit tests for weread/lib/read_stats.lua (WeRead reading-statistics data
-- layer): response normalization, period navigation, and the fetch shape.
-- All time assertions go through the module's own CST time domain
-- (M.cst_fmt / M.shift_period), so they hold regardless of the spec
-- runtime's local time zone.
local ReadStats = require("weread.lib.read_stats")

describe("ReadStats.normalize", function()
    it("maps the raw /readdata/detail payload onto the view schema", function()
        local data = ReadStats.normalize({
            totalReadTime = "3600",
            readDays = "5",
            dayAverageReadTime = 720,
            compare = 12.5,
            readTimes = { ["1764500000"] = 60, ["1764400000"] = 120 },
            readLongest = {
                { book = { title = "Book A", author = "Author A" }, readTime = 900 },
                { albumInfo = { name = "Audio B", authorName = "Narrator" }, readTime = 100 },
                { book = {} }, -- no title -> dropped
            },
            preferCategory = { { categoryTitle = "小说", readingTime = 500, readingCount = 3 } },
            preferAuthor = { { name = "张三", count = 4 } },
            preferPublisher = { { name = "出版社", count = 2 } },
            readStat = { { stat = "读过", counts = "12本" } },
            rank = { text = "Top 10%" },
        }, "monthly")
        assert.equals(3600, data.total_read_time)
        assert.equals(5, data.read_days)
        assert.equals(720, data.day_average)
        assert.equals(12.5, data.compare)
        -- buckets are time-sorted with day-of-month labels
        assert.equals(2, #data.buckets)
        assert.is_true(data.buckets[1].ts < data.buckets[2].ts)
        assert.equals(120, data.buckets[1].value)
        assert.equals(60, data.buckets[2].value)
        assert.equals(tonumber(ReadStats.cst_fmt("%d", data.buckets[2].ts)),
            tonumber(data.buckets[2].label))
        assert.equals(2, #data.top_books)
        assert.equals("Book A", data.top_books[1].title)
        assert.equals("Audio B", data.top_books[2].title)
        assert.equals(1, #data.prefer_category)
        assert.equals("张三", data.prefer_author[1].name)
        assert.equals(1, #data.summary)
        assert.equals("Top 10%", data.rank_text)
    end)

    it("yields defensive empties for missing or malformed payloads", function()
        local data = ReadStats.normalize(nil, "weekly")
        assert.equals(0, data.total_read_time)
        assert.equals(0, #data.buckets)
        assert.equals(0, #data.top_books)
        assert.is_nil(data.compare)
    end)
end)

describe("ReadStats.period_start", function()
    local ts = os.time({ year = 2026, month = 12, day = 5, hour = 12, min = 0, sec = 0, isdst = false })

    it("starts a week on Monday (Beijing time)", function()
        local start = ReadStats.period_start("weekly", ts)
        assert.equals("00", ReadStats.cst_fmt("%H", start))
        assert.equals("1", ReadStats.cst_fmt("%w", start)) -- Monday
        assert.is_true(start <= ts)
        assert.is_true(ts - start < 7 * 86400)
    end)

    it("starts a month and a year on their first day", function()
        assert.equals("01", ReadStats.cst_fmt("%d", ReadStats.period_start("monthly", ts)))
        assert.equals("01-01", ReadStats.cst_fmt("%m-%d", ReadStats.period_start("annually", ts)))
    end)
end)

describe("ReadStats.fetch", function()
    local function client_with(raw)
        return {
            get_read_stats = function(_client, mode, base_time)
                return raw, mode, base_time
            end,
        }
    end

    it("normalizes the payload and pins the removed local ledger field", function()
        local data = ReadStats.fetch(client_with({ totalReadTime = 42, baseTime = 1764000000 }), "monthly", nil)
        assert.equals(42, data.total_read_time)
        assert.is_nil(data.local_ledger)
        assert.is_nil(data.backlog_seconds)
    end)

    it("keeps the server-canonical base time and offers previous navigation", function()
        local data = ReadStats.fetch(client_with({ baseTime = 1764000000 }), "monthly", nil)
        assert.equals(1764000000, data.base_time)
        assert.equals(ReadStats.period_label("monthly", 1764000000), data.period_label)
        assert.equals(ReadStats.shift_period("monthly", 1764000000, -1), data.prev_base_time)
        assert.is_true(data.allow_prev)
    end)

    it("falls back to the local period start when the server omits baseTime", function()
        local seed = os.time({ year = 2026, month = 12, day = 5, hour = 12, isdst = false })
        local data = ReadStats.fetch(client_with({}), "monthly", seed)
        assert.equals(ReadStats.period_start("monthly", seed), data.base_time)
    end)

    it("allows forward navigation into a begun period and blocks a future one", function()
        local past = ReadStats.fetch(client_with({ baseTime = os.time() - 90 * 86400 }), "monthly", nil)
        assert.is_true(past.allow_next)
        local future = ReadStats.fetch(client_with({ baseTime = os.time() + 365 * 86400 }), "monthly", nil)
        assert.is_false(future.allow_next)
    end)

    it("treats overall as a single unbounded period", function()
        local data = ReadStats.fetch(client_with({}), "overall", nil)
        assert.equals(0, data.base_time)
        assert.equals("", data.period_label)
        assert.is_false(data.allow_prev)
        assert.is_false(data.allow_next)
        assert.is_nil(data.prev_base_time)
    end)

    it("defaults to the monthly mode", function()
        local mode_seen
        local client = {
            get_read_stats = function(_client, mode) mode_seen = mode return {} end,
        }
        ReadStats.fetch(client, nil, nil)
        assert.equals("monthly", mode_seen)
    end)
end)
