-- 默认 LuaSec；只有显式 auto/k4tls 才探测 Rust 后端。
local M = {
    _NAME = "weread.lib.transport",
    backend = "luasec",
    -- 2026-11-12：菜单显式选择标志——true 时 WEREAD_TLS_BACKEND 部署默认
    -- 失效（否则菜单勾选永远赢不了 koreader.sh 的 export）。init 时由
    -- settings.tls_backend 恢复，菜单回调置位。
    backend_explicit = false,
    -- 最近一次 resolve 的诊断原因；强制 k4tls 却加载失败时可被日志检索，
    -- 不改变 request 的 (1, code, headers) / (nil, err) 契约。
    last_reason = nil,
}

local http_ok, http = pcall(require, "socket.http")
local Pacing = require("weread.lib.pacing")

-- 2026-12-14 cleanup: mainline is LuaSec-only and the k4tls Lua binding is
-- preserved on origin/k4tls-archived. Explicit legacy auto/k4tls values
-- still resolve to LuaSec with a searchable reason instead of failing.

function M.resolve()
    local chosen = M.backend
    local env = os.getenv and os.getenv("WEREAD_TLS_BACKEND") or nil
    -- 2026-11-12：菜单显式选择（backend_explicit）优先于部署侧 env 默认，
    -- 否则菜单勾选无法覆盖 koreader.sh 的 export；env 仅在用户未显式
    -- 选择时作为部署默认生效（进行中的 A/B 观察不受影响）。
    if env and env ~= "" and not M.backend_explicit then
        chosen = env
    end
    if chosen == "k4tls" then
        -- Legacy explicit selection: make the LuaSec fallback discoverable
        -- in logs instead of silently pretending k4tls was available.
        M.last_reason = "k4tls-unavailable-fallback"
        return nil, M.last_reason
    end
    M.last_reason = "luasec"
    return nil, "luasec"
end

function M.request(req_opts)
    -- Request pacing: short same-scope gaps are slept through inline;
    -- cooldown-scale waits defer the request with a weread_pacing_wait
    -- token (string-error convention) so caller retries reschedule it.
    local wait, scope = Pacing.reserve_for_url(req_opts and req_opts.url)
    if wait and wait > 0 then
        if Pacing.sleep and wait <= Pacing.INLINE_SLEEP_MAX_SECONDS then
            Pacing.sleep(wait)
        else
            return nil, "weread_pacing_wait:" .. string.format("%.3f", wait)
                .. ":" .. tostring(scope)
        end
    end
    local backend = M.resolve()
    if backend then
        return backend.request(req_opts)
    end
    if not http_ok or not http then
        return nil, "transport: no backend available"
    end
    return http.request(req_opts)
end

return M
