local Cookie = {}

-- BUG-05 (2026-12-13): the merge layer and the credential file must share
-- ONE whitelist. Previously merge_set_cookie accepted these three auxiliary
-- keys while credential_store.sanitize() rejected everything except wr_*,
-- so one ordinary ptcz/RK/pgv_pvid cookie invalidated the WHOLE restored
-- credential set after restart.
local AUXILIARY_NAMES = { ptcz = true, RK = true, pgv_pvid = true }

function Cookie.is_allowed_name(name)
    if type(name) ~= "string" then
        return false
    end
    return name:match("^wr_[%w_]+$") ~= nil or AUXILIARY_NAMES[name] == true
end

function Cookie.is_valid_value(value)
    return type(value) == "string" and #value <= 4096
        and value:find("[%c;]") == nil
end

function Cookie.to_header(cookies)
    local parts = {}
    for key, value in pairs(cookies or {}) do
        -- Strip control characters from both key and value to prevent CRLF
        -- header injection (L-1 fix; S-08: the key was previously trusted).
        local safe_key = tostring(key or ""):gsub("[%c]", "")
        local safe_value = tostring(value or ""):gsub("[%c]", "")
        table.insert(parts, safe_key .. "=" .. safe_value)
    end
    table.sort(parts)
    return table.concat(parts, "; ")
end

function Cookie.merge(cookies, updates)
    local merged = {}
    for key, value in pairs(cookies or {}) do
        merged[key] = value
    end
    for key, value in pairs(updates or {}) do
        merged[key] = value
    end
    return merged
end

function Cookie.merge_set_cookie(cookies, set_cookie)
    if not set_cookie or set_cookie == "" then
        return cookies
    end
    cookies = cookies or {}
    if type(set_cookie) == "table" then
        for _, value in pairs(set_cookie) do
            Cookie.merge_set_cookie(cookies, value)
        end
        return cookies
    end
    for name, value in set_cookie:gmatch("([%w_]+)=([^;,\r\n]*)") do
        if Cookie.is_allowed_name(name) and Cookie.is_valid_value(value or "") then
            if value == "" then
                cookies[name] = nil
            else
                -- BUG-06: the 32-key cap applies to NEW keys only. Rejecting
                -- an update to an existing key broke wr_skey rotation once
                -- the jar was full (symptom: renewal succeeds, session dies).
                local allow = true
                if cookies[name] == nil then
                    local count = 0
                    for _ in pairs(cookies) do count = count + 1 end
                    if count >= 32 then
                        -- Skip only the NEW key. 2026-12-15: `break` here also
                        -- skipped later updates to EXISTING keys in the same
                        -- Set-Cookie header (including wr_skey rotation).
                        allow = false
                    end
                end
                if allow then
                    cookies[name] = value
                end
            end
        end
    end
    return cookies
end

function Cookie.has_login_cookie(cookies)
    -- Modern WeRead uses wr_gid instead of wr_skey; fall back to wr_gid as the login credential.
    if cookies and type(cookies.wr_skey) == "string" and #cookies.wr_skey >= 8 then
        return true
    end
    return cookies and type(cookies.wr_gid) == "string" and #cookies.wr_gid >= 5
end

return Cookie
