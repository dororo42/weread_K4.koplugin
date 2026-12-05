-- Classification of server-side per-book rejection codes carried in error
-- strings and response bodies. A "fatal" code means the server rejected the
-- book itself (not the session, not a transient hiccup): retrying the same
-- request is futile and only repeats the rejection. Consumers stop the
-- affected book's queue/report immediately and surface the code in their
-- status UI instead of retrying.
local M = {}

-- The single source of truth for per-book fatal codes. Extend only with
-- codes verified to persistently reject every request for one book.
M.FATAL_CODES = {
    ["-2003"] = true,
    ["-2008"] = true,
    ["-2030"] = true,
    ["-2040"] = true,
}

-- Accepts a number (already parsed) or an error string carrying the
-- "error_code=<n>" token emitted by client http_error messages and chapter
-- shard failures. Returns the numeric code, or nil when none is present.
function M.extract_code(value)
    if type(value) == "number" then
        return math.floor(value)
    end
    if type(value) ~= "string" then
        return nil
    end
    local code = value:match("error_code=(-?%d+)")
    if not code then
        return nil
    end
    return tonumber(code)
end

function M.is_fatal(value)
    local code = M.extract_code(value)
    return code ~= nil and M.FATAL_CODES[tostring(code)] == true
end

return M
