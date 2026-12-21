local diff = require("glab-review.diff")
local state = require("glab-review.state")
local store = require("glab-review.claude.store")
local text = require("glab-review.claude.text")
local util = require("glab-review.util")
local view = require("glab-review.claude.view")

local M = {}

-- Claude may move the cursor only once nothing was typed for this long.
local IDLE_MS = 3000
local CONTEXT_LINES = 30
local VISIBLE = { proposed = true, agreed = true, posted = true }

local augroup = vim.api.nvim_create_augroup("glab-review-claude", { clear = true })
local key_ns = vim.api.nvim_create_namespace("glab-review-claude-keys")

local session
local data = { findings = {}, comments = {}, asks = {} }
local last_key = 0
local waiting
local open_asks = {}
local stepped_to

function M.connected()
  return session ~= nil
end

local function is_queued(c)
  return not c.send and not c.delivered
end

local function of_mr(list, iid, keep)
  return vim.tbl_filter(function(item)
    return item.iid == iid and keep(item)
  end, list)
end

local function shown_findings()
  local cur = state.get()
  return cur and of_mr(data.findings, cur.mr.iid, function(f)
    return VISIBLE[f.status]
  end) or {}
end

function M.refresh()
  local cur = state.get()
  view.render({
    findings = shown_findings(),
    comments = cur and of_mr(data.comments, cur.mr.iid, is_queued) or {},
  })
end

local function require_connection()
  if not session then
    util.notify("not connected to a Claude review — :GlabReviewClaude connects")
  end
  return session ~= nil
end

-- A prompt or float can outlive the connection. Returns whether it was saved.
local function record(event)
  if not require_connection() then
    return false
  end
  store.append(session, "nvim", event)
  M.reload()
  return true
end

local function show_answer(ask)
  local title = text.location(ask)
  local body = ("**%s**\n\n%s"):format(ask.text, ask.answer or "_asking Claude…_")
  local buf = open_asks[ask.id]
  if buf and vim.api.nvim_buf_is_valid(buf) then
    view.set_float(buf, body)
    return
  end
  open_asks[ask.id] = view.float(title, body, {
    hint = " q close · c discuss in the main conversation ",
    map = {
      c = function()
        vim.cmd.close()
        local is_queued_now = record({
          op = "comment",
          id = store.new_id("c"),
          iid = ask.iid,
          path = ask.path,
          side = ask.side,
          line = ask.line,
          end_line = ask.end_line,
          code = ask.code,
          text = ask.text,
        })
        if is_queued_now then
          util.notify("queued for Claude")
        end
      end,
    },
  })
end

function M.reload()
  local before = {}
  for _, a in ipairs(data.asks) do
    before[a.id] = a
  end
  data = store.read(session)
  for _, a in ipairs(data.asks) do
    if a.answer and before[a.id] and not before[a.id].answer then
      local buf = open_asks[a.id]
      if buf and vim.api.nvim_buf_is_valid(buf) then
        show_answer(a)
      else
        util.notify("Claude answered — :GlabReviewClaudeAnswer shows it")
      end
    end
  end
  M.refresh()
end

function M.disconnect()
  if store.address(session) == vim.v.servername then
    store.set_address(session, nil)
  end
  vim.api.nvim_clear_autocmds({ group = augroup })
  vim.on_key(nil, key_ns)
  local name = session
  session, waiting = nil, nil
  data = { findings = {}, comments = {}, asks = {} }
  M.refresh()
  util.notify("disconnected from " .. name)
end

local function attach(s)
  session = s.name
  store.set_address(session, vim.v.servername)
  vim.on_key(function(_, typed)
    if typed and typed ~= "" then
      last_key = vim.uv.now()
    end
  end, key_ns)
  vim.api.nvim_create_autocmd({ "BufReadPost", "BufWinEnter" }, {
    group = augroup,
    callback = vim.schedule_wrap(M.refresh),
  })
  vim.api.nvim_create_autocmd("VimLeavePre", { group = augroup, callback = M.disconnect })
  M.reload()
  util.notify("connected to " .. session)
  if not store.has_listener(session) then
    util.notify(
      "Claude is not listening: is the nvim-glab-review plugin loaded there? What you send waits.",
      vim.log.levels.WARN
    )
  end
  local stack = require("glab-review.stack")
  if not stack.has(s.iid) then
    stack.load(s.iid)
  end
end

function M.toggle_connection()
  if session then
    M.disconnect()
    return
  end
  local project = store.project()
  local sessions = vim.tbl_filter(function(s)
    return s.project == project
  end, store.sessions())
  if #sessions == 0 then
    util.notify("no open Claude review for this project; start one in Claude first")
  elseif #sessions == 1 then
    attach(sessions[1])
  else
    vim.ui.select(sessions, {
      prompt = "Connect to",
      format_item = function(s)
        return ("%s  !%d  %s"):format(s.name, s.iid, vim.fn.fnamemodify(s.cwd, ":~"))
      end,
    }, function(choice)
      if choice then
        attach(choice)
      end
    end)
  end
end

local function here(line1, line2)
  local cur = state.get()
  if not cur then
    util.notify("no MR loaded — run sync first")
    return nil
  end
  local path, side = view.target(0)
  if not path then
    util.err("current buffer is not inside the repo")
    return nil
  end
  line1 = line1 or vim.api.nvim_win_get_cursor(0)[1]
  line2 = line2 or line1
  return {
    iid = cur.mr.iid,
    path = path,
    side = side,
    line = line1,
    end_line = line2,
    code = table.concat(vim.api.nvim_buf_get_lines(0, line1 - 1, line2, false), "\n"),
  }
end

local function with_input(prompt, at, fn)
  vim.ui.input({ prompt = ("%s %s > "):format(prompt, text.location(at)) }, function(input)
    if input and vim.trim(input) ~= "" then
      fn(vim.trim(input))
    end
  end)
end

function M.comment(line1, line2)
  local at = require_connection() and here(line1, line2)
  if not at then
    return
  end
  with_input("For Claude,", at, function(input)
    record(vim.tbl_extend("error", at, {
      op = "comment",
      id = store.new_id("c"),
      text = input,
    }))
  end)
end

function M.ask(line1, line2)
  local at = require_connection() and here(line1, line2)
  if not at then
    return
  end
  local from = math.max(1, at.line - CONTEXT_LINES)
  local around = vim.api.nvim_buf_get_lines(0, from - 1, at.end_line + CONTEXT_LINES, false)
  local hunk = at.side == "new" and diff.hunk_at(state.hunks_for_path(at.path), at.line)
  with_input("Ask,", at, function(input)
    local ask = vim.tbl_extend("error", at, {
      op = "ask",
      id = store.new_id("q"),
      text = input,
      around = table.concat(around, "\n"),
      hunk = hunk and table.concat(hunk.lines, "\n") or nil,
    })
    if record(ask) then
      show_answer(ask)
    end
  end)
end

function M.answer()
  local last = data.asks[#data.asks]
  if last then
    show_answer(last)
  else
    util.notify("nothing asked yet")
  end
end

function M.send()
  if not require_connection() then
    return
  end
  local ids = {}
  for _, c in ipairs(vim.tbl_filter(is_queued, data.comments)) do
    ids[#ids + 1] = c.id
  end
  if #ids == 0 then
    util.notify("nothing queued")
    return
  end
  store.append(session, "nvim", { op = "send", ids = ids })
  M.reload()
  local sent = ("sent %d comment(s)"):format(#ids)
  if store.has_listener(session) then
    util.notify(sent)
  else
    util.notify(
      sent .. ", but Claude is not listening; it gets them once it is back",
      vim.log.levels.WARN
    )
  end
end

function M.queue()
  local queued = vim.tbl_filter(is_queued, data.comments)
  if #queued == 0 then
    util.notify("nothing queued")
    return
  end
  vim.ui.select(queued, {
    prompt = "Queued for Claude",
    format_item = function(c)
      return ("%s  %s"):format(text.location(c), util.snippet(c.text))
    end,
  }, function(c)
    if not c then
      return
    end
    vim.ui.input({ prompt = "Edit (empty drops it) > ", default = c.text }, function(input)
      if not input then
        return
      end
      input = vim.trim(input)
      record(
        input == "" and { op = "drop", ids = { c.id } } or { op = "edit", id = c.id, text = input }
      )
    end)
  end)
end

function M.toggle_findings()
  local on = view.toggle()
  M.refresh()
  util.notify("Claude's findings " .. (on and "shown" or "hidden"))
end

-- Keeps code out of the overview, a sidebar or a list that has the focus.
local function focus_code_window()
  local function holds_code(win)
    local buf = vim.api.nvim_win_get_buf(win)
    local is_code = vim.bo[buf].buftype == ""
      or vim.b[buf].glab_review_base_path ~= nil
      or vim.b[buf].glab_review_rev ~= nil
    return is_code
      and vim.api.nvim_win_get_config(win).relative == ""
      and not vim.wo[win].winfixbuf
      and not require("glab-review.split").is_base_win(win)
  end
  if holds_code(0) then
    return
  end
  local wins = vim.list_extend(vim.api.nvim_tabpage_list_wins(0), vim.api.nvim_list_wins())
  for _, win in ipairs(wins) do
    if holds_code(win) then
      vim.api.nvim_set_current_win(win)
      return
    end
  end
  vim.cmd("topleft vnew")
end

local function in_checkout(path)
  return vim.uv.fs_stat((util.git_root() or "") .. "/" .. path) ~= nil
end

local function shows_base(item)
  local change = state.file(item.path)
  return item.side == "old" or change ~= nil and change.deleted_file
end

local function missing(item)
  if not shows_base(item) and not in_checkout(item.path) then
    return ("!%d has no file %s in the checkout"):format(item.iid, item.path)
  end
end

local function open_at(item)
  focus_code_window()
  local err = missing(item)
  if err then
    util.err(err)
    return false
  end
  if not shows_base(item) then
    require("glab-review.picker").jump_to_inline(item.path, item.line)
    return true
  end
  if not require("glab-review.split").show_base(item.path) then
    return false
  end
  pcall(vim.api.nvim_win_set_cursor, 0, { item.line, 0 })
  return true
end

local function open_finding(f)
  if not open_at(f) then
    return
  end
  local first = view.locate(vim.api.nvim_buf_get_lines(0, 0, -1, false), f)
  vim.api.nvim_win_set_cursor(0, { first, 0 })
end

local function go(item, open, may_switch)
  local cur = state.get()
  if cur and cur.mr.iid == item.iid then
    open(item)
  else
    require("glab-review.stack").go(item.iid, {
      may_switch = may_switch,
      after = function()
        open(item)
      end,
    })
  end
end

function M.step_finding(dir)
  local list = shown_findings()
  if #list == 0 then
    util.notify("no findings on this MR")
    return
  end
  local path = view.target(0) or ""
  local line = vim.api.nvim_win_get_cursor(0)[1]
  local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
  local at = {}
  for _, f in ipairs(list) do
    at[f.id] = f.path == path and view.locate(lines, f) or f.line
  end
  table.sort(list, function(a, b)
    if a.path ~= b.path then
      return a.path < b.path
    end
    if at[a.id] ~= at[b.id] then
      return at[a.id] < at[b.id]
    end
    return a.id < b.id
  end)

  -- On one line the cursor cannot tell findings apart; the last step can.
  local stepped, before, up_to = nil, 0, 0
  for i, f in ipairs(list) do
    local is_here = f.path == path and at[f.id] == line
    if is_here and f.id == stepped_to then
      stepped = i
    end
    if f.path < path or f.path == path and at[f.id] < line then
      before = i
    end
    if i == before or is_here then
      up_to = i
    end
  end
  local index = stepped and stepped + dir or dir > 0 and up_to + 1 or before
  index = (index - 1) % #list + 1
  stepped_to = list[index].id
  open_finding(list[index])
  util.echo(("finding %d/%d: %s"):format(index, #list, list[index].title))
end

function M.findings()
  local list = vim.tbl_filter(function(f)
    return VISIBLE[f.status]
  end, data.findings)
  if #list == 0 then
    util.notify("no findings yet")
    return
  end
  vim.ui.select(list, {
    prompt = "Findings",
    format_item = function(f)
      return ("%s [%s, %s] %s"):format(text.location(f), f.severity, f.status, f.title)
    end,
  }, function(f)
    if f then
      go(f, open_finding)
    end
  end)
end

function M.judge(status)
  if not require_connection() then
    return
  end
  local path, side = view.target(0)
  local line = vim.api.nvim_win_get_cursor(0)[1]
  local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
  local hits = vim.tbl_filter(function(f)
    if f.path ~= path or f.side ~= side then
      return false
    end
    local first, last = view.locate(lines, f)
    return line >= first and line <= last
  end, shown_findings())
  local function apply(f)
    if f and f.status == "posted" then
      util.notify("already posted to GitLab: " .. f.title)
    elseif f then
      vim.ui.input({ prompt = ("%s %s, why? > "):format(status, f.title) }, function(input)
        local note = vim.trim(input or "")
        if note == "" then
          util.notify("not judged: a comment is required")
          return
        end
        record({ op = "status", id = f.id, status = status, note = note })
        util.notify(("%s: %s"):format(status, f.title))
      end)
    end
  end
  if #hits == 0 then
    util.notify("no finding under the cursor")
  elseif #hits == 1 then
    apply(hits[1])
  else
    vim.ui.select(hits, {
      prompt = "Which finding?",
      format_item = function(f)
        return f.title
      end,
    }, apply)
  end
end

local function is_busy()
  return vim.api.nvim_get_mode().mode ~= "n"
    or vim.api.nvim_win_get_config(0).relative ~= ""
    or vim.uv.now() - last_key < IDLE_MS
end

local function may_move_to(target)
  if not is_busy() then
    return true
  end
  waiting = target
  util.echo(("Claude → %s (:GlabReviewClaudeFollow)"):format(text.location(target)))
  return false
end

local function show_target(target, may_move)
  if target.thread then
    local item = state.thread(target.thread)
    if not item then
      util.err(("!%d has no inline thread %s"):format(target.iid, target.thread))
    elseif item.sha then
      focus_code_window()
      require("glab-review.picker").jump_to_outdated(item, may_move)
    else
      show_target({
        iid = target.iid,
        path = item.side == "old" and item.note.position.new_path or item.path,
        side = item.side,
        line = item.line,
        end_line = item.line,
      })
    end
    return
  end
  if open_at(target) then
    view.flash(target.line, target.end_line)
  end
end

function M.follow()
  if not waiting then
    util.notify("Claude is not pointing anywhere")
    return
  end
  local target = waiting
  waiting = nil
  go(target, show_target)
end

local rpc = {}

rpc["goto"] = function(target)
  local cur = state.get()
  local is_shown = cur and cur.mr.iid == target.iid
  if is_shown and target.thread and not state.thread(target.thread) then
    return { error = ("!%d has no inline thread %s"):format(target.iid, target.thread) }
  end
  local err = is_shown and target.path and missing(target)
  if err then
    return { error = err }
  end
  if not may_move_to(target) then
    return { moved = false }
  end
  waiting = nil
  local function may_move()
    return may_move_to(target)
  end
  vim.schedule(function()
    go(target, function()
      show_target(target, may_move)
    end, may_move)
  end)
  return { moved = true, is_switching = not is_shown }
end

function rpc.reload(args)
  M.reload()
  local cur = state.get()
  if args.iid and cur and cur.mr.iid == args.iid then
    require("glab-review").reload({ quiet = true })
  end
  return {}
end

function rpc.context()
  local cur = state.get()
  local path, side = view.target(0)
  return {
    iid = cur and cur.mr.iid or nil,
    path = path,
    side = side or nil,
    line = vim.api.nvim_win_get_cursor(0)[1],
    visible = { vim.fn.line("w0"), vim.fn.line("w$") },
  }
end

function M.rpc(method, args)
  if not session then
    return { error = "nvim is not connected" }
  end
  return rpc[method](args)
end

return M
