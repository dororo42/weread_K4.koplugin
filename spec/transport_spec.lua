local module_name = "weread.lib.transport"

describe("weread.lib.transport deterministic selection", function()
    local saved, getenv, env, options, state, k4tls, http
    before_each(function()
        saved = {}
        for _, name in ipairs({ module_name, "weread.lib.k4tls", "socket.http" }) do
            saved[name] = { loaded = package.loaded[name], preload = package.preload[name] }
            package.loaded[name] = nil
        end
        getenv = os.getenv
        env = nil
        rawset(os, "getenv", function(name)
            if name == "WEREAD_TLS_BACKEND" then return env end
            return getenv(name)
        end)
        options = { available = true }
        state = { probes = 0, tls_calls = 0, http_calls = 0 }
        k4tls = {
            is_available = function()
                state.probes = state.probes + 1
                return options.available
            end,
            request = function(req)
                state.tls_calls = state.tls_calls + 1
                state.request = req
                if options.tls_error then return nil, options.tls_error end
                if options.tls_exception then error(options.tls_exception) end
                return 1, 201, state.tls_headers, "TLS status"
            end,
        }
        http = { request = function(req)
            state.http_calls = state.http_calls + 1
            state.request = req
            if options.http_error then return nil, options.http_error end
            return 1, 202, state.http_headers, "LuaSec status"
        end }
        state.tls_headers, state.http_headers = { TLS = "yes" }, { LuaSec = "yes" }
        package.preload["weread.lib.k4tls"] = function()
            if options.missing_tls then error("stub: missing k4tls module") end
            return k4tls
        end
        package.preload["socket.http"] = function()
            if options.missing_http then error("stub: missing socket.http module") end
            return http
        end
    end)
    after_each(function()
        rawset(os, "getenv", getenv)
        for name, previous in pairs(saved) do
            package.loaded[name], package.preload[name] = previous.loaded, previous.preload
        end
    end)

    local function check_request(transport, tls)
        local req = { url = "https://stub.invalid/", sink = function() return 1 end }
        local first, code, headers, status = transport.request(req)
        assert.equals(1, first)
        assert.equals(tls and 201 or 202, code)
        assert.equals(tls and state.tls_headers or state.http_headers, headers)
        assert.equals(tls and "TLS status" or "LuaSec status", status)
        assert.equals(req, state.request)
        assert.equals(tls and 1 or 0, state.tls_calls)
        assert.equals(tls and 0 or 1, state.http_calls)
    end
    it("defaults to LuaSec even with a loadable TLS library", function()
        local transport = require(module_name)
        assert.equals("luasec", transport.backend)
        local backend, reason = transport.resolve()
        assert.is_nil(backend)
        assert.equals("luasec", reason)
        check_request(transport, false)
        assert.equals(0, state.probes)
    end)
    for _, chosen in ipairs({ "luasec", "typo", "", false }) do
        it("fails safe without probing k4tls for backend " .. tostring(chosen), function()
            local transport = require(module_name)
            transport.backend = chosen
            local backend, reason = transport.resolve()
            assert.is_nil(backend)
            assert.equals("luasec", reason)
            check_request(transport, false)
            assert.equals(0, state.probes)
        end)
    end
    for _, chosen in ipairs({ "auto", "k4tls" }) do
        it("honors explicit " .. chosen .. " selection", function()
            local transport = require(module_name)
            transport.backend = chosen
            local backend, reason = transport.resolve()
            assert.equals(k4tls, backend)
            assert.equals("k4tls", reason)
            check_request(transport, true)
        end)
        it("falls back if " .. chosen .. " cannot load the library", function()
            options.available = false
            local transport = require(module_name)
            transport.backend = chosen
            local backend, reason = transport.resolve()
            assert.is_nil(backend)
            -- k4tls-unavailable-fallback (2026-11-10, P1-A WIP alignment):
            -- an EXPLICIT k4tls selection that cannot load must keep a
            -- searchable reason so the deploy/gate check does not mistake
            -- it for a normal LuaSec success; auto keeps luasec-fallback.
            local expected_reason = chosen == "k4tls"
                and "k4tls-unavailable-fallback" or "luasec-fallback"
            assert.equals(expected_reason, reason)
            assert.equals(expected_reason, transport.last_reason)
            check_request(transport, false)
        end)
        it("falls back if " .. chosen .. " cannot load the k4tls module", function()
            options.missing_tls = true
            local transport = require(module_name)
            transport.backend = chosen
            local backend, reason = transport.resolve()
            assert.is_nil(backend)
            local expected_reason = chosen == "k4tls"
                and "k4tls-unavailable-fallback" or "luasec-fallback"
            assert.equals(expected_reason, reason)
            check_request(transport, false)
            assert.equals(0, state.probes)
        end)
    end
    for _, chosen in ipairs({ "auto", "k4tls", "luasec", "typo" }) do
            -- 2026-11-12: the menu's explicit selection must outrank the
        -- deploy-side env default, otherwise a checked item could never
        -- override koreader.sh's WEREAD_TLS_BACKEND.
        it("lets an explicit k4tls choice outrank a luasec environment override", function()
            options.available = true
            local transport = require(module_name)
            transport.backend_explicit = true
            transport.backend = "k4tls"
            env = "luasec"
            local backend, reason = transport.resolve()
            assert.equals(k4tls, backend)
            assert.equals("k4tls", reason)
        end)
        it("lets an explicit luasec choice outrank a k4tls environment override", function()
            options.available = true
            local transport = require(module_name)
            transport.backend_explicit = true
            transport.backend = "luasec"
            env = "k4tls"
            local backend, reason = transport.resolve()
            assert.is_nil(backend)
            assert.equals("luasec", reason)
        end)
    it("honors the environment override " .. chosen, function()
            env = chosen
            local transport = require(module_name)
            transport.backend = chosen == "luasec" and "k4tls" or "luasec"
            local tls = chosen == "auto" or chosen == "k4tls"
            check_request(transport, tls)
            assert.equals(tls and 1 or 0, state.probes)
        end)
    end
    it("ignores an empty environment override", function()
        env = ""
        local transport = require(module_name)
        transport.backend = "k4tls"
        check_request(transport, true)
    end)
    for _, backend in ipairs({ "luasec", "auto", "k4tls" }) do
        it("returns nil,error when no backend is available for " .. backend, function()
            options.available, options.missing_http = false, true
            local transport = require(module_name)
            transport.backend = backend
            local first, err, third = transport.request({ url = "https://stub.invalid/" })
            assert.is_nil(first)
            assert.equals("transport: no backend available", err)
            assert.is_nil(third)
            assert.equals(0, state.tls_calls)
            assert.equals(0, state.http_calls)
        end)
    end
    it("can use k4tls without LuaSec installed when explicitly enabled", function()
        options.missing_http = true
        local transport = require(module_name)
        transport.backend = "k4tls"
        check_request(transport, true)
    end)
    it("preserves LuaSec nil,error without changing its shape", function()
        options.http_error = "LuaSec failure"
        local transport = require(module_name)
        transport.backend = "luasec"
        local first, err, third = transport.request({})
        assert.is_nil(first)
        assert.equals("LuaSec failure", err)
        assert.is_nil(third)
        assert.equals(1, state.http_calls)
        assert.equals(0, state.tls_calls)
    end)
    it("does not retry TLS request failures through LuaSec", function()
        options.tls_error = "certificate verify failed"
        local transport = require(module_name)
        transport.backend = "k4tls"
        local first, err, third = transport.request({})
        assert.is_nil(first)
        assert.equals("certificate verify failed", err)
        assert.is_nil(third)
        assert.equals(1, state.tls_calls)
        assert.equals(0, state.http_calls)
    end)
    it("does not swallow TLS exceptions or retry through LuaSec", function()
        options.tls_exception = "TLS raised"
        local transport = require(module_name)
        transport.backend = "auto"
        local ok, err = pcall(transport.request, {})
        assert.is_false(ok)
        assert.truthy(tostring(err):find("TLS raised", 1, true))
        assert.equals(1, state.tls_calls)
        assert.equals(0, state.http_calls)
    end)
end)

-- Request pacing behind transport.request: short same-scope gaps are slept
-- inline; cooldown-scale waits defer the request with a weread_pacing_wait
-- token; non-weread URLs and a disabled switch skip pacing entirely.
describe("weread.lib.transport request pacing hook", function()
    local saved, state, http
    before_each(function()
        saved = {}
        for _, name in ipairs(
            { module_name, "weread.lib.k4tls", "socket.http", "weread.lib.pacing" }) do
            saved[name] = { loaded = package.loaded[name], preload = package.preload[name] }
            package.loaded[name] = nil
        end
        package.preload["weread.lib.k4tls"] = function()
            return { is_available = function() return false end }
        end
        state = { http_calls = 0, sleeps = {} }
        http = { request = function(_req)
            state.http_calls = state.http_calls + 1
            return 1, 200, {}, "OK"
        end }
        package.preload["socket.http"] = function() return http end
    end)
    after_each(function()
        for name, previous in pairs(saved) do
            package.loaded[name], package.preload[name] = previous.loaded, previous.preload
        end
        -- The restored pacing instance (shared with other specs) must come
        -- back enabled and with clean state.
        local ok, pacing = pcall(require, "weread.lib.pacing")
        if ok and type(pacing) == "table" then
            pacing.set_enabled(true)
            pacing.reset()
        end
    end)

    local function load_paced_transport()
        local transport = require(module_name)
        local pacing = require("weread.lib.pacing")
        pacing.reset()
        pacing.set_enabled(true)
        local now = 1000000
        pacing.now = function() return now end
        pacing.set_now = function(value) now = value end
        pacing.random = function() return 0.5 end
        pacing.sleep = function(seconds)
            table.insert(state.sleeps, seconds)
        end
        return transport, pacing
    end

    it("defers requests while the scope cooldown exceeds the inline ceiling", function()
        local transport, pacing = load_paced_transport()
        pacing.penalize_url("https://weread.qq.com/web/book/read")
        local first, err = transport.request(
            { url = "https://weread.qq.com/web/book/read" })
        assert.is_nil(first)
        assert.equals("weread_pacing_wait:15.000:report", err)
        assert.equals(0, state.http_calls)
        assert.equals(0, #state.sleeps)
        -- The slot is left untouched: the retry defers again unchanged.
        local first2, err2 = transport.request(
            { url = "https://weread.qq.com/web/book/read" })
        assert.is_nil(first2)
        assert.equals("weread_pacing_wait:15.000:report", err2)
        assert.equals(0, state.http_calls)
        -- Past the cooldown the request dispatches immediately.
        pacing.set_now(1000015)
        local first3 = transport.request(
            { url = "https://weread.qq.com/web/book/read" })
        assert.equals(1, first3)
        assert.equals(1, state.http_calls)
    end)

    it("sleeps through short same-scope gaps inline", function()
        local transport = load_paced_transport()
        local read_url = "https://weread.qq.com/web/book/read"
        assert.equals(1, transport.request({ url = read_url }))
        assert.equals(1, transport.request({ url = read_url }))
        -- spacing 0.35 + jitter 0.5*0.25 = 0.475 (deterministic random stub);
        -- the slot arithmetic carries a 1e6 whole-seconds part, so compare
        -- with a tolerance.
        assert.is_true(math.abs(state.sleeps[1] - (0.35 + 0.5 * 0.25)) < 1e-6)
        assert.equals(2, state.http_calls)
        -- A different scope never waits on the report bucket (fresh bucket,
        -- wait 0, no sleep call at all).
        local slept_before = #state.sleeps
        assert.equals(1, transport.request(
            { url = "https://weread.qq.com/web/book/chapterInfos" }))
        assert.equals(slept_before, #state.sleeps)
        assert.equals(3, state.http_calls)
    end)

    it("skips pacing for non-weread urls and when disabled", function()
        local transport, pacing = load_paced_transport()
        local mock_url = "http://127.0.0.1:4321/web/book/read"
        assert.equals(1, transport.request({ url = mock_url }))
        assert.equals(1, transport.request({ url = mock_url }))
        assert.equals(2, state.http_calls)
        assert.equals(0, #state.sleeps)
        pacing.set_enabled(false)
        assert.equals(1, transport.request(
            { url = "https://weread.qq.com/web/book/read" }))
        assert.equals(1, transport.request(
            { url = "https://weread.qq.com/web/book/read" }))
        assert.equals(4, state.http_calls)
        assert.equals(0, #state.sleeps)
    end)
end)
