-- B-4 (2026-10-20 audit): pre-publish EPUB package verification ("开包验数").
-- Content.verify_epub_package parses the zip EOCD of the assembled tmp
-- archive in pure Lua and refuses to bless a truncated archive. The heavy
-- deps of weread.lib.content are stubbed (same set as
-- content_css_sanitize_spec.lua); the EOCD parser is exercised with
-- hand-crafted zip structures written to temp files.
package.preload["bit"] = function() return {} end
package.preload["weread.lib.crypto"] = function() return {} end
package.preload["weread.lib.reader_state"] = function() return {} end
package.preload["weread.lib.protocol"] = function()
    return { reader_url = function() return "https://weread.qq.com" end }
end
package.preload["weread.lib.book_store"] = function()
    return { resolved_dir = function()
        return rawget(_G, "__EPUB_CHAPTER_TEST_DIR") or "/tmp/weread-single-chapter-test"
    end }
end
package.preload["weread.lib.i18n"] = function()
    return { tr = function(text) return text end }
end
package.preload["ffi/util"] = function()
    return { template = function(text) return text end }
end
-- Single-chapter integration tests capture the entries handed to write_epub.
package.preload["ffi/archiver"] = function()
    return {
        Writer = {
            new = function()
                return {
                    open = function(self, path)
                        self._path = path
                        local f = assert(io.open(path, "wb"))
                        f:write("stub")
                        f:close()
                        return true
                    end,
                    setZipCompression = function() end,
                    addFileFromMemory = function() end,
                    close = function() end,
                }
            end,
        },
    }
end

local Content = require("weread.lib.content")

-- Real ZIP fixtures (stored entries) generated offline. The independent
-- central-directory parser must accept them, unlike the old EOCD-only stubs.
local ZIP7 = "\080\075\003\004\020\000\000\000\000\000\123\181\141\093\201\084\146\166\008\000\000\000\008\000\000\000\008\000\000\000\109\105\109\101\116\121\112\101\120\120\120\120\120\120\120\120\080\075\003\004\020\000\000\000\000\000\123\181\141\093\201\084\146\166\008\000\000\000\008\000\000\000\022\000\000\000\077\069\084\065\045\073\078\070\047\099\111\110\116\097\105\110\101\114\046\120\109\108\120\120\120\120\120\120\120\120\080\075\003\004\020\000\000\000\000\000\123\181\141\093\201\084\146\166\008\000\000\000\008\000\000\000\017\000\000\000\079\069\066\080\083\047\099\111\110\116\101\110\116\046\111\112\102\120\120\120\120\120\120\120\120\080\075\003\004\020\000\000\000\000\000\123\181\141\093\201\084\146\166\008\000\000\000\008\000\000\000\015\000\000\000\079\069\066\080\083\047\110\097\118\046\120\104\116\109\108\120\120\120\120\120\120\120\120\080\075\003\004\020\000\000\000\000\000\123\181\141\093\201\084\146\166\008\000\000\000\008\000\000\000\013\000\000\000\079\069\066\080\083\047\116\111\099\046\110\099\120\120\120\120\120\120\120\120\120\080\075\003\004\020\000\000\000\000\000\123\181\141\093\201\084\146\166\008\000\000\000\008\000\000\000\015\000\000\000\079\069\066\080\083\047\115\116\121\108\101\046\099\115\115\120\120\120\120\120\120\120\120\080\075\003\004\020\000\000\000\000\000\123\181\141\093\201\084\146\166\008\000\000\000\008\000\000\000\028\000\000\000\079\069\066\080\083\047\116\101\120\116\047\099\104\097\112\116\101\114\045\048\048\049\046\120\104\116\109\108\120\120\120\120\120\120\120\120\080\075\001\002\020\003\020\000\000\000\000\000\123\181\141\093\201\084\146\166\008\000\000\000\008\000\000\000\008\000\000\000\000\000\000\000\000\000\000\000\128\001\000\000\000\000\109\105\109\101\116\121\112\101\080\075\001\002\020\003\020\000\000\000\000\000\123\181\141\093\201\084\146\166\008\000\000\000\008\000\000\000\022\000\000\000\000\000\000\000\000\000\000\000\128\001\046\000\000\000\077\069\084\065\045\073\078\070\047\099\111\110\116\097\105\110\101\114\046\120\109\108\080\075\001\002\020\003\020\000\000\000\000\000\123\181\141\093\201\084\146\166\008\000\000\000\008\000\000\000\017\000\000\000\000\000\000\000\000\000\000\000\128\001\106\000\000\000\079\069\066\080\083\047\099\111\110\116\101\110\116\046\111\112\102\080\075\001\002\020\003\020\000\000\000\000\000\123\181\141\093\201\084\146\166\008\000\000\000\008\000\000\000\015\000\000\000\000\000\000\000\000\000\000\000\128\001\161\000\000\000\079\069\066\080\083\047\110\097\118\046\120\104\116\109\108\080\075\001\002\020\003\020\000\000\000\000\000\123\181\141\093\201\084\146\166\008\000\000\000\008\000\000\000\013\000\000\000\000\000\000\000\000\000\000\000\128\001\214\000\000\000\079\069\066\080\083\047\116\111\099\046\110\099\120\080\075\001\002\020\003\020\000\000\000\000\000\123\181\141\093\201\084\146\166\008\000\000\000\008\000\000\000\015\000\000\000\000\000\000\000\000\000\000\000\128\001\009\001\000\000\079\069\066\080\083\047\115\116\121\108\101\046\099\115\115\080\075\001\002\020\003\020\000\000\000\000\000\123\181\141\093\201\084\146\166\008\000\000\000\008\000\000\000\028\000\000\000\000\000\000\000\000\000\000\000\128\001\062\001\000\000\079\069\066\080\083\047\116\101\120\116\047\099\104\097\112\116\101\114\045\048\048\049\046\120\104\116\109\108\080\075\005\006\000\000\000\000\007\000\007\000\184\001\000\000\128\001\000\000\000\000"
local ZIP_COMMENT = "\080\075\003\004\020\000\000\000\000\000\123\181\141\093\201\084\146\166\008\000\000\000\008\000\000\000\008\000\000\000\109\105\109\101\116\121\112\101\120\120\120\120\120\120\120\120\080\075\003\004\020\000\000\000\000\000\123\181\141\093\201\084\146\166\008\000\000\000\008\000\000\000\022\000\000\000\077\069\084\065\045\073\078\070\047\099\111\110\116\097\105\110\101\114\046\120\109\108\120\120\120\120\120\120\120\120\080\075\003\004\020\000\000\000\000\000\123\181\141\093\201\084\146\166\008\000\000\000\008\000\000\000\017\000\000\000\079\069\066\080\083\047\099\111\110\116\101\110\116\046\111\112\102\120\120\120\120\120\120\120\120\080\075\003\004\020\000\000\000\000\000\123\181\141\093\201\084\146\166\008\000\000\000\008\000\000\000\015\000\000\000\079\069\066\080\083\047\110\097\118\046\120\104\116\109\108\120\120\120\120\120\120\120\120\080\075\003\004\020\000\000\000\000\000\123\181\141\093\201\084\146\166\008\000\000\000\008\000\000\000\013\000\000\000\079\069\066\080\083\047\116\111\099\046\110\099\120\120\120\120\120\120\120\120\120\080\075\003\004\020\000\000\000\000\000\123\181\141\093\201\084\146\166\008\000\000\000\008\000\000\000\015\000\000\000\079\069\066\080\083\047\115\116\121\108\101\046\099\115\115\120\120\120\120\120\120\120\120\080\075\003\004\020\000\000\000\000\000\123\181\141\093\201\084\146\166\008\000\000\000\008\000\000\000\028\000\000\000\079\069\066\080\083\047\116\101\120\116\047\099\104\097\112\116\101\114\045\048\048\049\046\120\104\116\109\108\120\120\120\120\120\120\120\120\080\075\001\002\020\003\020\000\000\000\000\000\123\181\141\093\201\084\146\166\008\000\000\000\008\000\000\000\008\000\000\000\000\000\000\000\000\000\000\000\128\001\000\000\000\000\109\105\109\101\116\121\112\101\080\075\001\002\020\003\020\000\000\000\000\000\123\181\141\093\201\084\146\166\008\000\000\000\008\000\000\000\022\000\000\000\000\000\000\000\000\000\000\000\128\001\046\000\000\000\077\069\084\065\045\073\078\070\047\099\111\110\116\097\105\110\101\114\046\120\109\108\080\075\001\002\020\003\020\000\000\000\000\000\123\181\141\093\201\084\146\166\008\000\000\000\008\000\000\000\017\000\000\000\000\000\000\000\000\000\000\000\128\001\106\000\000\000\079\069\066\080\083\047\099\111\110\116\101\110\116\046\111\112\102\080\075\001\002\020\003\020\000\000\000\000\000\123\181\141\093\201\084\146\166\008\000\000\000\008\000\000\000\015\000\000\000\000\000\000\000\000\000\000\000\128\001\161\000\000\000\079\069\066\080\083\047\110\097\118\046\120\104\116\109\108\080\075\001\002\020\003\020\000\000\000\000\000\123\181\141\093\201\084\146\166\008\000\000\000\008\000\000\000\013\000\000\000\000\000\000\000\000\000\000\000\128\001\214\000\000\000\079\069\066\080\083\047\116\111\099\046\110\099\120\080\075\001\002\020\003\020\000\000\000\000\000\123\181\141\093\201\084\146\166\008\000\000\000\008\000\000\000\015\000\000\000\000\000\000\000\000\000\000\000\128\001\009\001\000\000\079\069\066\080\083\047\115\116\121\108\101\046\099\115\115\080\075\001\002\020\003\020\000\000\000\000\000\123\181\141\093\201\084\146\166\008\000\000\000\008\000\000\000\028\000\000\000\000\000\000\000\000\000\000\000\128\001\062\001\000\000\079\069\066\080\083\047\116\101\120\116\047\099\104\097\112\116\101\114\045\048\048\049\046\120\104\116\109\108\080\075\005\006\000\000\000\000\007\000\007\000\184\001\000\000\128\001\000\000\024\000\116\114\097\105\108\105\110\103\032\097\114\099\104\105\118\101\032\099\111\109\109\101\110\116"
local ZIP_DECOY = "\106\117\110\107\080\075\005\006\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\080\075\003\004\020\000\000\000\000\000\123\181\141\093\201\084\146\166\008\000\000\000\008\000\000\000\008\000\000\000\109\105\109\101\116\121\112\101\120\120\120\120\120\120\120\120\080\075\003\004\020\000\000\000\000\000\123\181\141\093\201\084\146\166\008\000\000\000\008\000\000\000\022\000\000\000\077\069\084\065\045\073\078\070\047\099\111\110\116\097\105\110\101\114\046\120\109\108\120\120\120\120\120\120\120\120\080\075\003\004\020\000\000\000\000\000\123\181\141\093\201\084\146\166\008\000\000\000\008\000\000\000\017\000\000\000\079\069\066\080\083\047\099\111\110\116\101\110\116\046\111\112\102\120\120\120\120\120\120\120\120\080\075\003\004\020\000\000\000\000\000\123\181\141\093\201\084\146\166\008\000\000\000\008\000\000\000\015\000\000\000\079\069\066\080\083\047\110\097\118\046\120\104\116\109\108\120\120\120\120\120\120\120\120\080\075\003\004\020\000\000\000\000\000\123\181\141\093\201\084\146\166\008\000\000\000\008\000\000\000\013\000\000\000\079\069\066\080\083\047\116\111\099\046\110\099\120\120\120\120\120\120\120\120\120\080\075\003\004\020\000\000\000\000\000\123\181\141\093\201\084\146\166\008\000\000\000\008\000\000\000\015\000\000\000\079\069\066\080\083\047\115\116\121\108\101\046\099\115\115\120\120\120\120\120\120\120\120\080\075\003\004\020\000\000\000\000\000\123\181\141\093\201\084\146\166\008\000\000\000\008\000\000\000\028\000\000\000\079\069\066\080\083\047\116\101\120\116\047\099\104\097\112\116\101\114\045\048\048\049\046\120\104\116\109\108\120\120\120\120\120\120\120\120\080\075\001\002\020\003\020\000\000\000\000\000\123\181\141\093\201\084\146\166\008\000\000\000\008\000\000\000\008\000\000\000\000\000\000\000\000\000\000\000\128\001\000\000\000\000\109\105\109\101\116\121\112\101\080\075\001\002\020\003\020\000\000\000\000\000\123\181\141\093\201\084\146\166\008\000\000\000\008\000\000\000\022\000\000\000\000\000\000\000\000\000\000\000\128\001\046\000\000\000\077\069\084\065\045\073\078\070\047\099\111\110\116\097\105\110\101\114\046\120\109\108\080\075\001\002\020\003\020\000\000\000\000\000\123\181\141\093\201\084\146\166\008\000\000\000\008\000\000\000\017\000\000\000\000\000\000\000\000\000\000\000\128\001\106\000\000\000\079\069\066\080\083\047\099\111\110\116\101\110\116\046\111\112\102\080\075\001\002\020\003\020\000\000\000\000\000\123\181\141\093\201\084\146\166\008\000\000\000\008\000\000\000\015\000\000\000\000\000\000\000\000\000\000\000\128\001\161\000\000\000\079\069\066\080\083\047\110\097\118\046\120\104\116\109\108\080\075\001\002\020\003\020\000\000\000\000\000\123\181\141\093\201\084\146\166\008\000\000\000\008\000\000\000\013\000\000\000\000\000\000\000\000\000\000\000\128\001\214\000\000\000\079\069\066\080\083\047\116\111\099\046\110\099\120\080\075\001\002\020\003\020\000\000\000\000\000\123\181\141\093\201\084\146\166\008\000\000\000\008\000\000\000\015\000\000\000\000\000\000\000\000\000\000\000\128\001\009\001\000\000\079\069\066\080\083\047\115\116\121\108\101\046\099\115\115\080\075\001\002\020\003\020\000\000\000\000\000\123\181\141\093\201\084\146\166\008\000\000\000\008\000\000\000\028\000\000\000\000\000\000\000\000\000\000\000\128\001\062\001\000\000\079\069\066\080\083\047\116\101\120\116\047\099\104\097\112\116\101\114\045\048\048\049\046\120\104\116\109\108\080\075\005\006\000\000\000\000\007\000\007\000\184\001\000\000\154\001\000\000\000\000"

local function write_tmp(blob)
    local path = os.tmpname()
    local f = assert(io.open(path, "wb"))
    f:write(blob)
    f:close()
    return path
end
local function rm(path)
    if path then os.remove(path) end
end

describe("Content.verify_epub_package (B-4 pre-publish gate)", function()
    it("accepts a real archive whose central directory is complete", function()
        local path = write_tmp(ZIP7)
        local ok, total = Content.verify_epub_package(path, 4)
        assert.is_true(ok)
        assert.equals(7, total)
        rm(path)
    end)

    it("accepts a nil minimum by defaulting to 4", function()
        local path = write_tmp(ZIP7)
        local ok, total = Content.verify_epub_package(path)
        assert.is_true(ok)
        assert.equals(7, total)
        rm(path)
    end)

    it("rejects an entry count below the expected minimum", function()
        local path = write_tmp(ZIP7)
        local ok, err = Content.verify_epub_package(path, 9)
        assert.is_nil(ok)
        assert.is_not_nil(err:find("7 < expected minimum 9", 1, true))
        rm(path)
    end)

    it("finds the EOCD even behind a zip comment", function()
        local path = write_tmp(ZIP_COMMENT)
        local ok, total = Content.verify_epub_package(path, 4)
        assert.is_true(ok)
        assert.equals(7, total)
        rm(path)
    end)

    it("uses the LAST EOCD when decoy bytes are present", function()
        local path = write_tmp(ZIP_DECOY)
        local ok, total = Content.verify_epub_package(path, 4)
        assert.is_true(ok)
        assert.equals(7, total)
        rm(path)
    end)

    it("rejects files too small to hold an EOCD", function()
        local path = write_tmp("PK\005\006trunc")
        local ok, err = Content.verify_epub_package(path, 4)
        assert.is_nil(ok)
        assert.is_not_nil(err:find("no zip EOCD", 1, true))
        rm(path)
    end)

    it("rejects data without an EOCD record", function()
        local path = write_tmp(string.rep("A", 4096))
        local ok, err = Content.verify_epub_package(path, 4)
        assert.is_nil(ok)
        assert.is_not_nil(err:find("no zip EOCD", 1, true))
        rm(path)
    end)

    it("rejects a missing file", function()
        local ok, err = Content.verify_epub_package("/nonexistent/epub_verify.tmp", 4)
        assert.is_nil(ok)
        assert.is_not_nil(err:find("cannot open", 1, true))
    end)

    it("rejects an expected entry absent from the archive", function()
        local path = write_tmp(ZIP7)
        local ok, err = Content.verify_epub_package(path, 4, {
            "mimetype", "OEBPS/text/chapter-002.xhtml",
        })
        assert.is_nil(ok)
        assert.is_not_nil(err:find("expected entry missing", 1, true))
        rm(path)
    end)

    it("validates OPF manifest/spine references against archive names", function()
        local names = {
            ["OEBPS/content.opf"] = 1,
            ["OEBPS/text/chapter-001.xhtml"] = 1,
            ["OEBPS/style.css"] = 1,
        }
        local ok, err = Content._verify_epub_references([[
<manifest><item id="c1" href="text/chapter-001.xhtml"/></manifest>
<spine toc="toc"><itemref idref="c1"/></spine>]], names)
        assert.is_true(ok)
        assert.is_nil(err)
        local bad = Content._verify_epub_references([[
<manifest><item id="c1" href="text/chapter-002.xhtml"/></manifest>
<spine><itemref idref="c1"/></spine>]], names)
        assert.is_nil(bad)
    end)
end)

-- BUG-02 / BUG-03 (2026-12-13 report): canonical spool-relative asset path
-- and fail-closed reads. The old whole-path basename_safe() produced a
-- dangling metadata path; read fallback "" let missing content publish.
describe("EPUB input integrity helpers (BUG-02/03)", function()
    it("converts an absolute spool asset path to canonical relative form", function()
        local rel, err = Content.spool_asset_relative_path(
            "/cache/weread/B1/.dl",
            "/cache/weread/B1/.dl/assets/42/1.jpg")
        assert.is_nil(err)
        assert.equals("assets/42/1.jpg", rel)
    end)

    it("rejects an absolute asset path outside the spool", function()
        local rel = Content.spool_asset_relative_path(
            "/cache/weread/B1/.dl", "/cache/other/evil.jpg")
        assert.is_nil(rel)
    end)

    it("fails closed on a missing or empty required file", function()
        assert.has_error(function()
            Content.read_required_file("/nonexistent/report-20261213", "body")
        end)
        local path = os.tmpname()
        local f = assert(io.open(path, "wb"))
        f:close()
        assert.has_error(function() Content.read_required_file(path, "body") end)
        os.remove(path)
    end)
end)

-- Single/separate chapter downloads must produce the same complete package
-- skeleton as the streamed whole-book path.
describe("Content.save_chapter_epub package completeness", function()
    it("emits a TOC entry referenced by the OPF spine", function()
        rawset(_G, "__EPUB_CHAPTER_TEST_DIR", "/tmp")
        local captured
        local saved_add = Content._verify_epub_references
        local saved_verify = Content.verify_epub_package
        Content._verify_epub_references = function(opf, names)
            captured = { opf = opf, names = names }
            return true
        end
        Content.verify_epub_package = function() return true, 7 end
        local settings = {
            get = function(_self, key, default)
                if key == "cache_dir" then
                    return rawget(_G, "__EPUB_CHAPTER_TEST_DIR")
                end
                return default
            end,
        }
        local path = Content.save_chapter_epub(settings,
            { book_id = "B1", title = "Book" },
            { chapterUid = 1, title = "Chapter" },
            "<p>body</p>", {}, "body{}")
        Content._verify_epub_references = saved_add
        Content.verify_epub_package = saved_verify
        assert.is_string(path)
        assert.is_not_nil(captured)
        assert.equals(1, captured.names["OEBPS/toc.ncx"])
        assert.is_not_nil(captured.opf:find('id="toc"', 1, true))
        assert.is_not_nil(captured.opf:find('toc="toc"', 1, true))
    end)

    it("fails closed when the spooled chapter body is missing", function()
        rawset(_G, "__EPUB_CHAPTER_TEST_DIR", "/tmp")
        local settings = {
            get = function(_self, key, default)
                if key == "cache_dir" then
                    return rawget(_G, "__EPUB_CHAPTER_TEST_DIR")
                end
                return default
            end,
        }
        assert.has_error(function()
            Content.save_chapter_epub(settings,
                { book_id = "B1", title = "Book" },
                { chapterUid = 2, title = "Broken" }, nil, {}, "body{}")
        end)
    end)
end)

describe("OPF reference names accept streamed boolean set (2026-12-18)", function()
    local OPF = [[
<manifest><item id="c1" href="text/chapter-001.xhtml"/></manifest>
<spine><itemref idref="c1"/></spine>
]]

    it("accepts boolean presence values used by whole-book assembly", function()
        local ok, err = Content._verify_epub_references(OPF, {
            ["OEBPS/text/chapter-001.xhtml"] = true,
        })
        assert.is_true(ok)
        assert.is_nil(err)
    end)

    it("still rejects numeric zero entries", function()
        local ok, err = Content._verify_epub_references(OPF, {
            ["OEBPS/text/chapter-001.xhtml"] = 0,
        })
        assert.is_nil(ok)
        assert.is_not_nil(err:find("empty entry", 1, true))
    end)
end)

-- 2026-12-26 K4 《红的自传》: the remote-image cache reuses one href/file
-- when the same image URL appears in many chapters (30 chapters shared 3
-- images). save_book_epub_streamed concatenated every chapter's asset list
-- without deduplicating, so 31 duplicate addFileFromMemory names collapsed
-- in the archive and the pre-publish gate rejected the EPUB as truncated.
describe("Content.save_book_epub_streamed cross-chapter asset deduplication", function()
    local saved_archiver, saved_verify, saved_read_required, saved_resolved_dir
    local saved_dir, tmpdir

    setup(function()
        saved_archiver = package.loaded["ffi/archiver"]
        saved_verify = Content.verify_epub_package
        saved_read_required = Content.read_required_file
        saved_resolved_dir = package.loaded["weread.lib.book_store"].resolved_dir
        saved_dir = rawget(_G, "__EPUB_CHAPTER_TEST_DIR")
        tmpdir = os.tmpname()
        os.remove(tmpdir)
        assert(os.execute("mkdir -p " .. tmpdir))
        rawset(_G, "__EPUB_CHAPTER_TEST_DIR", tmpdir)
        package.loaded["weread.lib.book_store"].resolved_dir = function()
            return tmpdir .. "/B1"
        end
        Content.read_required_file = function(path)
            local f = assert(io.open(path, "rb"))
            local data = f:read("*a")
            f:close()
            return data
        end
    end)

    teardown(function()
        package.loaded["ffi/archiver"] = saved_archiver
        Content.verify_epub_package = saved_verify
        Content.read_required_file = saved_read_required
        package.loaded["weread.lib.book_store"].resolved_dir = saved_resolved_dir
        if saved_dir == nil then
            rawset(_G, "__EPUB_CHAPTER_TEST_DIR", nil)
        else
            rawset(_G, "__EPUB_CHAPTER_TEST_DIR", saved_dir)
        end
        if tmpdir then os.execute("rm -rf " .. tmpdir) end
    end)

    it("adds each shared image once and matches the expected entry count", function()
        local added = {}
        local opf_data
        local expected_min
        package.loaded["ffi/archiver"] = {
            Writer = {
                new = function()
                    return {
                        open = function(self, path)
                            local f = assert(io.open(path, "wb"))
                            f:close()
                            return true
                        end,
                        setZipCompression = function() end,
                        addFileFromMemory = function(_self, name, data)
                            added[#added + 1] = name
                            if name == "OEBPS/content.opf" then opf_data = data end
                        end,
                        close = function() end,
                    }
                end,
            },
        }
        Content.verify_epub_package = function(_path, min_entries)
            expected_min = min_entries
            return true, min_entries
        end

        local spool = tmpdir .. "/B1/.dl"
        assert(os.execute("mkdir -p " .. spool .. "/chapters"))
        assert(os.execute("mkdir -p " .. spool .. "/assets/1/inline"))
        assert(os.execute("mkdir -p " .. spool .. "/assets/3/inline"))
        local function write(path, data)
            local f = assert(io.open(path, "wb"))
            f:write(data)
            f:close()
        end
        write(spool .. "/assets/1/inline/1.png", "PNG1")
        write(spool .. "/assets/3/inline/1.png", "PNG2")
        local body_paths = {}
        for i = 1, 3 do
            local uid = tostring(i + 1)
            body_paths[uid] = spool .. "/chapters/" .. uid .. ".xhtml"
            write(body_paths[uid], "<p>chapter " .. uid .. "</p>")
        end
        local shared = { href = "images/shared.png", media_type = "image/png",
            file = "assets/1/inline/1.png" }
        local other = { href = "images/other.png", media_type = "image/png",
            file = "assets/3/inline/1.png" }
        local assets_by_uid = {
            ["2"] = { shared },
            ["3"] = { shared },
            ["4"] = { shared, other },
        }
        local chapters = {
            { chapterUid = 2 }, { chapterUid = 3 }, { chapterUid = 4 },
        }
        local settings = { get = function() return nil end }
        local book = { book_id = "B1", title = "Dedup" }
        local path = Content.save_book_epub_streamed(settings, book, chapters,
            body_paths, assets_by_uid, "full", "body{}", nil)
        assert.is_string(path)

        local unique = {}
        for _, name in ipairs(added) do
            assert.is_nil(unique[name], "duplicate ZIP entry: " .. name)
            unique[name] = true
        end
        assert.equals(#added, expected_min)
        assert.is_true(unique["OEBPS/images/shared.png"] == true)
        assert.is_true(unique["OEBPS/images/other.png"] == true)
        local _, href_count = opf_data:gsub('href="images/shared%.png"', "")
        assert.equals(1, href_count)
    end)
end)
