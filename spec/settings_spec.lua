-- Unit tests for weread/lib/settings.lua with KOReader's LuaSettings /
-- DataStorage / lfs / BookStore replaced by in-memory stubs. Focus: the
-- books-cache contract (S-02), mutate_book/remove_book, the sync-defaults
-- backfill (S-18) and the corrupted-config type guard (P2-A).
package.preload["datastorage"] = function()
    return {
        getFullDataDir = function() return "/tmp/weread-test/data" end,
        getSettingsDir = function() return "/tmp/weread-test/settings" end,
    }
end

-- In-memory stand-in for KOReader's LuaSettings. Store contents can be
-- pre-seeded through the global __TEST_STORES table keyed by file path.
package.preload["luasettings"] = function()
    local LuaSettings = {}
    LuaSettings.__index = LuaSettings

    function LuaSettings:open(path)
        local data = (_G.__TEST_STORES or {})[path] or {}
        return setmetatable({ data = data, _path = path }, LuaSettings)
    end

    function LuaSettings:readSetting(key, default)
        local value = self.data[key]
        if value == nil then return default end
        return value
    end

    function LuaSettings:saveSetting(key, value)
        self.data[key] = value
    end

    function LuaSettings:delSetting(key)
        self.data[key] = nil
    end

    function LuaSettings:flush()
        self.flush_count = (self.flush_count or 0) + 1
        -- F-16: Settings:flush() redirects the store to "<file>.tmp" for the
        -- framework write, then renames — the stub must actually write the
        -- tmp file so the redirect contract is exercisable in tests.
        local path = rawget(self, "path") or rawget(self, "_path")
        if type(path) == "string" and path ~= "" then
            local fh = io.open(path, "w")
            if fh then
                fh:write("flushed")
                fh:close()
            end
        end
    end

    return LuaSettings
end

package.preload["libs/libkoreader-lfs"] = function()
    return {
        -- F-16: Settings:flush() verifies the tmp file it renames, so the
        -- stub needs a real (io-based) existence probe instead of a
        -- constant nil. Directories still report nil (io.open fails on
        -- them), matching the old behaviour for the mkdir paths.
        attributes = function(path)
            if type(path) ~= "string" then return nil end
            local fh = io.open(path, "rb")
            if fh then
                fh:close()
                return "file"
            end
            return nil
        end,
        mkdir = function() return true end,
    }
end

-- BookStore stub: save records to an in-memory "disk" keyed by book id and
-- load them back (mirroring the real metadata/reading_state round-trip).
-- The disk resets on every Settings:new() via fresh_settings().
package.preload["weread.lib.book_store"] = function()
    local BookStore = {}
    function BookStore.load(_settings, book_id, index)
        local book = {}
        local saved = (_G.__TEST_DISK or {})[tostring(book_id)]
        if type(saved) == "table" then
            for key, value in pairs(saved) do book[key] = value end
        end
        if type(index) == "table" then
            for key, value in pairs(index) do book[key] = value end
        end
        book.book_id = book.book_id or tostring(book_id)
        book.cache_dir = book.cache_dir or ("cachedir-" .. tostring(book_id))
        return book
    end

    function BookStore.save(_settings, book_id, book)
        _G.__TEST_DISK = _G.__TEST_DISK or {}
        _G.__TEST_DISK[tostring(book_id)] = book
        return true, { cache_dir = "cachedir-" .. tostring(book_id) }
    end

    function BookStore.is_minimal_index(books)
        for _book_id, record in pairs(books or {}) do
            if type(record) ~= "table" then return false end
            for key in pairs(record) do
                if key ~= "cache_dir" then return false end
            end
        end
        return true
    end

    return BookStore
end

package.preload["weread.lib.i18n"] = function()
    return { tr = function(text) return text end }
end
package.preload["ffi/util"] = function()
    return { template = function(text) return text end }
end

local function fresh_settings(store_seed)
    _G.__TEST_STORES = { ["/tmp/weread-test/settings/weread.lua"] = store_seed or {} }
    _G.__TEST_DISK = {}
    -- N-3: start every case from a clean credential backend so the 0600
    -- file never leaks state between describes.
    os.remove("/tmp/weread-test/settings/weread.credentials.lua")
    local Settings = require("weread.lib.settings")
    -- require is cached; Settings:new() reads the (re-seeded) store each time.
    return Settings:new()
end

describe("Settings get(\"books\") cache contract (S-02 / H-8)", function()
    it("hands out the same shared table on repeated gets", function()
        local settings = fresh_settings()
        local first = settings:get("books", {})
        local second = settings:get("books", {})
        assert.is_true(first == second)
    end)

    it("rebuilds the cache after set(\"books\") invalidates it", function()
        local settings = fresh_settings()
        local before = settings:get("books", {})
        settings:set("books", { B1 = { title = "one" } })
        local after = settings:get("books", {})
        assert.is_false(before == after)
        assert.equals("one", after.B1.title)
    end)
end)

describe("Settings:mutate_book (S-02)", function()
    it("applies the change, persists it and updates the cache", function()
        local settings = fresh_settings()
        settings:set("books", { B1 = { title = "old" } })
        local ok = settings:mutate_book("B1", function(book)
            book.title = "new"
        end)
        assert.is_true(ok)
        assert.equals("new", settings:get("books", {}).B1.title)
        local index = settings.store:readSetting("books")
        assert.is_not_nil(index.B1)
    end)

    it("returns false for unknown books and invalid arguments", function()
        local settings = fresh_settings()
        assert.is_false(settings:mutate_book("missing", function() end))
        assert.is_false(settings:mutate_book("B1", nil))
        assert.is_false(settings:mutate_book("", function() end))
    end)
end)

describe("Settings:remove_book (S-20)", function()
    it("drops the record from the index and the cache", function()
        local settings = fresh_settings()
        settings:set("books", { B1 = { title = "one" }, B2 = { title = "two" } })
        local cached = settings:get("books", {})
        assert.is_not_nil(cached.B1)
        assert.is_true(settings:remove_book("B1"))
        assert.is_nil(settings:get("books", {}).B1)
        assert.is_not_nil(settings.store:readSetting("books").B2)
        assert.is_false(settings:remove_book("B1")) -- already gone
    end)
end)

describe("Sync defaults backfill (S-18)", function()
    it("flips missing keys for dual-device defaults on old configs", function()
        local settings = fresh_settings({
            sync = { pull_on_open = false },
        })
        -- Explicitly saved false is respected; only the missing key is filled.
        local sync = settings:get("sync", {})
        assert.equals(false, sync.pull_on_open)
        assert.equals(true, sync.upload_on_close)
        assert.equals(true, sync.ask_on_conflict)
    end)

    it("applies the new defaults when no sync config exists", function()
        local settings = fresh_settings()
        local sync = settings:get("sync", {})
        assert.equals(true, sync.pull_on_open)
        assert.equals(true, sync.upload_on_close)
    end)
end)

describe("Corrupted-config type guard (P2-A)", function()
    it("falls back to defaults when a table key holds a scalar", function()
        local settings = fresh_settings({
            read_report = "corrupted-by-power-loss",
        })
        local config = settings:get("read_report")
        assert.is_table(config)
        assert.equals(true, config.enabled)
    end)
end)

-- Legacy offline-reporting state (per-book watermark/pending-backlog
-- snapshots and the local reading-time ledger) is stripped once at load, so
-- configs saved by older versions upgrade cleanly without errors.
describe("Legacy read_report offline state cleanup", function()
    it("strips watermarks/ledgers/watermark from a stored config at load", function()
        local settings = fresh_settings({
            read_report = {
                enabled = true,
                interval_seconds = 60,
                watermarks = { B1 = { watermark = 1, pending_backlog = 600 } },
                ledgers = { B1 = { ["20261205"] = 300 } },
                watermark = 12345,
            },
        })
        local config = settings:get("read_report")
        assert.is_nil(config.watermarks)
        assert.is_nil(config.ledgers)
        assert.is_nil(config.watermark)
        assert.equals(true, config.enabled)
    end)

    it("flushes legacy removal once without changing progress or explicit options", function()
        local initial = fresh_settings()
        local store = initial.store.data
        store.read_report = {
            enabled = false, mode = "manual", book_id = "B1", time_only_enabled = true,
            watermarks = { B1 = { watermark = 1, pending_backlog = 600 } },
            ledgers = { B1 = { ["20261205"] = 300 } }, watermark = 1,
        }
        store.books = { B1 = { pending_upload_position = { percent = 42 } } }
        store.sync = { pull_on_open = false, upload_on_close = false, ask_on_conflict = true }
        local Settings = require("weread.lib.settings")
        local migrated = Settings:new()
        assert.equals(1, migrated.store.flush_count)
        assert.same({ enabled = false, mode = "manual", book_id = "B1", time_only_enabled = true },
            migrated.store:readSetting("read_report"))
        assert.same({ B1 = { pending_upload_position = { percent = 42 } } },
            migrated.store:readSetting("books"))
        assert.same({ pull_on_open = false, upload_on_close = false, ask_on_conflict = true },
            migrated.store:readSetting("sync"))
        local reopened = Settings:new()
        assert.is_nil(reopened.store.flush_count)
        assert.is_true(reopened:get("read_report").time_only_enabled)
    end)

    it("leaves a clean config untouched and keeps the time_only default off", function()
        local settings = fresh_settings({})
        local config = settings:get("read_report")
        assert.is_nil(config.watermarks)
        assert.equals(false, config.time_only_enabled)
    end)
end)

-- P0 (2026-09-29 audit Y-2): the manual-login template sandbox must hold on
-- every runtime. The old implementation restricted the environment only via
-- setfenv, which is nil on Lua 5.2+ — there the template silently ran with
-- full _G (io/require/ffi reachable). The fix loads 5.2+ chunks through
-- load(source, name, "t", sandbox_env). These tests run against a real
-- template file (io.open/loadfile are NOT stubbed) with only the lfs
-- existence probe pointed at it.
describe("Manual login template sandbox (audit Y-2)", function()
    local template_path = "/tmp/weread-test/settings/weread_manual_login.lua"
    local saved_attributes

    local function write_template(body)
        os.execute("mkdir -p /tmp/weread-test/settings")
        local fh = assert(io.open(template_path, "w"))
        fh:write(body)
        fh:close()
    end

    before_each(function()
        local lfs_stub = package.loaded["libs/libkoreader-lfs"]
        saved_attributes = lfs_stub.attributes
        lfs_stub.attributes = function(path)
            if path == template_path then return "file" end
            -- delegate to the base probe so the F-16 tmp-verification in
            -- Settings:flush() keeps working under this override
            return saved_attributes(path)
        end
    end)

    after_each(function()
        package.loaded["libs/libkoreader-lfs"].attributes = saved_attributes
        os.remove(template_path)
    end)

    it("imports a well-formed template and deletes the file", function()
        write_template('return { api_key = "wrk-abc", '
            .. 'cookies = { wr_skey = "skey12345", wr_vid = "123" } }')
        local settings = fresh_settings()
        assert.is_true(settings:import_manual_login())
        assert.equals("wrk-abc", settings:get("api_key"))
        assert.equals(false, io.open(template_path, "r") ~= nil)
    end)

    it("keeps io unreachable inside the template", function()
        -- Under the fixed sandbox this import SUCCEEDS (io is nil in the
        -- template environment). Under the old 5.2+ behaviour the template
        -- ran with full _G, the error() fired, and the import failed.
        write_template('if io ~= nil then error("SANDBOX ESCAPE: io reachable") end; '
            .. 'return { api_key = "wrk-abc", '
            .. 'cookies = { wr_skey = "skey12345", wr_vid = "123" } }')
        local settings = fresh_settings()
        assert.is_true(settings:import_manual_login())
        assert.equals("wrk-abc", settings:get("api_key"))
    end)

    it("keeps require unreachable inside the template", function()
        write_template('if require ~= nil then error("SANDBOX ESCAPE: require reachable") end; '
            .. 'return { api_key = "wrk-abc", '
            .. 'cookies = { wr_skey = "skey12345", wr_vid = "123" } }')
        local settings = fresh_settings()
        assert.is_true(settings:import_manual_login())
    end)

    it("still exposes the minimal os surface (S-17 contract)", function()
        write_template('return { api_key = "wrk-" .. (os and os.time and "t" or "x"), '
            .. 'cookies = { wr_skey = "skey12345", wr_vid = "123" } }')
        local settings = fresh_settings()
        assert.is_true(settings:import_manual_login())
        assert.equals("wrk-t", settings:get("api_key"))
    end)

    it("reports invalid_format for a template with syntax errors", function()
        write_template('return { api_key = "unterminated')
        local settings = fresh_settings()
        local ok, reason = settings:import_manual_login()
        assert.is_false(ok)
        assert.equals("invalid_format", reason)
    end)
end)

-- F-16 (2026-10-05 audit): the framework write lands in "<file>.tmp" and is
-- atomically renamed over the real settings file; the tmp file must be gone
-- afterwards and the real file must carry the flushed payload.
describe("Settings flush tmp+rename (F-16)", function()
    it("publishes weread.lua atomically and leaves no tmp behind", function()
        local settings = fresh_settings()
        settings:flush()
        local fh = io.open("/tmp/weread-test/settings/weread.lua", "r")
        assert.is_not_nil(fh)
        local content = fh and fh:read("*a")
        if fh then fh:close() end
        assert.equals("flushed", content)
        assert.is_nil(io.open("/tmp/weread-test/settings/weread.lua.tmp", "rb"))
    end)
end)

-- B5 (upstream 317ade4 borrow): the device fingerprint is generated once and
-- persisted; every later call returns the same value.
describe("Settings device fingerprint (B5 wr_fp)", function()
    it("generates once and persists across calls", function()
        local settings = fresh_settings()
        local first = settings:get_device_fingerprint()
        assert.equals("string", type(first))
        assert.is_true(#first > 0)
        assert.equals(first, settings:get_device_fingerprint())
        -- stored through the normal settings channel (NOT a credential:
        -- a per-device identifier must survive logout), not a side file
        assert.equals(first, settings:get("device_fingerprint"))
    end)
end)

-- N-3 (2026-10-20 audit): credentials (cookies / api_key / wr_ticket /
-- wr_wrpa / account) moved from weread.lua (LuaSettings, typically 0644 —
-- world-readable over USB) to a dedicated 0600 file. These tests cover the
-- migration, the routing, and the degraded fallback when the 0600 write
-- fails. The file itself is exercised end-to-end in
-- spec/credential_store_spec.lua.
describe("Credential file migration and routing (N-3)", function()
    local CRED_FILE = "/tmp/weread-test/settings/weread.credentials.lua"

    -- fresh_settings() always clears the file; this variant can keep it so
    -- a "reopen the plugin" step observes what the previous launch persisted.
    local function fresh(store_seed, clean_cred)
        _G.__TEST_STORES = { ["/tmp/weread-test/settings/weread.lua"] = store_seed or {} }
        _G.__TEST_DISK = {}
        if clean_cred then
            os.remove(CRED_FILE)
        end
        return require("weread.lib.settings"):new()
    end

    before_each(function()
        os.remove(CRED_FILE)
    end)

    it("migrates legacy LuaSettings credentials into the 0600 file", function()
        local settings = fresh({
            -- a real pre-v8.0 config that has credentials also carries the
            -- auth schema version (set at first login); without it the
            -- auth-schema migration would (correctly) invalidate them.
            auth_schema_version = 1,
            api_key = "wrk-legacy",
            cookies = { wr_skey = "legacy-skey" },
        })
        assert.equals("wrk-legacy", settings:get("api_key"))
        assert.equals("legacy-skey", settings:get("cookies", {}).wr_skey)
        -- the 0600 file now holds the payload; the plaintext copy is gone
        assert.is_not_nil(io.open(CRED_FILE, "rb"))
        assert.is_nil(settings.store:readSetting("api_key", nil))
        assert.is_nil(settings.store:readSetting("cookies", nil))
    end)

    it("routes credential writes to the file, not the settings store", function()
        local settings = fresh()
        settings:update_auth({ api_key = "wrk-new", cookies = { wr_skey = "s1" } })
        assert.equals("wrk-new", settings:get("api_key"))
        assert.is_nil(settings.store:readSetting("api_key", nil))
        -- a "reopen" (fresh Settings:new() over the same file) sees them
        local reopened = fresh({ auth_schema_version = 1 }, false)
        assert.equals("wrk-new", reopened:get("api_key"))
        assert.equals("s1", reopened:get("cookies", {}).wr_skey)
    end)

    it("keeps the legacy copy when the 0600 write fails (retry next launch)", function()
        local CredentialStore = require("weread.lib.credential_store")
        local saved_save = CredentialStore.save
        CredentialStore.save = function() return nil, "simulated failure" end
        local settings = fresh({
            auth_schema_version = 1,
            api_key = "wrk-legacy",
            cookies = { wr_skey = "legacy-skey" },
        })
        CredentialStore.save = saved_save
        -- degraded to the LuaSettings backend, still readable, file absent
        assert.equals("wrk-legacy", settings:get("api_key"))
        assert.equals("wrk-legacy", settings.store:readSetting("api_key", nil))
        assert.is_nil(io.open(CRED_FILE, "rb"))
    end)

    it("clears the credential file on reset_account (logout)", function()
        local settings = fresh({
            auth_schema_version = 1,
            api_key = "wrk-legacy",
            cookies = { wr_skey = "legacy-skey" },
        })
        settings:reset_account()
        assert.equals("", settings:get("api_key"))
        assert.same({}, settings:get("cookies", {}))
        local reopened = fresh({ auth_schema_version = 1 }, false)
        assert.equals("", reopened:get("api_key"))
        assert.same({}, reopened:get("cookies", {}))
    end)

    it("keeps non-credential settings in LuaSettings untouched", function()
        local settings = fresh({ api_key = "wrk-legacy" })
        settings:set("download_dir", "/mnt/us/books")
        assert.equals("/mnt/us/books", settings.store:readSetting("download_dir", nil))
        assert.equals("/mnt/us/books", settings:get("download_dir"))
    end)
end)

describe("Safe mode defaults", function()
    it("defaults to enabled on fresh installs", function()
        local settings = fresh_settings()
        local safe_mode = settings:get("safe_mode")
        assert.equals(true, safe_mode.enabled)
    end)

    it("serves the default for configs saved before the key existed", function()
        local settings = fresh_settings({
            cache = { download_book_images = true },
        })
        assert.equals(true, settings:get("safe_mode").enabled)
    end)

    it("respects an explicitly saved false", function()
        local settings = fresh_settings({
            safe_mode = { enabled = false },
        })
        assert.equals(false, settings:get("safe_mode").enabled)
    end)

    it("falls back to the default table on corrupted scalar values", function()
        local settings = fresh_settings({
            safe_mode = true,
        })
        local safe_mode = settings:get("safe_mode")
        assert.equals("table", type(safe_mode))
        assert.equals(true, safe_mode.enabled)
    end)

    it("persists a toggle through set + flush", function()
        local settings = fresh_settings()
        local safe_mode = settings:get("safe_mode")
        safe_mode.enabled = false
        settings:set("safe_mode", safe_mode)
        settings:flush()
        local reopened = fresh_settings({
            safe_mode = { enabled = false },
        })
        assert.equals(false, reopened:get("safe_mode").enabled)
    end)
end)

describe("Request pacing defaults", function()
    it("defaults to enabled on fresh installs", function()
        local settings = fresh_settings()
        assert.equals(true, settings:get("pacing").enabled)
    end)

    it("serves the default for configs saved before the key existed", function()
        local settings = fresh_settings({
            cache = { download_book_images = true },
        })
        assert.equals(true, settings:get("pacing").enabled)
    end)

    it("respects an explicitly saved false", function()
        local settings = fresh_settings({
            pacing = { enabled = false },
        })
        assert.equals(false, settings:get("pacing").enabled)
    end)

    it("falls back to the default table on corrupted scalar values", function()
        local settings = fresh_settings({
            pacing = "on",
        })
        local pacing = settings:get("pacing")
        assert.equals("table", type(pacing))
        assert.equals(true, pacing.enabled)
    end)
end)

-- BUG-08 (2026-12-13): a failed disk clear must not be reported as success.
describe("Settings.reset_account credential save failure (BUG-08)", function()
    local function fresh(store_seed)
        _G.__TEST_STORES = { ["/tmp/weread-test/settings/weread.lua"] = store_seed or {} }
        _G.__TEST_DISK = {}
        os.remove("/tmp/weread-test/settings/weread.credentials.lua")
        return require("weread.lib.settings"):new()
    end

    it("returns false and preserves the error when credential persistence fails", function()
        local settings = fresh({ auth_schema_version = 1, api_key = "wrk-x" })
        settings.cred_store = {
            save = function() return nil, "disk clear failed" end,
        }
        local ok, err = settings:reset_account()
        assert.is_false(ok)
        assert.equals("disk clear failed", err)
    end)
end)
