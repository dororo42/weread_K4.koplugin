-- 2026-12-16: Safe mode produces per-chapter EPUBs only. The book detail
-- menu used to gate "Open cached book" on getFullBookCachePath(), so a
-- successful partial download was reported as "Not cached" even though
-- "Clear book cache" was already present.

local noop = function() end
local global_store = {}
local existing_files = {}

local stubs = {
    ["ui/widget/buttondialog"] = {},
    ["ui/widget/confirmbox"] = {},
    ["ui/widget/infomessage"] = {},
    ["ui/widget/inputdialog"] = {},
    ["ui/widget/progressbardialog"] = {},
    ["ui/uimanager"] = { scheduleIn = noop, show = noop, close = noop },
    ["weread.lib.content"] = {},
    ["weread.lib.global_state"] = {
        get = function(key) return global_store[key] end,
        set = function(key, value) global_store[key] = value end,
        clear = function(key) global_store[key] = nil end,
    },
    ["weread.lib.logger"] = {
        info = noop, warn = noop, err = noop,
        scoped = function() return { info = noop, warn = noop, err = noop } end,
    },
    ["weread.lib.protocol"] = { is_mp_book = function() return false end },
    ["weread.lib.plugin_util"] = {
        tr = function(text) return text end,
        T = function(text) return text end,
        log_error = tostring,
        display_error = tostring,
        file_exists = function(path)
            return type(path) == "string" and existing_files[path] == true
        end,
    },
    ["weread.lib.shelf_trim"] = require("weread.lib.shelf_trim"),
}
local saved = {}
for name, mod in pairs(stubs) do
    saved[name] = package.loaded[name]
    package.loaded[name] = mod
end
package.loaded["weread.ui.library"] = nil
local Library = require("weread.ui.library")
for name in pairs(stubs) do
    if saved[name] ~= nil then package.loaded[name] = saved[name] end
    package.loaded[name] = nil
    if saved[name] ~= nil then package.loaded[name] = saved[name] end
end
package.loaded["weread.ui.library"] = nil

local function find_item(items, text)
    for _i, item in ipairs(items or {}) do
        if item.text == text then return item end
    end
    return nil
end

local function fake_plugin(books)
    local settings = {
        data = { shelf = { sort_order = "default" }, books = books or {} },
        get = function(self, key, default)
            local value = self.data[key]
            if value ~= nil then return value end
            return default
        end,
        set = function(self, key, value) self.data[key] = value end,
    }
    local plugin = setmetatable({ settings = settings }, { __index = Library })
    function plugin:safeCallback(_label, fn) return fn end
    function plugin:showList(_title, items)
        local menu = {
            item_table = items,
            page = 1, perpage = 14, page_num = 1,
            onNextPage = noop,
        }
        function menu.switchItemTable(menu_self, _new_title, new_items)
            menu_self.item_table = new_items
        end
        self.shelf_menu = menu
        return menu
    end
    function plugin:getFullBookCachePath(record)
        local path = type(record) == "table" and record.cached_full_book or nil
        if type(path) == "string" and existing_files[path] then return path end
        return nil
    end
    function plugin:resolveCachedPath(record)
        if type(record) ~= "table" then return nil end
        if type(record.cached_full_book) == "string" then
            return record.cached_full_book
        end
        if type(record.cached_chapters) == "table" then
            for _uid, path in pairs(record.cached_chapters) do
                if type(path) == "string" then return path end
            end
        end
        return nil
    end
    function plugin:bookRecordHasDownload(record)
        if type(record) ~= "table" then return false end
        if type(record.cached_full_book) == "string"
            and existing_files[record.cached_full_book] then return true end
        for _uid, path in pairs(record.cached_chapters or {}) do
            if existing_files[path] then return true end
        end
        return false
    end
    plugin.downloaded = {}
    function plugin:downloadChapterAndRead(_book, chapter)
        self.downloaded[#self.downloaded + 1] = chapter
    end
    function plugin:promotePrefetch() return false end
    function plugin.loadChapters(_self, book, callback) callback(book.chapters) end
    plugin.opened = {}
    function plugin:openFile(path) self.opened[#self.opened + 1] = path end
    return plugin
end

describe("Book detail partial cache (safe mode)", function()
    before_each(function()
        for key in pairs(global_store) do global_store[key] = nil end
        for key in pairs(existing_files) do existing_files[key] = nil end
    end)

    it("shows and opens a per-chapter cache without a full-book EPUB", function()
        local plugin = fake_plugin({
            B1 = {
                book_id = "B1",
                cached_chapters = { ["7"] = "/cache/B1/ch7.epub" },
            },
        })
        existing_files["/cache/B1/ch7.epub"] = true
        local book = { book_id = "B1", title = "Book", chapters = {} }
        plugin:showBookMenu(book)
        local item = find_item(plugin.shelf_menu.item_table, "Open cached book")
        assert.is_not_nil(item)
        assert.equals("Cached", item.post_text)
        assert.is_true(item.enabled_func())
        item.callback()
        assert.equals("/cache/B1/ch7.epub", plugin.opened[1])
        assert.is_not_nil(find_item(plugin.shelf_menu.item_table, "Clear book cache"))
    end)

    it("refreshes the detail menu after chapter download completes", function()
        local plugin = fake_plugin({ B1 = { book_id = "B1" } })
        local detail_changed
        plugin.showChapterList = function(_self, _book, on_cache_changed)
            detail_changed = on_cache_changed
        end
        plugin:showBookMenu({ book_id = "B1", title = "Book", chapters = {} })
        local chapter_item = find_item(plugin.shelf_menu.item_table, "Chapter list")
        assert.is_not_nil(chapter_item)
        chapter_item.callback()
        assert.is_function(detail_changed)

        plugin.settings.data.books.B1.cached_chapters = {
            ["7"] = "/cache/B1/ch7.epub",
        }
        detail_changed()
        local item = find_item(plugin.shelf_menu.item_table, "Open cached book")
        assert.equals("Cached", item.post_text)
        assert.is_true(item.enabled_func())
    end)
end)

describe("Full-book cache priority over chapter caches (2026-12-16)", function()
    before_each(function()
        for key in pairs(global_store) do global_store[key] = nil end
        for key in pairs(existing_files) do existing_files[key] = nil end
    end)

    local function book_with_both_caches()
        existing_files["/cache/B1/full.epub"] = true
        existing_files["/cache/B1/ch1.epub"] = true
        return {
            book_id = "B1",
            chapters = {
                { chapterUid = 1, title = "One" },
                { chapterUid = 2, title = "Two" },
            },
            cached_full_book = "/cache/B1/full.epub",
            cached_chapters = { ["1"] = "/cache/B1/ch1.epub" },
        }
    end

    it("opens the full book for a chapter that has no individual cache", function()
        local plugin = fake_plugin({ B1 = book_with_both_caches() })
        local book = plugin.settings.data.books.B1
        assert.is_true(plugin:jumpToChapter(book, book.chapters[2]))
        assert.equals("/cache/B1/full.epub", plugin.opened[1])
        assert.equals(0, #plugin.downloaded)
        local pending = global_store.pending_chapter_goto
        assert.is_not_nil(pending and pending.data)
        assert.equals(2, pending.data.index)
    end)

    it("prefers the full book in openChapter too", function()
        local plugin = fake_plugin({ B1 = book_with_both_caches() })
        local book = plugin.settings.data.books.B1
        plugin:openChapter(book, book.chapters[1])
        assert.equals("/cache/B1/full.epub", plugin.opened[1])
        assert.equals(0, #plugin.downloaded)
    end)

    it("prefers the full book for cloud-progress target chapters", function()
        local plugin = fake_plugin({ B1 = book_with_both_caches() })
        local book = plugin.settings.data.books.B1
        assert.is_true(plugin:openProgressTargetChapter(book, book.chapters[2]))
        assert.equals("/cache/B1/full.epub", plugin.opened[1])
        local pending = global_store.pending_chapter_goto
        assert.is_not_nil(pending and pending.data)
        assert.equals(2, pending.data.index)
    end)

    it("marks every chapter cached when a full-book EPUB exists", function()
        local plugin = fake_plugin({ B1 = book_with_both_caches() })
        local book = plugin.settings.data.books.B1
        plugin:showChapterList(book)
        local items = plugin.shelf_menu.item_table
        local cached_marks = 0
        for _i, item in ipairs(items) do
            if item.text == "One" or item.text == "Two" then
                if item.mandatory == "Cached" then
                    cached_marks = cached_marks + 1
                end
            end
        end
        assert.equals(2, cached_marks)
    end)
end)

describe("Book detail clear-cache entry (dual mode)", function()
    before_each(function()
        for key in pairs(global_store) do global_store[key] = nil end
        for key in pairs(existing_files) do existing_files[key] = nil end
    end)

    it("offers Clear book cache when full and chapter caches coexist", function()
        existing_files["/cache/B1/full.epub"] = true
        existing_files["/cache/B1/ch1.epub"] = true
        local plugin = fake_plugin({
            B1 = {
                book_id = "B1",
                cached_full_book = "/cache/B1/full.epub",
                cached_chapters = { ["1"] = "/cache/B1/ch1.epub" },
            },
        })
        plugin:showBookMenu({
            book_id = "B1", title = "Book", chapters = {},
            cached_full_book = "/cache/B1/full.epub",
            cached_chapters = { ["1"] = "/cache/B1/ch1.epub" },
        })
        local item = find_item(plugin.shelf_menu.item_table, "Clear book cache")
        assert.is_not_nil(item)
        local open_item = find_item(plugin.shelf_menu.item_table, "Open cached book")
        assert.equals("Cached", open_item.post_text)
    end)
end)
