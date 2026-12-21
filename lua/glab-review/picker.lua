-- fzf-lua pickers: merge-request selection, comment navigation, emoji choice.
local state = require("glab-review.state")
local util = require("glab-review.util")
local config = require("glab-review.config")

local M = {}

local function fzf()
  local ok, mod = pcall(require, "fzf-lua")
  if not ok then
    util.err("fzf-lua is required but not installed")
    return nil
  end
  return mod
end

-- Entries are encoded as "<index>\t<label>"; fzf displays only the label
-- (via --with-nth) and we recover the index from the selected line.
local DELIM = "\t"

local function run(entries, prompt, on_index)
  local f = fzf()
  if not f then
    return
  end
  f.fzf_exec(entries, {
    prompt = prompt,
    fzf_opts = {
      ["--delimiter"] = DELIM,
      ["--with-nth"] = "2..",
      ["--no-multi"] = "",
    },
    actions = {
      ["default"] = function(selected)
        local line = selected and selected[1]
        if not line then
          return
        end
        local idx = tonumber(line:match("^(%d+)" .. DELIM))
        if idx then
          on_index(idx)
        end
      end,
    },
  })
end

--- Pick from a list of MRs; calls `on_select(iid)`. `current` is marked.
function M.pick_mr(mrs, on_select, current)
  local entries = {}
  for i, mr in ipairs(mrs) do
    local author = mr.author and mr.author.username or "?"
    local draft = mr.draft and "[draft] " or ""
    local mark = mr.iid == current and "▶ " or ""
    entries[i] = ("%d%s%s!%d  %s%s  [@%s]"):format(i, DELIM, mark, mr.iid, draft, mr.title, author)
  end
  run(entries, "Merge requests> ", function(idx)
    local mr = mrs[idx]
    if mr then
      on_select(mr.iid)
    end
  end)
end

--- Pick any comment of the loaded MR and jump to its location.
function M.pick_comment()
  local cur = state.get()
  if not cur then
    return
  end

  -- Build a flat, indexed list of jump targets.
  local targets = {}
  local entries = {}

  local function add(label, target)
    local i = #targets + 1
    targets[i] = target
    entries[i] = i .. DELIM .. label
  end

  -- Open/resolved mark for resolvable discussions.
  local function state_mark(d)
    if not d.resolvable then
      return ""
    end
    return d.resolved and "✓ " or "○ "
  end

  -- Inline comments grouped by file (respecting the resolved filter).
  for path in pairs(cur.by_file) do
    for _, item in ipairs(state.inline_for_path(path)) do
      local author = item.note.author and item.note.author.username or "?"
      add(
        ("  %s%s:%d  @%s  %s"):format(
          state_mark(item.discussion),
          path,
          item.line,
          author,
          util.snippet(item.note.body)
        ),
        { kind = "inline", path = path, line = item.line }
      )
    end
  end

  -- General threads (live in the overview buffer).
  for _, d in ipairs(state.general()) do
    local n = d.notes[1]
    local author = n.author and n.author.username or "?"
    local mark = state_mark(d)
    add(
      ("  %s💬 @%s  %s"):format(mark, author, util.snippet(n.body)),
      { kind = "general", discussion_id = d.id }
    )
  end

  -- Pending drafts, which exist nowhere on the MR yet.
  for _, d in ipairs(state.drafts()) do
    local line, _, path = state.locate(d.position)
    if path and line then
      local where = ("%s:%d"):format(path, line)
      add(("  ✎ pending %s  %s"):format(where, util.snippet(d.note)), {
        kind = "inline",
        path = path,
        line = line,
      })
    else
      add(("  ✎ pending general  %s"):format(util.snippet(d.note)), { kind = "draft" })
    end
  end

  for _, item in
    ipairs(vim.tbl_filter(function(item)
      return state.visible(item.discussion)
    end, cur.outdated))
  do
    local author = item.note.author and item.note.author.username or "?"
    add(
      ("  ⚠ outdated %s:%d  @%s  %s"):format(
        item.path,
        item.line,
        author,
        util.snippet(item.note.body)
      ),
      { kind = "outdated", item = item }
    )
  end

  -- Positioned comments without a line — body preview only.
  for _, d in ipairs(vim.tbl_filter(state.visible, cur.unmapped)) do
    local n = d.notes[1]
    local author = n.author and n.author.username or "?"
    local p = n.position or {}
    add(
      ("  ⚠ outdated %s  @%s  %s"):format(p.new_path or p.old_path or "?", author, util.snippet(n.body)),
      { kind = "unmapped", body = n.body }
    )
  end

  if #entries == 0 then
    local hidden = state.hidden_count()
    if hidden > 0 then
      util.notify(("no open comments (%d resolved thread(s) hidden)"):format(hidden))
    else
      util.notify("no comments on this MR")
    end
    return
  end

  run(entries, "Comments> ", function(idx)
    local t = targets[idx]
    if not t then
      return
    end
    if t.kind == "inline" then
      M.jump_to_inline(t.path, t.line)
    elseif t.kind == "general" then
      require("glab-review.overview").jump_to_discussion(t.discussion_id)
    elseif t.kind == "draft" then
      require("glab-review.overview").open()
    elseif t.kind == "outdated" then
      M.jump_to_outdated(t.item)
    else
      util.notify(t.body)
    end
  end)
end

--- Open `path` (resolved against the repo root) and place the cursor on `line`.
function M.jump_to_inline(path, line)
  local root = util.git_root()
  local full = root and (root .. "/" .. path) or path
  if vim.api.nvim_buf_get_name(0) == full then
    vim.cmd("normal! m'")
  else
    vim.cmd.edit(vim.fn.fnameescape(full))
  end
  pcall(vim.api.nvim_win_set_cursor, 0, { line, 0 })
  vim.cmd("normal! zz")
end

M.jump_to_outdated = util.async(function(item, may_move)
  local win = vim.api.nvim_get_current_win()
  local iid = state.get().mr.iid
  local revision = require("glab-review.revision")
  local name = ("glab-review://%s/%s"):format(item.sha:sub(1, 8), item.path)
  local buf = revision.existing(name)
  if not buf then
    local err, lines = revision.read(item.sha, item.path)
    if err then
      util.err(err)
      return
    end
    buf = revision.existing(name) or revision.scratch(name, lines, item.path)
    vim.b[buf].glab_review_rev = { sha = item.sha, path = item.path }
  end
  local cur = state.get()
  if not cur or cur.mr.iid ~= iid or may_move and not may_move() then
    return
  end
  if vim.api.nvim_win_is_valid(win) and vim.wo[win].diff then
    win = require("glab-review.split").close() or win
  end
  if not vim.api.nvim_win_is_valid(win) then
    return
  end
  vim.api.nvim_win_call(win, function()
    vim.cmd("normal! m'")
    vim.api.nvim_win_set_buf(win, buf)
    pcall(vim.api.nvim_win_set_cursor, win, { item.line, 0 })
    vim.cmd("normal! zz")
  end)

  local msg = ("outdated thread, shown as of %s"):format(item.sha:sub(1, 8))
  local head = cur and cur.diff_refs and cur.diff_refs.head_sha
  local now = item.side == "new" and head and revision.rename(item.sha, head, item.path)
  util.notify(now and ("%s; the file is now %s"):format(msg, now) or msg)
end)

-- Status label/icon for a `/diffs` entry.
local function change_status(c)
  if c.new_file then
    return "A", "new"
  elseif c.deleted_file then
    return "D", "deleted"
  elseif c.renamed_file then
    return "R", "renamed"
  end
  return "M", "modified"
end

--- Picker over the files changed in the MR. `<Enter>` opens the selection;
--- `<Alt-q>`/`<Ctrl-q>` send it to the quickfix list. `files` is the `/diffs` list.
function M.pick_changed_files(files)
  local f = fzf()
  if not f then
    return
  end
  local root = util.git_root()

  local items = {} -- parallel to entries: { path, full, exists, status }
  local entries = {}
  for _, c in ipairs(files) do
    local path = c.new_path or c.old_path
    if path then
      local letter, status = change_status(c)
      local full = root and (root .. "/" .. path) or path
      local exists = vim.uv.fs_stat(full) ~= nil
      local i = #items + 1
      items[i] =
        { path = path, full = full, exists = exists, status = status, deleted = c.deleted_file }
      entries[i] = ("%d%s%s  %s"):format(i, DELIM, letter, path)
    end
  end

  if #entries == 0 then
    util.notify("no changed files on this MR")
    return
  end

  -- Map a list of selected fzf lines back to item tables.
  local function selected_items(selected)
    local out = {}
    for _, line in ipairs(selected or {}) do
      local idx = tonumber(line:match("^(%d+)" .. DELIM))
      if idx and items[idx] then
        out[#out + 1] = items[idx]
      end
    end
    return out
  end

  local function open(selected)
    local picked = selected_items(selected)
    local opened = 0
    for _, it in ipairs(picked) do
      if it.exists then
        vim.cmd.edit(vim.fn.fnameescape(it.full))
        opened = opened + 1
      elseif it.deleted then
        require("glab-review.split").show_base(it.path)
        opened = opened + 1
      else
        util.notify(("skipped %s (%s, not on disk)"):format(it.path, it.status))
      end
    end
    if opened == 0 and #picked > 0 then
      util.notify("nothing to open (selected files not on disk)")
    end
  end

  local function to_quickfix(selected)
    local picked = selected_items(selected)
    local qf = {}
    for _, it in ipairs(picked) do
      qf[#qf + 1] = {
        filename = it.full,
        lnum = 1,
        col = 1,
        text = it.status,
        valid = it.exists and 1 or 0,
      }
    end
    if #qf == 0 then
      return
    end
    vim.fn.setqflist({}, " ", { title = "MR changed files", items = qf })
    vim.cmd("copen")
  end

  f.fzf_exec(entries, {
    prompt = "Changed files> ",
    fzf_opts = {
      ["--delimiter"] = DELIM,
      ["--with-nth"] = "2..",
      ["--multi"] = "",
    },
    actions = {
      ["default"] = open,
      -- fzf-lua's default files picker binds send-to-quickfix to alt-q; mirror
      -- it here (with ctrl-q kept as an alias) so this picker behaves the same.
      ["alt-q"] = to_quickfix,
      ["ctrl-q"] = to_quickfix,
    },
  })
end

--- Pick an award emoji; calls `on_select(api_name)`.
function M.pick_emoji(on_select)
  local f = fzf()
  if not f then
    return
  end
  local emojis = config.get().emojis
  local entries = {}
  local names = {}
  for i, e in ipairs(emojis) do
    entries[i] = i .. DELIM .. e
    names[i] = e:match("(%S+)$") -- api name is the last token
  end
  run(entries, "React> ", function(idx)
    if names[idx] then
      on_select(names[idx])
    end
  end)
end

return M
