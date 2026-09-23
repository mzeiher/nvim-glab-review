-- Headless tests for the diff parser and SHA1 (used to build GitLab line codes
-- for multi-line inline comments).
--   nvim --headless -u NONE -c "set rtp+=." -c "luafile tests/diff_spec.lua"

package.path = "./lua/?.lua;./lua/?/init.lua;" .. package.path

local diff = require("glab-review.diff")
local util = require("glab-review.util")

local failures = 0
local function check(name, cond)
  io.write((cond and "ok   - " or "FAIL - ") .. name .. "\n")
  if not cond then
    failures = failures + 1
  end
end

-- SHA1 regression vectors.
check("sha1(abc)", util.sha1("abc") == "a9993e364706816aba3e25717850c26c9cd0d89d")
check("sha1(empty)", util.sha1("") == "da39a3ee5e6b4b0d3255bfef95601890afd80709")

-- A diff with a deletion, two additions, and surrounding context.
--   old: 1 line1, 2 old2, 3 line3, 4 line4
--   new: 1 line1, 2 new2, 3 new2b, 4 line3, 5 line4
local d = table.concat({
  "@@ -1,4 +1,5 @@",
  " line1",
  "-old2",
  "+new2",
  "+new2b",
  " line3",
  " line4",
}, "\n")

local map = diff.new_line_map(d)
check("context line1 -> old 1", map[1] == 1)
check("added new2 -> old 3", map[2] == 3)
check("added new2b -> old 3", map[3] == 3)
check("context line3 -> old 3", map[4] == 3)
check("context line4 -> old 4", map[5] == 4)

-- Multiple hunks accumulate independently.
local d2 = table.concat({
  "@@ -10,2 +10,2 @@",
  " a",
  " b",
  "@@ -50,1 +50,2 @@",
  " c",
  "+added",
}, "\n")
local map2 = diff.new_line_map(d2)
check("hunk2 context c -> old 50", map2[50] == 50)
check("hunk2 added -> old 51", map2[51] == 51)
check("line outside any hunk is absent", map2[999] == nil)

-- changed_lines: the deletion+two-additions diff above.
--   new: 1 line1(ctx) 2 new2(+) 3 new2b(+) 4 line3(ctx) 5 line4(ctx)
-- One line deleted, two added: first addition "changes" the deletion, the
-- second is a pure "add"; no leftover delete marker.
local cl = diff.changed_lines(d)
local function find_kind(list, ln)
  for _, s in ipairs(list) do
    if s.line == ln then
      return s.kind
    end
  end
  return nil
end
check("changed: line 2 is a change", find_kind(cl, 2) == "change")
check("changed: line 3 is an add", find_kind(cl, 3) == "add")
check("changed: context line 1 unmarked", find_kind(cl, 1) == nil)
check("changed: context line 4 unmarked", find_kind(cl, 4) == nil)
check("changed: total signs == 2", #cl == 2)

-- Pure deletion with no replacement -> a single delete marker anchored on the
-- new-side line that follows the removed content.
local ddel = table.concat({
  "@@ -1,3 +1,2 @@",
  " keep1",
  "-gone",
  " keep2",
}, "\n")
local cdel = diff.changed_lines(ddel)
check("delete: one sign", #cdel == 1)
check("delete: anchored on following new line 2", cdel[1].line == 2 and cdel[1].kind == "delete")

-- changedelete: more deletions than additions leaves a trailing delete marker.
local dcd = table.concat({
  "@@ -1,3 +1,1 @@",
  "-a",
  "-b",
  "+merged",
}, "\n")
local ccd = diff.changed_lines(dcd)
check("changedelete: addition at line 1 is a change", find_kind(ccd, 1) == "change")
check("changedelete: leftover deletion marked delete", find_kind(ccd, 2) == "delete")

-- Removed text rides along with the signs: the buffer holds the new side only,
-- so this is the only source for what the MR deleted.
local function find_sign(list, ln)
  for _, s in ipairs(list) do
    if s.line == ln then
      return s
    end
  end
end
check("removed text: change at 2 carries 'old2'", find_sign(cl, 2).removed[1] == "old2")
check("removed text: pure add carries none", find_sign(cl, 3).removed == nil)
check("removed text: delete marker carries 'gone'", find_sign(cdel, 2).removed[1] == "gone")
check(
  "removed text: change takes 'a', leftover delete keeps 'b'",
  find_sign(ccd, 1).removed[1] == "a"
    and #find_sign(ccd, 2).removed == 1
    and find_sign(ccd, 2).removed[1] == "b"
)

-- blocks(): contiguous runs of changed lines, one navigation target each.
local function spans(bs)
  local out = {}
  for _, b in ipairs(bs) do
    out[#out + 1] = ("%d-%d"):format(b.first, b.last)
  end
  return table.concat(out, " ")
end
check("blocks: adjacent change+add merge", spans(diff.blocks(cl)) == "2-3")
check("blocks: lone delete marker", spans(diff.blocks(cdel)) == "2-2")
check("blocks: change and its leftover delete merge", spans(diff.blocks(ccd)) == "1-2")
check("blocks: none for an empty sign list", #diff.blocks({}) == 0)
check("blocks: a one-line gap splits, touching lines do not", spans(diff.blocks({
  { line = 3, kind = "add" },
  { line = 4, kind = "add" },
  { line = 6, kind = "add" },
  { line = 20, kind = "delete" },
})) == "3-4 6-6 20-20")
check(
  "blocks: repeated line (delete on an added line) stays one block",
  spans(diff.blocks({ { line = 8, kind = "change" }, { line = 9, kind = "delete" } })) == "8-9"
)

-- hunks(): each hunk keeps its raw body and its new-side span, so a cursor line
-- can be matched to the hunk it belongs to.
local hs = diff.hunks(d)
check("hunks: one hunk", #hs == 1)
check("hunks: header kept", hs[1].header == "@@ -1,4 +1,5 @@")
check("hunks: body has all 6 lines", #hs[1].lines == 6)
check("hunks: spans new 1..5", hs[1].new_start == 1 and hs[1].new_last == 5)
check("hunk_at: line 3 hits the hunk", diff.hunk_at(hs, 3) == hs[1])
check("hunk_at: line 9 misses", diff.hunk_at(hs, 9) == nil)

local hs2 = diff.hunks(d2)
check("hunks: two hunks", #hs2 == 2)
check("hunks: second spans new 50..51", hs2[2].new_start == 50 and hs2[2].new_last == 51)
check("hunk_at: line 51 hits the second hunk", diff.hunk_at(hs2, 51) == hs2[2])
check("hunk_at: line 30 between hunks misses", diff.hunk_at(hs2, 30) == nil)

-- A deletion-only hunk collapses to the line the removed content sat in front of.
local hdel = diff.hunks(table.concat({ "@@ -1,2 +1,1 @@", " keep", "-gone" }, "\n"))
check("hunks: deletion-only spans new 1..1", hdel[1].new_start == 1 and hdel[1].new_last == 1)
check("hunk_at: the surviving line hits it", diff.hunk_at(hdel, 1) == hdel[1])

-- range_position: old side 2 ahead between the hunks, 1 ahead after them.
--   old: 1 a, 2 x, 3 y, 4 b, ..., 20 c, 21 d
--   new: 1 a, 2 b, ..., 18 c, 19 added, 20 d
local gitlab = require("glab-review.gitlab")
local drp = table.concat({
  "@@ -1,4 +1,2 @@",
  " a",
  "-x",
  "-y",
  " b",
  "@@ -20,2 +18,3 @@",
  " c",
  "+added",
  " d",
}, "\n")
local refs = { base_sha = "b", head_sha = "h", start_sha = "s" }
local sha = util.sha1("f.lua")
local function rp(l1, l2, old_path)
  return gitlab.range_position(refs, "f.lua", old_path, drp, l1, l2)
end

local outside = rp(5, 10)
check(
  "range: unchanged end outside hunks carries old_line",
  outside.old_line == 12 and outside.new_line == 10
)
check("range: start code extrapolated", outside.line_range.start.line_code == sha .. "_7_5")
check("range: end code extrapolated", outside.line_range["end"].line_code == sha .. "_12_10")

local ctx_end = rp(18, 20)
check("range: context end inside hunk carries old_line", ctx_end.old_line == 21)
check("range: context end code", ctx_end.line_range["end"].line_code == sha .. "_21_20")

local added_end = rp(2, 19)
check("range: added end has no old_line", added_end.old_line == nil and added_end.new_line == 19)
check(
  "range: added end code uses the old counter",
  added_end.line_range["end"].line_code == sha .. "_21_19"
)
check("range: start in first hunk", added_end.line_range.start.line_code == sha .. "_4_2")

check("range: old_path defaults to path", rp(5, 10).old_path == "f.lua")
check("range: rename keeps old_path", rp(5, 10, "old.lua").old_path == "old.lua")

if failures > 0 then
  io.write(("\n%d failure(s)\n"):format(failures))
  vim.cmd("cquit 1")
else
  io.write("\nall passed\n")
  vim.cmd("quit")
end
