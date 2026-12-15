-- Unit tests for weread/lib/cookie.lua (pure Lua, no KOReader deps).
local Cookie = require("weread.lib.cookie")

describe("Cookie.to_header", function()
    it("sorts cookies into a header string", function()
        assert.equals("a=1; b=2", Cookie.to_header({ b = "2", a = "1" }))
    end)

    it("returns an empty string for empty input", function()
        assert.equals("", Cookie.to_header(nil))
        assert.equals("", Cookie.to_header({}))
    end)

    it("strips control characters from keys and values (S-08)", function()
        local header = Cookie.to_header({ ["wr\r\n_skey"] = "abc\r\nDEF" })
        assert.equals("wr_skey=abcDEF", header)
    end)
end)

describe("Cookie.merge_set_cookie", function()
    it("accepts wr_ cookies and honours deletion via empty value", function()
        local cookies = { wr_skey = "old" }
        Cookie.merge_set_cookie(cookies, "wr_skey=NEW; Path=/; HttpOnly")
        assert.equals("NEW", cookies.wr_skey)
        Cookie.merge_set_cookie(cookies, "wr_skey=; Path=/")
        assert.is_nil(cookies.wr_skey)
    end)

    it("ignores non-allowlisted third-party cookies", function()
        local cookies = {}
        Cookie.merge_set_cookie(cookies, "tracker=xyz; wr_vid=42")
        assert.equals("42", cookies.wr_vid)
        assert.is_nil(cookies.tracker)
    end)

    it("keeps the allowlisted third-party cookies", function()
        local cookies = {}
        Cookie.merge_set_cookie(cookies, "ptcz=abc; RK=def; pgv_pvid=ghi; other=jkl")
        assert.equals("abc", cookies.ptcz)
        assert.equals("def", cookies.RK)
        assert.equals("ghi", cookies.pgv_pvid)
        assert.is_nil(cookies.other)
    end)

    it("passes through table-form set-cookie headers", function()
        local cookies = {}
        Cookie.merge_set_cookie(cookies, { "wr_skey=one", "wr_rt=two" })
        assert.equals("one", cookies.wr_skey)
        assert.equals("two", cookies.wr_rt)
    end)
end)

describe("Cookie.has_login_cookie", function()
    it("accepts a modern wr_gid fallback", function()
        assert.is_true(Cookie.has_login_cookie({ wr_gid = "1234567" }))
        assert.is_true(Cookie.has_login_cookie({ wr_skey = "abcdefgh" }))
        assert.is_false(Cookie.has_login_cookie({ wr_skey = "short" }))
        -- nil input falls through the `and` chain to a nil return (falsy).
        assert.is_nil(Cookie.has_login_cookie(nil))
    end)
end)

-- BUG-06 (2026-12-13): the 32-key ceiling applies only to NEW keys.
describe("Cookie.merge_set_cookie capacity (BUG-06)", function()
    it("updates an existing key at the 32-key cap", function()
        local cookies = {}
        for i = 1, 32 do cookies["wr_k" .. i] = "old" .. i end
        Cookie.merge_set_cookie(cookies, "wr_k32=new32")
        assert.equals("new32", cookies.wr_k32)
        local count = 0
        for _ in pairs(cookies) do count = count + 1 end
        assert.equals(32, count)
    end)

    it("rejects a 33rd key but allows it after a delete", function()
        local cookies = {}
        for i = 1, 32 do cookies["wr_k" .. i] = "v" .. i end
        Cookie.merge_set_cookie(cookies, "wr_k33=rejected")
        assert.is_nil(cookies.wr_k33)
        cookies.wr_k32 = nil
        Cookie.merge_set_cookie(cookies, "wr_k33=accepted")
        assert.equals("accepted", cookies.wr_k33)
    end)
end)

describe("Cookie.merge_set_cookie full jar (2026-12-15 review)", function()
    it("still updates an existing key after rejecting a new key in one header", function()
        local cookies = {}
        for i = 1, 32 do cookies["wr_k" .. i] = "old" .. i end
        Cookie.merge_set_cookie(cookies,
            "wr_new=rejected; wr_k32=new32; wr_k1=new1")
        assert.is_nil(cookies.wr_new)
        assert.equals("new32", cookies.wr_k32)
        assert.equals("new1", cookies.wr_k1)
        local count = 0
        for _ in pairs(cookies) do count = count + 1 end
        assert.equals(32, count)
    end)
end)
