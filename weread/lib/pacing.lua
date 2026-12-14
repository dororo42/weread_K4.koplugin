-- Request-level pacing: every plugin HTTP request flows through
-- transport.request, which consults this module before dispatching. Three
-- in-memory, per-scope mechanisms:
--   * spacing — a small minimum gap between two requests of the same scope;
--     per-scope buckets keep chapter downloads, reading reports and login
--     traffic from bunching into bursts on the same endpoints
--   * jitter — additive 0-0.25s so consecutive gaps never land on an exact
--     fixed period
--   * cooldown — a 15/30/60/90s ladder (then a 300s default) applied to a
--     scope after the server answers 429/499 or a 4xx body saying so; a
--     success resets the ladder for that scope
-- Transport runs inline on the UI loop, so waits longer than
-- INLINE_SLEEP_MAX_SECONDS are never slept through: the request is deferred
-- with a "weread_pacing_wait:<seconds>:<scope>" error token (matches the
-- repo's string-error convention) and the caller's own retry/backoff picks
-- it up later. All time/sleep/random seams are injectable for specs.

local M = {
    _NAME = "weread.lib.pacing",
    -- Seconds to keep between two requests of the same scope. Small by
    -- design: the reading-report cadence (read_report) owns the big
    -- rhythm; pacing only smooths same-scope bursts.
    SPACING_SECONDS = {
        report = 0.35,
        content = 0.35,
        mp = 0.35,
        login = 0.5,
        gateway = 0.35,
        other = 0.35,
        asset = 0,
    },
    DEFAULT_SPACING_SECONDS = 0.35,
    -- Additive jitter ceiling; each reservation waits spacing + random*JITTER.
    JITTER_SECONDS = 0.25,
    -- Consecutive server pushback in one scope cools that scope down for
    -- LADDER_SECONDS[1..n], then COOLDOWN_SECONDS.
    LADDER_SECONDS = { 15, 30, 60, 90 },
    COOLDOWN_SECONDS = 300,
    -- 2026-12-14 code review: transport runs on the KOReader UI loop. Never
    -- block it for cooldown-scale waits; 1s covers normal spacing+jitter
    -- only, while 15/30/60/90/300s cooldowns are deferred.
    INLINE_SLEEP_MAX_SECONDS = 1,
    -- Master switch (mirrors settings "pacing".enabled; menu-toggleable).
    enabled = true,
}

local socket_ok, socket = pcall(require, "socket")

-- Fractional clocks matter for the sub-second spacing; without luasocket
-- (spec runtime) os.time's integer seconds still keep the cooldown maths
-- honest, and sleep stays nil so nothing ever blocks.
M.now = socket_ok and socket and socket.gettime or os.time
M.sleep = socket_ok and socket and socket.sleep or nil
-- 2026-12-14: never reseed the process-wide math.random table (KOReader
-- shares it). A module-local Park-Miller generator keeps jitter varied
-- without perturbing other plugins.
local rng_state = (os.time() % 2147483646) + 1
local function local_random()
    rng_state = (16807 * rng_state) % 2147483647
    return rng_state / 2147483647
end
M.random = local_random

local scopes = {}

local function host_matches(host, suffix)
    return host == suffix:sub(2) or host:sub(-#suffix) == suffix
end

local function state(scope)
    local s = scopes[scope]
    if not s then
        s = { next_at = 0, penalty_index = 0, cooldown_until = 0 }
        scopes[scope] = s
    end
    return s
end

-- Clears every scope bucket (spec seams; runtime state is process-lifetime).
function M.reset()
    for key in pairs(scopes) do
        scopes[key] = nil
    end
end

-- Scope buckets: weread API families get their own gap so a chapter download
-- run never collides with the reading report or login renewal cadence;
-- image/asset hosts are spaced at zero (no gap). Anything outside the
-- plugin's own hosts (mock gateways, external sites) returns nil and is
-- never paced.
function M.scope_for_url(url)
    local text = tostring(url or "")
    local host = text:match("^https?://([^/:]+)")
        or text:match("^//([^/:]+)") or ""
    host = host:lower()
    local path = text:match("^https?://[^/]+(/[%w%.%/_%-]*)") or ""
    if host_matches(host, ".i.weread.qq.com") then
        return "gateway"
    end
    if host_matches(host, ".weread.qq.com") then
        if path == "/web/book/read" or path == "/web/book/getProgress" then
            return "report"
        end
        if path:find("/web/book/", 1, true) == 1
            or path:find("/web/reader/", 1, true) == 1 then
            return "content"
        end
        if path:find("/web/mp/", 1, true) == 1 then
            return "mp"
        end
        if path:find("/web/login/", 1, true) == 1
            or path:find("/api/auth/", 1, true) == 1 then
            -- ENG-05: QR uid/otp/loginInfo endpoints are /api/auth/*, not
            -- /web/login/*. They used to be classified as "asset" (spacing 0).
            return "login"
        end
        -- res./cdn./p* image subdomains carry non-/web/ paths.
        return "asset"
    end
    if host_matches(host, ".mmbiz.qpic.cn")
        or host_matches(host, ".mmbiz.qlogo.cn") then
        return "asset"
    end
    return nil
end

-- True when the server is pushing back: 429/499 status, or a 4xx body whose
-- head says so (rate-limit bodies are tiny; the head-only scan keeps
-- multi-megabyte chapter payloads cheap).
function M.is_rate_limited(http_code, body)
    local code = tonumber(http_code)
    if code == 429 or code == 499 then
        return true
    end
    if not code or code < 400 or code >= 600 then
        return false
    end
    local head = tostring(body or ""):sub(1, 2048):lower()
    return head:find("too many requests", 1, true) ~= nil
        or head:find("rate limit", 1, true) ~= nil
        or head:find("请求频率超限", 1, true) ~= nil
        or head:find("请求频率受限", 1, true) ~= nil
end

-- Books the next send slot for the scope and returns the seconds the caller
-- must wait before dispatching (0 = go now). Long waits return unbooked: a
-- deferred attempt re-reserves when it actually runs.
function M.reserve(scope)
    local s = state(scope)
    local now = M.now()
    local wait = math.max(0, math.max(s.cooldown_until, s.next_at) - now)
    if wait > M.INLINE_SLEEP_MAX_SECONDS then
        return wait
    end
    local spacing = M.SPACING_SECONDS[scope]
    if spacing == nil then
        spacing = M.DEFAULT_SPACING_SECONDS
    end
    local send_at = now + wait
    s.next_at = send_at + spacing
        + (spacing > 0 and (M.random() * M.JITTER_SECONDS) or 0)
    return wait
end

-- Advance the cooldown ladder for the scope (consecutive pushback escalates;
-- note_success resets). Returns the applied cooldown seconds.
function M.penalize(scope)
    local s = state(scope)
    s.penalty_index = math.min((s.penalty_index or 0) + 1, #M.LADDER_SECONDS + 1)
    local delay = M.LADDER_SECONDS[s.penalty_index] or M.COOLDOWN_SECONDS
    s.cooldown_until = M.now() + delay
    return delay
end

function M.note_success(scope)
    local s = state(scope)
    s.penalty_index = 0
    s.cooldown_until = 0
end

function M.reserve_for_url(url)
    if not M.enabled then
        return nil, nil
    end
    local scope = M.scope_for_url(url)
    if not scope then
        return nil, nil
    end
    return M.reserve(scope), scope
end

function M.penalize_url(url)
    local scope = M.scope_for_url(url)
    if scope then
        M.penalize(scope)
    end
end

function M.note_success_url(url)
    local scope = M.scope_for_url(url)
    if scope then
        M.note_success(scope)
    end
end

function M.set_enabled(value)
    M.enabled = value == true
end

return M
