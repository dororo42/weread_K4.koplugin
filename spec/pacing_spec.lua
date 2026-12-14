-- Unit tests for weread/lib/pacing.lua (request-level pacing): scope
-- classification, per-scope spacing with additive jitter, the cooldown
-- ladder, and the defer token contract. All time/random seams are injected;
-- the module's own state is reset between tests.
--
-- The module is loaded FRESH: earlier specs (client_redirect_spec) install
-- a passive pacing stub whose entries must not shadow the real module here.
-- The saved package state is restored on teardown.
local SAVED = {}
local STUB_NAMES = { "weread.lib.pacing", "socket" }
for _, name in ipairs(STUB_NAMES) do
    SAVED[name] = { loaded = package.loaded[name], preload = package.preload[name] }
    package.preload[name] = nil
    package.loaded[name] = nil
end
teardown(function()
    for _, name in ipairs(STUB_NAMES) do
        package.preload[name] = SAVED[name] and SAVED[name].preload or nil
        package.loaded[name] = SAVED[name] and SAVED[name].loaded or nil
    end
end)

local Pacing = require("weread.lib.pacing")

-- Slots are booked as (now + wait); the six-digit whole-seconds part eats
-- float64 headroom, so gap assertions compare with a tolerance instead of
-- exact float equality.
local function almost_equal(actual, expected)
    assert.is_true(math.abs(actual - expected) < 1e-6,
        tostring(actual) .. " ~= " .. tostring(expected))
end

describe("Pacing.scope_for_url", function()
    it("buckets the reading-report endpoints", function()
        assert.equals("report", Pacing.scope_for_url("https://weread.qq.com/web/book/read"))
        assert.equals("report",
            Pacing.scope_for_url("https://weread.qq.com/web/book/getProgress?b=x"))
    end)

    it("buckets chapter and reader traffic as content", function()
        assert.equals("content",
            Pacing.scope_for_url("https://weread.qq.com/web/book/chapterInfos"))
        assert.equals("content",
            Pacing.scope_for_url("https://weread.qq.com/web/book/chapter/abc?v=1"))
        assert.equals("content",
            Pacing.scope_for_url("https://weread.qq.com/web/reader/x"))
    end)

    it("buckets mp, login and gateway families", function()
        assert.equals("mp", Pacing.scope_for_url("https://weread.qq.com/web/mp/articles"))
        assert.equals("login", Pacing.scope_for_url("https://weread.qq.com/web/login/renewal"))
        assert.equals("gateway",
            Pacing.scope_for_url("https://i.weread.qq.com/api/agent/gateway"))
    end)

    it("buckets image and asset hosts with no gap", function()
        assert.equals("asset", Pacing.scope_for_url("https://res.weread.qq.com/a/b.png"))
        assert.equals("asset", Pacing.scope_for_url("//p3.weread.qq.com/img/c.jpg"))
        assert.equals("asset", Pacing.scope_for_url("https://mmbiz.qpic.cn/m/a.jpg"))
        assert.equals(0, Pacing.SPACING_SECONDS.asset)
    end)

    it("never paces foreign hosts or malformed urls", function()
        assert.is_nil(Pacing.scope_for_url("http://127.0.0.1:4321/web/book/read"))
        assert.is_nil(Pacing.scope_for_url("https://mp.weixin.qq.com/s/abc"))
        assert.is_nil(Pacing.scope_for_url("https://stub.invalid/"))
        assert.is_nil(Pacing.scope_for_url(nil))
        assert.is_nil(Pacing.scope_for_url(""))
    end)
end)

describe("Pacing.reserve spacing", function()
    before_each(function()
        Pacing.reset()
        Pacing.set_enabled(true)
    end)

    it("sends the first request of a scope immediately", function()
        local now = 1000000
        Pacing.now = function() return now end
        Pacing.random = function() return 0.5 end
        assert.equals(0, Pacing.reserve("report"))
    end)

    it("keeps the spacing gap between same-scope requests", function()
        local now = 1000000
        Pacing.now = function() return now end
        Pacing.random = function() return 0.5 end
        Pacing.reserve("report")
        -- spacing 0.35 + jitter 0.5*0.25 = 0.475 (deterministic stub).
        almost_equal(Pacing.reserve("report"), 0.475)
    end)

    it("jitter spans the full 0-0.25s band", function()
        local now = 1000000
        Pacing.now = function() return now end
        -- Step like transport does with a real clock: wait out the returned
        -- gap, then reserve again. A booking's jitter shows up in the NEXT
        -- request's wait.
        local function step()
            local wait = Pacing.reserve("report")
            now = now + wait
            return wait
        end
        Pacing.random = function() return 0 end
        step()
        almost_equal(step(), 0.35)
        Pacing.random = function() return 1 end
        step()
        almost_equal(step(), 0.6)
    end)

    it("keeps scopes independent", function()
        local now = 1000000
        Pacing.now = function() return now end
        Pacing.random = function() return 0.5 end
        Pacing.reserve("report")
        assert.equals(0, Pacing.reserve("content"))
        assert.equals(0, Pacing.reserve("login"))
    end)

    it("applies no gap to the asset scope", function()
        local now = 1000000
        Pacing.now = function() return now end
        Pacing.random = function() return 0.5 end
        assert.equals(0, Pacing.reserve("asset"))
        assert.equals(0, Pacing.reserve("asset"))
        assert.equals(0, Pacing.reserve("asset"))
    end)

    it("uses the default spacing for unknown scopes", function()
        local now = 1000000
        Pacing.now = function() return now end
        Pacing.random = function() return 0 end
        Pacing.reserve("future_scope")
        almost_equal(Pacing.reserve("future_scope"), Pacing.DEFAULT_SPACING_SECONDS)
    end)
end)

describe("Pacing cooldown ladder", function()
    before_each(function()
        Pacing.reset()
        Pacing.set_enabled(true)
    end)

    it("climbs 15/30/60/90 then holds the default", function()
        local now = 1000000
        Pacing.now = function() return now end
        Pacing.random = function() return 0 end
        assert.equals(15, Pacing.penalize("report"))
        assert.equals(30, Pacing.penalize("report"))
        assert.equals(60, Pacing.penalize("report"))
        assert.equals(90, Pacing.penalize("report"))
        assert.equals(300, Pacing.penalize("report"))
        assert.equals(300, Pacing.penalize("report"))
    end)

    it("defers on cooldown without booking the send slot", function()
        local now = 1000000
        Pacing.now = function() return now end
        Pacing.random = function() return 0 end
        Pacing.penalize("report")
        -- 15s > INLINE_SLEEP_MAX: the caller must defer, and the slot must
        -- stay untouched so a retry re-reserves against the same deadline.
        assert.equals(15, Pacing.reserve("report"))
        assert.equals(15, Pacing.reserve("report"))
        now = 1000014
        assert.equals(1, Pacing.reserve("report"))
        now = 1000015
        -- Cooldown cleared, but the slot booked at 1000014 still gates.
        almost_equal(Pacing.reserve("report"), 0.35)
        now = 1000016
        assert.equals(0, Pacing.reserve("report"))
    end)

    it("resets the ladder on success", function()
        local now = 1000000
        Pacing.now = function() return now end
        Pacing.penalize("report")
        Pacing.penalize("report")
        Pacing.note_success("report")
        assert.equals(15, Pacing.penalize("report"))
    end)

    it("clears an active cooldown on success", function()
        local now = 1000000
        Pacing.now = function() return now end
        Pacing.random = function() return 0 end
        Pacing.penalize("report")
        assert.equals(15, Pacing.reserve("report"))
        Pacing.note_success("report")
        assert.equals(0, Pacing.reserve("report"))
    end)

    it("keeps ladders per scope", function()
        local now = 1000000
        Pacing.now = function() return now end
        Pacing.penalize("content")
        Pacing.penalize("content")
        assert.equals(15, Pacing.penalize("report"))
        assert.equals(60, Pacing.penalize("content"))
    end)
end)

describe("Pacing.is_rate_limited", function()
    it("flags 429 and 499 statuses", function()
        assert.is_true(Pacing.is_rate_limited(429))
        assert.is_true(Pacing.is_rate_limited("429"))
        assert.is_true(Pacing.is_rate_limited(499))
    end)

    it("flags 4xx bodies that say they are rate limited", function()
        assert.is_true(Pacing.is_rate_limited(403,
            '{"errCode":-10102,"errMsg":"请求频率超限"}'))
        assert.is_true(Pacing.is_rate_limited(400, "HTTP 400 Too Many Requests"))
        assert.is_true(Pacing.is_rate_limited(403, "rate limited by upstream"))
        assert.is_true(Pacing.is_rate_limited(403, "请求频率受限"))
    end)

    it("scans only the response head", function()
        local filler = string.rep("x", 2048)
        assert.is_false(Pacing.is_rate_limited(403, filler .. "too many requests"))
        assert.is_true(Pacing.is_rate_limited(403, filler:sub(1, 2000) .. "rate limit"))
    end)

    it("ignores successes and unrelated failures", function()
        assert.is_false(Pacing.is_rate_limited(200))
        assert.is_false(Pacing.is_rate_limited(200, "rate limit"))
        assert.is_false(Pacing.is_rate_limited(404, "not found"))
        assert.is_false(Pacing.is_rate_limited(500, "internal error"))
        assert.is_false(Pacing.is_rate_limited(nil))
    end)
end)

describe("Pacing enabled switch and url wrappers", function()
    before_each(function()
        Pacing.reset()
        Pacing.set_enabled(true)
    end)

    it("respects the enabled flag for reservations", function()
        local now = 1000000
        Pacing.now = function() return now end
        Pacing.random = function() return 0 end
        Pacing.set_enabled(false)
        local wait, scope = Pacing.reserve_for_url("https://weread.qq.com/web/book/read")
        assert.is_nil(wait)
        assert.is_nil(scope)
        Pacing.set_enabled(true)
        wait, scope = Pacing.reserve_for_url("https://weread.qq.com/web/book/read")
        assert.equals(0, wait)
        assert.equals("report", scope)
    end)

    it("returns no scope for unpaced urls", function()
        local now = 1000000
        Pacing.now = function() return now end
        local wait, scope = Pacing.reserve_for_url("http://127.0.0.1:1/x")
        assert.is_nil(wait)
        assert.is_nil(scope)
    end)

    it("penalize_url and note_success_url follow the url scope", function()
        local now = 1000000
        Pacing.now = function() return now end
        Pacing.random = function() return 0 end
        Pacing.penalize_url("https://weread.qq.com/web/login/renewal")
        Pacing.penalize_url("https://weread.qq.com/web/login/renewal")
        assert.equals(30, Pacing.reserve("login"))
        Pacing.note_success_url("https://weread.qq.com/web/login/renewal")
        assert.equals(0, Pacing.reserve("login"))
        -- Foreign urls are silently ignored.
        Pacing.penalize_url("http://127.0.0.1:1/x")
        Pacing.note_success_url(nil)
    end)
end)

describe("Pacing UI-loop safety (2026-12-14 review)", function()
    it("caps inline sleep to sub-second gaps only", function()
        assert.equals(1, Pacing.INLINE_SLEEP_MAX_SECONDS)
    end)

    it("uses a module-local PRNG without reseeding math.random", function()
        local saved = math.randomseed
        local called = false
        rawset(math, "randomseed", function() called = true end)
        local a, b = Pacing.random(), Pacing.random()
        rawset(math, "randomseed", saved)
        assert.is_false(called)
        assert.is_true(type(a) == "number" and type(b) == "number")
    end)
end)
