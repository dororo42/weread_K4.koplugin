-- Unit tests for weread/lib/error_codes.lua (per-book fatal server-code
-- classification) plus the fetch_chapter_shard contract that embeds the
-- server's error code into shard failure messages.
--
-- Pure-module describes need no stubs. The content integration describe
-- stubs content.lua's module dependencies (bit / crypto / logger /
-- reader_state / plugin_util / book_store) with deterministic factories and
-- loads the REAL protocol module on top of them; pre-existing entries are
-- restored on teardown so other specs are unaffected.

local ErrorCodes = require("weread.lib.error_codes")

describe("ErrorCodes extract_code", function()
    it("passes numbers through, floored", function()
        assert.equals(-2003, ErrorCodes.extract_code(-2003))
        -- math.floor rounds toward negative infinity.
        assert.equals(-2004, ErrorCodes.extract_code(-2003.9))
        assert.equals(12, ErrorCodes.extract_code(12.9))
        assert.equals(0, ErrorCodes.extract_code(0.5))
    end)

    it("reads the error_code token from client error strings", function()
        assert.equals(-2003, ErrorCodes.extract_code(
            "/web/book/chapter/t_0 failed: HTTP 403, error_code=-2003"))
        assert.equals(12, ErrorCodes.extract_code(
            "HTTP 400, content_type=application/json, error_code=12"))
    end)

    it("returns nil for strings without the token and non-strings", function()
        assert.is_nil(ErrorCodes.extract_code(
            "/web/book/chapter/t_0 failed: HTTP 502"))
        assert.is_nil(ErrorCodes.extract_code("HTTP 200, body_bytes=12"))
        assert.is_nil(ErrorCodes.extract_code(nil))
        assert.is_nil(ErrorCodes.extract_code({}))
        assert.is_nil(ErrorCodes.extract_code(true))
    end)
end)

describe("ErrorCodes is_fatal", function()
    it("accepts the four per-book fatal codes", function()
        for _, code in ipairs({ -2003, -2008, -2030, -2040 }) do
            assert.is_true(ErrorCodes.is_fatal(code))
        end
    end)

    it("accepts codes embedded in error strings", function()
        assert.is_true(ErrorCodes.is_fatal(
            "/web/book/chapter/t_0 failed: HTTP 403, error_code=-2008"))
    end)

    it("rejects auth, transient and absent codes", function()
        assert.is_false(ErrorCodes.is_fatal(-2012))
        assert.is_false(ErrorCodes.is_fatal(-2013))
        assert.is_false(ErrorCodes.is_fatal(0))
        assert.is_false(ErrorCodes.is_fatal(429))
        assert.is_false(ErrorCodes.is_fatal("HTTP 502 without a code"))
        assert.is_false(ErrorCodes.is_fatal(nil))
    end)
end)

-- ---------------------------------------------------------------
-- fetch_chapter_shard error_code embedding (weread/lib/content.lua)
-- ---------------------------------------------------------------

local SAVED = {}
local STUB_NAMES = {
    "bit", "weread.lib.crypto", "weread.lib.logger",
    "weread.lib.reader_state", "weread.lib.plugin_util",
    "weread.lib.book_store", "weread.lib.protocol", "weread.lib.content",
}

-- Pure-Lua 32-bit bitops (same semantics as the protocol_spec emulation).
local bit_impl = {}
local function bxor(a, b)
    local result, weight = 0, 1
    a, b = math.floor(a), math.floor(b)
    for _ = 1, 32 do
        local x, y = a % 2, b % 2
        if x ~= y then result = result + weight end
        a, b = (a - x) / 2, (b - y) / 2
        weight = weight * 2
    end
    return result
end
local function band(a, b)
    local result, weight = 0, 1
    a, b = math.floor(a), math.floor(b)
    for _ = 1, 32 do
        if a % 2 == 1 and b % 2 == 1 then result = result + weight end
        a, b = (a - a % 2) / 2, (b - b % 2) / 2
        weight = weight * 2
    end
    return result
end
bit_impl.bxor = bxor
bit_impl.band = band
bit_impl.lshift = function(x, n) return (math.floor(x) * 2 ^ n) % 4294967296 end

local function proxy_stub()
    return setmetatable({}, {
        __index = function() return function() end end,
        __call = function() return nil end,
    })
end

local function install_content_stubs()
    for _, name in ipairs(STUB_NAMES) do
        SAVED[name] = {
            loaded = package.loaded[name],
            preload = package.preload[name],
        }
    end
    package.preload["bit"] = function() return bit_impl end
    package.loaded["bit"] = bit_impl
    local crypto = {
        md5_hex = function(_s) return "0123456789abcdef0123456789abcdef" end,
        sha1_hex = function(_s)
            return "0123456789abcdef0123456789abcdef01234567"
        end,
        sha256_hex = function(_s) return string.rep("0", 64) end,
    }
    package.preload["weread.lib.crypto"] = function() return crypto end
    package.loaded["weread.lib.crypto"] = crypto
    local logger = { info = function() end, warn = function() end,
        err = function() end }
    logger.scoped = function() return logger end
    package.preload["weread.lib.logger"] = function() return logger end
    package.loaded["weread.lib.logger"] = logger
    for _, name in ipairs({
        "weread.lib.reader_state", "weread.lib.plugin_util",
        "weread.lib.book_store",
    }) do
        package.preload[name] = proxy_stub
        package.loaded[name] = proxy_stub()
    end
    -- Force a fresh real-protocol + content load chain on top of the stubs.
    -- Clearing preload matters: earlier specs (read_report_spec,
    -- content_integrity_spec) leave factories behind during busted's shared
    -- load phase, and a stale factory would shadow the real module here.
    package.preload["weread.lib.protocol"] = nil
    package.loaded["weread.lib.protocol"] = nil
    package.preload["weread.lib.content"] = nil
    package.loaded["weread.lib.content"] = nil
end

local function uninstall_content_stubs()
    for _, name in ipairs(STUB_NAMES) do
        package.preload[name] = SAVED[name] and SAVED[name].preload or nil
        package.loaded[name] = SAVED[name] and SAVED[name].loaded or nil
    end
end

describe("Content.fetch_chapter_shard error_code embedding", function()
    local Content

    setup(function()
        install_content_stubs()
        Content = require("weread.lib.content")
    end)

    teardown(uninstall_content_stubs)

    local function make_client(body, code, decoded)
        return {
            json_encode = function(_s, _data) return "{}" end,
            json_decode = function(_s, _text) return decoded end,
            request = function(_s, _opts) return body, code end,
        }
    end

    it("embeds the server error code from a JSON rejection body", function()
        local client = make_client('{"errCode":-2003,"errMsg":"restricted"}',
            403, { errCode = -2003 })
        local ok, err = pcall(Content.fetch_chapter_shard, client, {},
            { book_id = "B1", psvts = "p" }, { chapterUid = "c1" },
            "/web/book/chapter/t_0", {})
        assert.is_false(ok)
        assert.truthy(tostring(err):find("error_code=-2003", 1, true))
        assert.truthy(tostring(err):find("failed: HTTP 403", 1, true))
    end)

    it("omits the token when the body carries no code", function()
        local client = make_client('{"unexpected":1}', 403, { unexpected = 1 })
        local ok, err = pcall(Content.fetch_chapter_shard, client, {},
            { book_id = "B1", psvts = "p" }, { chapterUid = "c1" },
            "/web/book/chapter/t_0", {})
        assert.is_false(ok)
        assert.falsy(tostring(err):find("error_code=", 1, true))
    end)

    it("omits the token when the body is not JSON", function()
        local client = make_client("<html>blocked</html>", 403, nil)
        local ok, err = pcall(Content.fetch_chapter_shard, client, {},
            { book_id = "B1", psvts = "p" }, { chapterUid = "c1" },
            "/web/book/chapter/t_0", {})
        assert.is_false(ok)
        assert.falsy(tostring(err):find("error_code=", 1, true))
    end)

    it("returns the text untouched on 2xx", function()
        local client = make_client("<chapter/>", 200)
        local text = Content.fetch_chapter_shard(client, {},
            { book_id = "B1", psvts = "p" }, { chapterUid = "c1" },
            "/web/book/chapter/t_0", {})
        assert.equals("<chapter/>", text)
    end)
end)
