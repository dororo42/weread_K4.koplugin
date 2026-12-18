-- Unit tests for weread/lib/credential_store.lua (N-3, 2026-10-20 audit):
-- the dedicated 0600 credential file that replaced plaintext credentials in
-- weread.lua (LuaSettings, typically 0644 — world-readable whenever the
-- Kindle is USB-mounted).
--
-- Runs against a real temp directory. Under Lua 5.1 (busted/CI) the module's
-- io.open + chmod fallback is the path under test; the ffi path is
-- device-only (LuaJIT) and shares the same write/fsync/rename sequence.
local CredentialStore = require("weread.lib.credential_store")

local TEST_DIR = "/tmp/weread-credential-store-test"
local TEST_PATH = TEST_DIR .. "/weread.credentials.lua"

local function reset()
    os.execute("rm -rf " .. TEST_DIR)
    os.execute("mkdir -p " .. TEST_DIR)
end

local function file_mode(path)
    local handle = io.popen(string.format("stat -c %%a %q", path))
    if not handle then
        return nil
    end
    local mode = handle:read("*a")
    handle:close()
    return mode and mode:gsub("%s+$", "") or nil
end

describe("CredentialStore round-trip", function()
    before_each(reset)

    it("writes and reads back a full credential payload", function()
        local store = assert(CredentialStore.new(TEST_PATH))
        local ok, err = store:save({
            api_key = "wrk-abc123",
            wr_ticket = "",
            wr_wrpa = "",
            cookies = { wr_skey = "skey-xyz", wr_vid = "12345" },
            account = { name = "tester", user_vid = "12345", login_time = 1700000000 },
        })
        assert.is_true(ok)
        assert.is_nil(err)
        assert.is_true(store:exists())
        local loaded = store:load()
        assert.equals("wrk-abc123", loaded.api_key)
        assert.equals("skey-xyz", loaded.cookies.wr_skey)
        assert.equals("12345", loaded.cookies.wr_vid)
        assert.equals("tester", loaded.account.name)
        assert.equals(1700000000, loaded.account.login_time)
    end)

    it("escapes control characters and percent signs in values", function()
        local store = assert(CredentialStore.new(TEST_PATH))
        -- Account fields are display-only and may legitimately arrive with
        -- odd characters; cookie values stay injection-safe (sanitize still
        -- rejects CR/LF/';' in them — the escaping is about file safety,
        -- not a licence to store header-unsafe cookies).
        assert.is_true(store:save({
            cookies = { wr_skey = "abc%def" },
            account = { name = "a\tb\nc%d" },
        }))
        local loaded = store:load()
        assert.equals("abc%def", loaded.cookies.wr_skey)
        assert.equals("a\tb\nc%d", loaded.account.name)
    end)

    it("creates the file with 0600 permissions", function()
        local store = assert(CredentialStore.new(TEST_PATH))
        assert.is_true(store:save({ api_key = "wrk-1" }))
        assert.equals("600", file_mode(TEST_PATH))
    end)

    it("leaves no tmp behind and keeps the old payload when rename fails", function()
        local store = assert(CredentialStore.new(TEST_PATH))
        assert.is_true(store:save({ api_key = "first" }))
        -- F-11 lesson under test: os.rename signals failure by RETURNING
        -- (nil, msg); the save must check it, clean the tmp and keep the
        -- previous file intact.
        local saved_rename = os.rename
        -- luacheck: push
        -- luacheck: ignore os
        os.rename = function() return nil, "simulated failure" end
        local ok, err = store:save({ api_key = "second" })
        os.rename = saved_rename
        -- luacheck: pop
        -- Lua convention: nil + message on failure (truthy only on success)
        assert.is_nil(ok)
        assert.equals("rename failed", err)
        assert.is_nil(io.open(TEST_PATH .. ".tmp", "rb"))
        assert.equals("first", store:load().api_key)
    end)

    it("treats a missing file as empty rather than an error", function()
        local store = assert(CredentialStore.new(TEST_PATH))
        assert.is_false(store:exists())
        assert.same({}, store:load())
    end)

    it("ignores a malformed file instead of crashing", function()
        local store = assert(CredentialStore.new(TEST_PATH))
        local fh = assert(io.open(TEST_PATH, "wb"))
        fh:write("this is not the expected format\n")
        fh:close()
        assert.same({}, store:load())
    end)

    it("ignores a hand-edited payload that fails sanitisation", function()
        local store = assert(CredentialStore.new(TEST_PATH))
        local fh = assert(io.open(TEST_PATH, "wb"))
        fh:write("weread-credentials-v1\n")
        fh:write("cookie:tracker\tvalue\n")
        fh:write("cookie:wr_skey\ta\r\nb\n")
        fh:close()
        assert.same({}, store:load())
    end)
end)

describe("CredentialStore.sanitize", function()
    it("accepts a well-formed payload and normalises missing keys", function()
        local clean = assert(CredentialStore.sanitize({ api_key = "k" }))
        assert.equals("k", clean.api_key)
        assert.equals("", clean.wr_ticket)
        assert.same({}, clean.cookies)
        assert.same({}, clean.account)
    end)

    it("rejects implausible shapes", function()
        assert.is_nil(CredentialStore.sanitize("nope"))
        assert.is_nil(CredentialStore.sanitize({ api_key = 42 }))
        assert.is_nil(CredentialStore.sanitize({ api_key = "x\r\ny" }))
        assert.is_nil(CredentialStore.sanitize({ cookies = "x" }))
        assert.is_nil(CredentialStore.sanitize({ cookies = { wr_skey = "a;b" } }))
        assert.is_nil(CredentialStore.sanitize({ account = "x" }))
        -- BUG-05: a valid auxiliary Cookie is shared with Cookie.merge and
        -- must NOT invalidate the whole credential file.
        local clean = CredentialStore.sanitize({ api_key = "wrk-1",
            cookies = { wr_skey = "abc", ptcz = "pt", RK = "rk", pgv_pvid = "pv",
                tracker = "ignored" } })
        assert.is_not_nil(clean)
        assert.equals("abc", clean.cookies.wr_skey)
        assert.equals("pt", clean.cookies.ptcz)
        assert.equals("rk", clean.cookies.RK)
        assert.equals("pv", clean.cookies.pgv_pvid)
        assert.is_nil(clean.cookies.tracker)
    end)

    it("enforces the per-value size cap", function()
        assert.is_nil(CredentialStore.sanitize({ api_key = string.rep("x", 8193) }))
    end)
end)

-- Regression (2026-10-20 device crash): the v8.1 first release required
-- credential_store at main.lua load time; its unguarded load-time probe
-- accessed ffi.C.O_EXCL, KOReader's ffi/posix_h.lua does NOT declare that
-- symbol, the probe threw "missing declaration for symbol 'O_EXCL'", and
-- KOReader's plugin loader silently skipped the whole plugin ("Plugin
-- loaded weread_K4" never appears; the menu entry vanishes entirely).
describe("CredentialStore with hostile ffi (posix_h missing declarations)", function()
    before_each(reset)

    it("requires cleanly and degrades to io.open+chmod", function()
        -- ffi loads, but ffi.C THROWS on every undeclared symbol — the
        -- exact shape observed on the K4.
        package.preload["ffi"] = function()
            local C = setmetatable({}, {
                __index = function(_, symbol)
                    error("missing declaration for symbol '"
                        .. tostring(symbol) .. "'")
                end,
            })
            return { C = C, new = function() return 0 end }
        end
        package.loaded["weread.lib.credential_store"] = nil
        -- The require itself must not throw (the v8.1 regression did).
        local HostileStore = require("weread.lib.credential_store")
        local store = assert(HostileStore.new(TEST_PATH))
        local ok, err = store:save({ api_key = "wrk-fallback" })
        assert.is_true(ok)
        assert.is_nil(err)
        -- The fallback still enforces 0600 and round-trips.
        assert.equals("600", file_mode(TEST_PATH))
        assert.equals("wrk-fallback", store:load().api_key)
    end)

    teardown(function()
        -- Drop the hostile stub and the module loaded under it so later
        -- specs get a clean environment.
        package.preload["ffi"] = nil
        package.loaded["ffi"] = nil
        package.loaded["weread.lib.credential_store"] = nil
    end)
end)

-- BUG-05/07 (2026-12-13): auxiliary cookies round-trip; chmod failure must
-- not be reported as a successful credential write.
describe("CredentialStore release-gate failure paths (BUG-05/07)", function()
    before_each(reset)

    it("round-trips auxiliary cookies together with critical wr_* fields", function()
        local store = assert(CredentialStore.new(TEST_PATH))
        assert.is_true(store:save({
            api_key = "wrk-aux",
            cookies = { wr_skey = "skey", wr_gid = "gid", ptcz = "pt",
                RK = "rk", pgv_pvid = "pv" },
        }))
        local loaded = store:load()
        assert.equals("skey", loaded.cookies.wr_skey)
        assert.equals("gid", loaded.cookies.wr_gid)
        assert.equals("pt", loaded.cookies.ptcz)
        assert.equals("rk", loaded.cookies.RK)
        assert.equals("pv", loaded.cookies.pgv_pvid)
    end)

    it("accepts a stat mode with a leading zero", function()
        local store = assert(CredentialStore.new(TEST_PATH))
        local saved_popen = io.popen
        rawset(io, "popen", function()
            return setmetatable({}, {
                __index = function(_self, key)
                    if key == "read" then
                        return function() return "0600" end
                    end
                    return function() end
                end,
            })
        end)
        local ok, err = store:save({ api_key = "mode-lead-zero" })
        rawset(io, "popen", saved_popen)
        assert.is_true(ok, tostring(err))
        assert.equals("mode-lead-zero", store:load().api_key)
    end)

    it("does not return success when chmod fails", function()
        local store = assert(CredentialStore.new(TEST_PATH))
        assert.is_true(store:save({ api_key = "first" }))
        local saved_execute = os.execute
        rawset(os, "execute", function() return false, "chmod failed" end)
        local ok, err = store:save({ api_key = "second" })
        rawset(os, "execute", saved_execute)
        assert.is_nil(ok)
        assert.is_not_nil(err)
        local loaded = store:load()
        assert.equals("first", loaded.api_key)
    end)
end)

describe("CredentialStore FAT mode fallback (2026-12-18)", function()
    before_each(reset)

    it("saves when chmod reports success but the filesystem keeps mode 755", function()
        local store = assert(CredentialStore.new(TEST_PATH))
        local saved_execute, saved_popen = os.execute, io.popen
        rawset(os, "execute", function() return true end)
        rawset(io, "popen", function()
            return setmetatable({}, {
                __index = function(_self, key)
                    if key == "read" then return function() return "755\n" end end
                    return function() end
                end,
            })
        end)
        local ok, err = store:save({ api_key = "fat-mode" })
        rawset(os, "execute", saved_execute)
        rawset(io, "popen", saved_popen)
        assert.is_true(ok, tostring(err))
        assert.equals("fat-mode", store:load().api_key)
    end)
end)
