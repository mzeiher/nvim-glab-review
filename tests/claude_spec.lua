-- Run with `make test`. Drives bin/glab-review against this nvim's own socket.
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
local repo = tmp .. "/repo"
vim.fn.mkdir(repo, "p")
vim.env.XDG_STATE_HOME = tmp .. "/state"
vim.env.CLAUDE_CODE_SESSION_ID = "session-one"
vim.env.CLAUDE_PID = "4001"

local claude = require("glab-review.claude")
local state = require("glab-review.state")
local store = require("glab-review.claude.store")
local text = require("glab-review.claude.text")
local view = require("glab-review.claude.view")

local function at(lines, line, code)
  local first, last, gone = view.locate(lines, { line = line, code = code })
  return ("%d-%d%s"):format(first, last, gone and " gone" or "")
end
check("unmoved code stays", at({ "a", "b", "c" }, 2, "b") == "2-2")
check("code that moved down is followed", at({ "x", "y", "a", "b" }, 2, "b") == "4-4")
check("code that moved up is followed", at({ "b", "x", "y" }, 3, "b") == "1-1")
check("the nearest copy wins", at({ "b", "x", "x", "b", "x" }, 5, "b") == "4-4")
check("a block must match as a whole", at({ "a", "x", "a", "b" }, 1, "a\nb") == "3-4")
check("changed code is reported gone", at({ "a", "z" }, 2, "b") == "2-2 gone")
check("gone past the end is clamped", at({ "a" }, 9, "b\nc") == "1-1 gone")
check("code is found in a file that shrank a lot", at({ "a", "b", "c" }, 480, "b") == "2-2")
check("wrap breaks between words", vim.deep_equal(text.wrap("aa bb cc", 5), { "aa bb", "cc" }))
check("wrap keeps empty lines", vim.deep_equal(text.wrap("a\n\nb", 5), { "a", "", "b" }))
local fenced = text.comments({ { iid = 1, path = "a", line = 1, code = "```", text = "t" } })
check("code holding a fence gets a longer one", fenced:find("````\n```\n````", 1, true) ~= nil)

local function git(...)
  local out = vim.system({ "git", ... }, { cwd = repo, text = true }):wait()
  assert(out.code == 0, out.stderr)
  return vim.trim(out.stdout)
end
git("init", "-q")
git("config", "user.email", "t@t")
git("config", "user.name", "t")
git("config", "commit.gpgsign", "false")
local f = assert(io.open(repo .. "/a.ts", "w"))
f:write("one\ntwo\nthree\nfour\n")
f:close()
f = assert(io.open(repo .. "/gone.ts", "w"))
f:write("gone\n")
f:close()
git("add", ".")
git("commit", "-qm", "c")
local head = git("rev-parse", "HEAD")
os.remove(repo .. "/gone.ts")

vim.cmd.cd(repo)
require("glab-review").setup({ keymaps = false })
local notes = {}
vim.notify = function(msg)
  notes[#notes + 1] = msg
end
local function noted(pattern)
  return vim.wait(2000, function()
    return table.concat(notes, "\n"):find(pattern, 1, true) ~= nil
  end, 10)
end
local answers = {}
vim.ui.input = function(_, done)
  done(table.remove(answers, 1))
end

-- The command calls back into this process, so wait without blocking it.
local function run(args, stdin, env)
  local out
  vim.system(
    vim.list_extend({ root .. "/bin/glab-review" }, args),
    { stdin = stdin, text = true, env = env },
    function(o)
      out = o
    end
  )
  vim.wait(8000, function()
    return out ~= nil
  end, 10)
  return out
end

local function project(url)
  git("config", "remote.origin.url", url)
  return store.project()
end
local same = "gitlab.com/group/sub/repo"
check(
  "an https remote names its project",
  project("https://user@gitlab.com/group/sub/repo.git") == same
)
check("an scp-style remote too", project("git@gitlab.com:group/sub/repo.git") == same)
check("an ssh remote too", project("ssh://git@gitlab.com/group/sub/repo") == same)

local function bundle(iid)
  return {
    mr = {
      iid = iid,
      title = "t",
      diff_refs = { base_sha = head, start_sha = head, head_sha = head },
    },
    discussions = {},
    changes = {
      {
        new_path = "a.ts",
        old_path = "a.ts",
        diff = "@@ -1,3 +1,4 @@\n one\n+two\n three\n four\n",
      },
      { new_path = "gone.ts", old_path = "gone.ts", deleted_file = true, diff = "" },
    },
  }
end
local loaded, load_opts = {}, nil
require("glab-review.stack").load = function(iid, opts)
  loaded[#loaded + 1] = iid
  load_opts = opts
end

claude.toggle_connection()
check("connecting needs a session", noted("no open Claude review") and not claude.connected())
check("commands need a session", run({ "pull" }).code == 1)
check(
  "a name cannot leave the state folder",
  run({ "start", "--name", "../x", "--mr", "7" }).code == 1
)
check("start opens a session", run({ "start", "--name", "topic", "--mr", "!7" }).code == 0)
check("goto without nvim fails", run({ "goto", "!7", "a.ts:2" }).code == 1)

project("https://gitlab.com/group/other.git")
claude.toggle_connection()
check("a session of another project is not offered", not claude.connected())
project("https://gitlab.com/group/sub/repo.git")
claude.toggle_connection()
check("the only session connects directly", claude.connected())
check("and loads its stack", vim.deep_equal(loaded, { 7 }))
check("a missing Claude side is reported", noted("Claude is not listening"))

require("glab-review.load").set(bundle(7))
vim.cmd.edit("a.ts")
local buf = vim.api.nvim_get_current_buf()
local function marks()
  local ns = vim.api.nvim_get_namespaces()["glab-review-claude"]
  return vim.tbl_map(function(m)
    return m[2] + 1
  end, vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, {}))
end

local function finding(over)
  return vim.tbl_extend("force", {
    path = "a.ts",
    line = 2,
    end_line = 3,
    severity = "blocker",
    title = "T",
    body = "B",
  }, over or {})
end
local function annotate(list)
  return run({ "annotate", "--mr", "7", "--head", head }, vim.json.encode(list))
end
local bad = annotate({ finding(), finding({ line = 4, end_line = 9 }) })
check(
  "a line past the end is refused",
  bad.code == 1 and bad.stderr:find("lines 1-4", 1, true) ~= nil
)
check("and nothing of that batch is added", #store.read("topic").findings == 0)
check("an unknown severity is refused", annotate({ finding({ severity = "huge" }) }).code == 1)
check("a missing file is refused", annotate({ finding({ path = "no.ts" }) }).code == 1)
check("a finding is added", annotate({ finding() }).code == 0)
check("and shows in nvim at once", vim.deep_equal(marks(), { 2, 3 }))

vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "zero" })
claude.refresh()
check("marks follow moved code", vim.deep_equal(marks(), { 3, 4 }))
vim.cmd("silent undo")

vim.api.nvim_win_set_cursor(0, { 1, 0 })
claude.step_finding(1)
check("next finding jumps there", vim.fn.line(".") == 2)
local id = store.read("topic").findings[1].id
answers = { "  " }
claude.judge("agreed")
check("judging without a comment is refused", store.read("topic").findings[1].status == "proposed")
check("and says why", noted("a comment is required"))
answers = { "valid" }
claude.judge("agreed")
check("agreeing is recorded", store.read("topic").findings[1].status == "agreed")
check("with its comment", store.read("topic").findings[1].note == "valid")
check("which shows under the finding", vim.tbl_contains(
  vim.tbl_map(function(m)
    return vim.inspect(m[4].virt_lines)
  end, vim.api.nvim_buf_get_extmarks(buf, vim.api.nvim_get_namespaces()["glab-review-claude"], 0, -1, { details = true })),
  function(lines)
    return lines:find("agreed: valid", 1, true) ~= nil
  end,
  { predicate = true }
))
check(
  "Claude reads the comment",
  run({ "findings" }).stdout:find('"note":"valid"', 1, true) ~= nil
)
check(
  "posted keeps the thread id",
  run({ "status", id, "posted", "--discussion", "abc" }).code == 0
    and store.read("topic").findings[1].discussion == "abc"
)
check(
  "Claude reads the status back",
  run({ "findings" }).stdout:find('"status":"posted"', 1, true) ~= nil
)
claude.judge("agreed")
check("judging does not take back posted", store.read("topic").findings[1].status == "posted")
check("posting keeps the comment", store.read("topic").findings[1].note == "valid")
check("and says why", noted("already posted"))
run({ "status", id, "resolved" })
check("a resolved finding leaves the view", #marks() == 0)

vim.api.nvim_win_set_cursor(0, { 1, 0 })
local shown = run({ "goto", "!7", "a.ts:3-4" })
check("goto moves an idle nvim", vim.wait(1000, function()
  return vim.fn.line(".") == 3
end, 10) and shown.stdout:find("shown", 1, true) ~= nil)

local missing = run({ "goto", "!7", "no/such.lua:3" })
check(
  "goto reports a file that is not there",
  missing.code == 1 and missing.stderr:find("no file", 1, true) ~= nil
)

vim.cmd("botright new")
vim.bo.buftype = "nofile"
local side_buf = vim.api.nvim_get_current_buf()
run({ "goto", "!7", "a.ts:2" })
vim.wait(1000, function()
  return vim.api.nvim_get_current_buf() == buf
end, 10)
check(
  "goto leaves a special window alone",
  vim.api.nvim_get_current_buf() == buf and vim.fn.bufwinid(side_buf) ~= -1
)
vim.api.nvim_buf_delete(side_buf, { force = true })

annotate({
  finding({ line = 2, end_line = 2, title = "A" }),
  finding({ line = 2, end_line = 2, title = "B" }),
  finding({ line = 4, end_line = 4, title = "C" }),
})
local function walk(dir)
  local visited = {}
  local echo = vim.api.nvim_echo
  vim.api.nvim_echo = function(chunks)
    visited[#visited + 1] = chunks[1][1]:match(": (.+)$")
  end
  for _ = 1, 3 do
    claude.step_finding(dir)
  end
  vim.api.nvim_echo = echo
  table.sort(visited)
  return table.concat(visited, ",")
end
vim.api.nvim_win_set_cursor(0, { 1, 0 })
check("stepping reaches every finding on a line", walk(1) == "A,B,C")
check("and backwards", walk(-1) == "A,B,C")
for _, item in ipairs(store.read("topic").findings) do
  run({ "status", item.id, "resolved" })
end
vim.api.nvim_win_set_cursor(0, { 3, 0 })

local float = vim.api.nvim_open_win(vim.api.nvim_create_buf(false, true), true, {
  relative = "editor",
  width = 5,
  height = 1,
  row = 1,
  col = 1,
})
local busy = run({ "goto", "!7", "a.ts:1" })
check("goto leaves a busy nvim alone", busy.stdout:find("busy", 1, true) ~= nil)
vim.api.nvim_win_close(float, true)
check("the cursor did not move", vim.fn.line(".") == 3)
claude.follow()
check("follow goes there afterwards", vim.fn.line(".") == 1)

local context = vim.json.decode(run({ "context" }).stdout)
check(
  "context says where the user is",
  context.iid == 7 and context.path == "a.ts" and context.line == 1
)

answers = { "why?" }
claude.comment(2, 3)
check("a comment is marked in the code", vim.deep_equal(marks(), { 2, 3 }))
local pulled = run({ "pull" }).stdout
check(
  "pull hands it over with its code",
  pulled:find("!7 a.ts:2-3", 1, true) ~= nil
    and pulled:find("two\nthree", 1, true) ~= nil
    and pulled:find("why?", 1, true) ~= nil
)
check("and only once", run({ "pull" }).stdout == "nothing queued\n")
check("a delivered comment leaves the view", #marks() == 0)

local with_threads = bundle(7)
local at_head = { new_path = "a.ts", new_line = 3, head_sha = head, base_sha = head }
local on_old_version =
  { old_path = "a.ts", old_line = 2, head_sha = ("1"):rep(40), base_sha = head }
local removed_line = { old_path = "a.ts", old_line = 2, head_sha = head, base_sha = head }
local before_rename =
  { old_path = "gone.ts", new_path = "renamed.ts", old_line = 1, head_sha = head, base_sha = head }
with_threads.discussions = {
  { id = "at-head", notes = { { id = 101, position = at_head } } },
  { id = "on-old-version", notes = { { id = 102, position = on_old_version } } },
  { id = "removed-line", notes = { { id = 103, position = removed_line } } },
  { id = "before-rename", notes = { { id = 104, position = before_rename } } },
}
table.insert(with_threads.changes, { new_path = "renamed.ts", old_path = "gone.ts", diff = "" })
table.insert(with_threads.changes, { new_path = "pushed-later.ts", old_path = "pushed-later.ts" })
require("glab-review.load").set(with_threads)
vim.api.nvim_win_set_cursor(0, { 1, 0 })
run({ "goto", "!7", "--discussion", "at-head" })
check(
  "goto a thread shows its line",
  vim.wait(1000, function()
    return vim.api.nvim_get_current_buf() == buf and vim.fn.line(".") == 3
  end, 10)
)
run({ "goto", "!7", "--discussion", "on-old-version" })
check(
  "goto an outdated thread shows it at its commit",
  vim.wait(3000, function()
    local name = ("glab-review://%s/a.ts"):format(head:sub(1, 8))
    return vim.api.nvim_buf_get_name(0) == name and vim.fn.line(".") == 2
  end, 10)
)
vim.api.nvim_set_current_buf(buf)
local busy_float = vim.api.nvim_open_win(vim.api.nvim_create_buf(false, true), true, {
  relative = "editor",
  width = 5,
  height = 1,
  row = 1,
  col = 1,
})
run({ "goto", "!7", "--discussion", "on-old-version" })
vim.api.nvim_win_close(busy_float, true)
claude.follow()
check(
  "follow shows an outdated thread too",
  vim.wait(3000, function()
    return vim.api.nvim_buf_get_name(0) == ("glab-review://%s/a.ts"):format(head:sub(1, 8))
  end, 10)
)
vim.api.nvim_set_current_buf(buf)
run({ "goto", "!7", "--discussion", "removed-line" })
check(
  "goto a thread on a removed line shows the base",
  vim.wait(1000, function()
    local name = ("glab-review://base/%s/a.ts"):format(head:sub(1, 8))
    return vim.api.nvim_buf_get_name(0) == name and vim.fn.line(".") == 2
  end, 10)
)
vim.api.nvim_set_current_buf(buf)
run({ "goto", "!7", "--discussion", "before-rename" })
check(
  "a removed line of a renamed file opens its base under the new name",
  vim.wait(1000, function()
    return vim.b.glab_review_base_path == "renamed.ts"
  end, 10)
)
local not_here = run({ "goto", "!7", "pushed-later.ts:1" })
check(
  "goto refuses a file of the MR missing from the checkout",
  not_here.code == 1 and not_here.stderr:find("pushed-later.ts in the checkout", 1, true) ~= nil
)
local no_thread = run({ "goto", "!7", "--discussion", "nope" })
check(
  "goto reports a thread that is not there",
  no_thread.code == 1 and no_thread.stderr:find("no inline thread nope", 1, true) ~= nil
)
vim.api.nvim_set_current_buf(buf)
require("glab-review.load").set(bundle(7))

local lines, watcher = {}, nil
watcher = vim.system({ root .. "/bin/glab-review", "watch" }, {
  stdout = function(_, chunk)
    for line in (chunk or ""):gmatch("[^\n]+") do
      lines[#lines + 1] = vim.json.decode(line)
    end
  end,
})
local function received(n)
  return vim.wait(3000, function()
    return #lines == n
  end, 10)
end
check(
  "the watcher announces itself",
  vim.wait(3000, function()
    return store.has_listener("topic")
  end, 10)
)

answers = { "first", "second" }
claude.comment(1)
claude.comment(4)
check("queued comments wait", not vim.wait(800, function()
  return #lines > 0
end, 10))
claude.send()
check(
  "send delivers them as one message",
  received(1)
    and lines[1].kind == "comments"
    and lines[1].text:find("first", 1, true) ~= nil
    and lines[1].text:find("second", 1, true) ~= nil
)

check("what is on its way is not pulled too", run({ "pull" }).stdout == "nothing queued\n")
run(vim.list_extend({ "ack", "topic", "returned" }, lines[1].ids))
check("comments Claude did not take are queued again", #marks() == 2)
claude.send()
check("and can be sent again", received(2))
run(vim.list_extend({ "ack", "topic", "delivered" }, lines[2].ids))
check("delivered ones are gone", #marks() == 0)
check("and not sent twice", not vim.wait(800, function()
  return #lines > 2
end, 10))

vim.env.CLAUDE_CODE_SESSION_ID = "after-clear"
check("a /clear keeps the session", run({ "findings" }).code == 0)

answers = { "what is this?" }
claude.ask(2)
check(
  "a question is delivered",
  received(3)
    and lines[3].kind == "ask"
    and lines[3].text:find("Question: what is this?", 1, true) ~= nil
)
check("with the change around it", lines[3].text:find("+two", 1, true) ~= nil)
run({ "answer", lines[3].session, lines[3].ids[1] }, "because")
check(
  "the answer shows in the float",
  table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n"):find("because", 1, true) ~= nil
)
vim.cmd.close()

check(
  "another Claude session has no access",
  run({ "pull" }, nil, { CLAUDE_CODE_SESSION_ID = "other", CLAUDE_PID = "4002" }).code == 1
)
local windows, gone_shown = #vim.api.nvim_list_wins(), 0
for _ = 1, 3 do
  run({ "goto", "!7", "./gone.ts:1" })
  if vim.wait(1000, function()
    return vim.b.glab_review_base_path == "gone.ts"
  end, 10) then
    gone_shown = gone_shown + 1
  end
  run({ "goto", "!7", "./a.ts:1" })
  vim.wait(1000, function()
    return vim.api.nvim_get_current_buf() == buf
  end, 10)
end
check("goto shows a deleted file as it was", gone_shown == 3)
check(
  "deleted and other files share a window",
  vim.api.nvim_get_current_buf() == buf and #vim.api.nvim_list_wins() == windows
)

annotate({ finding({ path = "./a.ts", line = 1, end_line = 1, title = "D" }) })
check("a ./ path finds its file", vim.deep_equal(marks(), { 1 }))
vim.api.nvim_win_set_cursor(0, { 1, 0 })
require("glab-review.split").open()
vim.cmd.wincmd("h")
notes = {}
claude.judge("rejected")
check("the old side has no finding to judge", noted("no finding under the cursor"))
require("glab-review.split").close()

local elsewhere = run({ "goto", "!9", "a.ts:1" })
check("another MR is a switch, not shown", elsewhere.stdout:find("switching to !9", 1, true) ~= nil)
vim.wait(1000, function()
  return loaded[#loaded] == 9
end, 10)
float = vim.api.nvim_open_win(vim.api.nvim_create_buf(false, true), true, {
  relative = "editor",
  width = 5,
  height = 1,
  row = 1,
  col = 1,
})
check("a user busy by then is not switched", load_opts.may_switch() == false)
vim.api.nvim_win_close(float, true)
check("and may be once idle", load_opts.may_switch() == true)

local loads = #loaded
run({ "goto", "!9", "renamed-since.ts:1" })
vim.wait(1000, function()
  return #loaded > loads
end, 10)
notes = {}
require("glab-review.load").set(bundle(9))
load_opts.after()
check("a file gone after a switch is reported", noted("!9 has no file renamed-since.ts"))
check("not as a git error", not table.concat(notes, "\n"):find("fatal", 1, true))
require("glab-review.load").set(bundle(7))

vim.env.CLAUDE_CODE_SESSION_ID = "resumed"
run({ "findings" })
vim.env.CLAUDE_PID = "4003"
check("a restart keeps the session", run({ "findings" }).code == 0)
vim.env.CLAUDE_CODE_SESSION_ID = "cleared-again"
check("and so does a /clear after it", run({ "findings" }).code == 0)

local socket = tmp .. "/stuck"
local stuck = vim.system({ "nvim", "--headless", "-u", "NONE", "--listen", socket })
vim.wait(3000, function()
  return vim.uv.fs_stat(socket) ~= nil
end, 10)
stuck:kill("sigstop")
store.set_address("topic", socket)
local unanswered = run({ "context" })
check(
  "a suspended nvim is reported",
  unanswered.code == 1 and unanswered.stderr:find("does not answer", 1, true) ~= nil
)
local last_finding = store.read("topic").findings[5].id
check("and does not fail what was stored", run({ "status", last_finding, "resolved" }).code == 0)
stuck:kill("sigkill")
store.set_address("topic", vim.v.servername)

answers = { "later" }
claude.ask(1)
local discuss = vim.fn.maparg("c", "n", false, true).callback

check("end closes the session", run({ "end" }).code == 0)
check("the watcher stops with it", watcher:wait(3000).code == 0)
check("an ended session is not offered", #store.sessions() == 0)
claude.disconnect()
check("disconnect clears the view", #marks() == 0 and not claude.connected())
check("and withdraws the address", store.address("topic") == nil)
notes = {}
check("a float that outlived it does no harm", pcall(discuss) and noted("not connected"))

vim.env.CLAUDE_CODE_SESSION_ID = "session-two"
run({ "start", "--name", "topic", "--mr", "7" })
check("reopening a topic keeps its findings", #store.read("topic").findings == 5)

vim.fn.delete(tmp, "rf")
if failures > 0 then
  io.write(("\n%d failure(s)\n"):format(failures))
  vim.cmd("cquit 1")
end
io.write("\nall passed\n")
vim.cmd("quitall!")
