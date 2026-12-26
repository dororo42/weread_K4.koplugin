local Crypto = require("weread.lib.crypto")
local ReaderState = require("weread.lib.reader_state")
local WeRead = require("weread.lib.protocol")
local bit = require("bit")
local logger = require("weread.lib.logger")
local PluginUtil = require("weread.lib.plugin_util")
local BookStore = require("weread.lib.book_store")

local Content = {}

local b64chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

local function base64_encode(data)
    local out = {}
    local len = #data
    for i = 1, len, 3 do
        local a = data:byte(i)
        local b = i + 1 <= len and data:byte(i + 1) or 0
        local c = i + 2 <= len and data:byte(i + 2) or 0
        local n = a * 65536 + b * 256 + c
        table.insert(out, b64chars:sub(bit.rshift(n, 18) % 64 + 1, bit.rshift(n, 18) % 64 + 1))
        table.insert(out, b64chars:sub(bit.rshift(n, 12) % 64 + 1, bit.rshift(n, 12) % 64 + 1))
        if i + 1 <= len then
            table.insert(out, b64chars:sub(bit.rshift(n, 6) % 64 + 1, bit.rshift(n, 6) % 64 + 1))
        else
            table.insert(out, "=")
        end
        if i + 2 <= len then
            table.insert(out, b64chars:sub(n % 64 + 1, n % 64 + 1))
        else
            table.insert(out, "=")
        end
    end
    return table.concat(out)
end

local function basename_safe(value)
    value = tostring(value or ""):gsub("[^%w%._-]", "_")
    -- P0 (2026-09-29 audit Y-1): exactly "." or ".." would turn
    -- "<root>/<name>" into a path traversal; every other dotted name is a
    -- legal directory/file name.
    if value == "" or value == "." or value == ".." then
        value = "weread"
    end
    return value
end

-- Directory name a book is stored under (sanitized book id). Exposed so the
-- local-cache scanner can match on-disk directory names against shelf book ids.
function Content.book_dir_name(book_id)
    return basename_safe(book_id)
end

function Content.book_cache_dir(settings, book_id)
    return settings.cache_dir .. "/" .. Content.book_dir_name(book_id)
end

-- Resolve where a book's files actually live. The current settings.cache_dir may
-- differ from where a book was downloaded (the user changed it since), so prefer
-- concrete evidence of the real location: an explicit book.cache_dir (set when any
-- file — chapter or MP article — is written), then the directory of a stored
-- cached_file/chapter path, and only as a last resort the path recomputed under
-- the current root. This keeps deletion, stats and moves on the real files instead
-- of orphaning them. MP article-only books have no cached_file, so book.cache_dir
-- is the only thing that pins them down.
function Content.book_resolved_dir(settings, book_id, book)
    -- S-07 (2026-09-05): delegate to BookStore.resolved_dir so both copies
    -- share one implementation and the download-root validation. This copy
    -- previously trusted book.cache_dir / recorded paths unconditionally.
    local dir = BookStore.resolved_dir(settings, book_id, book)
    if type(dir) == "string" and dir ~= "" then
        return dir
    end
    return Content.book_cache_dir(settings, book_id)
end

function Content.catalog_cache_path(settings, book)
    local book_id = book and (book.book_id or book.bookId)
    if not book_id then
        return nil
    end
    return Content.book_resolved_dir(settings, book_id, book) .. "/catalog.json"
end

function Content.save_catalog_cache(client, settings, book, chapters)
    if type(chapters) ~= "table" then
        return false, "chapter list is not a table"
    end
    local path = Content.catalog_cache_path(settings, book)
    if not path then
        return false, "missing book id"
    end
    local dir = path:match("^(.*)/[^/]+$")
    PluginUtil.mkdirs(dir)
    local ok, encoded = pcall(function()
        return client:json_encode({
            version = 1,
            updated_at = os.time(),
            chapters = chapters,
        })
    end)
    if not ok then
        return false, encoded
    end
    local tmp_path = path .. ".tmp"
    local file, err = io.open(tmp_path, "wb")
    if not file then
        return false, err
    end
    local write_ok, write_err = file:write(encoded)
    -- H-3 fix (aligned with book_store.lua): check close() return value.
    -- write() may succeed while data sits in the buffer; close() is where
    -- the actual flush (and disk-full / IO errors) can fail. Without this
    -- check a truncated tmp file would be renamed over the real catalog
    -- cache, corrupting the chapter list.
    local close_ok, close_err = file:close()
    if not write_ok then
        os.remove(tmp_path)
        return false, write_err
    end
    if not close_ok then
        os.remove(tmp_path)
        return false, close_err or "close failed"
    end
    local rename_ok, rename_err = os.rename(tmp_path, path)
    if not rename_ok then
        os.remove(tmp_path)
        return false, rename_err
    end
    book.cache_dir = dir
    return true, path
end

function Content.load_catalog_cache(client, settings, book)
    local path = Content.catalog_cache_path(settings, book)
    if not path then
        return nil
    end
    local file = io.open(path, "rb")
    if not file then
        return nil
    end
    local encoded = file:read("*a")
    file:close()
    local ok, decoded = pcall(function()
        return client:json_decode(encoded)
    end)
    if not ok or type(decoded) ~= "table" then
        logger.warn("ignore invalid catalog cache:", path)
        return nil
    end
    local chapters = decoded.chapters
    if type(chapters) ~= "table" then
        return nil
    end
    book.chapters = chapters
    return chapters
end

local function filename_safe(value)
    value = tostring(value or ""):gsub("[%z%c/\\:%*%?\"<>|]", "_")
    value = value:gsub("^%s+", ""):gsub("%s+$", "")
    value = value:gsub("%s+", " ")
    if value == "" then
        value = "weread"
    end
    return value
end

local function item_id(prefix, value)
    return prefix .. basename_safe(value):gsub("%.", "_")
end

local function utc_modified()
    return os.date("!%Y-%m-%dT%H:%M:%SZ")
end

local function media_type_for(data)
    if data:sub(1, 8) == "\137PNG\r\n\026\n" then
        return ".png", "image/png"
    elseif data:sub(1, 3) == "\255\216\255" then
        return ".jpg", "image/jpeg"
    elseif data:sub(1, 6) == "GIF87a" or data:sub(1, 6) == "GIF89a" then
        return ".gif", "image/gif"
    elseif data:sub(1, 4) == "RIFF" and data:sub(9, 12) == "WEBP" then
        return ".webp", "image/webp"
    end
    return ".bin", "application/octet-stream"
end

local function trim_nulls(value)
    return tostring(value or ""):gsub("%z.*$", ""):gsub("%s+$", "")
end

local function tar_entries(data)
    local entries = {}
    local offset = 1
    while offset + 511 <= #data do
        local header = data:sub(offset, offset + 511)
        if header:match("^%z+$") then
            break
        end
        local name = trim_nulls(header:sub(1, 100))
        local size_text = trim_nulls(header:sub(125, 136)):gsub("%s", "")
        local size = tonumber(size_text, 8) or 0
        local typeflag = header:sub(157, 157)
        -- 2026-10-05 audit (A/I5 downgraded to hardening): a malformed
        -- 8-octet size field can be negative; only size <= -512 could move
        -- the offset backwards and loop forever. Stop parsing instead.
        if size < 0 then
            break
        end
        local body_start = offset + 512
        local body_end = body_start + size - 1
        if name ~= "" and (typeflag == "0" or typeflag == "" or typeflag == "\0") and size > 0 then
            table.insert(entries, {
                name = name,
                data = data:sub(body_start, body_end),
            })
        end
        offset = body_start + math.ceil(size / 512) * 512
    end
    return entries
end

local function basename(path)
    return tostring(path or ""):match("([^/]+)$") or tostring(path or "")
end

local function unique_asset_name(used, name, ext)
    local base = filename_safe(name)
    if not base:lower():match(ext:gsub("%.", "%%.") .. "$") then
        base = base .. ext
    end
    local candidate = base
    local index = 2
    while used[candidate] do
        local stem = base:gsub("%.[^%.]+$", "")
        candidate = stem .. "-" .. tostring(index) .. ext
        index = index + 1
    end
    used[candidate] = true
    return candidate
end

local function write_file(path, data)
    -- v4.5 fix: ensure the parent directory exists (e.g. the spool "assets/"
    -- folder is only created by spool_chapter; the asset metadata json sits
    -- one level up and failed to write on first download).
    local dir = path:match("^(.*/)")
    if dir and dir ~= "" then
        PluginUtil.mkdirs(dir)
    end
    local tmp_path = path .. ".tmp"
    local file, err = io.open(tmp_path, "wb")
    if not file then
        error(err)
    end
    local write_ok, write_err = file:write(data)
    -- H-3 fix: check close() return value so a failed flush (disk full / IO
    -- error) is caught before the tmp file is renamed over the real file.
    local close_ok, close_err = file:close()
    if not write_ok then
        os.remove(tmp_path)
        error(write_err or "write failed")
    end
    if not close_ok then
        os.remove(tmp_path)
        error(close_err or "close failed")
    end
    local rename_ok, rename_err = os.rename(tmp_path, path)
    if not rename_ok then
        os.remove(tmp_path)
        error(rename_err or "rename failed")
    end
end

-- R3' (2026-10-05 audit): the EPUB is assembled into a .tmp file and
-- atomically renamed over the target. The old code wrote the final path
-- directly: a power loss mid-write on FAT left a truncated EPUB, and
-- re-downloading the same book destroyed the previous valid copy before the
-- new one existed. Same tmp+rename discipline as write_file/BookStore.
-- B-4 (2026-10-20 audit, "发布前开包验数"): before an assembled archive is
-- renamed over the target, parse its zip End-Of-Central-Directory record in
-- pure Lua and require the recorded entry count. A truncated/empty tmp
-- archive (power loss, archiver failure) must never replace a good EPUB.
-- Pure string ops so the spec runtime (plain Lua 5.1, no ffi) can test it.
local function le16(a, b)
    return (a or 0) + (b or 0) * 256
end

-- Independent central-directory reader. Deliberately does not reuse the
-- writer's entry count: a truncated or mis-indexed archive must be caught
-- from the bytes on disk before rename.
local function read_zip_entry_names(path)
    local f, open_err = io.open(path, "rb")
    if not f then return nil, "cannot open epub: " .. tostring(open_err) end
    local size = f:seek("end")
    local window = math.min(size, 65557)
    f:seek("set", size - window)
    local tail = f:read(window)
    local eocd
    for i = #tail - 21, 1, -1 do
        if tail:sub(i, i + 3) == "PK\005\006" then
            eocd = i
            break
        end
    end
    if not eocd then
        f:close()
        return nil, "no zip EOCD record"
    end
    local total = le16(tail:byte(eocd + 10, eocd + 11))
    local cd_size = le16(tail:byte(eocd + 12, eocd + 13))
        + le16(tail:byte(eocd + 14, eocd + 15)) * 65536
    local cd_offset = le16(tail:byte(eocd + 16, eocd + 17))
        + le16(tail:byte(eocd + 18, eocd + 19)) * 65536
    f:seek("set", cd_offset)
    local cd = f:read(cd_size)
    f:close()
    if not cd or #cd < cd_size then
        return nil, "short central directory"
    end
    local names, offset = {}, 1
    for _i = 1, total do
        if cd:sub(offset, offset + 3) ~= "PK\001\002" then
            return nil, "bad central directory signature"
        end
        local name_len = le16(cd:byte(offset + 28, offset + 29))
        local extra_len = le16(cd:byte(offset + 30, offset + 31))
        local comment_len = le16(cd:byte(offset + 32, offset + 33))
        local raw_size = le16(cd:byte(offset + 24, offset + 25))
            + le16(cd:byte(offset + 26, offset + 27)) * 65536
        local name = cd:sub(offset + 46, offset + 45 + name_len)
        if #name ~= name_len then
            return nil, "truncated central directory name"
        end
        names[name] = raw_size
        offset = offset + 46 + name_len + extra_len + comment_len
        if offset > #cd + 1 then
            return nil, "central directory overrun"
        end
    end
    return names
end

-- Collect every local target referenced by the generated OPF (manifest
-- hrefs, spine idrefs and the toc id). External URLs are ignored.
local function opf_referenced_files(opf)
    local ids, refs = {}, {}
    for id, href in opf:gmatch('<item%s+id="([^"]+)"%s+href="([^"]+)"') do
        ids[id] = href
    end
    for idref in opf:gmatch('<itemref%s+idref="([^"]+)"') do
        if ids[idref] then refs[#refs + 1] = ids[idref] end
    end
    local toc = opf:match('<spine[^>]*%s+toc="([^"]+)"')
    if toc and ids[toc] then refs[#refs + 1] = ids[toc] end
    for _id, href in pairs(ids) do
        if not href:match("^%a[%w+.-]*://") then
            refs[#refs + 1] = href
        end
    end
    return refs
end

local EPUB_REQUIRED_ENTRIES = {
    "mimetype", "META-INF/container.xml", "OEBPS/content.opf",
    "OEBPS/nav.xhtml", "OEBPS/toc.ncx", "OEBPS/style.css",
}

local function validate_opf_references(opf, names)
    for _i, href in ipairs(opf_referenced_files(opf)) do
        local entry = "OEBPS/" .. href
        local value = names[entry]
        if value == nil or value == false then
            return nil, "OPF references missing entry: " .. entry
        end
        -- Callers use both a size map (central-directory parser and
        -- write_epub) and a presence set (save_book_epub_streamed uses
        -- `true`). Boolean `true` means "entry exists, size unknown"; only
        -- numeric sizes can be checked for zero-length payloads.
        if type(value) == "number" and value <= 0 then
            return nil, "OPF references empty entry: " .. entry
        end
    end
    return true
end

--- Verify an assembled EPUB before publishing: independent central-directory
--- parse, required entries, optional expected-name set and non-empty payloads.
function Content.verify_epub_package(path, min_entries, expected_names)
    min_entries = math.max(tonumber(min_entries) or 4, 4)
    local names, err = read_zip_entry_names(path)
    if not names then return nil, err end
    local count = 0
    for _name in pairs(names) do count = count + 1 end
    if count < min_entries then
        return nil, string.format(
            "epub entry count %d < expected minimum %d (truncated publish?)",
            count, min_entries)
    end
    for _i, required in ipairs(EPUB_REQUIRED_ENTRIES) do
        if not names[required] then
            return nil, "missing required epub entry: " .. required
        end
        if names[required] <= 0 then
            return nil, "empty required epub entry: " .. required
        end
    end
    if type(expected_names) == "table" then
        local list = expected_names[1] and expected_names or {}
        for _i, name in ipairs(list) do
            if not names[name] then
                return nil, "expected entry missing from archive: " .. name
            end
            if names[name] <= 0 then
                return nil, "expected entry is empty: " .. name
            end
        end
    end
    return true, count
end

Content._verify_epub_references = validate_opf_references

local function write_epub(path, entries)
    local tmp_path = path .. ".tmp"
    local Archiver = require("ffi/archiver")
    local archive = Archiver.Writer:new{}
    if not archive:open(tmp_path, "epub") then
        error("failed to open archive for writing: " .. tostring(archive.err))
    end

    local mtime = os.time()

    archive:setZipCompression("store")
    local mimetype_data = "application/epub+zip"
    for _, entry in ipairs(entries) do
        if entry.name == "mimetype" then
            mimetype_data = entry.data
            break
        end
    end
    archive:addFileFromMemory("mimetype", mimetype_data, mtime)

    archive:setZipCompression("deflate")
    for _, entry in ipairs(entries) do
        if entry.name ~= "mimetype" then
            archive:addFileFromMemory(entry.name, entry.data or "", mtime)
        end
    end

    local entry_names = {}
    local opf_data
    for _i, entry in ipairs(entries) do
        entry_names[#entry_names + 1] = entry.name
        if entry.name == "OEBPS/content.opf" then opf_data = entry.data end
    end
    if opf_data then
        local name_set = {}
        for _i, name in ipairs(entry_names) do name_set[name] = 1 end
        local ok_refs, ref_err = Content._verify_epub_references(opf_data, name_set)
        if not ok_refs then
            os.remove(tmp_path)
            error("epub OPF reference check failed: " .. tostring(ref_err))
        end
    end
    archive:close()
    -- B-4 + V2 BUG-03: independent central-directory verification of every
    -- expected entry, not just a writer-supplied EOCD count.
    local ok_verify, v_err = Content.verify_epub_package(tmp_path, #entries, entry_names)
    if not ok_verify then
        os.remove(tmp_path)
        error("epub verification failed before publish: " .. tostring(v_err))
    end
    -- R3': os.rename signals failure by returning nil (not raising).
    local ok_rename = os.rename(tmp_path, path)
    if not ok_rename then
        os.remove(tmp_path)
        error("failed to publish epub (rename): " .. tostring(path))
    end
end

local function xml_escape(value)
    value = tostring(value or "")
    value = value:gsub("&", "&amp;")
    value = value:gsub("<", "&lt;")
    value = value:gsub(">", "&gt;")
    value = value:gsub("\"", "&quot;")
    return value
end

-- WeRead EPUB chapters may decode to multiple concatenated XHTML documents.
-- The first <body> is often a title shell; main content lives in later bodies.
local function body_fragment(xhtml)
    xhtml = tostring(xhtml or "")
    local bodies = {}
    local remaining = xhtml
    while remaining ~= "" do
        local body_start = remaining:find("<body", 1, true)
        if not body_start then
            break
        end
        local body_open_end = remaining:find(">", body_start, true)
        if not body_open_end then
            break
        end
        local body_close = remaining:find("</body>", body_open_end, true)
        if not body_close then
            bodies[#bodies + 1] = remaining:sub(body_open_end + 1)
            break
        end
        bodies[#bodies + 1] = remaining:sub(body_open_end + 1, body_close - 1)
        remaining = remaining:sub(body_close + 7)
    end
    if #bodies > 0 then
        return table.concat(bodies, "\n")
    end
    xhtml = xhtml:gsub("<%?xml.-%?>", "")
    xhtml = xhtml:gsub("<!DOCTYPE.-%>", "")
    return xhtml
end

local function checked_body(response_text)
    if not response_text or #response_text <= 32 then
        return ""
    end
    local expected = response_text:sub(1, 32)
    local body = response_text:sub(33)
    local actual = Crypto.md5_hex(body):upper()
    if actual ~= expected then
        error("Shard MD5 mismatch")
    end
    return body
end

-- D-03 (2026-11-15 user audit): the old decoder pushed one 1-byte Lua string
-- per output byte into a table then table.concat — for a 1MB chapter that is
-- ~750k transient strings/slots plus the final concat, an avoidable RSS spike
-- on 256MB devices. Rewritten as: byte-index table + 4-byte batch reads, with
-- a LuaJIT FFI preallocated buffer as the primary path and a chunked-concat
-- fallback when ffi is unavailable. Output is byte-identical to the old one.
local b64_decode_table          -- char code -> 0..63
local b64_pad_table             -- char code -> true for '='
local function init_b64_decode_table()
    if b64_decode_table then return end
    b64_decode_table = {}
    b64_pad_table = {}
    for i = 0, 63 do
        local code = b64chars:byte(i + 1)
        b64_decode_table[code] = i
    end
    b64_pad_table[string.byte("=")] = true
end

local ok_ffi, ffi = pcall(require, "ffi")

local function b64_decode_ffi(data, len, out_len)
    local buf = ffi.new("uint8_t[?]", out_len)
    local out = 0
    local i = 1
    local t = b64_decode_table
    while i <= len - 3 do
        local a, b, c, d = data:byte(i, i + 3)
        local av, bv = t[a], t[b]
        if av and bv then
            buf[out] = av * 4 + math.floor(bv / 16)
            out = out + 1
            local cv = c and t[c]
            if cv and not b64_pad_table[c] then
                buf[out] = (bv % 16) * 16 + math.floor(cv / 4)
                out = out + 1
                local dv = d and t[d]
                if dv and not b64_pad_table[d] then
                    buf[out] = (cv % 4) * 64 + dv
                    out = out + 1
                end
            end
        end
        i = i + 4
    end
    return ffi.string(buf, out)
end

local function b64_decode_chunked(data, len)
    local result = {}
    local chunk = {}
    local chunk_len = 0
    local out_total = 0
    local i = 1
    local t = b64_decode_table
    while i <= len - 3 do
        local a, b, c, d = data:byte(i, i + 3)
        local av, bv = t[a], t[b]
        if av and bv then
            chunk[chunk_len + 1] = string.char(av * 4 + math.floor(bv / 16))
            chunk_len = chunk_len + 1
            local cv = c and t[c]
            if cv and not b64_pad_table[c] then
                chunk[chunk_len + 1] = string.char((bv % 16) * 16 + math.floor(cv / 4))
                chunk_len = chunk_len + 1
                local dv = d and t[d]
                if dv and not b64_pad_table[d] then
                    chunk[chunk_len + 1] = string.char((cv % 4) * 64 + dv)
                    chunk_len = chunk_len + 1
                end
            end
        end
        i = i + 4
        if chunk_len >= 65536 then
            result[#result + 1] = table.concat(chunk)
            chunk = {}
            chunk_len = 0
            out_total = out_total + 1
        end
    end
    if chunk_len > 0 then
        result[#result + 1] = table.concat(chunk)
    end
    return table.concat(result)
end

local function base64_decode(data)
    data = data:gsub("-", "+"):gsub("_", "/")
    local pad = #data % 4
    if pad > 0 then
        data = data .. string.rep("=", 4 - pad)
    end
    data = data:gsub("[^" .. b64chars .. "=]", "")
    init_b64_decode_table()
    local len = #data
    local out_len = math.floor(len / 4) * 3
    if ok_ffi and ffi then
        return b64_decode_ffi(data, len, out_len)
    end
    return b64_decode_chunked(data, len)
end

local function swap_positions(encoded)
    local length = #encoded
    if length < 4 then
        return {}
    end
    if length < 11 then
        return {0, 2}
    end

    local n = math.min(4, math.floor((length + 9) / 10))
    local tmp = {}
    for i = length, length - n + 1, -1 do
        local byte = encoded:byte(i)
        local bin = {}
        repeat
            table.insert(bin, 1, tostring(byte % 2))
            byte = math.floor(byte / 2)
        until byte == 0
        local value = tonumber(table.concat(bin), 4) or 0
        table.insert(tmp, tostring(value))
    end
    tmp = table.concat(tmp)

    local result = {}
    local m = length - n - 2
    local step = #tostring(m)
    local i = 1
    while #result < 10 and i + step - 1 < #tmp do
        table.insert(result, (tonumber(tmp:sub(i, i + step - 1)) or 0) % m)
        local end2 = math.min(i + step, #tmp)
        if i + 1 <= #tmp then
            table.insert(result, (tonumber(tmp:sub(i + 1, end2)) or 0) % m)
        end
        i = i + step
    end
    return result
end

local function reverse_swaps(encoded, positions)
    -- OPT-01: LuaJIT uses one fixed FFI buffer (no per-byte Lua strings);
    -- strict Lua 5.1 falls back to a byte-number table rebuilt in chunks.
    local byte_count = #encoded
    if ok_ffi and ffi and type(ffi.new) == "function" then
        local ok_buf, buf = pcall(ffi.new, "unsigned char[?]", byte_count)
        if ok_buf and buf then
            for i = 1, byte_count do buf[i - 1] = encoded:byte(i) end
            for i = #positions, 1, -2 do
                for k = 1, 0, -1 do
                    local left = positions[i] + k
                    local right = positions[i - 1] + k
                    buf[left], buf[right] = buf[right], buf[left]
                end
            end
            return ffi.string(buf, byte_count)
        end
    end
    local bytes = {}
    for i = 1, byte_count do
        bytes[i] = encoded:byte(i)
    end
    for i = #positions, 1, -2 do
        for k = 1, 0, -1 do
            local left = positions[i] + k + 1
            local right = positions[i - 1] + k + 1
            bytes[left], bytes[right] = bytes[right], bytes[left]
        end
    end
    -- Lua 5.1's unpack stack limit is lower than LuaJIT's; 4096 stays safe
    -- in the strict CI sentinel while still amortising allocations.
    local CHUNK = 4096
    local parts, part_count = {}, 0
    local n = #bytes
    for start = 1, n, CHUNK do
        local finish = math.min(start + CHUNK - 1, n)
        part_count = part_count + 1
        parts[part_count] = string.char(unpack(bytes, start, finish))
    end
    return table.concat(parts)
end

local function decode_encoded_body(body)
    if #body == 0 then
        return ""
    end
    local encoded = body:sub(2)
    local restored = reverse_swaps(encoded, swap_positions(encoded))
    return base64_decode(restored)
end

function Content.decode_content_shards(e0, e1, e3)
    local body = checked_body(e0) .. checked_body(e1) .. checked_body(e3)
    return decode_encoded_body(body)
end

function Content.decode_content_shard(e0)
    return decode_encoded_body(checked_body(e0))
end

function Content.extract_reader_state(html, json_decode)
    return ReaderState.extract(html, json_decode)
end

function Content.normalize_chapters(payload, book_id)
    local records = payload
    if type(payload) == "table" and payload.data then
        records = payload.data
    end
    if type(records) ~= "table" then
        return {}
    end
    if records.bookId or records.updated then
        records = { records }
    end
    for record_index, record in ipairs(records) do
        if tostring(record.bookId or "") == tostring(book_id) then
            return record.updated or record.chapterInfos or record.chapters or {}
        end
    end
    return {}
end

function Content.first_readable_chapter(chapters)
    for chapter_index, chapter in ipairs(chapters or {}) do
        if tonumber(chapter.wordCount or 0) > 0 and tostring(chapter.title or "") ~= "封面" then
            return chapter
        end
    end
end

function Content.readable_chapters(chapters)
    local out = {}
    for chapter_index, chapter in ipairs(chapters or {}) do
        if tonumber(chapter.wordCount or 0) > 0 and tostring(chapter.title or "") ~= "封面" then
            table.insert(out, chapter)
        end
    end
    return out
end

local function chapter_level(chapter)
    local level = tonumber(chapter and chapter.level or 1) or 1
    if level < 1 then
        level = 1
    elseif level > 6 then
        level = 6
    end
    return level
end

local function build_chapter_tree(chapters, filename_for)
    local root = { children = {} }
    local stack = { root }
    for chapter_index, chapter in ipairs(chapters or {}) do
        local level = chapter_level(chapter)
        if level > #stack then
            level = #stack
        end
        while #stack > level do
            table.remove(stack)
        end
        local parent = stack[#stack] or root
        local node = {
            title = chapter.title or ("Chapter " .. tostring(chapter.chapterUid or chapter_index)),
            href = filename_for(chapter_index, chapter),
            children = {},
        }
        table.insert(parent.children, node)
        stack[level + 1] = node
    end
    return root.children
end

local function build_nav_items(chapters, filename_for)
    local tree = build_chapter_tree(chapters, filename_for)
    local function render(nodes)
        local out = {}
        for node_index, node in ipairs(nodes or {}) do
            table.insert(out, [[<li><a href="]] .. xml_escape(node.href) .. [[">]] .. xml_escape(node.title) .. [[</a>]])
            if node.children and #node.children > 0 then
                table.insert(out, "<ol>")
                table.insert(out, render(node.children))
                table.insert(out, "</ol>")
            end
            table.insert(out, "</li>")
        end
        return table.concat(out, "\n")
    end

    return render(tree)
end

local function build_ncx_points(chapters, filename_for)
    local tree = build_chapter_tree(chapters, filename_for)
    local play_order = 0
    local function render(nodes)
        local out = {}
        for node_index, node in ipairs(nodes or {}) do
            play_order = play_order + 1
            local current_order = play_order
            table.insert(out, [[<navPoint id="navPoint-]] .. tostring(current_order) .. [[" playOrder="]] .. tostring(current_order) .. [[">]])
            table.insert(out, [[<navLabel><text>]] .. xml_escape(node.title) .. [[</text></navLabel>]])
            table.insert(out, [[<content src="]] .. xml_escape(node.href) .. [["/>]])
            if node.children and #node.children > 0 then
                table.insert(out, render(node.children))
            end
            table.insert(out, "</navPoint>")
        end
        return table.concat(out, "\n")
    end
    return render(tree), play_order
end

function Content.save_chapter_epub(settings, book, chapter, xhtml, assets, css)
    local book_id = book.book_id or book.bookId
    local dir = Content.book_resolved_dir(settings, book_id, book)
    PluginUtil.mkdirs(dir)
    book.cache_dir = dir
    local book_title = book.title or "WeRead"
    local path = dir .. "/" .. filename_safe(book_title .. " - " .. (chapter.title or tostring(chapter.chapterUid or "chapter"))) .. ".epub"
    local title = chapter.title or book.title or "WeRead"
    local author = book.author or "WeRead"
    local manifest_assets = {}
    local asset_entries = {}
    for asset_index, asset in ipairs(assets or {}) do
        table.insert(manifest_assets, [[<item id="asset_]] .. tostring(asset_index) .. [[" href="]] .. xml_escape(asset.href) .. [[" media-type="]] .. xml_escape(asset.media_type) .. [["/>]])
        -- v4.0: assets may be spooled to disk ({href, media_type, file}) so
        -- peak memory stays at one chapter's assets instead of the whole book.
        local asset_data = asset.data
        if asset_data == nil and asset.file then
            asset_data = Content.read_required_file(asset.file, "chapter asset")
        end
        if asset_data == nil or #asset_data == 0 then
            error("chapter asset has no data: " .. tostring(asset.href), 0)
        end
        table.insert(asset_entries, { name = "OEBPS/" .. asset.href, data = asset_data })
    end
    if type(xhtml) ~= "string" or #xhtml == 0 then
        error("missing required EPUB input (chapter body): "
            .. tostring(chapter.chapterUid or title), 0)
    end
    local chapter_xhtml = [[<?xml version="1.0" encoding="utf-8"?>
<!DOCTYPE html>
<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops" lang="zh-CN">
<head>
<title>]] .. xml_escape(title) .. [[</title>
<link rel="stylesheet" type="text/css" href="../style.css"/>
</head>
<body>
]] .. body_fragment(xhtml) .. [[
</body>
</html>]]
    local opf = [[<?xml version="1.0" encoding="utf-8"?>
<package xmlns="http://www.idpf.org/2007/opf" unique-identifier="bookid" version="3.0" prefix="dcterms: http://purl.org/dc/terms/">
<metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
<dc:identifier id="bookid">weread-]] .. xml_escape(book_id) .. [[-]] .. xml_escape(chapter.chapterUid or "chapter") .. [[</dc:identifier>
<dc:title>]] .. xml_escape(book_title) .. [[</dc:title>
<dc:creator>]] .. xml_escape(author) .. [[</dc:creator>
<dc:publisher>WeRead</dc:publisher>
<dc:source>]] .. xml_escape(WeRead.reader_url(book_id, chapter.chapterUid)) .. [[</dc:source>
<dc:language>zh-CN</dc:language>
<meta property="dcterms:modified">]] .. utc_modified() .. [[</meta>
</metadata>
<manifest>
<item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
<item id="toc" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
<item id="style" href="style.css" media-type="text/css"/>
<item id="chapter" href="text/chapter.xhtml" media-type="application/xhtml+xml"/>
]] .. table.concat(manifest_assets, "\n") .. [[
</manifest>
<spine toc="toc">
<itemref idref="chapter"/>
</spine>
</package>]]
    local nav = [[<?xml version="1.0" encoding="utf-8"?>
<html xmlns="http://www.w3.org/1999/xhtml">
<head><title>Navigation</title></head>
<body>
<nav epub:type="toc" xmlns:epub="http://www.idpf.org/2007/ops">
<ol><li><a href="text/chapter.xhtml">]] .. xml_escape(title) .. [[</a></li></ol>
</nav>
</body>
</html>]]
    css = css or [[body { line-height: 1.7; margin: 5%; } img { max-width: 100%; }]]
    local ncx = [[<?xml version="1.0" encoding="utf-8"?>
<ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1">
<head>
<meta name="dtb:uid" content="weread-]] .. xml_escape(book_id) .. [[-]] .. xml_escape(chapter.chapterUid or "chapter") .. [["/>
<meta name="dtb:depth" content="1"/>
<meta name="dtb:totalPageCount" content="0"/>
<meta name="dtb:maxPageNumber" content="0"/>
</head>
<docTitle><text>]] .. xml_escape(title) .. [[</text></docTitle>
<navMap>
<navPoint id="chapter-1" playOrder="1"><navLabel><text>]] .. xml_escape(title) .. [[</text></navLabel><content src="text/chapter.xhtml"/></navPoint>
</navMap>
</ncx>]]
    local entries = {
        { name = "mimetype", data = "application/epub+zip" },
        { name = "META-INF/container.xml", data = [[<?xml version="1.0" encoding="utf-8"?><container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>]] },
        { name = "OEBPS/content.opf", data = opf },
        { name = "OEBPS/nav.xhtml", data = nav },
        { name = "OEBPS/toc.ncx", data = ncx },
        { name = "OEBPS/style.css", data = css },
        { name = "OEBPS/text/chapter.xhtml", data = chapter_xhtml },
    }
    for asset_index, asset in ipairs(asset_entries) do
        table.insert(entries, asset)
    end
    write_epub(path, entries)
    return path
end

-- 沿革：v4.0 起删除 Content.save_book_epub（全内存整本聚合，无任何调用方）。
-- 其"整本书正文+资产全部驻留内存拼表"的模式与 v4.0 的 K4 256MB 内存目标
-- 相悖；下载器统一走 save_book_epub_streamed（整本，磁盘流式）与
-- save_chapter_epub（单章/分章）。write_epub 仍被 save_chapter_epub 使用。

-- ============ v4.0: disk-backed download spooling ============
-- Chapters are written to <cache_dir>/.dl/ as they finish instead of being
-- held in RAM (方案4: memory optimization for 100+ chapter books on K4's
-- 256MB), and a progress.json tracks completion so interrupted downloads can
-- be resumed (方案5: breakpoint resume).

function Content.read_file(path)
    if type(path) ~= "string" or path == "" then
        return nil
    end
    local file = io.open(path, "rb")
    if not file then
        return nil
    end
    local data = file:read("*a")
    file:close()
    return data
end

-- BUG-03 (2026-12-13): reading failure is NOT legitimate empty content.
-- Callers that publish an EPUB must fail loudly rather than substituting ""
-- and shipping an archive that merely has the expected number of entries.
function Content.file_exists(path)
    if type(path) ~= "string" or path == "" then
        return false
    end
    local file = io.open(path, "rb")
    if not file then
        return false
    end
    file:close()
    return true
end

function Content.read_required_file(path, label)
    local data = Content.read_file(path)
    if data == nil then
        error("missing required EPUB input (" .. tostring(label or "file") .. "): "
            .. tostring(path), 0)
    end
    if #data == 0 then
        error("empty required EPUB input (" .. tostring(label or "file") .. "): "
            .. tostring(path), 0)
    end
    return data
end

-- BUG-02 (2026-12-13): asset.file may be an absolute spool path written by
-- the download layer. Normalize it back to the canonical spool-relative
-- form once, instead of running basename_safe() over the whole path (which
-- turned every slash into an underscore and produced a dangling reference).
function Content.spool_asset_relative_path(spool, file)
    local rel = tostring(file or "")
    if rel == "" then
        return nil, "empty asset path"
    end
    if rel:sub(1, 1) == "/" then
        local prefix = spool:gsub("/+$", "") .. "/"
        if rel:sub(1, #prefix) ~= prefix then
            return nil, "asset path outside spool"
        end
        rel = rel:sub(#prefix + 1)
    end
    -- Reject ".." only as a path segment: a benign filename such as
    -- "1..jpg" (produced by older spool releases) is not a traversal.
    if rel:sub(1, 1) == "/" or rel == ".." or rel:find("^%.[%/]")
        or rel:find("/%.%./") or rel:find("/%.%.$") then
        return nil, "unsafe asset path"
    end
    if rel:sub(1, 7) ~= "assets/" then
        return nil, "asset path not in spool assets directory"
    end
    return rel
end

-- Public atomic writer (the internal write_file does tmp+rename+close check).
function Content.write_file(path, data)
    write_file(path, data)
end

function Content.spool_dir(settings, book)
    local book_id = book.book_id or book.bookId
    return Content.book_resolved_dir(settings, book_id, book) .. "/.dl"
end

function Content.spool_body_path(settings, book, uid)
    return Content.spool_dir(settings, book) .. "/chapters/" .. basename_safe(uid) .. ".xhtml"
end

function Content.spool_assets_meta_path(settings, book, uid)
    return Content.spool_dir(settings, book) .. "/assets/" .. basename_safe(uid) .. ".json"
end

-- B2 (upstream v1.6.0 borrow): per-chapter length marker + a separate
-- rendered/ directory. length is the cheap half-write detector (sha256 is
-- deliberately deferred until a device benchmark proves the pure-Lua cost);
-- rendered/ keeps footnote-transformed copies so the pristine spool body is
-- never overwritten in place (re-render after a footnotes_mode switch needs
-- the original).
Content.base64_decode = base64_decode

function Content.spool_body_meta_path(settings, book, uid)
    return Content.spool_dir(settings, book) .. "/chapters/" .. basename_safe(uid) .. ".meta"
end

function Content.spool_rendered_path(settings, book, uid)
    return Content.spool_dir(settings, book) .. "/rendered/" .. basename_safe(uid) .. ".xhtml"
end

-- True when the spooled body may be reused on resume. With a .meta marker
-- the byte length must match; legacy spools without a marker stay lenient.
function Content.spool_body_complete(settings, book, uid, body)
    local meta = Content.read_file(Content.spool_body_meta_path(settings, book, uid))
    if not meta then return true end
    local length = tonumber(meta:match("^length=(%d+)"))
    if not length then return true end
    if length ~= #body then return false end
    -- D-05 (2026-11-15 user audit): length alone cannot detect content
    -- corruption — a matching length with changed bytes resumed into a
    -- silently broken chapter. Newer spools carry md5; legacy spools
    -- (length-only) stay lenient.
    local expected_md5 = meta:match("md5=([0-9A-Fa-f]+)")
    if not expected_md5 then return true end
    return Crypto.md5_hex(body):upper() == expected_md5:upper()
end

-- Progress file is per download mode so a paused whole-book download and a
-- paused separate-chapter download never clobber each other.
function Content.spool_progress_path(settings, book, mode)
    local name = mode == "separate" and "progress-separate.json" or "progress.json"
    return Content.spool_dir(settings, book) .. "/" .. name
end

-- Write one finalized chapter (XHTML + asset binaries) into the spool.
-- Returns body_path, assets_meta (list of {href, media_type, file}).
function Content.spool_chapter(settings, book, uid, xhtml, assets)
    local spool = Content.spool_dir(settings, book)
    PluginUtil.mkdirs(spool .. "/chapters")
    local safe_uid = basename_safe(uid)
    local body_path = spool .. "/chapters/" .. safe_uid .. ".xhtml"
    Content.write_file(body_path, xhtml)
    -- D-05: carry md5 alongside length so resume can reject corrupted bodies.
    Content.write_file(Content.spool_body_meta_path(settings, book, uid),
        "length=" .. tostring(#xhtml) .. "\nmd5=" .. Crypto.md5_hex(xhtml):upper())
    local assets_meta = {}
    if assets and #assets > 0 then
        local assets_dir = spool .. "/assets/" .. safe_uid
        PluginUtil.mkdirs(assets_dir)
        for asset_index, asset in ipairs(assets) do
            local asset_file = tostring(asset_index)
            if asset.data then
                -- legacy in-memory asset: write to spool
                Content.write_file(assets_dir .. "/" .. asset_file, asset.data)
                table.insert(assets_meta, {
                    href = asset.href,
                    media_type = asset.media_type,
                    file = "assets/" .. safe_uid .. "/" .. asset_file,
                })
            elseif asset.file then
                -- D-02: already written by download layer. BUG-02: keep the
                -- canonical spool-relative path (absolute paths are stripped
                -- of the spool prefix) and reject anything outside assets/.
                local rel, rel_err = Content.spool_asset_relative_path(spool, asset.file)
                if not rel then
                    error("invalid spool asset path: " .. tostring(rel_err), 0)
                end
                local full = spool .. "/" .. rel
                if Content.read_file(full) == nil then
                    error("spool asset does not exist: " .. full, 0)
                end
                table.insert(assets_meta, {
                    href = asset.href,
                    media_type = asset.media_type,
                    file = rel,
                })
            end
        end
    end
    return body_path, assets_meta
end

-- Recursively delete the spool directory (no shell commands).
function Content.clear_spool(settings, book)
    local spool = Content.spool_dir(settings, book)
    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    if not ok_lfs or not lfs then
        return
    end
    local function rmdir(path)
        local ok, iter, dir_obj = pcall(lfs.dir, path)
        if not ok then return end
        for entry in iter, dir_obj do
            if entry ~= "." and entry ~= ".." then
                local child = path .. "/" .. entry
                local attr = lfs.attributes(child)
                if attr and attr.mode == "directory" then
                    rmdir(child)
                else
                    os.remove(child)
                end
            end
        end
        lfs.rmdir(path)
    end
    if lfs.attributes(spool, "mode") == "directory" then
        rmdir(spool)
    end
end

-- Remove one chapter's spool files (body + assets + asset metadata) but keep
-- progress.json, so a single-chapter job never wipes a paused whole-book
-- download's resume state.
function Content.remove_spool_chapter(settings, book, uid)
    local spool = Content.spool_dir(settings, book)
    local safe_uid = basename_safe(uid)
    os.remove(spool .. "/chapters/" .. safe_uid .. ".xhtml")
    os.remove(Content.spool_body_meta_path(settings, book, uid))
    os.remove(Content.spool_rendered_path(settings, book, uid))
    os.remove(Content.spool_assets_meta_path(settings, book, uid))
    local assets_dir = spool .. "/assets/" .. safe_uid
    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    if ok_lfs and lfs and lfs.attributes(assets_dir, "mode") == "directory" then
        local ok, iter, dir_obj = pcall(lfs.dir, assets_dir)
        if ok then
            for entry in iter, dir_obj do
                if entry ~= "." and entry ~= ".." then
                    os.remove(assets_dir .. "/" .. entry)
                end
            end
            lfs.rmdir(assets_dir)
        end
    end
end

-- Streamed whole-book EPUB assembly: reads each chapter body and each asset
-- from disk on demand, so peak memory stays at one chapter + one asset
-- instead of the whole book (v4.0 memory fix for K4's 256MB).
function Content.save_book_epub_streamed(settings, book, chapters, body_paths, assets_by_uid, suffix, css, cover_data)
    local book_id = book.book_id or book.bookId
    local dir = Content.book_resolved_dir(settings, book_id, book)
    PluginUtil.mkdirs(dir)
    book.cache_dir = dir
    local book_title = book.title or "WeRead"
    local path = dir .. "/" .. filename_safe(book_title .. " - " .. (suffix or "book")) .. ".epub"
    local author = book.author or "WeRead"
    local manifest_items = {
        [[<item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>]],
        [[<item id="toc" href="toc.ncx" media-type="application/x-dtbncx+xml"/>]],
        [[<item id="style" href="style.css" media-type="text/css"/>]],
    }
    local spine_items = {}
    local cover_meta = ""
    local cover_img_href
    local cover_xhtml
    if cover_data and #cover_data > 0 then
        local ext, mime = media_type_for(cover_data)
        cover_img_href = "images/cover" .. ext
        table.insert(manifest_items, [[<item id="cover-image" href="]] .. xml_escape(cover_img_href) .. [[" media-type="]] .. xml_escape(mime) .. [[" properties="cover-image"/>]])
        table.insert(manifest_items, [[<item id="cover" href="text/cover.xhtml" media-type="application/xhtml+xml"/>]])
        table.insert(spine_items, [[<itemref idref="cover"/>]])
        cover_xhtml = [[<?xml version="1.0" encoding="utf-8"?>
<!DOCTYPE html>
<html xmlns="http://www.w3.org/1999/xhtml" lang="zh-CN">
<head><title>Cover</title>
<style>html,body{margin:0;padding:0;width:100%;height:100%;overflow:hidden;}img{display:block;width:100%;height:100%;object-fit:contain;}</style>
</head>
<body><img src="../]] .. xml_escape(cover_img_href) .. [[" alt="Cover"/></body>
</html>]]
        cover_meta = '\n<meta name="cover" content="cover-image"/>'
    end
    -- Collect asset metadata across chapters (no data loaded yet). The
    -- remote-image cache deliberately reuses one href/file for a URL seen in
    -- many chapters; deduplicate by href before building the OPF manifest
    -- and ZIP, otherwise duplicate addFileFromMemory names collapse in the
    -- archive and make n_added disagree with the real entry count.
    local asset_list = {}
    local seen_asset_hrefs = {}
    for chapter_index, chapter in ipairs(chapters or {}) do
        local uid = tostring(chapter.chapterUid or chapter_index)
        for _i, asset in ipairs((assets_by_uid and assets_by_uid[uid]) or {}) do
            local href = asset and asset.href
            if type(href) == "string" and href ~= "" and not seen_asset_hrefs[href] then
                seen_asset_hrefs[href] = true
                table.insert(asset_list, asset)
            end
        end
    end
    for asset_index, asset in ipairs(asset_list) do
        table.insert(manifest_items, [[<item id="asset_]] .. tostring(asset_index) .. [[" href="]] .. xml_escape(asset.href) .. [[" media-type="]] .. xml_escape(asset.media_type) .. [["/>]])
    end
    local chapter_filenames = {}
    for chapter_index, chapter in ipairs(chapters or {}) do
        local uid = tostring(chapter.chapterUid or chapter_index)
        local filename = string.format("text/chapter-%03d.xhtml", chapter_index)
        chapter_filenames[chapter_index] = filename
        local id = item_id("chapter_", uid)
        table.insert(manifest_items, [[<item id="]] .. id .. [[" href="]] .. filename .. [[" media-type="application/xhtml+xml"/>]])
        table.insert(spine_items, [[<itemref idref="]] .. id .. [["/>]])
    end
    local opf = [[<?xml version="1.0" encoding="utf-8"?>
<package xmlns="http://www.idpf.org/2007/opf" unique-identifier="bookid" version="3.0" prefix="dcterms: http://purl.org/dc/terms/">
<metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
<dc:identifier id="bookid">weread-]] .. xml_escape(book_id) .. [[-]] .. xml_escape(suffix or "book") .. [[</dc:identifier>
<dc:title>]] .. xml_escape(book_title) .. [[</dc:title>
<dc:creator>]] .. xml_escape(author) .. [[</dc:creator>
<dc:publisher>WeRead</dc:publisher>
<dc:source>]] .. xml_escape(WeRead.reader_url(book_id)) .. [[</dc:source>
<dc:language>zh-CN</dc:language>
<meta property="dcterms:modified">]] .. utc_modified() .. [[</meta>]] .. cover_meta .. [[
</metadata>
<manifest>
]] .. table.concat(manifest_items, "\n") .. [[
</manifest>
<spine toc="toc">
]] .. table.concat(spine_items, "\n") .. [[
</spine>
</package>]]
    local ncx_points = build_ncx_points(chapters, function(chapter_index)
        return chapter_filenames[chapter_index]
    end)
    local ncx = [[<?xml version="1.0" encoding="utf-8"?>
<ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1">
<head>
<meta name="dtb:uid" content="weread-]] .. xml_escape(book_id) .. [[-]] .. xml_escape(suffix or "book") .. [["/>
<meta name="dtb:depth" content="6"/>
<meta name="dtb:totalPageCount" content="0"/>
<meta name="dtb:maxPageNumber" content="0"/>
</head>
<docTitle><text>]] .. xml_escape(book_title) .. [[</text></docTitle>
<navMap>
]] .. ncx_points .. [[
</navMap>
</ncx>]]
    local nav = [[<?xml version="1.0" encoding="utf-8"?>
<html xmlns="http://www.w3.org/1999/xhtml">
<head><title>Navigation</title></head>
<body>
<nav epub:type="toc" xmlns:epub="http://www.idpf.org/2007/ops">
<ol>
]] .. build_nav_items(chapters, function(chapter_index)
        return chapter_filenames[chapter_index]
    end) .. [[
</ol>
</nav>
</body>
</html>]]
    css = css or [[body { line-height: 1.7; margin: 5%; } img { max-width: 100%; }]]

    -- R3' (2026-10-05 audit): streamed assembly also lands in a .tmp and is
    -- renamed over the target only after a clean close (see write_epub).
    local tmp_path = path .. ".tmp"
    local Archiver = require("ffi/archiver")
    local archive = Archiver.Writer:new{}
    if not archive:open(tmp_path, "epub") then
        error("failed to open archive for writing: " .. tostring(archive.err))
    end
    local mtime = os.time()
    local entry_names = {}
    local function add_entry(name, data, mt)
        entry_names[#entry_names + 1] = name
        archive:addFileFromMemory(name, data, mt or mtime)
    end
    archive:setZipCompression("store")
    add_entry("mimetype", "application/epub+zip", mtime)
    archive:setZipCompression("deflate")
    add_entry("META-INF/container.xml", [[<?xml version="1.0" encoding="utf-8"?><container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>]], mtime)
    if cover_data and #cover_data > 0 then
        add_entry("OEBPS/" .. cover_img_href, cover_data, mtime)
        add_entry("OEBPS/text/cover.xhtml", cover_xhtml, mtime)
    end
    local spool = Content.spool_dir(settings, book)
    for chapter_index, chapter in ipairs(chapters or {}) do
        local uid = tostring(chapter.chapterUid or chapter_index)
        -- B2: prefer the footnote-rendered copy; the pristine spool body is
        -- the fallback (and what a resumed re-render reads from).
        local body = Content.read_file(Content.spool_rendered_path(settings, book, uid))
            or Content.read_file(body_paths and body_paths[uid])
            or Content.read_file(Content.spool_body_path(settings, book, uid))
        if not body or #body == 0 then
            error("missing or empty chapter body for uid=" .. tostring(uid), 0)
        end
        local title = chapter.title or ("Chapter " .. uid)
        local chapter_xhtml = [[<?xml version="1.0" encoding="utf-8"?>
<!DOCTYPE html>
<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops" lang="zh-CN">
<head>
<title>]] .. xml_escape(title) .. [[</title>
<link rel="stylesheet" type="text/css" href="../style.css"/>
</head>
<body>
]] .. body_fragment(body) .. [[
</body>
</html>]]
        add_entry("OEBPS/" .. chapter_filenames[chapter_index], chapter_xhtml, mtime)
    end
    for _asset_index, asset in ipairs(asset_list) do
        local data = Content.read_required_file(spool .. "/" .. asset.file, "book asset")
        add_entry("OEBPS/" .. asset.href, data, mtime)
    end
    add_entry("OEBPS/content.opf", opf, mtime)
    add_entry("OEBPS/nav.xhtml", nav, mtime)
    add_entry("OEBPS/toc.ncx", ncx, mtime)
    add_entry("OEBPS/style.css", css, mtime)
    local name_set = {}
    for _i, name in ipairs(entry_names) do name_set[name] = true end
    local ok_refs, ref_err = Content._verify_epub_references(opf, name_set)
    if not ok_refs then
        os.remove(tmp_path)
        error("epub OPF reference check failed: " .. tostring(ref_err))
    end
    archive:close()
    -- B-4 (2026-10-20 audit): verify the tmp archive before publishing.
    -- Count exactly what this assembly added: mimetype + container.xml
    -- (+ cover.xhtml/cover image when present) + one file per chapter +
    -- one per asset + opf/nav/ncx/css.
    local n_added = 2
    if cover_data and #cover_data > 0 then
        n_added = n_added + 2
    end
    n_added = n_added + #(chapters or {}) + #asset_list + 4
    local ok_verify, v_err = Content.verify_epub_package(tmp_path, n_added, entry_names)
    if not ok_verify then
        os.remove(tmp_path)
        error("epub verification failed before publish: " .. tostring(v_err))
    end
    local ok_rename = os.rename(tmp_path, path)
    if not ok_rename then
        os.remove(tmp_path)
        error("failed to publish epub (rename): " .. tostring(path))
    end
    return path
end

function Content.rewrite_image_sources(xhtml, src_map)
    if not src_map or not next(src_map) then
        return xhtml
    end
    local function replace_src(quote, src)
        local clean = tostring(src or ""):gsub("&amp;", "&")
        local key = basename(clean:match("^[^%?#]+") or clean)
        local href = src_map[key]
        if href then
            return "src=" .. quote .. href .. quote
        end
        return "src=" .. quote .. src .. quote
    end
    xhtml = xhtml:gsub("src=(['\"])(.-)%1", replace_src)
    return xhtml
end

-- P1 (2026-09-29 audit): chapter inline images are fetched only from
-- WeRead-operated hosts. The book-chapter tar-asset channel above is
-- already host-safe (chapter.tar points at weread), but a plain <img src>
-- inside the chapter XHTML used to be fetched from ANY host — a poisoned
-- book source could turn e-readers into arbitrary fetchers. Untrusted URLs
-- keep their original src (same outcome as a failed download) and log the
-- host so a legitimately new CDN domain surfaces in crash.log immediately.
-- Scheme note: http is accepted like the MP allowlist below — cookie safety
-- is enforced independently (client.lua attaches cookies over HTTPS only).
-- D-02 (2026-11-15 user audit): per-chapter cumulative asset limits.
-- Without these, images accumulate in the assets array unbounded —
-- a chapter with many illustrations can OOM a 256MB device.
local MAX_CHAPTER_ASSET_BYTES = 64 * 1024 * 1024  -- 64 MiB per chapter
local MAX_CHAPTER_ASSET_COUNT = 200

local TRUSTED_IMAGE_HOST_SUFFIXES = {
    "weread.qq.com",     -- includes the res/cdn/p* subdomains
    "mmbiz.qpic.cn",
    "mmbiz.qlogo.cn",
}

-- 2026-12-23: res.weread.qq.com inline images 302-redirect to signed URLs on
-- WeRead's image CDN, `wrco-<digits>.<region>.gfp.tencent-cloud.com`. The
-- per-hop url_validator in Client:get_binary rejects that hop unless this CDN
-- shape is allowed; otherwise every whole-book image download fails silently
-- and the EPUB keeps remote https:// res.weread.qq.com src attributes.
-- Match ONLY the `wrco-<digits>.*.gfp.tencent-cloud.com` shape — never a
-- generic tencent-cloud.com suffix or a lookalike host.
local WEREAD_CDN_HOST = "^wrco%-" .. "%d+" .. "%.[%w%-]+%.gfp%.tencent%-cloud%.com$"

local function is_trusted_image_url(src)
    local url = tostring(src or "")
    if url:match("^//") then
        url = "https:" .. url
    end
    local host = url:match("^https?://([^/]+)")
    if not host then
        return false
    end
    host = host:lower():gsub(":%d+$", "")
    if host:match(WEREAD_CDN_HOST) then
        return true
    end
    for _i, suffix in ipairs(TRUSTED_IMAGE_HOST_SUFFIXES) do
        if host == suffix or host:sub(-(#suffix + 1)) == "." .. suffix then
            return true
        end
    end
    return false
end
Content.is_trusted_image_url = is_trusted_image_url

function Content.download_remote_images(client, settings, book, xhtml, used_names, progress, opts, chapter_uid)
    local assets = {}
    local total_bytes = 0
    -- D-02: per-item disk write setup. Keep inline spool assets under a
    -- per-chapter "inline/" subdir so neither TAR assets nor other chapters'
    -- inline images can overwrite the same numbered file.
    local spool_assets_dir
    if settings and book then
        local safe_uid = basename_safe(chapter_uid or book.current_chapter_uid or "inline")
        spool_assets_dir = Content.spool_dir(settings, book) .. "/assets/" .. safe_uid .. "/inline"
        PluginUtil.mkdirs(spool_assets_dir)
    end
    used_names = used_names or {}
    used_names.__remote_image_hrefs = used_names.__remote_image_hrefs or {}
    local remote_image_hrefs = used_names.__remote_image_hrefs
    local function fetchable_url(src)
        local url = tostring(src or "")
        if url:match("^//") then
            url = "https:" .. url
        end
        if url:match("^https?://") then
            return url
        end
    end
    -- Both passes share one predicate: the total counter must only count
    -- images the allowlist actually lets us attempt.
    local function should_fetch(src)
        local url = fetchable_url(src)
        return url ~= nil and is_trusted_image_url(url)
    end
    local img_total = 0
    xhtml:gsub('src=(["\'])(.-)%1', function(_, src)
        if should_fetch(src) then
            img_total = img_total + 1
        end
    end)
    if img_total == 0 then
        return xhtml, assets
    end
    local index = 0
    local body = xhtml:gsub('src=(["\'])(.-)%1', function(quote, src)
        local url = fetchable_url(src)
        if not url then
            return "src=" .. quote .. src .. quote
        end
        if not is_trusted_image_url(url) then
            logger.warn("inline image host not trusted, keeping original src:",
                "host=", tostring(url:match("^https?://([^/]+)")))
            return "src=" .. quote .. src .. quote
        end
        index = index + 1
        if progress then
            progress(index, img_total)
        end
        -- BUG-12 (2026-12-13): the cache used to hold only an href string,
        -- was populated BEFORE the size/count check and before write, and a
        -- cache hit never added the asset to THIS assembly's manifest.
        -- A cached value is now a full descriptor and is trusted only after
        -- its backing file/data is revalidated for the current assembly.
        local cached = remote_image_hrefs[url]
        local cached_href
        if type(cached) == "table" and type(cached.href) == "string" then
            local usable = false
            if cached.file and Content.file_exists(cached.file) then
                usable = true
            elseif cached.data and #cached.data > 0 then
                usable = true
            end
            if usable and total_bytes + (cached.bytes or #(cached.data or "")) <= MAX_CHAPTER_ASSET_BYTES
                and #assets < MAX_CHAPTER_ASSET_COUNT then
                local already = false
                for _, existing in ipairs(assets) do
                    if existing.href == cached.href then
                        already = true
                        break
                    end
                end
                if not already then
                    local hit_asset = { href = cached.href, media_type = cached.media_type }
                    if cached.file then
                        hit_asset.file = cached.file
                    else
                        hit_asset.data = cached.data
                    end
                    table.insert(assets, hit_asset)
                    total_bytes = total_bytes + (cached.bytes or #(cached.data or ""))
                end
                cached_href = cached.href
            end
        end
        if cached_href then
            return "src=" .. quote .. "../" .. cached_href .. quote
        end
        local ok, data = pcall(function()
            return client:get_binary(url, {
                referer = "https://weread.qq.com/",
                timeout = opts and opts.timeout,
                -- N-1: re-validate every redirect hop against the image
                -- allowlist — a whitelisted CDN must not be able to bounce
                -- the fetch to an arbitrary host (welite B-6 lesson).
                url_validator = is_trusted_image_url,
            })
        end)
        if not ok or not data or #data == 0 then
            return "src=" .. quote .. src .. quote
        end
        local ext, mt = media_type_for(data)
        if not mt:match("^image/") then
            return "src=" .. quote .. src .. quote
        end
        local seed = basename((url:match("^[^%?#]+") or url))
        local fname = unique_asset_name(used_names, seed ~= "" and seed or ("img" .. tostring(index)), ext)
        local href = "images/" .. fname
        if total_bytes + #data > MAX_CHAPTER_ASSET_BYTES or #assets >= MAX_CHAPTER_ASSET_COUNT then
            logger.warn("remote image limit reached, skipping:", "bytes=", tostring(total_bytes))
            return "src=" .. quote .. src .. quote
        end
        local asset_entry = { href = href, media_type = mt }
        if spool_assets_dir then
            -- media_type_for() returns an extension WITH a leading dot.
            local fpath = spool_assets_dir .. "/" .. tostring(#assets + 1) .. ext
            Content.write_file(fpath, data)
            asset_entry.file = fpath
            total_bytes = total_bytes + #data
        else
            asset_entry.data = data
            total_bytes = total_bytes + #data
        end
        table.insert(assets, asset_entry)
        -- Cache only after the limit check and successful write/memory keep.
        remote_image_hrefs[url] = {
            href = href, media_type = mt, file = asset_entry.file,
            data = asset_entry.data, bytes = #data,
        }
        return "src=" .. quote .. "../" .. href .. quote
    end)
    return body, assets
end

-- B9 (2026-09-16, reMarkable official-client borrow): background prefetch
-- requests accept a per-call opts.timeout so the Downloader can relax the
-- transport timeout for data-plane fetches (chapter shards, chapter image
-- archives, inline images). Control-plane requests (reader state, css,
-- catalog) keep the client default on purpose: they must fail fast in the
-- foreground, and prefetch restarts them cheaply on the next attempt.
function Content.download_chapter_assets(client, settings, book, chapter, used_names, opts)
    if not chapter or not chapter.tar or chapter.tar == "" then
        return {}, {}
    end
    used_names = used_names or {}
    local book_id = book.book_id or book.bookId
    local referer = WeRead.reader_url(book_id, chapter.chapterUid)
    local tar_url = tostring(chapter.tar)
    if tar_url:match("^//") then
        tar_url = "https:" .. tar_url
    elseif tar_url:match("^/") then
        tar_url = "https://weread.qq.com" .. tar_url
    end
    local raw = client:get_binary(tar_url, {
        referer = referer,
        timeout = opts and opts.timeout,
        max_bytes = 32 * 1024 * 1024,
    })
    -- D-02 (2026-11-15 user audit): per-item disk write instead of memory
    -- accumulation. Each TAR entry is written to the spool assets directory
    -- immediately after extraction, keeping only the file reference in the
    -- assets list. Cumulative byte/count limits guard against OOM.
    local spool_assets_dir
    if settings then
        local safe_uid = basename_safe(chapter.chapterUid or "tar")
        spool_assets_dir = Content.spool_dir(settings, book) .. "/assets/" .. safe_uid
        PluginUtil.mkdirs(spool_assets_dir)
    end
    local assets = {}
    local src_map = {}
    local total_bytes = 0
    for entry_index, entry in ipairs(tar_entries(raw)) do
        local ext, media_type = media_type_for(entry.data)
        if media_type:match("^image/") then
            if total_bytes + #entry.data > MAX_CHAPTER_ASSET_BYTES or #assets >= MAX_CHAPTER_ASSET_COUNT then
                logger.warn("chapter asset limit reached, skipping remaining:",
                    "bytes=", tostring(total_bytes), "count=", tostring(#assets))
                break
            end
            local stem = basename(entry.name)
            local filename = unique_asset_name(used_names, stem, ext)
            local href = "images/" .. filename
            local epub_relative = "../" .. href
            local asset_entry = {
                href = href,
                media_type = media_type,
            }
            if spool_assets_dir then
                -- ext already starts with "." from media_type_for().
                local fname = tostring(#assets + 1) .. ext
                local fpath = spool_assets_dir .. "/" .. fname
                Content.write_file(fpath, entry.data)
                asset_entry.file = "assets/" .. basename_safe(chapter.chapterUid or "tar") .. "/" .. fname
                total_bytes = total_bytes + #entry.data
            else
                asset_entry.data = entry.data
            end
            table.insert(assets, asset_entry)
            src_map[stem] = epub_relative
            src_map[filename] = epub_relative
        end
    end
    return assets, src_map
end

function Content.ensure_reader_state(client, book)
    local book_id = book.book_id or book.bookId
    local reader_url = book.reader_url or WeRead.reader_url(book_id)
    local reader_html = client:get_text(reader_url, { referer = reader_url })
    local state = Content.extract_reader_state(reader_html, function(encoded)
        return client:json_decode(encoded)
    end)
    book.book_id = book.book_id or state.book_id or book.bookId
    book.title = book.title or state.title
    book.author = book.author or state.author
    -- These values belong to one Web Reader session. Never retain a cached
    -- value when the freshly opened reader omits it (notably pclts).
    book.psvts = state.psvts
    book.pclts = state.pclts
    book.token = state.token
    book.reader_url = reader_url

    ReaderState.apply_to_book(book, state)

    if not book.psvts then
        error("reader.psvts not found")
    end
    -- Record freshness timestamp so refresh_reader_state's TTL check (H-9)
    -- works on the download path too (read_report sets it separately).
    book.read_context_updated_at = os.time()
    return state
end

-- TTL for reader state freshness: skip refresh if recently updated (H-9 fix).
local READER_STATE_TTL_SECONDS = 15 * 60

--- Refresh psvts before downloading a chapter (matches per-chapter reader page fetch).
function Content.refresh_reader_state(client, book, chapter)
    local book_id = book.book_id or book.bookId
    -- Check TTL: skip refresh if state is still fresh
    local age = os.time() - (tonumber(book.read_context_updated_at) or 0)
    if tostring(book.psvts or "") ~= ""
        and age < READER_STATE_TTL_SECONDS then
        return
    end
    book.psvts = nil
    if chapter and chapter.chapterUid then
        book.reader_url = WeRead.reader_url(book_id, chapter.chapterUid)
    else
        book.reader_url = book.reader_url or WeRead.reader_url(book_id)
    end
    Content.ensure_reader_state(client, book)
end

-- P2 (2026-09-19, gateway /_list discovery): fetch the chapter catalog via
-- the official Skill Gateway `/book/chapterinfo` (Bearer, cookie-free — the
-- same channel v6.5 already uses for gateway-first progress pulls). The
-- gateway needs no web session, so the catalog keeps working when the web
-- cookie has expired (-2012), and the response shape
-- ({bookId, chapters=[{chapterUid,chapterIdx,title,wordCount,…}]}) is
-- consumed by normalize_chapters unchanged. Returns nil when the gateway
-- answer is unusable (callers fall back to the web chapterInfos endpoint).
function Content.fetch_catalog_gateway(client, book)
    local book_id = book.book_id or book.bookId
    local catalog = client:gateway("/book/chapterinfo", { bookId = tostring(book_id) })
    local chapters = Content.readable_chapters(
        Content.normalize_chapters(catalog, book_id))
    if type(chapters) ~= "table" or #chapters == 0 then
        return nil
    end
    book.chapters = chapters
    return chapters
end

function Content.fetch_catalog(client, book)
    local book_id = book.book_id or book.bookId
    -- P2: gateway-first. The web chapterInfos endpoint stays as fallback
    -- (no API key configured, or gateway transport/API failure), preserving
    -- the pre-existing behaviour in every failure case.
    local gw_ok, gw_chapters = pcall(Content.fetch_catalog_gateway, client, book)
    if gw_ok and type(gw_chapters) == "table" and #gw_chapters > 0 then
        return gw_chapters
    end
    if not gw_ok then
        logger.warn("gateway chapterinfo unavailable, falling back to web:",
            tostring(gw_chapters))
    end
    local reader_url = book.reader_url or WeRead.reader_url(book_id)
    local catalog = client:post_json("https://weread.qq.com/web/book/chapterInfos", {
        bookIds = { tostring(book_id) },
    }, { referer = reader_url })
    local chapters = Content.readable_chapters(Content.normalize_chapters(catalog, book_id))
    book.chapters = chapters
    return chapters
end

function Content.fetch_chapter_shard(client, _settings, book, chapter, endpoint, opts)
    if not book.psvts then
        Content.ensure_reader_state(client, book)
    end
    local book_id = book.book_id or book.bookId
    if not chapter then
        error("chapter is required")
    end

    local chapter_url = WeRead.reader_url(book_id, chapter.chapterUid)
    local is_style_shard = endpoint:find("/e_2", 1, true) ~= nil
    local params = WeRead.make_content_params(book_id, chapter.chapterUid, book.psvts, {
        sc = 1,
        style = is_style_shard,
    })
    local text, code = client:request({
        url = "https://weread.qq.com" .. endpoint,
        method = "POST",
        -- D-06 (2026-11-15 user audit): chapter body shards previously had no
        -- hard response-size cap (the Lua binding defaults kick in only on the
        -- archived native path). 8 MiB matches the per-image cap; a real shard is well
        -- below 1 MiB, so anything larger is garbage worth failing on.
        max_bytes = 8 * 1024 * 1024,
        headers = {
            ["Content-Type"] = "application/json;charset=UTF-8",
            ["Origin"] = "https://weread.qq.com",
            ["Referer"] = chapter_url,
        },
        body = client:json_encode(params),
        -- B9: optional relaxed timeout for background prefetch (nil = default).
        timeout = opts and opts.timeout,
    })
    if not code or code < 200 or code >= 300 then
        -- Surface the server's error code (when the rejection body carries
        -- one) with the shared "error_code=" token so callers can tell a
        -- per-book rejection from plain network noise (weread.lib.error_codes).
        local body_code
        if type(text) == "string" and #text <= 65536 then
            local ok_body, data = pcall(client.json_decode, client, text)
            if ok_body and type(data) == "table" then
                body_code = data.errCode or data.errcode or data.code
            end
        end
        local message = endpoint .. " failed: HTTP " .. tostring(code or "unknown")
        if body_code ~= nil then
            message = message .. ", error_code=" .. tostring(body_code)
        end
        error(message)
    end
    if text == "{}" then
        error(endpoint .. " returned empty object")
    end
    return text
end

function Content.txt_to_xhtml(text)
    text = text:gsub("\r\n", "\n"):gsub("\r", "\n")
    local parts = {}
    for line in (text .. "\n"):gmatch("(.-)\n") do
        line = line:match("^(.-)%s*$") or ""
        if line ~= "" then
            table.insert(parts, "<p>" .. xml_escape(line) .. "</p>")
        end
    end
    return '<?xml version="1.0" encoding="utf-8"?>\n'
        .. '<html xmlns="http://www.w3.org/1999/xhtml"><head><title></title></head>\n'
        .. '<body>\n' .. table.concat(parts, "\n") .. '\n</body></html>'
end

function Content.fetch_txt_as_xhtml(client, settings, book, chapter, opts)
    local t0 = Content.fetch_chapter_shard(client, settings, book, chapter, "/web/book/chapter/t_0", opts)
    local ok_t1, t1 = pcall(Content.fetch_chapter_shard, client, settings, book, chapter, "/web/book/chapter/t_1", opts)
    if not ok_t1 then t1 = "" end
    local plain = Content.decode_content_shards(t0, t1, "")
    return Content.txt_to_xhtml(plain)
end

function Content.fetch_chapter_xhtml(client, settings, book, chapter, opts)
    Content.refresh_reader_state(client, book, chapter)

    if book._content_format == "txt" then
        return Content.fetch_txt_as_xhtml(client, settings, book, chapter, opts)
    end

    local ok, e0 = pcall(Content.fetch_chapter_shard, client, settings, book, chapter, "/web/book/chapter/e_0", opts)

    if ok and e0:sub(1, 1) == "{" and e0:find('"bookId"', 1, true) then
        book._content_format = "txt"
        return Content.fetch_txt_as_xhtml(client, settings, book, chapter, opts)
    end

    if not ok then
        error(e0)
    end

    book._content_format = "epub"
    return Content.decode_content_shards(
        e0,
        Content.fetch_chapter_shard(client, settings, book, chapter, "/web/book/chapter/e_1", opts),
        Content.fetch_chapter_shard(client, settings, book, chapter, "/web/book/chapter/e_3", opts)
    )
end

-- Ported from upstream PR #137 (2026-09-05): true when the text following the
-- literal "0" of a font-size declaration (already captured by the caller's
-- pattern) is only an optional unit plus whitespace and an optional !important
-- flag, i.e. the declared size really is zero. Zero times any unit is still
-- zero length, so an empty tail (bare 0) and every letter-unit form
-- (px/em/rem/vh/...) count; fractional sizes such as 0.5rem never match
-- because "." is not a letter.
local function is_zero_font_size(tail)
    local value = tail:lower():match("^%s*(.-)%s*$")
    if value:sub(-10) == "!important" then
        value = (value:match("^(.-)%s*!important$") or ""):match("^%s*(.-)%s*$")
    end
    return value == "" or value == "%" or value:match("^%a+$") ~= nil
end

-- Ported from upstream PR #137. Known limitations: property-name matching is
-- case-sensitive (all observed WeRead shards are lowercase), a CSS comment
-- containing exactly "font-size: 0" may have its interior rewritten without
-- structural harm, and only top-level rules naming exactly html/body are
-- touched (:root, descendant selectors and @media-wrapped rules are left
-- as-is).
--
-- True when the selector list names nothing but the root elements, i.e. every
-- comma-separated selector is exactly html or body (case- and
-- whitespace-insensitive). Compound selectors such as "body p" or
-- "body, .wrapper" also style other content, so they never qualify.
local function is_root_selector_list(selectors)
    local count = 0
    for selector in (selectors or ""):gmatch("[^,]+") do
        count = count + 1
        local name = selector:lower():gsub("^%s+", ""):gsub("%s+$", "")
        if name ~= "html" and name ~= "body" then return false end
    end
    return count > 0
end

-- Ported from upstream PR #137: remove every zero `font-size` declaration from
-- one braceless declaration block. The sentinel "{" guarantees the boundary
-- capture below always has a character to inspect, even when the declaration
-- opens the block.
local function strip_zero_font_sizes(block)
    local removed = 0
    local cleaned = ("{" .. block):gsub("([^%w%-])(%s*)font%-size%s*:%s*0([^;}]*)(;?)", function(boundary, leading, tail, _terminator)
        if not is_zero_font_size(tail) then
            return nil -- keep fractional sizes such as 0.5rem untouched
        end
        removed = removed + 1
        return boundary .. leading
    end)
    return cleaned:sub(2), removed
end

-- Ported from upstream PR #137: strip hostile `font-size: 0` declarations from
-- server-provided book css, but only inside rules whose selector list is
-- exactly `html` and/or `body`. WeRead shards occasionally ship
-- `html, body { ... font-size: 0; }`; WeRead's own apps ignore root-element
-- sizing but crengine honors it, collapsing the whole book to a near-zero font
-- size on device. Elsewhere `font-size: 0` can be intentional (e.g. hiding
-- whitespace between inline-block items), so every other rule passes through
-- verbatim.
local function sanitize_book_css_pass(css)
    local removed = 0
    -- Scan whole `selector { block }` units (balanced braces); untouched units
    -- are returned verbatim so no other declaration can be disturbed.
    local sanitized = css:gsub("([^{}]*)(%b{})", function(prelude, block)
        -- Text before the last ";" belongs to an at-rule or a previous
        -- statement, not to this block's selector list.
        local selectors = prelude:match("[^;]*$") or ""
        if not is_root_selector_list(selectors) then
            return prelude .. block
        end
        local cleaned, dropped = strip_zero_font_sizes(block:sub(2, -2))
        removed = removed + dropped
        return prelude .. "{" .. cleaned .. "}"
    end)
    return sanitized, removed
end

-- Ported from upstream PR #137 (2026-09-05): public entry point.
function Content.sanitize_book_css(css)
    if type(css) ~= "string" or css == "" then
        return css, 0
    end
    -- Each pass consumes one boundary character per match, so adjacent zero
    -- declarations ("font-size:0;font-size:0") need repeated passes until the
    -- fixpoint; the cap only guards pathological input.
    local removed_total = 0
    local sanitized = css
    for _i = 1, 16 do
        local removed
        sanitized, removed = sanitize_book_css_pass(sanitized)
        removed_total = removed_total + removed
        if removed == 0 then break end
    end
    return sanitized, removed_total
end

function Content.fetch_chapter_css(client, settings, book, chapter)
    local ok, css = pcall(function()
        return Content.decode_content_shard(Content.fetch_chapter_shard(client, settings, book, chapter, "/web/book/chapter/e_2"))
    end)
    if ok then
        -- Ported from upstream PR #137 (2026-09-05): WeRead shards
        -- occasionally ship `html, body { font-size: 0 }`, which WeRead's own
        -- apps ignore but crengine honors — the whole book collapses to a
        -- near-zero font size ("opens to blank pages"). Strip those before the
        -- CSS lands in the EPUB style sheet.
        local sanitized, removed = Content.sanitize_book_css(css)
        if removed > 0 then
            logger.warn("removed ", removed,
                " hostile font-size:0 declarations from book css")
        end
        return sanitized
    end
    return nil
end

-- K4 fork: underlines/thoughts removed; the downloader path is the sole caller
-- of fetch_single_chapter_source (annotation batching no longer applies).
function Content.fetch_single_chapter_source(client, settings, book, chapter, state, opts)
    state = state or {}
    local xhtml = Content.fetch_chapter_xhtml(client, settings, book, chapter, opts)
    if not state.css then
        state.css = Content.fetch_chapter_css(client, settings, book, chapter)
    end
    return xhtml
end

function Content.finalize_single_chapter_content(client, settings, book, chapter, xhtml, state, opts)
    state = state or {}
    local chapter_assets = {}
    local cache = settings:get("cache", {})
    if cache.download_book_images then
        state.used_asset_names = state.used_asset_names or {}
        local tar_assets, src_map = Content.download_chapter_assets(
            client, settings, book, chapter, state.used_asset_names, opts)
        for _, asset in ipairs(tar_assets) do
            table.insert(chapter_assets, asset)
        end
        xhtml = Content.rewrite_image_sources(xhtml, src_map)
        local inline_xhtml, inline_assets = Content.download_remote_images(
            client, settings, book, xhtml, state.used_asset_names, nil, opts,
            chapter and chapter.chapterUid)
        xhtml = inline_xhtml
        for _, asset in ipairs(inline_assets) do
            table.insert(chapter_assets, asset)
        end
    end
    return xhtml, chapter_assets
end

-- K4 fork note: the former Content.fetch_chapters_epub (a synchronous
-- whole-book fetch loop predating the async Downloader state machine) was
-- removed as dead code — no caller remained. The Downloader drives chapter
-- fetching via fetch_single_chapter_source + finalize_single_chapter_content
-- and aggregates via save_book_epub / save_chapter_epub.

function Content.parse_mp_articles(data)
    local articles = {}
    for _, group in ipairs(data.reviews or {}) do
        for _, sub in ipairs(group.subReviews or {}) do
            local review = sub.review or sub
            local mp = review.mpInfo or {}
            local review_ids = {}
            local seen_ids = {}
            for _, review_id in ipairs({ sub.reviewId, review.reviewId, mp.originalId }) do
                review_id = tostring(review_id or "")
                if review_id ~= "" and not seen_ids[review_id] then
                    seen_ids[review_id] = true
                    table.insert(review_ids, review_id)
                end
            end
            table.insert(articles, {
                reviewId = review.reviewId or sub.reviewId or "",
                reviewIds = review_ids,
                originalId = mp.originalId or "",
                bookId = review.belongBookId or "",
                sourceUrl = mp.content_url or mp.contentUrl or mp.source_url or mp.sourceUrl or mp.url
                    or review.content_url or review.contentUrl or review.source_url or review.sourceUrl or review.url or "",
                title = mp.title or "",
                pic_url = mp.pic_url or "",
                createTime = review.createTime or 0,
            })
        end
    end
    return articles
end

function Content.extract_mp_body(html)
    html = tostring(html or "")
    local body = html:match('<div[^>]*id="js_content"[^>]*>(.-)</div>%s*<script')
    if not body then
        body = html:match('class="rich_media_content[^"]*"[^>]*>(.-)</div>%s*<script')
    end
    if not body then
        body = html:match('<div[^>]*id="js_content"[^>]*>(.*)')
    end
    if not body or body == "" then
        return nil
    end
    body = body:gsub("<script.-</script>", "")
    body = body:gsub("<style.-</style>", "")
    body = body:gsub(' src=""', '')
    body = body:gsub(" src=''", "")
    body = body:gsub("data%-src=", "src=")
    return body
end

local function strip_mp_reader_font_styles(html)
    local blocked = {
        ["font"] = true,
        ["font-family"] = true,
        ["line-height"] = true,
        ["color"] = true,
        ["-webkit-text-fill-color"] = true,
        ["opacity"] = true,
        ["page-break-before"] = true,
        ["page-break-after"] = true,
        ["page-break-inside"] = true,
        ["break-before"] = true,
        ["break-after"] = true,
        ["break-inside"] = true,
        ["text-size-adjust"] = true,
        ["-webkit-text-size-adjust"] = true,
    }

    local function relative_heading_size(value)
        local lower = tostring(value or ""):lower():gsub("%s*!important%s*$", "")
        local px = tonumber(lower:match("^%s*([%d%.]+)%s*px%s*$"))
        if px then
            return px >= 18 and string.format("%.2fem", px / 16) or nil
        end
        local pt = tonumber(lower:match("^%s*([%d%.]+)%s*pt%s*$"))
        if pt then
            return pt >= 13.5 and string.format("%.2fem", pt / 12) or nil
        end
        local rem = tonumber(lower:match("^%s*([%d%.]+)%s*rem%s*$"))
        if rem then
            return rem > 1.05 and string.format("%.2fem", rem) or nil
        end
        local em = tonumber(lower:match("^%s*([%d%.]+)%s*em%s*$"))
        if em then
            return em > 1.05 and string.format("%.2fem", em) or nil
        end
        local percent = tonumber(lower:match("^%s*([%d%.]+)%s*%%%s*$"))
        if percent then
            return percent > 105 and string.format("%.0f%%", percent) or nil
        end
        local keyword = lower:match("^%s*(.-)%s*$")
        if keyword == "large" or keyword == "larger" or keyword == "x-large" or keyword == "xx-large" then
            return keyword
        end
        return nil
    end

    return tostring(html or ""):gsub('style=(["\'])(.-)%1', function(quote, style)
        local kept = {}
        for decl in style:gmatch("[^;]+") do
            local name, value = decl:match("^%s*([^:]+)%s*:%s*(.-)%s*$")
            if name and value then
                local property = name:lower()
                if property == "font-size" then
                    local heading_size = relative_heading_size(value)
                    if heading_size then
                        table.insert(kept, "font-size: " .. heading_size)
                    end
                elseif not blocked[property] then
                    table.insert(kept, name .. ": " .. value)
                end
            end
        end
        if #kept == 0 then
            return ""
        end
        return "style=" .. quote .. table.concat(kept, "; ") .. quote
    end)
end

function Content.strip_mp_images(html)
    html = tostring(html or "")
    html = html:gsub(
        "<[pP][iI][cC][tT][uU][rR][eE][^>]*>.-</[pP][iI][cC][tT][uU][rR][eE]%s*>",
        ""
    )
    html = html:gsub("<[iI][mM][gG][^>]*>", "")
    html = html:gsub("</[iI][mM][gG]%s*>", "")
    html = html:gsub("<[sS][oO][uU][rR][cC][eE][^>]*>", "")
    return html
end

local function strip_blank_mp_blocks(html)
    html = tostring(html or "")
    html = html:gsub("<mp%-common%-profile[^>]->.-</mp%-common%-profile>", "")
    html = html:gsub("<mp%-style%-type[^>]->.-</mp%-style%-type>", "")
    html = html:gsub("<[bB][rR]%s*/?%s*>", "<br/>")
    html = html:gsub("&nbsp;", " ")
    html = html:gsub("&#160;", " ")
    html = html:gsub("&#x[aA]0;", " ")
    html = html:gsub("\194\160", " ")

    for _ = 1, 12 do
        local previous = html
        for _, tag in ipairs({ "a", "span", "p", "section", "div", "figure", "picture" }) do
            html = html:gsub("<" .. tag .. "[^>]->%s*<br/>%s*</" .. tag .. ">", "")
            html = html:gsub("<" .. tag .. "[^>]->%s*</" .. tag .. ">", "")
        end
        if html == previous then
            break
        end
    end

    for _ = 1, 4 do
        local updated = html:gsub("(%s*<br/>%s*)%s*<br/>%s*", "<br/>")
        if updated == html then
            break
        end
        html = updated
    end
    html = html:gsub("\n%s*\n%s*\n+", "\n\n")
    return html
end

-- #132 (2026-09-05, ported from upstream): hard cap on a single article
-- image. The binary still has to be received before its size is known, but
-- oversized payloads are dropped immediately instead of accumulating in RAM
-- (K4/K5 have 256MB total).
local MP_IMAGE_MAX_BYTES = 64 * 1024 * 1024

-- #132 (2026-09-05): anchor the allowlist to protocol + host. WeRead serves
-- article images from mmbiz.qpic.cn / mmbiz.qlogo.cn only; the previous
-- unanchored match would accept URLs like "//evil.com/?x=mmbiz.qpic.cn".
local function is_mp_image_url(src)
    local url = tostring(src or "")
    if url:match("^//") then url = "https:" .. url end
    return url:match("^https?://mmbiz%.qpic%.cn/") ~= nil
        or url:match("^https?://mmbiz%.qlogo%.cn/") ~= nil
end
Content.is_mp_image_url = is_mp_image_url

-- #132 (2026-09-05): sibling directory holding an MP article's streamed
-- images (<title>.html next to <title>.assets/). Cleaned up with the book
-- directory by cache management.
function Content.mp_article_assets_dir(settings, book, article)
    local dir = Content.book_resolved_dir(settings,
        book.book_id or book.bookId, book)
    local title = filename_safe(article.title or "article")
    return dir .. "/" .. title .. ".assets"
end

-- #132 (2026-09-05, ported from upstream): stream article images to a sibling
-- assets directory and reference them relatively. The previous implementation
-- base64-inlined every image into the HTML string, keeping the binary and its
-- encoded copy in RAM for the whole article (multi-image MP posts pushed the
-- 256MB K4/K5 close to OOM). Each image is written to disk as soon as it
-- arrives, so the peak footprint stays at one image. Returns the rewritten
-- HTML and the list of written assets.
function Content.download_mp_images(client, body_html, progress, assets_dir)
    assets_dir = tostring(assets_dir or "")
    if assets_dir ~= "" then
        PluginUtil.mkdirs(assets_dir)
    end
    local written = {}
    local used_names = {}
    local img_total = 0
    body_html:gsub('src=(["\'])(.-)%1', function(_quote, src)
        if is_mp_image_url(src) then
            img_total = img_total + 1
        end
    end)
    local index = 0
    local body = body_html:gsub('src=(["\'])(.-)%1', function(quote, src)
        if not is_mp_image_url(src) then
            return "src=" .. quote .. src .. quote
        end
        index = index + 1
        if progress then
            progress(index, img_total)
        end
        local url = src
        if url:match("^//") then
            url = "https:" .. url
        end
        local ok, data = pcall(function()
            -- N-1: the sink now enforces MP_IMAGE_MAX_BYTES mid-download
            -- (the post-check below stays as the backstop), and every
            -- redirect hop is re-validated against the MP host allowlist.
            return client:get_binary(url, {
                referer = "https://weread.qq.com/",
                max_bytes = MP_IMAGE_MAX_BYTES,
                url_validator = is_mp_image_url,
            })
        end)
        if not ok or type(data) ~= "string" or #data == 0 then
            logger.warn("MP image download failed, keeping original src:",
                "url=", url)
            return "src=" .. quote .. src .. quote
        end
        if #data > MP_IMAGE_MAX_BYTES then
            logger.warn("MP image exceeds size cap, dropping:",
                "url=", url, "bytes=", tostring(#data),
                "cap=", tostring(MP_IMAGE_MAX_BYTES))
            return "src=" .. quote .. src .. quote
        end
        local ext, mt = media_type_for(data)
        if assets_dir == "" then
            -- Defensive: no assets directory, fall back to inlining.
            local b64 = base64_encode(data)
            return "src=" .. quote .. "data:" .. mt .. ";base64," .. b64 .. quote
        end
        local fname = unique_asset_name(used_names, "img" .. tostring(index), ext)
        local file = io.open(assets_dir .. "/" .. fname, "wb")
        if not file then
            logger.warn("MP image write failed, keeping original src:",
                "path=", assets_dir .. "/" .. fname)
            return "src=" .. quote .. src .. quote
        end
        file:write(data)
        file:close()
        local href = assets_dir:match("([^/\\]+)$") .. "/" .. fname
        table.insert(written, {
            href = href,
            path = assets_dir .. "/" .. fname,
            media_type = mt,
        })
        return "src=" .. quote .. href .. quote
    end)
    return body, written
end

function Content.mp_article_path(settings, book, article)
    local book_id = book.book_id or book.bookId
    local dir = Content.book_resolved_dir(settings, book_id, book)
    local title = filename_safe(article.title or "article")
    return dir .. "/" .. title .. ".html"
end

function Content.mp_article_cached_path(settings, book, article)
    local html_path = Content.mp_article_path(settings, book, article)
    local f = io.open(html_path, "r")
    if f then
        f:close()
        return html_path
    end
    local epub_path = html_path:gsub("%.html$", ".epub")
    f = io.open(epub_path, "r")
    if f then
        f:close()
        return epub_path
    end
    return nil
end

function Content.save_mp_article_html(settings, book, article, body_html)
    local book_id = book.book_id or book.bookId
    local dir = Content.book_resolved_dir(settings, book_id, book)
    -- Pin the real directory on the record so later lookups, moves and cleanup
    -- can find these files after the download directory changes.
    book.cache_dir = dir
    PluginUtil.mkdirs(dir)
    local title = article.title or "Article"
    local path = Content.mp_article_path(settings, book, article)
    body_html = strip_mp_reader_font_styles(body_html)
    body_html = strip_blank_mp_blocks(body_html)

    local html = [[<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8"/>
<title>]] .. xml_escape(title) .. [[</title>
<style>
html, body {
  color: #000 !important;
  font-size: 1em !important;
  line-height: 1.7;
  margin: 0;
  padding: 0;
  -webkit-text-size-adjust: 100%;
  text-size-adjust: 100%;
}
body {
  margin: 0 !important;
  padding: 0 !important;
}
body * {
  color: inherit !important;
  font-family: inherit !important;
  line-height: inherit !important;
}
img {
  display: inline !important;
  max-width: 100%;
  height: auto;
  margin: 0.2em 0 !important;
  vertical-align: middle;
  page-break-before: auto !important;
  page-break-after: auto !important;
  break-before: auto !important;
  break-after: auto !important;
}
h1 {
  font-size: 1.35em !important;
  line-height: 1.35 !important;
  margin: 0 0 1em;
}
p {
  margin: 0.25em 0 !important;
}
</style>
</head>
<body>
<h1>]] .. xml_escape(title) .. [[</h1>
]] .. body_html .. [[
</body>
</html>]]

    write_file(path, html)
    return path
end

function Content.fetch_mp_article_html(client, settings, book, article, opts)
    opts = opts or {}
    local book_id = article.bookId
    if not book_id or book_id == "" then
        book_id = book.book_id or book.bookId
    end
    local referer = book_id and book_id ~= "" and WeRead.mp_reader_url(book_id) or "https://weread.qq.com/"
    local candidate_ids = {}
    local seen_ids = {}
    local function add_candidate(review_id)
        review_id = tostring(review_id or "")
        if review_id ~= "" and not seen_ids[review_id] then
            seen_ids[review_id] = true
            table.insert(candidate_ids, review_id)
        end
    end
    add_candidate(article.reviewId)
    for _, review_id in ipairs(article.reviewIds or {}) do
        add_candidate(review_id)
    end
    add_candidate(article.originalId)
    add_candidate(tostring(article.reviewId or ""):match("^MP_WXS_%d+_(.+)$"))

    local html, meta, used_review_id
    local attempts = {}
    local function fetch_candidates(prefix, request_opts)
        for candidate_index, review_id in ipairs(candidate_ids) do
            local ok, candidate_html, candidate_meta = pcall(function()
                return client:get_mp_content(review_id, {
                    referer = referer,
                    skip_mp_auth_headers = request_opts and request_opts.skip_mp_auth_headers,
                })
            end)
            if ok then
                table.insert(
                    attempts,
                    prefix .. tostring(candidate_index) .. ":" .. tostring(candidate_meta and candidate_meta.length or #(candidate_html or ""))
                )
                if candidate_html and not candidate_html:match("^%s*$") then
                    html = candidate_html
                    meta = candidate_meta
                    used_review_id = review_id
                    return true
                end
                meta = meta or candidate_meta
            else
                table.insert(attempts, prefix .. tostring(candidate_index) .. ":error")
            end
        end
        return false
    end

    fetch_candidates("")
    if not html or html:match("^%s*$") then
        logger.info("MP content empty, renewing cookie before retry")
        local renew_ok = pcall(function()
            return client:renew_cookie()
        end)
        table.insert(attempts, renew_ok and "renew:ok" or "renew:error")
        if renew_ok then
            fetch_candidates("renewed:", { skip_mp_auth_headers = true })
        end
    end

    local source_url = tostring(article.sourceUrl or "")
    if (not html or html:match("^%s*$")) and source_url:match("^https?://mp%.weixin%.qq%.com/") then
        local ok, source_html, source_meta = pcall(function()
            return client:get_public_text(source_url)
        end)
        if ok and source_html and not source_html:match("^%s*$") then
            html = source_html
            meta = source_meta
            used_review_id = "source_url"
        else
            table.insert(attempts, "source_url:error")
        end
    end
    local body = Content.extract_mp_body(html)
    if not body then
        local empty_response = not html or html:match("^%s*$") ~= nil
        logger.warn(
            "could not extract MP article body:",
            "reason=", empty_response and "empty_response" or "missing_body",
            "candidate_count=", tostring(#candidate_ids),
            "used_candidate=", used_review_id and "yes" or "no",
            "html_length=", tostring(meta and meta.length or #(html or "")),
            "content_type=", tostring(meta and meta.content_type or ""),
            "attempts=", table.concat(attempts, ","),
            "has_source_url=", source_url ~= "" and "yes" or "no"
        )
        if empty_response then
            error("Article content response is empty. See KOReader log for details.", 0)
        end
        error("Could not extract article body. See KOReader log for details.", 0)
    end
    local cache = settings:get("cache", {})
    if cache.download_mp_images then
        -- #132 (2026-09-05): stream images into a sibling assets directory
        -- and reference them relatively instead of base64-inlining the whole
        -- article into RAM.
        body = Content.download_mp_images(client, body, opts.progress,
            Content.mp_article_assets_dir(settings, book, article))
    else
        body = Content.strip_mp_images(body)
    end
    return Content.save_mp_article_html(settings, book, article, body)
end

return Content
