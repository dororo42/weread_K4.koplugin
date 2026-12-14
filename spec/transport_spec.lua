local module_name = "weread.lib.transport"

describe("weread.lib.transport deterministic selection (LuaSec-only)", function()
    local saved, getenv, env, options, state, http, k4tls_requires
    before_each(function()
        saved = {}
        for _, name in ipairs({ module_name, "socket.http" }) do
            saved[name] = { loaded = package.loaded[name], preload = package.preload[name] }
            package.loaded[name] = nil
        end
        k4tls_requires = 0
        package.preload["weread.lib.k4tls"] = function()
            k4tls_requires = k4tls_requires + 1
            error("mainline must never require the archived k4tls module")
        end
        getenv = os.getenv
        env = nil
        rawset(os, "getenv", function(name)
            if name == "WEREAD_TLS_BACKEND" then return env end
            return getenv(name)
        end)
        options = {}
        state = { http_calls = 0 }
        http = { request = function(req)
            state.http_calls = state.http_calls + 1
            state.request = req
            if options.http_error then return nil, options.http_error end
            return 1, 202, state.http_headers, "LuaSec status"
        end }
        state.http_headers = { LuaSec = "yes" }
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
        package.preload["weread.lib.k4tls"] = nil
    end)

    local function check_request(transport)
        local req = { url = "https://stub.invalid/", sink = function() return 1 end }
        local first, code, headers, status = transport.request(req)
        assert.equals(1, first)
        assert.equals(202, code)
        assert.equals(state.http_headers, headers)
        assert.equals("LuaSec status", status)
        assert.equals(req, state.request)
        assert.equals(1, state.http_calls)
    end

    it("never loads the archived k4tls module, even for legacy selections", function()
        local transport = require(module_name)
        assert.equals(0, k4tls_requires)
        assert.is_nil(select(1, transport.resolve()))
        transport.backend = "k4tls"
        local backend, reason = transport.resolve()
        assert.is_nil(backend)
        assert.equals("k4tls-unavailable-fallback", reason)
        assert.equals(0, k4tls_requires, "mainline must not require archived code")
        check_request(transport)
    end)

    it("defaults to LuaSec", function()
        local transport = require(module_name)
        assert.equals("luasec", transport.backend)
        local backend, reason = transport.resolve()
        assert.is_nil(backend)
        assert.equals("luasec", reason)
        check_request(transport)
    end)

    for _, chosen in ipairs({ "luasec", "typo", "", false, "auto" }) do
        it("resolves to LuaSec for backend " .. tostring(chosen), function()
            local transport = require(module_name)
            transport.backend = chosen
            local backend, reason = transport.resolve()
            assert.is_nil(backend)
            assert.equals("luasec", reason)
            check_request(transport)
        end)
    end

    it("falls back with a searchable reason for explicit k4tls", function()
        local transport = require(module_name)
        transport.backend = "k4tls"
        local backend, reason = transport.resolve()
        assert.is_nil(backend)
        assert.equals("k4tls-unavailable-fallback", reason)
        assert.equals("k4tls-unavailable-fallback", transport.last_reason)
        check_request(transport)
    end)

    it("lets an explicit LuaSec choice outrank a legacy k4tls env override", function()
        local transport = require(module_name)
        transport.backend_explicit = true
        transport.backend = "luasec"
        env = "k4tls"
        local backend, reason = transport.resolve()
        assert.is_nil(backend)
        assert.equals("luasec", reason)
        check_request(transport)
    end)

    it("honors a legacy k4tls environment override as a LuaSec fallback", function()
        env = "k4tls"
        local transport = require(module_name)
        local backend, reason = transport.resolve()
        assert.is_nil(backend)
        assert.equals("k4tls-unavailable-fallback", reason)
        check_request(transport)
    end)

    it("ignores an empty environment override", function()
        env = ""
        local transport = require(module_name)
        transport.backend = "k4tls"
        local _, reason = transport.resolve()
        assert.equals("k4tls-unavailable-fallback", reason)
    end)

    for _, backend in ipairs({ "luasec", "auto", "k4tls" }) do
        it("returns nil,error when no backend is available for " .. backend, function()
            options.missing_http = true
            local transport = require(module_name)
            transport.backend = backend
            local first, err, third = transport.request({ url = "https://stub.invalid/" })
            assert.is_nil(first)
            assert.equals("transport: no backend available", err)
            assert.is_nil(third)
            assert.equals(0, state.http_calls)
        end)
    end

    it("preserves LuaSec nil,error without changing its shape", function()
        options.http_error = "LuaSec failure"
        local transport = require(module_name)
        local first, err, third = transport.request({})
        assert.is_nil(first)
        assert.equals("LuaSec failure", err)
        assert.is_nil(third)
        assert.equals(1, state.http_calls)
    end)
end)

-- Request pacing behind transport.request: short same-scope gaps are slept
-- inline; cooldown-scale waits defer the request with a weread_pacing_wait
-- token; non-weread URLs and a disabled switch skip pacing entirely.
describe("weread.lib.transport request pacing hook", function()
    local saved, state, http
    before_each(function()
        saved = {}
        for _, name in ipairs({ module_name, "socket.http", "weread.lib.pacing" }) do
            saved[name] = { loaded = package.loaded[name], preload = package.preload[name] }
            package.loaded[name] = nil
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
        local first2, err2 = transport.request(
            { url = "https://weread.qq.com/web/book/read" })
        assert.is_nil(first2)
        assert.equals("weread_pacing_wait:15.000:report", err2)
        assert.equals(0, state.http_calls)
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
        assert.is_true(math.abs(state.sleeps[1] - (0.35 + 0.5 * 0.25)) < 1e-6)
        assert.equals(2, state.http_calls)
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
