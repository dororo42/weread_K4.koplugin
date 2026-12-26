-- B7 (upstream 6a577ad borrow): i18n language fallback — when no explicit
-- "language" setting exists, follow KOReader's initialized gettext locale
-- before defaulting to English.
package.preload["ffi/util"] = function()
    return { template = function(text) return text end }
end

-- busted single state: earlier specs (settings_spec) leave an i18n stub in
-- package.preload/loaded; load the REAL module for these tests and restore
-- the pre-spec state at teardown.
local __PRE_I18N = { loaded = package.loaded["weread.lib.i18n"], preload = package.preload["weread.lib.i18n"] }
package.loaded["weread.lib.i18n"] = nil
package.preload["weread.lib.i18n"] = nil
local I18n = require("weread.lib.i18n")
teardown(function()
    if __PRE_I18N.loaded ~= nil then
        package.loaded["weread.lib.i18n"] = __PRE_I18N.loaded
    else
        package.loaded["weread.lib.i18n"] = nil
    end
    if __PRE_I18N.preload ~= nil then
        package.preload["weread.lib.i18n"] = __PRE_I18N.preload
    else
        package.preload["weread.lib.i18n"] = nil
    end
end)

describe("I18n.language fallback chain (B7)", function()
    local saved_gettext
    local saved_settings

    before_each(function()
        saved_gettext = package.loaded["gettext"]
        saved_settings = _G.G_reader_settings
    end)
    after_each(function()
        package.loaded["gettext"] = saved_gettext
        _G.G_reader_settings = saved_settings
    end)

    it("prefers the explicit language setting", function()
        _G.G_reader_settings = { readSetting = function() return "fr" end }
        assert.equals("fr", I18n.language())
    end)

    it("falls back to the KOReader gettext locale when no setting exists", function()
        _G.G_reader_settings = { readSetting = function() return nil end }
        package.loaded["gettext"] = { current_lang = "zh" }
        assert.equals("zh", I18n.language())
    end)

    it("defaults to en without a setting and without gettext", function()
        _G.G_reader_settings = { readSetting = function() return nil end }
        package.loaded["gettext"] = nil
        assert.equals("en", I18n.language())
    end)
end)

describe("Settings menu Chinese translations (2026-12-23)", function()
    it("translates safe mode and request pacing menu entries", function()
        local saved = I18n.language
        I18n.language = function() return "zh_CN" end
        local keys = {
            "Safe mode", "Request pacing", "Book images",
            "WeRead · Reading time report status",
            "Wi-Fi status icon",
            "Keeps a short gap between requests of the same kind; when the server pushes back (429/499), pauses that scope for 15-300s before resuming. Disabling it sends requests immediately and may trigger server rate limits.",
            "Safe mode is on: whole-book download is disabled. Download chapters individually, or turn it off under Settings → Download settings → Safe mode.",
        }
        for _, key in ipairs(keys) do
            local tr = I18n.tr(key)
            assert.is_true(tr ~= key, "missing Chinese translation: " .. key)
            assert.is_true(tr:find("[\228-\233]", 1) ~= nil, "not Chinese: " .. key)
        end
        assert.equals("WIFI状态图标", I18n.tr("Wi-Fi status icon"))
        I18n.language = saved
    end)
end)
