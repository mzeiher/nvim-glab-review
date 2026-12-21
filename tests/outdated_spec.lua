local root = vim.uv.cwd()
package.path = ("%s/lua/?.lua;%s/lua/?/init.lua;"):format(root, root) .. package.path

local failures = 0
local function check(name, cond)
  io.write((cond and "ok   - " or "FAIL - ") .. name .. "\n")
  if not cond then
    failures = failures + 1
  end
end

local tmp = vim.fn.tempname()
local origin, repo = tmp .. "/origin", tmp .. "/repo"
vim.fn.mkdir(origin, "p")

local function git(dir, ...)
  local out = vim.system({ "git", ... }, { cwd = dir, text = true }):wait()
  assert(out.code == 0, out.stderr)
  return vim.trim(out.stdout)
end
local function write(dir, path, text)
  vim.fn.mkdir(vim.fs.dirname(dir .. "/" .. path), "p")
  local f = assert(io.open(dir .. "/" .. path, "w"))
  f:write(text)
  f:close()
end
local function commit(dir)
  git(dir, "add", "-A")
  git(dir, "commit", "-qm", "c")
  return git(dir, "rev-parse", "HEAD")
end

git(origin, "init", "-q", "-b", "main")
git(origin, "config", "user.email", "t@t")
git(origin, "config", "user.name", "t")
git(origin, "config", "commit.gpgsign", "false")
git(origin, "config", "uploadpack.allowAnySHA1InWant", "true")
write(origin, "README", "base one\nbase two\n")
local base = commit(origin)
local same = "s1\ns2\ns3\ns4\ns5\n"
local edited = "e1\ne2\ne3\ne4\ne5\ne6\ne7\ne8\n"
write(origin, "m/1_same/up.sql", same)
write(origin, "m/1_edit/up.sql", edited)
local old_head = commit(origin)
git(origin, "mv", "m/1_same", "m/2_same")
git(origin, "mv", "m/1_edit", "m/2_edit")
write(origin, "m/2_edit/up.sql", edited .. "e9\n")
local head = commit(origin)
git(origin, "switch", "-q", "-c", "elsewhere", base)
write(origin, "only-remote.txt", "remote one\nremote two\n")
local remote_only = commit(origin)
git(origin, "switch", "-q", "main")

local out = vim
  .system({ "git", "clone", "-q", "--single-branch", "-b", "main", "file://" .. origin, repo })
  :wait()
assert(out.code == 0, out.stderr)
check(
  "the rig lacks the remote-only commit",
  vim.system({ "git", "cat-file", "-e", remote_only }, { cwd = repo }):wait().code ~= 0
)

local api_sha = ("f"):rep(40)
local glab = tmp .. "/glab"
write(
  tmp,
  "glab",
  ([[#!/bin/sh
case "$*" in
  *ref=%s*) printf 'from api\n' ;;
  *) echo "404 File Not Found" >&2; exit 1 ;;
esac
]]):format(api_sha)
)
vim.uv.fs_chmod(glab, tonumber("755", 8))

vim.cmd.cd(repo)
require("glab-review").setup({ keymaps = false, glab_cmd = glab })
local notes = {}
vim.notify = function(msg)
  notes[#notes + 1] = msg
end
local function noted(pattern)
  return vim.wait(3000, function()
    return table.concat(notes, "\n"):find(pattern, 1, true) ~= nil
  end, 10)
end

local note_ids = 0
local function thread(id, position)
  local p = vim.tbl_extend("keep", position, { base_sha = base, head_sha = old_head })
  note_ids = note_ids + 1
  local note = { id = note_ids, body = id, author = { username = "u" }, position = p }
  return { id = id, notes = { note } }
end
local discussions = {
  thread("renamed", { new_path = "m/1_same/up.sql", old_path = "m/1_same/up.sql", new_line = 3 }),
  thread("edited", { new_path = "m/1_edit/up.sql", old_path = "m/1_edit/up.sql", new_line = 2 }),
  thread("removed", { old_path = "README", new_path = "README", old_line = 2 }),
  thread("current", { new_path = "m/2_edit/up.sql", new_line = 9, head_sha = head }),
  thread("fetched", { new_path = "only-remote.txt", new_line = 2, head_sha = remote_only }),
  thread("api", { new_path = "x.txt", new_line = 1, head_sha = api_sha }),
  thread("nowhere", { new_path = "x.txt", new_line = 1, head_sha = ("e"):rep(40) }),
}
local state = require("glab-review.state")
require("glab-review.load").set({
  mr = { iid = 1, diff_refs = { base_sha = base, start_sha = base, head_sha = head } },
  discussions = discussions,
})

local function ids(list)
  return table.concat(
    vim.tbl_map(function(item)
      return item.discussion.id .. "@" .. item.line
    end, list),
    ","
  )
end
check(
  "an exact rename puts the thread on the renamed file",
  ids(state.inline_for_path("m/2_same/up.sql")) == "renamed@3"
)
check("nothing stays on the old name", #state.inline_for_path("m/1_same/up.sql") == 0)
check(
  "a thread at the head stays put",
  ids(state.inline_for_path("m/2_edit/up.sql")) == "current@9"
)
check(
  "an edited file's thread is outdated",
  ids(state.outdated_at(old_head, "m/1_edit/up.sql")) == "edited@2"
)
check("and not on the current file", #state.inline_for_path("m/1_edit/up.sql") == 0)
check("an old-side thread reads at its base", ids(state.outdated_at(base, "README")) == "removed@2")
check("a thread is found by its id", state.thread("edited").sha == old_head)

local picker = require("glab-review.picker")
local function open(id)
  notes = {}
  picker.jump_to_outdated(state.thread(id))
  vim.wait(3000, function()
    local said = table.concat(notes, "\n")
    return said:find("outdated thread", 1, true) or said:find("not available", 1, true)
  end, 10)
  return vim.api.nvim_buf_get_lines(0, 0, -1, false)
end
local function shown_as(sha, path)
  return vim.api.nvim_buf_get_name(0) == ("glab-review://%s/%s"):format(sha:sub(1, 8), path)
end

local lines = open("edited")
check("an outdated thread opens its file at its commit", shown_as(old_head, "m/1_edit/up.sql"))
check("with the text of that commit", table.concat(lines, "\n") .. "\n" == edited)
check("on its line", vim.fn.line(".") == 2)
check("read-only", not vim.bo.modifiable)
check("it says where the file is now", noted("the file is now m/2_edit/up.sql"))
check("and says nothing of git", not table.concat(notes, "\n"):find("fatal", 1, true))
local inline_ns = vim.api.nvim_get_namespaces()["glab-review-inline"]
local signs = vim.api.nvim_buf_get_extmarks(0, inline_ns, 0, -1, { details = true })
check(
  "its sign marks it outdated",
  #signs == 1 and signs[1][2] == 1 and vim.trim(signs[1][4].sign_text) == "⚠"
)
local here = require("glab-review.inline").threads_in(0)
check("a reply at the cursor finds it", ids(here) == "edited@2")

lines = open("removed")
check("an old-side thread opens the base", shown_as(base, "README") and lines[2] == "base two")

lines = open("fetched")
check("a missing commit is fetched", shown_as(remote_only, "only-remote.txt"))
check("and read", lines[2] == "remote two" and vim.fn.line(".") == 2)

lines = open("api")
check(
  "a commit git cannot get is read from GitLab",
  shown_as(api_sha, "x.txt") and lines[1] == "from api"
)

local nowhere = vim.api.nvim_get_current_buf()
open("nowhere")
check("a commit nobody has is reported", noted("x.txt at eeeeeeee is not available"))
check("and nothing opens", vim.api.nvim_get_current_buf() == nowhere)

local stays = vim.api.nvim_get_current_buf()
notes = {}
picker.jump_to_outdated(state.thread("edited"), function()
  return false
end)
vim.wait(500)
check("a user busy by then keeps the window", vim.api.nvim_get_current_buf() == stays)

local asked_from = vim.api.nvim_get_current_win()
notes = {}
picker.jump_to_outdated(state.thread("edited"))
vim.cmd("new")
noted("outdated thread")
check(
  "it opens in the window it was asked from",
  vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(asked_from))
      == ("glab-review://%s/m/1_edit/up.sql"):format(old_head:sub(1, 8))
    and vim.api.nvim_buf_get_name(0) == ""
)
vim.cmd("close")

vim.cmd.edit(repo .. "/README")
require("glab-review.split").open()
notes = {}
picker.jump_to_outdated(state.thread("edited"))
noted("outdated thread")
check(
  "an open split is left, not diffed against",
  not vim.wo.diff and #vim.api.nvim_tabpage_list_wins(0) == 1
)

state.set_hide_resolved(true)
state.thread("edited").discussion.resolved = true
check(
  "the resolved filter hides outdated threads",
  #state.outdated_at(old_head, "m/1_edit/up.sql") == 0
)
state.set_hide_resolved(false)

vim.fn.delete(tmp, "rf")
if failures > 0 then
  io.write(("\n%d failure(s)\n"):format(failures))
  vim.cmd("cquit 1")
end
io.write("\nall passed\n")
vim.cmd("quitall!")
