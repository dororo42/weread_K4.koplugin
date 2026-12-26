-- Unit tests for the chapter inline-image host allowlist (2026-09-29 audit
-- P1-6). Content.download_remote_images used to fetch ANY http(s) src found
-- in a book chapter's XHTML — a poisoned book source could turn e-readers
-- into arbitrary fetchers. The allowlist anchors to WeRead-operated hosts;
-- untrusted URLs keep their original src (same outcome as a failed download)
-- and are logged.
--
-- The MP-article channel (download_mp_images, upstream PR #132) has its own
-- anchored allowlist, covered in mp_images_spec.lua.
--
-- NOTE: busted runs all specs in ONE Lua state; stubs follow the
-- prefetch_guard_spec.lua pattern (preload + package.loaded, restore
-- pre-existing entries at teardown).
local __SPEC_STUB_NAMES = {
    "bit", "weread.lib.crypto", "weread.lib.reader_state",
    "weread.lib.protocol", "weread.lib.book_store", "libs/libkoreader-lfs",
    "weread.lib.i18n", "ffi/util", "weread.lib.logger",
    "weread.lib.plugin_util", "weread.lib.content",
}
local __PREEXISTING = {}
for _, name in ipairs(__SPEC_STUB_NAMES) do
    __PREEXISTING[name] = { loaded = package.loaded[name], preload = package.preload[name] }
end
local function preload_stub(name, factory)
    package.preload[name] = factory
    package.loaded[name] = factory()
end

local function __INSTALL_STUBS()
    preload_stub("bit", function() return {} end)
    preload_stub("weread.lib.crypto", function() return {} end)
    preload_stub("weread.lib.reader_state", function() return {} end)
    preload_stub("weread.lib.protocol", function()
        return {
            reader_url = function(book_id, chapter_uid)
                return "https://weread.qq.com/web/reader/" .. tostring(book_id)
                    .. "/" .. tostring(chapter_uid)
            end,
        }
    end)
    preload_stub("weread.lib.book_store", function() return {} end)
    -- download_remote_images normally keeps assets in memory (spooling is
    -- the caller's job), so a no-op lfs stub is enough for those tests.
    preload_stub("libs/libkoreader-lfs", function()
        return { attributes = function() return nil end, mkdir = function() return true end }
    end)
    preload_stub("weread.lib.i18n", function()
        return { tr = function(text) return text end }
    end)
    preload_stub("ffi/util", function()
        return { template = function(text) return text end }
    end)
    preload_stub("weread.lib.logger", function()
        return {
            info = function() end, warn = function() end, err = function() end,
            scoped = function() return { info = function() end, warn = function() end, err = function() end } end,
        }
    end)
    package.loaded["weread.lib.plugin_util"] = nil
    package.loaded["weread.lib.content"] = nil
end
__INSTALL_STUBS()

local function __CLEAR()
    for name, saved in pairs(__PREEXISTING) do
        if saved.loaded ~= nil then
            package.loaded[name] = saved.loaded
        else
            package.loaded[name] = nil
        end
        if saved.preload ~= nil then
            package.preload[name] = saved.preload
        else
            package.preload[name] = nil
        end
    end
end

local Content = require("weread.lib.content")

-- Fake PNG payload: magic bytes so media_type_for detects image/png. Use
-- decimal escapes only — Lua 5.1 (CI) has no \x escape.
local PNG = "\137PNG\r\n\026\n" .. string.rep("x", 64)

describe("Content.is_trusted_image_url host anchoring (audit P1-6)", function()
    teardown(__CLEAR)

    it("accepts WeRead-operated hosts over http(s)", function()
        assert.equals(true, Content.is_trusted_image_url("https://weread.qq.com/a.png"))
        assert.equals(true, Content.is_trusted_image_url("https://res.weread.qq.com/wrepub/x.jpg"))
        assert.equals(true, Content.is_trusted_image_url("http://p3.weread.qq.com/img.gif"))
        assert.equals(true, Content.is_trusted_image_url("https://mmbiz.qpic.cn/m.png"))
        assert.equals(true, Content.is_trusted_image_url("https://mmbiz.qlogo.cn/n.png"))
    end)

    it("accepts protocol-relative URLs on trusted hosts", function()
        assert.equals(true, Content.is_trusted_image_url("//res.weread.qq.com/x.png"))
    end)

    it("rejects lookalike hosts and non-image URLs", function()
        -- Prefix-spoofing must fail: the host must END at the suffix.
        assert.equals(false, Content.is_trusted_image_url("https://weread.qq.com.evil.com/a.png"))
        assert.equals(false, Content.is_trusted_image_url("https://evil.com/?x=weread.qq.com"))
        assert.equals(false, Content.is_trusted_image_url("//evil.com/?x=mmbiz.qpic.cn"))
        assert.equals(false, Content.is_trusted_image_url("https://mmbiz.qpic.cn.evil.com/a.png"))
        -- Other schemes and relative paths are not fetchable images.
        assert.equals(false, Content.is_trusted_image_url("ftp://weread.qq.com/a.png"))
        assert.equals(false, Content.is_trusted_image_url("images/local.png"))
        assert.equals(false, Content.is_trusted_image_url(nil))
    end)
end)

describe("Content.download_remote_images allowlist enforcement", function()
    teardown(__CLEAR)

    it("downloads and rewrites images on trusted hosts", function()
        local fetched = {}
        local client = {
            get_binary = function(_self, url)
                fetched[#fetched + 1] = url
                return PNG
            end,
        }
        local body = '<p><img src="https://res.weread.qq.com/wrepub/a.png"/></p>'
        local out, assets = Content.download_remote_images(client, nil, nil, body, {}, nil)
        assert.equals(1, #fetched)
        assert.equals(1, #assets)
        assert.equals("images/a.png", assets[1].href)
        assert.is_not_nil(out:find('src="../images/a%.png"'))
    end)

    it("never fetches untrusted hosts and keeps the original src", function()
        local fetches = 0
        local client = {
            get_binary = function()
                fetches = fetches + 1
                return PNG
            end,
        }
        local body = '<p><img src="https://example.com/pic.png"/></p>'
        local out, assets = Content.download_remote_images(client, nil, nil, body, {}, nil)
        assert.equals(0, fetches)
        assert.equals(0, #assets)
        assert.is_not_nil(out:find('src="https://example%.com/pic%.png"'))
    end)

    it("skips untrusted hosts in the progress total as well", function()
        -- img_total counts only fetchable (allowlisted) images, so the
        -- progress callback sees the real attempt count.
        local client = { get_binary = function() return PNG end }
        local body = '<p><img src="https://example.com/a.png"/>'
            .. '<img src="https://weread.qq.com/b.png"/></p>'
        local seen_total
        Content.download_remote_images(client, nil, nil, body, {}, function(_i, total)
            seen_total = total
        end)
        assert.equals(1, seen_total)
    end)

    it("keeps a mixed chapter intact: trusted fetched, untrusted untouched", function()
        local client = {
            get_binary = function(_self, url)
                return PNG
            end,
        }
        local body = '<p><img src="https://weread.qq.com/good.png"/>'
            .. '<img src="https://tracker.example/pixel.png"/></p>'
        local out, assets = Content.download_remote_images(client, nil, nil, body, {}, nil)
        assert.equals(1, #assets)
        assert.is_not_nil(out:find('src="../images/good%.png"'))
        assert.is_not_nil(out:find('src="https://tracker%.example/pixel%.png"'))
    end)
end)

-- BUG-12 (2026-12-13): a cache hit is a full asset descriptor and is added
-- to the CURRENT assembly instead of leaving a dangling local src.
describe("Content.download_remote_images cache descriptor (BUG-12)", function()
    teardown(__CLEAR)

    it("reuses cached data and still emits an asset for the second assembly", function()
        local fetches = 0
        local client = {
            get_binary = function()
                fetches = fetches + 1
                return PNG
            end,
        }
        local body = '<p><img src="https://res.weread.qq.com/wrepub/shared.png"/></p>'
        local used_names = {}
        local first_out, first_assets = Content.download_remote_images(
            client, nil, nil, body, used_names, nil)
        assert.is_not_nil(first_out)
        local second_out, second_assets = Content.download_remote_images(
            client, nil, nil, body, used_names, nil)
        assert.equals(1, fetches)
        assert.equals(1, #first_assets)
        assert.equals(1, #second_assets)
        assert.equals(PNG, second_assets[1].data)
        assert.equals(first_assets[1].href, second_assets[1].href)
        assert.is_not_nil(second_out:find('src="../images/shared.png"', 1, true))
    end)
end)

describe("WeRead image CDN redirect hosts (2026-12-23)", function()
    teardown(__CLEAR)

    it("accepts wrco-* .gfp.tencent-cloud.com redirect targets", function()
        assert.equals(true, Content.is_trusted_image_url(
            "https://wrco-40036.sh.gfp.tencent-cloud.com/CB_3300177520/Figure-0002-0001.jpg?sign=abc"))
        assert.equals(true, Content.is_trusted_image_url(
            "https://wrco-40036.sh.gfp.tencent-cloud.com/CB_1/x.png"))
    end)

    it("still rejects generic tencent-cloud.com and lookalikes", function()
        assert.equals(false, Content.is_trusted_image_url(
            "https://evil.gfp.tencent-cloud.com/a.png"))
        assert.equals(false, Content.is_trusted_image_url(
            "https://wrco-40036.sh.gfp.tencent-cloud.com.evil.com/a.png"))
        assert.equals(false, Content.is_trusted_image_url(
            "https://tencent-cloud.com/a.png"))
    end)
end)

-- 2026-12-26 K4 whole-book download failure: media_type_for() returns an
-- extension with a leading dot (".jpg"), so download_remote_images wrote
-- "1..jpg" and download_chapter_assets wrote "1..png". The BUG-02 spool path
-- guard rejected any ".." substring as "unsafe asset path", aborting the
-- chapter at spool_chapter(). Fix both filename builders, make the guard
-- reject ".." only as a path segment, and isolate inline spool assets per
-- chapter so two chapters never overwrite the same numbered file.
describe("Spool asset extension and path guard compatibility (2026-12-26)", function()
    local saved_lfs, saved_md5, saved_resolved_dir, tmpdir

    setup(function()
        -- Previous describe teardowns clear every stub entry.
        __INSTALL_STUBS()
        saved_lfs = package.loaded["libs/libkoreader-lfs"]
        saved_md5 = package.loaded["weread.lib.crypto"].md5_hex
        saved_resolved_dir = package.loaded["weread.lib.book_store"].resolved_dir
        package.loaded["libs/libkoreader-lfs"] = require("lfs")
        package.loaded["weread.lib.crypto"].md5_hex = function() return "0000" end
        tmpdir = os.tmpname()
        os.remove(tmpdir)
        assert(os.execute("mkdir -p " .. tmpdir))
        package.loaded["weread.lib.book_store"].resolved_dir = function()
            return tmpdir .. "/B1"
        end
        Content = require("weread.lib.content")
    end)

    teardown(function()
        package.loaded["libs/libkoreader-lfs"] = saved_lfs
        if package.loaded["weread.lib.crypto"] then
            package.loaded["weread.lib.crypto"].md5_hex = saved_md5
        end
        if package.loaded["weread.lib.book_store"] then
            package.loaded["weread.lib.book_store"].resolved_dir = saved_resolved_dir
        end
        if tmpdir then
            os.execute("rm -rf " .. tmpdir)
        end
        __CLEAR()
    end)

    local function make_settings()
        return { get = function(_self, key, default) return default end }
    end

    local function make_book()
        return { book_id = "B1", cache_dir = tmpdir .. "/B1" }
    end

    it("rejects '..' path segments but accepts benign '..' inside a filename", function()
        local spool = "/cache/weread/B1/.dl"
        assert.equals("assets/42/1..jpg",
            Content.spool_asset_relative_path(spool, spool .. "/assets/42/1..jpg"))
        assert.is_nil(Content.spool_asset_relative_path(spool, spool .. "/assets/42/../evil.jpg"))
        assert.is_nil(Content.spool_asset_relative_path(spool, spool .. "/assets/.."))
        assert.is_nil(Content.spool_asset_relative_path(spool, "../assets/42/1.jpg"))
    end)

    it("spools inline JPEG assets without double dots and isolates chapters", function()
        local JPEG = "\255\216\255" .. string.rep("y", 64)
        local client = { get_binary = function() return JPEG end }
        local settings, book, used = make_settings(), make_book(), {}
        local first_xhtml = '<p><img src="https://res.weread.qq.com/wrepub/a.jpg"/></p>'
        local _, first_assets = Content.download_remote_images(
            client, settings, book, first_xhtml, used, nil, nil, "7")
        assert.equals(1, #first_assets)
        assert.equals("assets/7/inline/1.jpg",
            first_assets[1].file:match("assets/7/inline/[^/]+$"))
        assert.is_nil(first_assets[1].file:find("%.%.)", 1, true))
        local _, first_meta = Content.spool_chapter(settings, book, "7", "<p>x</p>", first_assets)
        assert.equals(1, #first_meta)
        assert.equals("assets/7/inline/1.jpg", first_meta[1].file)

        local second_xhtml = '<p><img src="https://res.weread.qq.com/wrepub/b.jpg"/></p>'
        local _, second_assets = Content.download_remote_images(
            client, settings, book, second_xhtml, used, nil, nil, "8")
        local _, second_meta = Content.spool_chapter(settings, book, "8", "<p>y</p>", second_assets)
        assert.equals(1, #second_meta)
        assert.equals("assets/8/inline/1.jpg", second_meta[1].file)
        local spool = Content.spool_dir(settings, book)
        assert.equals(JPEG, Content.read_file(spool .. "/" .. first_meta[1].file))
        assert.equals(JPEG, Content.read_file(spool .. "/" .. second_meta[1].file))
    end)

    it("spools TAR image assets without double dots", function()
        local PNG_DATA = PNG
        local name = "fig1.png"
        local header = name .. string.rep("\0", 100 - #name)
            .. string.rep("\0", 24)
            .. string.format("%011o\0", #PNG_DATA)
            .. string.rep("\0", 20) .. "0"
            .. string.rep("\0", 512 - 157)
        local padded = PNG_DATA .. string.rep("\0", math.ceil(#PNG_DATA / 512) * 512 - #PNG_DATA)
        local tar = header .. padded .. string.rep("\0", 1024)
        local client = { get_binary = function() return tar end }
        local settings, book = make_settings(), make_book()
        local chapter = { chapterUid = 9, tar = "https://weread.qq.com/tar/9" }
        local assets = Content.download_chapter_assets(client, settings, book, chapter, {})
        assert.equals(1, #assets)
        assert.equals("assets/9/1.png", assets[1].file)
        local _, meta = Content.spool_chapter(settings, book, "9", "<p>z</p>", assets)
        assert.equals("assets/9/1.png", meta[1].file)
    end)
end)
