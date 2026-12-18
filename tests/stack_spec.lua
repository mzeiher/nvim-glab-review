-- Run with `make test`. Uses a throwaway git repo and a stand-in for glab.
local root = vim.uv.cwd()
package.path = ("%s/lua/?.lua;%s/lua/?/init.lua;"):format(root, root) .. package.path

local failures = 0
local function check(name, cond)
  io.write((cond and "ok   - " or "FAIL - ") .. name .. "\n")
  if not cond then
    failures = failures + 1
  end
end

local stack = require("glab-review.stack")
local state = require("glab-review.state")

local function mr(iid, source, target)
  return { iid = iid, source_branch = source, target_branch = target, title = "MR " .. iid }
end
local function iids(list)
  return table.concat(
    vim.tbl_map(function(m)
      return m.iid
    end, list or {}),
    ","
  )
end

local open = { mr(3, "c", "b"), mr(1, "a", "main"), mr(9, "x", "main"), mr(2, "b", "a") }
check("chain from the middle is bottom first", iids((stack.chain(open, 2))) == "1,2,3")
check("chain from the top is the same", iids((stack.chain(open, 3))) == "1,2,3")
check("a lone MR is a stack of one", iids((stack.chain(open, 9))) == "9")
check("an MR that is not open has no chain", stack.chain(open, 404) == nil)

local forked = { mr(1, "a", "main"), mr(2, "b", "a"), mr(3, "c", "a"), mr(4, "d", "c") }
local below_fork, forks = stack.chain(forked, 1)
check("chain stops below a fork", iids(below_fork) == "1")
check("the branches of the fork are reported", iids(forks) == "2,3")
check("starting above the fork follows that branch", iids((stack.chain(forked, 4))) == "1,3,4")
check(
  "branches that target each other end the walk",
  iids((stack.chain({ mr(1, "a", "b"), mr(2, "b", "a") }, 1))) == "2,1"
)

local release = { mr(50, "main", "production"), mr(1, "a", "main"), mr(2, "b", "a") }
check("the release MR is not below the stacks", iids((stack.chain(release, 2, "main"))) == "1,2")
local on_release, release_forks = stack.chain(release, 50, "main")
check("and nothing is above it", iids(on_release) == "50" and #release_forks == 0)
local from_fork =
  vim.tbl_extend("force", mr(5, "a", "main"), { source_project_id = 8, target_project_id = 9 })
check(
  "a fork's branch of the same name is no parent",
  iids((stack.chain({ from_fork, mr(2, "b", "a") }, 2))) == "2"
)

local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp .. "/api", "p")
local repo, origin = tmp .. "/repo", tmp .. "/origin"
local function sh(cwd, ...)
  local out = vim.system({ ... }, { cwd = cwd, text = true }):wait()
  assert(out.code == 0, table.concat({ ... }, " ") .. ": " .. out.stderr)
  return vim.trim(out.stdout)
end
local function write(path, text)
  local f = assert(io.open(path, "w"))
  f:write(text)
  f:close()
end

sh(tmp, "git", "init", "-q", "-b", "main", origin)
for _, kv in ipairs({ { "user.email", "t@t" }, { "user.name", "t" }, { "commit.gpgsign", "false" } }) do
  sh(origin, "git", "config", kv[1], kv[2])
end
local function commit(files)
  for path, text in pairs(files) do
    if text then
      write(origin .. "/" .. path, text)
    else
      os.remove(origin .. "/" .. path)
    end
  end
  sh(origin, "git", "add", "-A")
  sh(origin, "git", "commit", "-qm", "c")
  return sh(origin, "git", "rev-parse", "HEAD")
end
local base = commit({ ["a.ts"] = "a1\na2\n", ["old.ts"] = "old\n" })
local head1 = commit({ ["a.ts"] = "a1\nmr1\na2\n", ["only1.ts"] = "x\n" })
local head2 = commit({
  ["a.ts"] = "a1\nmr1\nmr2\na2\n",
  ["only1.ts"] = false,
  ["old.ts"] = false,
  ["b.ts"] = "b\n",
})
local head3 = commit({ ["b.ts"] = "b\nmr3\n" })
sh(origin, "git", "update-ref", "refs/merge-requests/3/head", head3)
sh(origin, "git", "update-ref", "refs/merge-requests/1/head", head1)
sh(origin, "git", "update-ref", "refs/merge-requests/2/head", head2)
sh(origin, "git", "reset", "-q", "--hard", base)
sh(tmp, "git", "clone", "-q", origin, repo)

local function respond(name, value)
  write(tmp .. "/api/" .. name, vim.json.encode(value))
end
local mr1 = vim.tbl_extend("force", mr(1, "a", "main"), { sha = head1 })
local mr2 = vim.tbl_extend("force", mr(2, "b", "a"), { sha = head2 })
local mr3 = vim.tbl_extend("force", mr(3, "c", "b"), { sha = head3 })
respond("merge_requests", { mr2, mr3, mr1 })
respond(":fullpath", { default_branch = "main" })
respond(
  "1",
  vim.tbl_extend(
    "force",
    mr1,
    { diff_refs = { base_sha = base, start_sha = base, head_sha = head1 } }
  )
)
respond(
  "2",
  vim.tbl_extend(
    "force",
    mr2,
    { diff_refs = { base_sha = head1, start_sha = head1, head_sha = head2 } }
  )
)
respond(
  "3",
  vim.tbl_extend(
    "force",
    mr3,
    { diff_refs = { base_sha = head2, start_sha = head2, head_sha = head3 } }
  )
)
respond("3.diffs", { { new_path = "b.ts", old_path = "b.ts", diff = "@@ -1 +1,2 @@\n b\n+mr3\n" } })
respond("1.diffs", {
  { new_path = "a.ts", old_path = "a.ts", diff = "@@ -1,2 +1,3 @@\n a1\n+mr1\n a2\n" },
  { new_path = "only1.ts", old_path = "only1.ts", new_file = true, diff = "@@ -0,0 +1 @@\n+x\n" },
})
respond("2.diffs", {
  { new_path = "old.ts", old_path = "old.ts", deleted_file = true, diff = "@@ -1 +0,0 @@\n-old\n" },
  { new_path = "b.ts", old_path = "b.ts", new_file = true, diff = "@@ -0,0 +1 @@\n+b\n" },
  { new_path = "a.ts", old_path = "a.ts", diff = "@@ -1,3 +1,4 @@\n a1\n mr1\n+mr2\n a2\n" },
})
write(
  tmp .. "/glab",
  ([[#!/bin/sh
path=${2%%%%\?*}
case "$path" in
  */merge_requests) f=merge_requests ;;
  */diffs) p=${path%%/diffs}; f=${p##*/}.diffs ;;
  */discussions|*/draft_notes) echo '[]'; exit ;;
  *) f=${path##*/} ;;
esac
cat "%s/api/$f"
]]):format(tmp)
)
sh(tmp, "chmod", "+x", tmp .. "/glab")

vim.cmd.cd(repo)
require("glab-review").setup({ glab_cmd = tmp .. "/glab", keymaps = false })
local notes = {}
vim.notify = function(msg)
  notes[#notes + 1] = msg
end
local function noted(pattern)
  return table.concat(notes, "\n"):find(pattern, 1, true) ~= nil
end
local function shows(iid)
  return vim.wait(8000, function()
    return state.get() and state.get().mr.iid == iid and noted(("MR %d"):format(iid))
  end, 20)
end
local function head()
  return sh(repo, "git", "rev-parse", "HEAD")
end
local function current_file()
  return vim.fn.fnamemodify(vim.api.nvim_buf_get_name(0), ":t")
end
local function signs(buf)
  local ns = vim.api.nvim_get_namespaces()["glab-review-changes"]
  return vim.tbl_map(function(m)
    return m[2] + 1
  end, vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, {}))
end

stack.load(1)
check("loading shows the MR", shows(1))
check("its head is checked out", head() == head1)
check(
  "the first changed file opens on its change",
  current_file() == "a.ts" and vim.fn.line(".") == 2
)
local a = vim.api.nvim_get_current_buf()
check("change marks belong to MR 1", vim.deep_equal(signs(a), { 2 }))

vim.cmd.split("only1.ts")
local only1 = vim.api.nvim_get_current_buf()
vim.cmd.wincmd("p")
notes = {}
stack.step(1)
check("stepping up shows MR 2", shows(2))
check("its head is checked out too", head() == head2)
check("an open buffer gets the new text", vim.api.nvim_buf_get_lines(a, 2, 3, false)[1] == "mr2")
check("marks of MR 1 are gone", vim.deep_equal(signs(a), { 3 }))
check("the cursor stays in a file MR 2 changes too", current_file() == "a.ts")
check("the buffer of a file MR 2 lacks is closed", not vim.api.nvim_buf_is_valid(only1))
check("a clean stack has no rebase warning", not noted("needs a rebase"))

require("glab-review.split").open()
check(
  "side by side opens a second diff window",
  vim.wo.diff and #vim.api.nvim_tabpage_list_wins(0) == 3
)
vim.cmd.wincmd("h")
check(
  "the left side is the version before the MR",
  vim.api.nvim_buf_get_lines(0, 0, -1, false)[3] == "a2"
)
vim.cmd.wincmd("l")
require("glab-review.split").toggle()
check("toggling closes it", not vim.wo.diff)

require("glab-review.split").show_base("old.ts")
check("a deleted file opens as it was", vim.api.nvim_buf_get_lines(0, 0, -1, false)[1] == "old")
notes = {}
stack.step(1)
check("switching leaves the old version of a file", shows(3) and current_file() == "b.ts")

notes = {}
stack.step(1)
check("the top is the top", vim.wait(1000, function()
  return noted("already at the top")
end, 20) and head() == head3)

notes = {}
stack.step(-1)
stack.step(-1)
check("two quick steps move two MRs", shows(1) and head() == head1)
notes = {}
stack.step(1)
shows(2)
vim.cmd.edit("a.ts")

require("glab-review.split").open()
vim.cmd.wincmd("h")
vim.cmd.only()
notes = {}
stack.step(1)
check("a switch works with only the old side left open", shows(3) and head() == head3)
local sides = {}
for _, win in ipairs(vim.api.nvim_list_wins()) do
  if vim.wo[win].diff then
    sides[#sides + 1] = vim.b[vim.api.nvim_win_get_buf(win)].glab_review_base_path or "code"
  end
end
table.sort(sides)
check("and compares the new MR's file", table.concat(sides, ",") == "b.ts,code")
notes = {}
stack.step(-1)
shows(2)
vim.cmd.edit("a.ts")

local overview = require("glab-review.overview")
overview.open()
local overview_buf = vim.api.nvim_get_current_buf()
vim.bo[overview_buf].modified = true
notes = {}
stack.step(1)
check("unsaved overview text stops a switch", vim.wait(3000, function()
  return noted("unsaved text")
end, 20) and head() == head2)
vim.bo[overview_buf].modified = false
vim.cmd.close()

write(repo .. "/a.ts", "local edit\n")
vim.cmd("silent! checktime")
notes = {}
stack.step(-1)
check(
  "a local change git would lose stops the switch",
  vim.wait(5000, function()
    return noted("could not switch to !1")
  end, 20)
)
check("and leaves MR 2 in place", head() == head2 and state.get().mr.iid == 2)
sh(repo, "git", "checkout", "-q", "--", "a.ts")

notes = {}
stack.switch(1)
stack.switch(2)
stack.switch(1)
check("of overlapping switches the latest wins", shows(1) and head() == head1)

sh(repo, "git", "switch", "-q", "-c", "a")
require("glab-review.picker").pick_mr = function(_, on_select)
  on_select(1)
end
notes = {}
require("glab-review").sync()
vim.wait(5000, function()
  return noted("loaded ")
end, 20)
local pushed = vim.deepcopy(mr1)
pushed.diff_refs = { base_sha = base, start_sha = base, head_sha = head2 }
respond("1", pushed)
require("glab-review").reload()
vim.wait(5000, function()
  return state.get().diff_refs.head_sha == head2
end, 20)
vim.wait(300)
check("after a sync, new commits are loaded", state.get().diff_refs.head_sha == head2)
check(
  "and the branch stays checked out",
  vim.trim(sh(repo, "git", "branch", "--show-current") or "") == "a" and head() == head1
)

local rebased = vim.deepcopy(mr2)
rebased.diff_refs = { base_sha = base, start_sha = base, head_sha = head2 }
respond("2", rebased)
notes = {}
stack.load(2)
check(
  "an MR not based on the one below is flagged",
  vim.wait(8000, function()
    return noted("not based on the head of !1")
  end, 20)
)

sh(origin, "git", "reset", "-q", "--hard", head1)
local head1b = commit({ ["a.ts"] = "a1\nmr1\nmr1b\na2\n" })
sh(origin, "git", "update-ref", "refs/merge-requests/1/head", head1b)
local function mr1_at(sha)
  local out = vim.deepcopy(mr1)
  out.diff_refs = sha and { base_sha = base, start_sha = base, head_sha = sha } or nil
  respond("1", out)
end
local function settled()
  return vim.wait(8000, function()
    return not stack.is_switching()
  end, 20)
end

mr1_at(head1)
stack.load(1)
settled()
vim.cmd.edit("old.ts")
mr1_at(head1b)
require("glab-review").reload()
vim.wait(5000, function()
  return head() == head1b
end, 20)
settled()
check("new commits are checked out", head() == head1b)
check("and the file being read stays", current_file() == "old.ts")

vim.cmd.edit("a.ts")
require("glab-review.split").open()
overview.open()
notes = {}
stack.step(1)
shows(2)
settled()
local diffs = vim.tbl_filter(function(win)
  return vim.wo[win].diff
end, vim.api.nvim_list_wins())
check("side by side survives a switch from the overview", #diffs == 2)
check("and the overview keeps the focus", vim.api.nvim_get_current_buf() == overview_buf)
vim.cmd.close()
require("glab-review.split").close()

stack.load(1)
stack.forget()
settled()
check("forgetting the stack stops a load", head() == head2 and not stack.has(1))

notes = {}
stack.load(1)
stack.load(3)
stack.step(-1)
check(
  "a step waits for a stack that is loading",
  vim.wait(1000, function()
    return noted("still loading")
  end, 10)
)
check("which then shows", shows(3) and settled() and head() == head3)
check("the load it replaced never does", not noted("MR 1"))

mr1_at(nil)
stack.load(3)
settled()
vim.wait(1000)
notes = {}
stack.step(-1)
check("an MR above one without a diff shows", shows(2) and settled())
check("without an error", not noted("could not switch"))

mr1_at(head1)
stack.load(1)
settled()
mr1_at(head1b)
local hook = repo .. "/.git/hooks/post-checkout"
vim.fn.mkdir(vim.fs.dirname(hook), "p")
write(hook, "#!/bin/sh\nsleep 1\n")
sh(repo, "chmod", "+x", hook)
stack.step(1)
require("glab-review").reload()
settled()
vim.wait(500)
check("a reload does not undo a switch", head() == head2 and state.get().mr.iid == 2)

vim.fn.delete(tmp, "rf")
if failures > 0 then
  io.write(("\n%d failure(s)\n"):format(failures))
  vim.cmd("cquit 1")
end
io.write("\nall passed\n")
vim.cmd("quitall!")
