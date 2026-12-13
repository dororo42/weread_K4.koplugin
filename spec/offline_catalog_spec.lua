-- ENG-02 / ENG-03 (2026-12-13 release gate): the local-cache scanner must
-- apply repair-only changes, and a corrupt SQLite payload must invalidate the
-- whole result instead of silently returning a partial shelf/catalogue.
local SAVED = {}
for _, name in ipairs({
    "weread.lib.logger", "weread.lib.crypto", "json",
    "lua-ljsqlite3/init", "weread.lib.scan", "weread.lib.library_db",
}) do
    SAVED[name] = { loaded = package.loaded[name], preload = package.preload[name] }
end
local function stub(name, value)
    package.preload[name] = function() return value end
    package.loaded[name] = value
end
local function restore()
    for name, saved in pairs(SAVED) do
        if saved.loaded ~= nil then package.loaded[name] = saved.loaded
        else package.loaded[name] = nil end
        if saved.preload ~= nil then package.preload[name] = saved.preload
        else package.preload[name] = nil end
    end
end

stub("weread.lib.logger", {
    info = function() end, warn = function() end, err = function() end,
    scoped = function() return { info = function() end, warn = function() end, err = function() end } end,
})
stub("weread.lib.crypto", { sha256_hex = function() return string.rep("a", 40) end })
stub("json", {
    decode = function(value)
        if value == "BAD" then return nil end
        if value == "BOOK1" then return { book_id = "B1", title = "Book One" } end
        if value == "CH1" then return { uid = "u1", title = "Chapter One" } end
        return nil
    end,
    encode = function() return "{}" end,
})

local function make_stmt(rows)
    local stmt = { closed = false }
    function stmt:reset() self._index = 1; return self end
    function stmt:bind() return self end
    function stmt:step()
        local row = rows[self._index or 1]
        self._index = (self._index or 1) + 1
        return row
    end
    function stmt:close() self.closed = true end
    return stmt
end

local rows = {}
local db = {
    exec = function() end,
    prepare = function(_self, sql)
        if sql:find("FROM books", 1, true) then
            return make_stmt(rows.books or {})
        end
        return make_stmt(rows.chapters or {})
    end,
    close = function() end,
}
stub("lua-ljsqlite3/init", { open = function() return db end })

package.loaded["weread.lib.scan"] = nil
package.loaded["weread.lib.library_db"] = nil
local Scan = require("weread.lib.scan")
local LibraryDB = require("weread.lib.library_db")

describe("offline catalog release gate", function()
    teardown(restore)

    describe("scan repair-only changes (ENG-02)", function()

    it("counts and applies an author-only repair", function()
        local fs = {
            dir = function(path)
                if path == "/root" then
                    local emitted = false
                    return function()
                        if emitted then return nil end
                        emitted = true
                        return "B1"
                    end
                end
                if path == "/root/B1" then
                    local emitted = false
                    return function()
                        if emitted then return nil end
                        emitted = true
                        return "book.epub"
                    end
                end
                return function() return nil end
            end,
            attributes = function(path)
                if path == "/root/B1" then return { mode = "directory" } end
                if path == "/root/B1/book.epub" then
                    return { mode = "file", size = 10 }
                end
                return nil
            end,
        }
        local books = {
            B1 = { book_id = "B1", cache_dir = "/root/B1",
                cached_file = "/root/B1/book.epub", title = "Known" },
        }
        local allowed = { B1 = { book_id = "B1", title = "Shelf Title", author = "Author" } }
        local added, updated, changed = Scan.scan_root({
            root = "/root", fs = fs, books = books, allowed = allowed,
            is_mp = function() return false end, dry_run = false, now = 1,
        })
        assert.equals(0, added)
        assert.equals(1, updated)
        assert.is_true(changed.B1)
        assert.equals("Author", books.B1.author)
    end)
end)

    describe("LibraryDB corrupt payload integrity (ENG-03)", function()

    local function new_db()
        return LibraryDB:new({
            data_dir = "/tmp",
            get = function(_self, key, default)
                if key == "account" then return { user_vid = "42" } end
                return default
            end,
        })
    end

    it("returns nil for a shelf containing one corrupt row", function()
        rows.books = { { "BOOK1" }, { "BAD" } }
        assert.is_nil(new_db():getShelf())
    end)

    it("returns nil for a catalogue containing one corrupt row", function()
        rows.chapters = { { "CH1" }, { "BAD" } }
        assert.is_nil(new_db():getChapters("B1"))
    end)

    it("still returns a fully valid shelf", function()
        rows.books = { { "BOOK1" } }
        local shelf = new_db():getShelf()
        assert.equals(1, #shelf)
        assert.equals("B1", shelf[1].book_id)
    end)
end)
end)
