local ltn12 = require("ltn12")
local logger = require("weread.lib.logger")
local socketutil = require("socketutil")
local transport = require("weread.lib.transport")
local Pacing = require("weread.lib.pacing")
local Cookie = require("weread.lib.cookie")
local WeRead = require("weread.lib.protocol")

-- P0-A (2026-09-18, crash-report E3): force IPv4-first DNS resolution at
-- module load so every request path (read/getProgress/gateway/download)
-- inherits it once. The K4 has no IPv6 stack while weread.qq.com has AAAA
-- records; the patch is pcall-guarded and falls back to the stock resolver
-- on any unexpected shape (it must never introduce a new failure mode).
-- The module handle is kept for is_resolution_error() in Client:request().
local ipv4_dns
do
    local ok_ipv4, module = pcall(require, "weread.lib.ipv4_dns")
    if ok_ipv4 and module then
        ipv4_dns = module
        local ok_patch, patch_result, patch_err = pcall(function()
            local socket = require("socket")
            return ipv4_dns.apply(socket)
        end)
        if not ok_patch then
            logger.warn("IPv4 DNS patch skipped:", tostring(patch_err))
        elseif patch_result == false then
            -- N2 (2026-10-26 unified review v3): a silent no-patch leaves
            -- AAAA-first resolution unguarded; make the fallback observable.
            logger.warn("IPv4 DNS patch not applied: socket surface missing")
        end
    end
end

local ok_json, json = pcall(require, "json")
if not ok_json then
    ok_json, json = pcall(require, "rapidjson")
end

-- Default HTTP timeout for synchronous LuaSocket requests. These run on the
-- UI thread — read-report's subprocess fork is disabled on K4
-- (read_report.lua runs the pipeline inline), so a long timeout means a
-- long UI freeze on the K4 under weak network. 8s keeps weak-network
-- tolerance while capping the worst-case freeze (K4 tuning: reduced from
-- 10s; weak-network recovery relies on retry, not long waits).
local DEFAULT_TIMEOUT_SECONDS = 8
-- N-1 (2026-10-20 audit): default ceiling for binary downloads (covers,
-- illustrations). Bounded by the sink in request(), not by a post-download
-- check — on K4's 256MB the body is already in memory by then. Generous for
-- real artwork; callers with tighter needs pass their own max_bytes.
local MAX_BINARY_BYTES = 8 * 1024 * 1024
-- ENG-01 (2026-12-13): control/text responses also need a bounded mid-body
-- sink. Chapters/archives may opt into a larger explicit max_bytes; ordinary
-- JSON/HTML must never grow an unbounded Lua string on a bad endpoint.
local MAX_TEXT_BYTES = 4 * 1024 * 1024
-- ENG-01 release gate: control-plane responses get endpoint-scale budgets.
-- These are bounded ceilings, NOT recommended allocations on K4.
local TEXT_LIMITS = {
    login = 1 * 1024 * 1024,
    report = 2 * 1024 * 1024,
    content = 8 * 1024 * 1024,
    mp = 8 * 1024 * 1024,
}
-- 2026-12-15: /shelf/sync is a gateway API (the URL alone is generic), and
-- the device shelf is ~10k books. The old 4MiB URL-default truncated it in
-- mid-body (`binary response exceeds the 4194304-byte limit`). This is still
-- a bounded ceiling, not a recommended allocation; only this endpoint gets
-- the larger budget.
local SHELF_SYNC_MAX_BYTES = 16 * 1024 * 1024
-- 2026-12-15: gateway calls share ONE URL, so the URL-based helper cannot
-- scale them individually. Keep bounded per-API ceilings; unknown APIs keep
-- the conservative 4MiB default.
local GATEWAY_API_LIMITS = {
    ["/shelf/sync"] = SHELF_SYNC_MAX_BYTES,
    ["/book/chapterinfo"] = 16 * 1024 * 1024,
    ["/book/info"] = 2 * 1024 * 1024,
    ["/book/getprogress"] = 1 * 1024 * 1024,
    ["/readdata/detail"] = 8 * 1024 * 1024,
    ["/store/search"] = 8 * 1024 * 1024,
}
local function text_limit_for(url)
    local text = tostring(url or "")
    local path = text:match("^https?://[^/]+(/[^%?#]*)") or ""
    if path:find("/web/login/", 1, true) == 1
        or path:find("/api/auth/", 1, true) == 1 then
        return TEXT_LIMITS.login
    end
    if path == "/web/book/read" or path == "/web/book/getProgress" then
        return TEXT_LIMITS.report
    end
    if path:find("/web/book/", 1, true) == 1
        or path:find("/web/reader/", 1, true) == 1 then
        return TEXT_LIMITS.content
    end
    if path:find("/web/mp/", 1, true) == 1 then
        return TEXT_LIMITS.mp
    end
    return MAX_TEXT_BYTES
end
local Client = {}
Client.__index = Client

local PluginUtil = require("weread.lib.plugin_util")

local function header_value(headers, name)
    if type(headers) ~= "table" or type(name) ~= "string" then return nil end
    if headers[name] ~= nil then return headers[name] end
    local target = name:lower()
    if headers[target] ~= nil then return headers[target] end
    for key, value in pairs(headers) do
        if type(key) == "string" and key:lower() == target then return value end
    end
    return nil
end

local function scalar_header_value(headers, name)
    local value = header_value(headers, name)
    if type(value) == "table" then
        if value[1] == nil then return nil end
        return tostring(value[1])
    end
    return value
end

local function http_error(client, code, text, headers)
    text = text or ""
    local content_type = tostring(header_value(headers, "content-type") or "unknown")
    local parts = {
        "HTTP " .. tostring(code),
        "content_type=" .. content_type,
        "body_bytes=" .. tostring(#text),
    }
    local looks_like_json = content_type:lower():find("json", 1, true)
        or text:match("^%s*{") ~= nil
        or text:match("^%s*%[") ~= nil
    if looks_like_json and #text <= 65536 then
        local ok, data = pcall(function()
            return client:json_decode(text)
        end)
        if ok and type(data) == "table" then
            local err_code = data.errCode or data.errcode or data.code
            local err_message = data.errMsg or data.errmsg or data.message or data.msg
            if err_code ~= nil then
                table.insert(parts, "error_code=" .. tostring(err_code))
            end
            if err_message ~= nil then
                local message = tostring(err_message):gsub("[%c]+", " "):sub(1, 200)
                table.insert(parts, "error_message=" .. message)
            end
        end
    end
    return table.concat(parts, ", ")
end

local function deepcopy(value)
    if type(value) ~= "table" then
        return value
    end
    local out = {}
    for key, item in pairs(value) do
        out[key] = deepcopy(item)
    end
    return out
end

local function table_summary(value)
    if type(value) ~= "table" then
        return type(value)
    end
    local count = 0
    for _key in pairs(value) do
        count = count + 1
    end
    return "table(" .. tostring(count) .. ")"
end

local function log_error(err)
    local text = tostring(err):gsub("[%c]+", " ")
    if #text > 500 then
        return text:sub(1, 500) .. "..."
    end
    return text
end

local function log_response(label, context, text)
    context = context or {}
    text = text or ""
    -- S-01 (2026-09-05): redact credential-looking values before the body
    -- reaches crash.log (see PluginUtil.redact_body).
    -- F-13 (2026-10-05 audit): redact BEFORE truncating. The JSON redaction
    -- pattern requires the closing quote, so a credential whose value
    -- crossed the 500-byte cut no longer matched and leaked raw into
    -- crash.log (the file users paste into issues).
    local redacted_text = PluginUtil.redact_body(text)
    local truncated_text = #redacted_text > 500
        and redacted_text:sub(1, 500) .. "...[truncated]" or redacted_text
    logger.err(
        label,
        "method=", tostring(context.method or "unknown"),
        "url=", tostring(PluginUtil.display_error(context.url or "unknown")),
        "api=", tostring(context.api_name or "unknown"),
        "status=", tostring(context.code or "unknown"),
        "content_type=", tostring(header_value(context.headers, "content-type") or "unknown"),
        "body_bytes=", tostring(#text),
        "response_body=", PluginUtil.redact_body(truncated_text)
    )
end

local function merge_req_opts(default_opts, user_opts)
    default_opts = default_opts or {}
    local result = deepcopy(default_opts)
    if not user_opts then
        return result
    end
    for k, v in pairs(user_opts) do
        if k == "headers" and type(v) == "table" then
            result.headers = type(result.headers) == "table" and result.headers or {}
            -- S-19 (2026-09-05): index existing headers by lowercase name
            -- once and keep the index updated while replacing, instead of
            -- rescanning every existing header per incoming key.
            local headers = result.headers
            local lower_index = {}
            for existing_key in pairs(headers) do
                if type(existing_key) == "string" then
                    lower_index[existing_key:lower()] = existing_key
                end
            end
            for hk, hv in pairs(v) do
                local target = tostring(hk):lower()
                local existing = lower_index[target]
                if existing ~= nil then
                    headers[existing] = nil
                end
                headers[hk] = deepcopy(hv)
                lower_index[target] = hk
            end
        else
            result[k] = deepcopy(v)
        end
    end
    return result
end

local function is_weread_url(url)
    local scheme, authority = tostring(url or ""):match("^(https?)://([^/]+)")
    if not scheme or scheme ~= "https" then
        return false
    end
    local host = authority:lower():gsub(":%d+$", "")
    return host == "weread.qq.com" or host:sub(-#".weread.qq.com") == ".weread.qq.com"
end

local function absolute_url(base_url, location)
    if type(location) ~= "string" or location == "" then
        return nil
    end
    if location:match("^https?://") then
        return location
    end
    if location:sub(1, 2) == "//" then
        local scheme = tostring(base_url or ""):match("^(https?)://")
        if scheme then
            return scheme .. ":" .. location
        end
    end
    local scheme, host = tostring(base_url or ""):match("^(https?)://([^/]+)")
    if not scheme then
        return location
    end
    if location:sub(1, 1) == "/" then
        return scheme .. "://" .. host .. location
    end
    local prefix = base_url:match("^(https?://.*/)") or (scheme .. "://" .. host .. "/")
    return prefix .. location
end

local function url_origin(url)
    local scheme, authority = tostring(url or ""):match("^(https?)://([^/]+)")
    if not scheme then
        return nil
    end
    return scheme:lower() .. "://" .. authority:lower()
end

local function clear_cross_origin_headers(headers)
    for key in pairs(headers or {}) do
        local name = tostring(key):lower()
        if name == "authorization" or name == "cookie" or name == "origin"
            or name == "referer" or name == "x-wr-ticket" or name == "x-wrpa-0"
            or name:sub(1, 5) == "x-wr-" then
            headers[key] = nil
        end
    end
end

-- B-3 (2026-10-20 audit, ported from welite's mock service design): a
-- test-only origin override for the CI fault-injection gateway
-- (dev/mock_gateway.py). When set, every https://*.weread.qq.com URL is
-- rewritten to the given origin (e.g. http://127.0.0.1:PORT) so specs can
-- drive the REAL luasocket transport against slow/dropping/empty servers.
-- Production code never calls set_test_origin; nil restores live behaviour.
local test_origin
function Client.set_test_origin(origin)
    if origin == nil then
        test_origin = nil
        return
    end
    origin = tostring(origin):gsub("/+$", "")
    test_origin = origin ~= "" and origin or nil
end

local function rewrite_test_url(url)
    if not test_origin or type(url) ~= "string" then
        return url
    end
    -- Matches the bare origin ("weread.qq.com") and any subdomain
    -- ("i.weread.qq.com"); CDN hosts (wered.127.net etc.) are untouched.
    return (url:gsub("^https://[%w%-]*%.?weread%.qq%.com", test_origin))
end

function Client:new(settings)
    return setmetatable({
        settings = settings,
    }, self)
end

function Client:json_encode(data)
    if not ok_json then
        error("JSON module is not available")
    end
    if json.encode then
        return json.encode(data)
    end
    return json:encode(data)
end

function Client:json_decode(text)
    if not ok_json then
        error("JSON module is not available")
    end
    if json.decode then
        return json.decode(text)
    end
    return json:decode(text)
end

function Client:decode_http_json(text, context)
    local ok, data = pcall(self.json_decode, self, text)
    if not ok then
        log_response("HTTP JSON decode failed:", context, text)
        error(data, 0)
    end

    if type(data) == "table" then
        local err_code = data.errCode or data.errcode
        local failed_succ = data.succ ~= nil
            and data.succ ~= true
            and tonumber(data.succ) ~= 1
        if (err_code ~= nil and tonumber(err_code) ~= 0) or failed_succ then
            log_response("API response reported an error:", context, text)
        end
    end
    return data
end

function Client:request(opts)
    opts = opts or {}
    -- B-3: the mock-gateway specs rewrite weread origins to the local
    -- gateway; capture weread-ness BEFORE the rewrite so cookie handling
    -- keeps its live semantics (is_weread_url itself requires https).
    local was_weread = is_weread_url(opts.url)
    opts.url = rewrite_test_url(opts.url)
    local body = opts.body
    local response
    local headers = {
        ["User-Agent"] = WeRead.USER_AGENT,
        ["Accept"] = "application/json, text/plain, */*"
    }
    local is_handle_cookie = not opts.skip_cookie and was_weread

    if is_handle_cookie then
        local cookies = self.settings:get("cookies", {})
        local cookie_header = Cookie.to_header(cookies)
        if cookie_header ~= "" then
            headers["Cookie"] = cookie_header
        end
    end

    if body then
        headers["Content-Length"] = tostring(#body)
    end
    local block_timeout = DEFAULT_TIMEOUT_SECONDS
    -- F-21 (2026-10-05 audit): every request must carry a TOTAL deadline.
    -- The old default was total_timeout = -1 (unlimited) and a number-type
    -- opts.timeout only raised the block timeout — KOReader's socketutil
    -- resets the block timeout between chunks, so a slow-drip connection
    -- could hang a synchronous UI-thread request indefinitely (the 09/16
    -- tick freezes; measured worst 26.9s, unbounded by design). Defaults
    -- now pair block with total = block * 2; explicit {block, total} tables
    -- keep their semantics.
    local total_timeout = block_timeout * 2
    if type(opts.timeout) == "table" and opts.timeout[1] then
        block_timeout = opts.timeout[1]
        total_timeout = opts.timeout[2] or block_timeout * 2
    elseif type(opts.timeout) == "number" then
        block_timeout = opts.timeout
        total_timeout = block_timeout * 2
    end
    socketutil:set_timeout(block_timeout, total_timeout)

    local req_opts = merge_req_opts({
        method = body and "POST" or "GET",
        headers = headers,
    }, opts)
    -- Redirects are handled explicitly by request_follow so credentials can be
    -- rebuilt for every destination instead of being copied across origins.
    req_opts.redirect = false
    -- N2 REVERTED (2026-10-31 device regression): passing create=tcp4 here
    -- overrides https.lua's own socket factory, so the plain tcp4 socket was
    -- used WITHOUT LuaSec wrapping → every request went plaintext to port 443
    -- (server: "400 The plain HTTP request was sent to HTTPS port"; all weread
    -- requests failed on device since v8.3). The E3 freeze must instead be
    -- fixed with a create function that RETURNS A LUASEC-WRAPPED socket
    -- (socket.tcp4() + ssl.wrap with proper params) — deferred until that can
    -- be tested on device.
    local diagnostic_api = req_opts.diagnostic_api
    req_opts.diagnostic_api = nil
    -- N-1: the sink bound is consumed above; never forward it to http.request.
    req_opts.max_bytes = nil

    -- P0-A (2026-09-18, crash-report E3): resolution-class transport errors
    -- (IPv6 literal on an AF_INET socket, fast DNS failures) are transient
    -- ordering artifacts — a single retry re-runs resolution with a fresh
    -- getaddrinfo. Connect-phase failures write no body bytes, so
    -- re-creating the default sink keeps the retry side-effect-free;
    -- user-provided sinks are reused as-is. R-6 (2026-09-19, review): the
    -- string source is rebuilt per attempt as well — it was safe only under
    -- the implicit assumption that resolution errors strike before any body
    -- byte is pulled; rebuilding removes that assumption.
    -- F-23 (2026-10-05 audit): two fixes. ① LuaSocket http.request signals
    -- failure by RETURNING (nil, err) — the old retry only inspected pcall
    -- errors, so a WANT_READ ("wantread") failure-shape request never
    -- retried even though the QR-login path treats the identical state as
    -- transient (10 such failures in the 09/22 storm, each followed by a
    -- manual retry succeeding). ② the retryable class now covers
    -- wantread/closed/refused/reset via the shared PluginUtil classifier.
    -- "timeout" is deliberately EXCLUDED here: with the F-21 total deadline
    -- a timeout has already consumed the whole budget and retrying would
    -- double the UI-thread freeze — caller-level retries (downloader
    -- chapter retry, read_report next tick) own that class. Still a single
    -- immediate retry, never a backoff loop on the UI thread.
    local function is_retryable_transport_error(err)
        local text = tostring(err or ""):lower()
        if text:find("timeout", 1, true) then return false end
        return PluginUtil.is_transient_transport_error(text)
    end
    local results
    -- N-1 (2026-10-20 audit): binary downloads carry a response ceiling. The
    -- bounded sink aborts MID-BODY — a lying Content-Length cannot bypass it —
    -- which is the only placement that protects K4's 256MB before the F-21
    -- total deadline even fires (welite W-3: post-download size checks arrive
    -- after the memory is already spent). Applied only when the caller asked
    -- for a bound and supplied no sink of its own; caller-owned sinks keep
    -- their exact semantics (they may stream to disk).
    local max_bytes = tonumber(opts.max_bytes)
    if max_bytes and max_bytes <= 0 then max_bytes = nil end
    -- 2026-11-10 (audit 🟢-3, user-approved option a): caller-owned sinks
    -- get NO mid-body retry protection — `sink_to_use = opts.sink` is reused
    -- as-is across attempts, so a mid-body "closed" (retryable per the
    -- transient list) would splice the partial first body with the retry's
    -- full body into the caller's stream. No production caller passes
    -- opts.sink today (every path uses the rebuilt default sink); anyone
    -- adding one must either disable retry for that call or make the sink
    -- restart-safe. Deliberately documented, not guarded: guarding a
    -- non-existent caller is premature.
    -- Request timeouts are carried by the active LuaSec transport. The
    -- archived k4tls C-ABI path live on origin/k4tls-archived; mainline
    -- transport always resolves to LuaSec.
    req_opts.block_timeout = block_timeout
    req_opts.total_timeout = total_timeout
    req_opts.transport_max_bytes = max_bytes
    -- Transport retries cover only read-shaped requests. A write request
    -- must never be blindly replayed: a lost response may mean the server
    -- already committed the mutation. Callers carrying writes pass
    -- transport_retries = 0 and own the uncertain-outcome handling
    -- (read_report drops an unconfirmed window by rule instead).
    local transport_retries = tonumber(opts.transport_retries)
    if transport_retries == nil then
        -- BUG-16 (2026-12-13): safe default. Only idempotent/read-shaped
        -- requests get one blind transport retry. POST/PUT/DELETE and any
        -- unknown method default to ZERO; a caller with an idempotency key
        -- may still opt in explicitly via transport_retries=1.
        local method = tostring(req_opts.method or opts.method or "GET"):upper()
        transport_retries = (method == "GET" or method == "HEAD"
            or method == "OPTIONS") and 1 or 0
    end
    for attempt = 1, transport_retries + 1 do
        local sink_to_use = opts.sink
        if not sink_to_use then
            response = {}
            if max_bytes then
                local received = 0
                sink_to_use = function(chunk, err)
                    if err then return nil, err end
                    if chunk then
                        received = received + #chunk
                        if received > max_bytes then
                            error("binary response exceeds the "
                                .. tostring(max_bytes) .. "-byte limit")
                        end
                        table.insert(response, chunk)
                    end
                    return 1
                end
            else
                sink_to_use = socketutil.table_sink(response)
            end
        end
        req_opts.sink = sink_to_use
        req_opts.source = body and ltn12.source.string(body) or nil
        results = { pcall(transport.request, req_opts) }
        socketutil:reset_timeout()
        -- Failure shapes: pcall error → (false, err); http.request failure
        -- → (true, nil, err). Normalize to the error value.
        local transport_ok = results[1] and results[2] ~= nil
        if transport_ok then
            break
        end
        local err_text = tostring(results[2] ~= nil and results[2] or results[3])
        local retryable = attempt == 1 and is_retryable_transport_error(err_text)
        if not retryable and attempt == 1 and ipv4_dns then
            retryable = ipv4_dns.is_resolution_error(err_text)
        end
        if not retryable then
            break
        end
        logger.warn(
            "HTTP transport retry after transient error:",
            "method=", tostring(req_opts.method),
            "url=", PluginUtil.safe_url(req_opts.url),
            "api=", tostring(diagnostic_api or "unknown"),
            "attempt=", tostring(attempt),
            "error=", PluginUtil.safe_url(err_text)
        )
    end
    -- B-3 (2026-10-20 audit): transport failure reaches this point in TWO
    -- shapes — pcall-raise (results[1]=false, results[2]=err) and luasocket
    -- return (results={true, nil, err}). The old guard (`if not results[1]`)
    -- only caught the first: in the return shape, results[3] ("closed") then
    -- flowed into raw_code, request() RETURNED a nil code, and post_json's
    -- 2xx check masked the transport failure as a generic "HTTP nil"
    -- (observed live against the drop-mode mock gateway). Both shapes must
    -- surface the real error.
    if not results[1] or results[2] == nil then
        local err_text = tostring(results[2] ~= nil and results[2] or results[3])
        logger.err(
            "HTTP transport failed:",
            "method=", tostring(req_opts.method),
            "url=", PluginUtil.safe_url(req_opts.url),
            "api=", tostring(diagnostic_api or "unknown"),
            "error=", PluginUtil.safe_url(err_text)
        )
        error(err_text)
    end
    local _, raw_code, resp_headers, status = results[2], results[3], results[4], results[5]
    if status == nil and type(raw_code) == "string" then
        status = raw_code
    end

    if not opts.sink then response = table.concat(response) end
    if is_handle_cookie and opts.persist_response_cookies ~= false then
        local set_cookie = header_value(resp_headers, "set-cookie")
        if set_cookie then
            self.settings:merge_set_cookie(set_cookie)
        end
    end

    local code = tonumber(raw_code)
    -- Request pacing feedback: server pushback (429/499, or a 4xx body that
    -- says so) advances the cooldown ladder for the request's scope; any
    -- <400 response resets it. Transport-level spacing/cooldown lives in
    -- weread/lib/pacing.lua behind transport.request.
    if code and Pacing.is_rate_limited(code, type(response) == "string" and response or nil) then
        Pacing.penalize_url(opts.url)
    elseif code and code < 400 then
        Pacing.note_success_url(opts.url)
    end
    if code and code >= 400 then
        log_response("HTTP response failed:", {
            method = req_opts.method,
            url = req_opts.url,
            api_name = diagnostic_api,
            code = code,
            headers = resp_headers,
        }, type(response) == "string" and response or "")
    elseif not code then
        log_response("HTTP response unavailable:", {
            method = req_opts.method,
            url = req_opts.url,
            api_name = diagnostic_api,
            code = status or raw_code,
            headers = resp_headers,
        }, type(response) == "string" and response or "")
    end

    return response, code, resp_headers or {}, status
end

function Client:request_follow(opts, max_redirects, url_validator)
    local request_opts = deepcopy(opts or {})
    max_redirects = max_redirects or request_opts.maxredirects or 5
    request_opts.maxredirects = nil
    local url = rewrite_test_url(request_opts.url)

    for _redirect_index = 0, max_redirects do
        request_opts.url = url
        -- N-1 (2026-10-20 audit): when the caller supplies a per-hop
        -- validator (image allowlists), EVERY hop — the first included —
        -- must pass it. Credential scoping below already keeps cookies off
        -- foreign origins, but nothing stopped a whitelisted CDN from
        -- redirecting the fetch to an arbitrary host, turning the device
        -- into a fetcher for it (welite B-6 lesson: re-validate each hop,
        -- not just the first).
        if url_validator and not url_validator(url) then
            error("redirect target not allowed: "
                .. PluginUtil.display_error(url))
        end
        local text, code, headers, status = self:request(request_opts)
        local is_redirect = code == 301 or code == 302 or code == 303
            or code == 307 or code == 308
        if not is_redirect then
            return text, code, headers, status, url
        end

        local next_url = absolute_url(url, header_value(headers, "location"))
        if not next_url then
            return text, code, headers, status, url
        end
        -- F-14 hardening (2026-10-05 audit, downgraded from important after
        -- the cookie-leak claim was refuted: is_weread_url attaches
        -- credentials over https only, and the origin change below clears
        -- them). What remains true: an https→http hop would return a
        -- plaintext body as a trusted API result — refuse the downgrade.
        if url:sub(1, 8) == "https://" and next_url:sub(1, 7) == "http://" then
            error("insecure redirect downgrade refused: "
                .. PluginUtil.display_error(next_url))
        end
        if url_origin(url) ~= url_origin(next_url) then
            clear_cross_origin_headers(request_opts.headers)
        end
        if code == 303 or ((code == 301 or code == 302)
            and request_opts.method ~= "GET" and request_opts.method ~= "HEAD") then
            request_opts.method = "GET"
            request_opts.body = nil
            request_opts.source = nil
            if request_opts.headers then
                for key in pairs(request_opts.headers) do
                    if tostring(key):lower() == "content-length" then
                        request_opts.headers[key] = nil
                    end
                end
            end
        end
        url = next_url
    end
    error("Too many redirects")
end

Client.text_limit_for_url = text_limit_for

function Client:post_json(url, data, opts)
    opts = opts or {}
    opts.max_bytes = tonumber(opts.max_bytes) or text_limit_for(url)
    local referer = header_value(opts.headers, "Referer") or opts.referer
    local req_opts = merge_req_opts(opts, {
        url = url,
        method = "POST",
        body = self:json_encode(data),
        headers = {
            ["Content-Type"] = "application/json;charset=UTF-8",
            ["Origin"] = "https://weread.qq.com",
            ["Referer"] = referer or "https://weread.qq.com/",
        }})
    local text, code, resp_headers = self:request(req_opts)
    if code and code >= 200 and code < 300 then
        return self:decode_http_json(text, {
            method = "POST",
            url = url,
            api_name = opts.diagnostic_api,
            code = code,
            headers = resp_headers,
        }), code, resp_headers
    end
    error(http_error(self, code, text, resp_headers))
end

function Client:get_text(url, opts)
    opts = opts or {}
    opts.max_bytes = tonumber(opts.max_bytes) or text_limit_for(url)
    local accept = header_value(opts.headers, "Accept") or opts.accept
    local referer = header_value(opts.headers, "Referer") or opts.referer
    local req_opts = merge_req_opts(opts, {
        url = url,
        method = "GET",
        headers = {
            ["Accept"] = accept or "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
            ["Referer"] = referer or "https://weread.qq.com/",
        }})
    local text, code, resp_headers = self:request(req_opts)
    if code and code >= 200 and code < 300 then
        return text, code, resp_headers
    end
    error(http_error(self, code, text, resp_headers))
end

function Client:get_public_text(url, opts)
    opts = opts or {}
    opts.max_bytes = tonumber(opts.max_bytes) or text_limit_for(url)
    local req_opts = merge_req_opts(opts, {
        maxredirects = 5,
        headers = {
            ["Accept"] = header_value(opts.headers, "Accept") or opts.accept or "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
            ["Referer"] = header_value(opts.headers, "Referer") or opts.referer or "https://mp.weixin.qq.com/",
        }
    })
    local text, code, resp_headers, _, final_url = self:request_follow(
        merge_req_opts(req_opts, { url = url, method = "GET" })
    )
    if not code or code < 200 or code >= 300 then
        error(http_error(self, code, text, resp_headers))
    end
    return text, {
        code = code,
        content_type = header_value(resp_headers, "content-type"),
        length = #(text or ""),
        url = final_url or url,
    }
end

-- N-1 (2026-10-20 audit): every binary download is bounded (request's sink
-- aborts mid-body at max_bytes, default MAX_BINARY_BYTES) and, when the
-- caller passes opts.url_validator, every redirect hop is re-validated
-- against it. Both close the welite-audit gaps "download path has no
-- response ceiling" (W-3) and "only the first hop is whitelisted" (B-6).
function Client:get_binary(url, opts)
    opts = opts or {}
    local url_validator = opts.url_validator
    local req_opts = merge_req_opts(opts, {
        maxredirects = 5,
        max_bytes = tonumber(opts.max_bytes) or MAX_BINARY_BYTES,
        headers = {
            ["Accept"] = header_value(opts.headers, "Accept") or opts.accept or "*/*",
            ["Referer"] = header_value(opts.headers, "Referer") or opts.referer or "https://weread.qq.com/",
        }
    })
    -- The validator is consumed by request_follow below; never forward it.
    req_opts.url_validator = nil
    local text, code, resp_headers = self:request_follow(
        merge_req_opts(req_opts, { url = url, method = "GET" }),
        nil,
        url_validator
    )
    if code and code >= 200 and code < 300 then
        return text, code, resp_headers
    end
    error(http_error(self, code, text, resp_headers))
end

-- B2 (2026-09-16, reMarkable official-client borrow): classify a renewal
-- attempt instead of collapsing it into succ / error. The official client
-- distinguishes four states and only the truly-expired one clears the
-- session; K4 keeps its own (already race-protected) flow but now knows WHY
-- a renewal failed:
--   replaced  – succ=1; new credentials merged (SESSION_REPLACED)
--   stale     – server rejected (succ!=1 / errcode) but HTTP OK; the current
--               credentials stay valid (official STALE_SESSION_RESPONSE:
--               "-2013 with a replacement session key" is this class); the
--               caller should back off without clearing anything
--   expired   – HTTP 401/403, or a server error message that names the
--               session/login; the official SESSION_EXPIRED class: the
--               caller should prompt re-login, not silently retry
--   network   – transport-level failure (pcall error: timeout/DNS/reset);
--               official SESSION_RENEWAL_FAILED: credentials unknown, keep
--               them and retry later
-- The classification is attached to the result table as _renewal_outcome and
-- the function keeps returning (result, code, headers) for compatibility;
-- the rejection error now carries the status word as well.
local function classify_renewal_error(text)
    text = tostring(text or ""):lower()
    if text:find("invalid session", 1, true) or text:find("session expired", 1, true)
        or text:find("please log in", 1, true) or text:find("not logged in", 1, true)
        or text:find("login expired", 1, true) then
        return "expired"
    end
    return "stale"
end

-- 2026-11-10 device fix (K5): the renewal endpoint answers succ=1 even for a
-- server-side dead session (-2012 "登录超时"), handing back a stub-length
-- wr_skey that every later request rejects — the UI announced "cookie renewed"
-- while the session stayed dead. A usable key is at least 8 characters,
-- matching Cookie.has_login_cookie (#wr_skey >= 8).
-- 2026-12-26 K4 correction: K4's legitimate server-issued wr_skey is ALSO
-- 8 characters (observed in a Set-Cookie that /web/book/read immediately
-- accepted). All 9 K4 "stub-length wr_skey (8 chars)" renewal rejections in
-- the 12-day log self-recovered without QR login, so 16 was a false-positive
-- threshold on K4. With 8, succ=1 + a server-issued key is "replaced" and
-- clears the auth strike; a genuinely dead session is still caught by the
-- subsequent -2012 report strikes.
local RENEWAL_MIN_SKEY_LENGTH = 8

-- Extract the wr_skey value from a Set-Cookie header value. LuaSocket
-- collapses repeated Set-Cookie headers into an array table, so both shapes
-- are accepted (the old string-only check mis-classified that case).
local function renewal_skey_value(set_cookie)
    local blob
    if type(set_cookie) == "table" then
        blob = table.concat(set_cookie, "\n")
    elseif type(set_cookie) == "string" then
        blob = set_cookie
    end
    if not blob then return nil end
    return blob:match("wr_skey=([^;,\r\n%s]+)")
end

function Client:renew_cookie()
    local outcome = { status = "network", http_ok = false }
    local ok, result, code, resp_headers = pcall(function()
        return self:post_json("https://weread.qq.com/web/login/renewal", {
            rq = "%2Fweb%2Fbook%2Fread",
            ql = false,
        }, {
            -- Do not persist renewal cookies until the response explicitly confirms
            -- success; failed renewals must leave the current credential set intact.
            persist_response_cookies = false,
            -- BUG-16: cookie renewal mutates session state. If the server
            -- commits and the response is lost, a blind retry would renew
            -- twice; mark the outcome uncertain instead.
            transport_retries = 0,
        })
    end)
    if not ok then
        -- post_json raises "HTTP <code>, ..." for HTTP-level rejections and
        -- bare transport text (timeout / DNS / reset) otherwise.
        local err_text = tostring(result)
        local http_code = tonumber(err_text:match("^HTTP (%d%d%d)"))
        if http_code == 401 or http_code == 403 then
            -- Official SESSION_EXPIRED shape: the server refused the
            -- credentials outright; re-login required.
            outcome.status = "expired"
            error("Cookie renewal rejected (" .. outcome.status .. "): " .. err_text)
        elseif http_code then
            -- Other HTTP-level errors: server-side rejection without session
            -- certainty; keep the current credentials and back off.
            outcome.status = classify_renewal_error(err_text)
            error("Cookie renewal rejected (" .. outcome.status .. "): " .. err_text)
        end
        -- Transport-level failure: timeout / DNS / connection reset. The
        -- current credentials are neither confirmed valid nor invalid.
        outcome.status = "network"
        error("Cookie renewal network failure: " .. err_text)
    end
    outcome.http_ok = code and code >= 200 and code < 300 or false
    -- Both branches need the header; take it once.
    local set_cookie = header_value(resp_headers, "set-cookie")
    local skey_value = renewal_skey_value(set_cookie)
    local skey_usable = skey_value ~= nil
        and #skey_value >= RENEWAL_MIN_SKEY_LENGTH
    if WeRead.is_success_response(result) then
        -- False-positive guard (2026-11-10 device K5): succ=1 without a
        -- usable session key is a dead-session renewal, not a recovery —
        -- surface it as expired so the caller (and the UI) asks for a
        -- fresh login instead of announcing success.
        if not skey_usable then
            -- 2026-12-17: a genuinely dead session returns a stub-length
            -- wr_skey (K5); a transient K4 auth glitch returns succ=1 with
            -- NO Set-Cookie at all and succeeds ~1 minute later without a
            -- re-login. Treat only the former as expired; the latter is a
            -- stale rejection and must not count toward the session-expiry
            -- latch. A Set-Cookie present without wr_skey is still expired.
            local no_cookie = skey_value == nil and set_cookie == nil
            outcome.status = no_cookie and "stale" or "expired"
            local detail = no_cookie and "no Set-Cookie header"
                or (skey_value == nil and "no wr_skey in Set-Cookie header"
                    or ("stub-length wr_skey (" .. tostring(#skey_value) .. " chars)"))
            error("Cookie renewal rejected (" .. outcome.status .. "): renewal "
                .. "returned succ=1 with " .. detail
                .. " (no usable session key)")
        end
        outcome.status = "replaced"
    else
        local err_code = result and (result.errCode or result.errcode or result.code) or nil
        local err_message = result and (result.errMsg or result.errmsg or result.message or result.msg) or nil
        -- Official STALE vs EXPIRED split for an HTTP-OK rejection: a -2013
        -- WITH a usable replacement session key is STALE (store the new key
        -- first, keep the session, back off); without one it is EXPIRED.
        if skey_usable then
            outcome.status = "stale"
            -- Official STALE_SESSION_RESPONSE: store the replacement key
            -- first ("with a replacement session key"), then treat the tick
            -- as rejected -- the next attempt runs with the fresh key.
            pcall(function()
                self.settings:update_auth({
                    cookies = Cookie.merge_set_cookie(
                        self.settings:get("cookies", {}),
                        set_cookie
                    ),
                }, { replace_cookies = true })
            end)
        else
            outcome.status = "expired"
        end
        error("Cookie renewal rejected (" .. outcome.status .. "): "
            .. "errCode=" .. tostring(err_code) .. " "
            .. tostring(err_message or "no message"))
    end
    result._renewal_outcome = outcome
    local updates = {}
    if set_cookie then
        updates.cookies = Cookie.merge_set_cookie(
            self.settings:get("cookies", {}),
            set_cookie
        )
    end
    local wr_ticket = scalar_header_value(resp_headers, "x-wr-ticket")
    if wr_ticket and wr_ticket ~= "" then
        updates.wr_ticket = wr_ticket
    end
    local wr_wrpa = scalar_header_value(resp_headers, "x-wrpa-0")
    if wr_wrpa and wr_wrpa ~= "" then
        updates.wr_wrpa = wr_wrpa
    end
    self.settings:update_auth(updates, { replace_cookies = true })
    return result, code, resp_headers
end

function Client:gateway(api_name, params)
    local payload = merge_req_opts({
        api_name = api_name,
        skill_version = (params and params.skill_version) or WeRead.SKILL_VERSION
    }, params)

    local api_key = self.settings:get("api_key", "")
    if api_key == "" then
        error("WeRead API key is not configured")
    end
    local request_opts = {
        diagnostic_api = api_name,
        skip_cookie = true,
        headers = {
            ["Authorization"] = "Bearer " .. api_key,
        },
    }
    local api_limit = GATEWAY_API_LIMITS[api_name]
    if api_limit then
        request_opts.max_bytes = api_limit
    end
    return self:post_json("https://i.weread.qq.com/api/agent/gateway",
        payload, request_opts)
end

function Client:get_shelf()
    logger.info(
        "shelf sync request:",
        "api=/shelf/sync",
        "skill_version=", WeRead.SKILL_VERSION,
        "auth=api_key",
        "cookies=skipped",
        "params=none"
    )
    local ok, result, code, headers = pcall(
        self.gateway,
        self,
        "/shelf/sync",
        {}
    )
    if not ok then
        logger.err(
            "shelf sync failed:",
            "api=/shelf/sync",
            "skill_version=", WeRead.SKILL_VERSION,
            "error=", log_error(result)
        )
        error(result, 0)
    end

    logger.info(
        "shelf sync completed:",
        "api=/shelf/sync",
        "http_status=", tostring(code or "unknown"),
        "response=", table_summary(result),
        "books=", table_summary(type(result) == "table" and result.books or nil),
        "archive=", table_summary(type(result) == "table" and result.archive or nil),
        "albums=", table_summary(type(result) == "table" and result.albums or nil),
        "mp=", table_summary(type(result) == "table" and result.mp or nil)
    )
    -- A 2xx gateway error payload must not be treated as a valid empty shelf:
    -- the caller would cache {} and make the next open look "up to date".
    local err_code = type(result) == "table"
        and (result.errCode or result.errcode) or nil
    if type(result) ~= "table" or type(result.books) ~= "table"
        or (err_code ~= nil and tonumber(err_code) ~= 0) then
        error("shelf sync returned no valid books payload"
            .. (err_code ~= nil and (" (errCode=" .. tostring(err_code) .. ")") or ""), 0)
    end
    return result, code, headers
end

function Client:get_book_info(book_id)
    return self:gateway("/book/info", { bookId = book_id })
end

function Client:get_progress(book_id)
    return self:gateway("/book/getprogress", { bookId = book_id })
end

function Client:get_web_progress(book_id)
    local url = "https://weread.qq.com/web/book/getProgress?bookId="
        .. WeRead.urlencode(book_id)
        .. "&_=" .. tostring(os.time() * 1000)
    local text, code, headers = self:get_text(url, {
        accept = "application/json, text/plain, */*",
        referer = WeRead.reader_url(book_id),
    })
    return self:decode_http_json(text, {
        method = "GET",
        url = url,
        code = code,
        headers = headers,
    })
end

-- Reading statistics detail.
-- mode: "weekly" | "monthly" | "annually" | "overall"
-- base_time: optional Unix timestamp; server normalizes it to the period start
--            (Monday / 1st of month / Jan 1st). Pass 0/nil for the current period.
function Client:get_read_stats(mode, base_time)
    local params = { mode = mode or "monthly" }
    if base_time and tonumber(base_time) and tonumber(base_time) > 0 then
        params.baseTime = tonumber(base_time)
    end
    return self:gateway("/readdata/detail", params)
end

function Client:get_mp_articles(book_id, max_idx, count, wr_ticket)
    local url = string.format(
        "https://weread.qq.com/web/mp/articles?bookId=%s&maxIdx=%d&count=%d",
        WeRead.urlencode(book_id),
        max_idx or 0,
        count or 100
    )

    local custom_headers = {
        ["Accept"] = "application/json, text/plain, */*",
        ["Referer"] = "https://weread.qq.com/",
    }

    if wr_ticket and wr_ticket ~= "" then
        custom_headers["x-wr-ticket"] = wr_ticket
    end

    local wrpa = self.settings:get("wr_wrpa", "")
    if wrpa ~= "" then
        custom_headers["x-wrpa-0"] = wrpa
    end

    local text, code, resp_headers = self:request({
        url = url,
        method = "GET",
        headers = custom_headers,
    })

    if code and code >= 200 and code < 300 then
        local data = self:decode_http_json(text, {
            method = "GET",
            url = url,
            code = code,
            headers = resp_headers,
        })
        if data.errCode and data.errCode ~= 0 then
            return nil, data.errCode
        end
        return data, nil
    end
    error(http_error(self, code, text, resp_headers))
end

function Client:get_mp_content(review_id, opts)
    opts = opts or {}
    local url = "https://weread.qq.com/web/mp/content?reviewId=" .. WeRead.urlencode(review_id)

    local custom_headers = {
        ["Accept"] = "text/html,application/xhtml+xml,*/*",
        ["Referer"] = opts.referer or "https://weread.qq.com/",
    }
    if not opts.skip_mp_auth_headers then
        local wr_ticket = self.settings:get("wr_ticket", "")
        if wr_ticket ~= "" then custom_headers["x-wr-ticket"] = wr_ticket end

        local wrpa = self.settings:get("wr_wrpa", "")
        if wrpa ~= "" then custom_headers["x-wrpa-0"] = wrpa end
    end

    local text, code, resp_headers = self:request({
        url = url,
        method = "GET",
        headers = custom_headers,
        timeout = opts.timeout,
    })

    if code and code >= 200 and code < 300 then
        return text, {
            code = code,
            content_type = header_value(resp_headers, "content-type"),
            length = #(text or ""),
            url = url,
        }
    end
    error(http_error(self, code, text, resp_headers))
end

function Client:report_read(payload, referer, opts)
    opts = opts or {}
    return self:post_json("https://weread.qq.com/web/book/read", payload, {
        referer = referer or "https://weread.qq.com/",
        -- P0-3a (2026-08-26): optional degraded timeout from read_report
        -- (weak-network failure streak); nil falls back to the 8s default.
        timeout = opts.timeout,
        -- The report write is never transport-retried: a lost response
        -- leaves the interval unconfirmed, and read_report handles that
        -- window by rule (drop after the second unconfirmed send) instead
        -- of replaying a possibly-committed mutation.
        transport_retries = 0,
    })
end

-- K4 fork: the chapter underlines/reviews fetchers (get_chapter_underlines,
-- get_chapter_reviews, get_chapter_reviews_batch, build_chapter_review_batches)
-- were removed together with the underlines/thoughts feature. get_mp_content
-- above is intentionally kept: it serves public-account article rendering.

return Client
