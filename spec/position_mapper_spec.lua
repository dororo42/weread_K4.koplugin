-- Unit tests for PositionMapper percent baselines (2026-10-05 audit F-17).
--
-- The local percent used to be floored (systematically ≤1 point low) while
-- the remote value is a float, so compare() saw a one-directional bias and
-- could judge "remote_ahead" at the threshold boundary even when the two
-- positions agree — walking the reading position backwards one pull at a
-- time. The fix rounds the local percent and compares both sides on a
-- shared 0.1-point baseline.
local PM = require("weread.lib.position_mapper")

local CHAPTERS = {
    { chapterUid = "u1", chapterIdx = 1, wordCount = 10000 },
}

describe("PositionMapper local percent rounding (F-17)", function()
    it("rounds the local percent instead of flooring it", function()
        -- 0.2199 * 100 = 21.9 → floor said 21, round says 22
        local position = PM.local_to_remote(CHAPTERS, 0.2199, { is_full_book = true })
        assert.equals(22, position.percent)
    end)

    it("keeps the exact fraction alongside the rounded percent", function()
        local position = PM.local_to_remote(CHAPTERS, 0.2199, { is_full_book = true })
        assert.equals(0.2199, position.fraction)
    end)
end)

describe("PositionMapper.compare shared baseline (F-17)", function()
    it("judges same when the float remote sits within the threshold of the rounded local", function()
        -- With the old floor the local side read 21 vs remote 23.99 →
        -- delta 2.99 → "remote_ahead" (a phantom regression); on the shared
        -- baseline the delta is 1.99 → same.
        local local_position = PM.local_to_remote(CHAPTERS, 0.2199, { is_full_book = true })
        assert.equals(22, local_position.percent)
        local comparison = PM.compare(local_position,
            { percent = 23.99, chapter_uid = "u1" }, 2)
        assert.equals("same", comparison)
    end)

    it("still detects a real remote lead past the threshold", function()
        local local_position = { percent = 22, chapter_uid = "u1" }
        local comparison = PM.compare(local_position,
            { percent = 30.4, chapter_uid = "u1" }, 2)
        assert.equals("remote_ahead", comparison)
    end)

    it("still detects a real local lead past the threshold", function()
        local local_position = { percent = 40, chapter_uid = "u1" }
        local comparison = PM.compare(local_position,
            { percent = 30.4, chapter_uid = "u1" }, 2)
        assert.equals("local_ahead", comparison)
    end)
end)

-- W-3 (2026-10-26 unified review v2, welite quality-audit #12 lesson): the
-- jump-target percent stays fractional. The old call site computed
-- floor(fraction*100+0.5); the half-point loss crosses page boundaries, so
-- "jump to page 29" reproducibly landed on page 28. main.lua's
-- goto_fraction now passes fraction_to_percent(fraction) straight through.
describe("PositionMapper.fraction_to_percent (W-3)", function()
    it("keeps the percent fractional", function()
        assert.is_true(math.abs(PM.fraction_to_percent(0.2949) - 29.49) < 1e-9)
        assert.is_true(math.abs(PM.fraction_to_percent(0.999) - 99.9) < 1e-9)
    end)

    it("no longer rounds to the nearest integer percent", function()
        -- the old integer pipeline would have produced 29 for this input
        assert.is_true(PM.fraction_to_percent(0.2949) > 29
            and PM.fraction_to_percent(0.2949) < 30)
    end)

    it("clamps out-of-range fractions", function()
        assert.equals(0, PM.fraction_to_percent(-0.5))
        assert.equals(100, PM.fraction_to_percent(1.5))
    end)

    it("treats garbage as zero", function()
        assert.equals(0, PM.fraction_to_percent(nil))
        assert.equals(0, PM.fraction_to_percent("not-a-number"))
    end)
end)

-- Ported from upstream 81e139a (2026-09-19): the full-book branch binary-
-- searches the nondecreasing cumulative word counts instead of a linear
-- scan, and local_to_remote accepts options.catalog so callers can reuse a
-- prebuilt catalog (progress_sync caches it in document_context).
describe("PositionMapper.local_to_remote binary search and catalog reuse (81e139a port)", function()
    local BOUNDARY_CHAPTERS = {
        { chapterUid = "b1", chapterIdx = 1, wordCount = 10000 },
        { chapterUid = "b2", chapterIdx = 2, wordCount = 0 },
        { chapterUid = "b3", chapterIdx = 3, wordCount = 10000 },
    }

    it("skips an empty chapter exactly on the target boundary", function()
        -- target = 10000: b1 ends exactly at it, b2 is empty on it, so the
        -- first end strictly after the target is b3.
        local position = PM.local_to_remote(BOUNDARY_CHAPTERS, 0.5, { is_full_book = true })
        assert.equals("b3", position.chapter_uid)
    end)

    it("falls back to the last non-empty chapter at the end of the book", function()
        local position = PM.local_to_remote(BOUNDARY_CHAPTERS, 1, { is_full_book = true })
        assert.equals("b3", position.chapter_uid)
        assert.equals(10000, position.chapter_offset)
    end)

    it("reuses a prebuilt catalog passed via options.catalog", function()
        local map = PM.catalog(BOUNDARY_CHAPTERS)
        local direct = PM.local_to_remote(BOUNDARY_CHAPTERS, 0.75, { is_full_book = true })
        -- chapters are ignored when a catalog is supplied, proving the
        -- caller may pass any value there (progress_sync passes a stale
        -- document's chapters and the cached catalog).
        local reused = PM.local_to_remote({ not_a_chapter_list = true }, 0.75,
            { is_full_book = true, catalog = map })
        assert.equals(direct.chapter_uid, reused.chapter_uid)
        assert.equals(direct.percent, reused.percent)
        assert.equals(direct.chapter_offset, reused.chapter_offset)
    end)

    it("matches the linear reference over a 200-chapter catalog", function()
        local many = {}
        for i = 1, 200 do
            many[i] = {
                chapterUid = string.format("c%03d", i),
                chapterIdx = i,
                wordCount = 100 + (i % 7) * 10,
            }
        end
        -- The pre-81e139a linear scan, kept here as the reference semantics
        -- the binary search must reproduce exactly.
        local function expected_uid(fraction)
            local total = 0
            for _, ch in ipairs(many) do total = total + ch.wordCount end
            local target = fraction * total
            local before = 0
            for _, ch in ipairs(many) do
                local after = before + ch.wordCount
                if ch.wordCount > 0 and target < after then
                    return ch.chapterUid
                end
                before = after
            end
            for i = #many, 1, -1 do
                if many[i].wordCount > 0 then return many[i].chapterUid end
            end
        end
        for _, fraction in ipairs({ 0.0, 0.2199, 0.5, 0.737, 0.999, 1.0 }) do
            local position = PM.local_to_remote(many, fraction, { is_full_book = true })
            assert.equals(expected_uid(fraction), position.chapter_uid)
        end
    end)
end)
