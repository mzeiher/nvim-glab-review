-- Public entry point: setup(), user-facing commands, and the sync/load flow.
local config = require("glab-review.config")
local util = require("glab-review.util")
local state = require("glab-review.state")
local gitlab = require("glab-review.gitlab")
local load = require("glab-review.load")

local M = {}

--- Reload the currently loaded MR from the server (after a mutation).
M.reload = util.async(function(opts)
  local cur = state.get()
  if not cur then
    return
  end
  local iid = cur.mr.iid
  local err, bundle = load.fetch(iid)
  if err then
    util.err(err)
    return
  end
  local stack = require("glab-review.stack")
  stack.store(iid, bundle)
  -- The stack may have moved on to another MR while this was loading.
  local now = state.get()
  if not now or now.mr.iid ~= iid then
    return
  end
  local old_head = now.diff_refs and now.diff_refs.head_sha
  local new_head = bundle.mr.diff_refs and bundle.mr.diff_refs.head_sha
  if stack.has(iid) and old_head ~= new_head then
    if not stack.is_switching() then
      util.notify(("!%d has new commits"):format(iid))
      stack.switch(iid, { keeps_file = true })
    end
    return
  end
  load.set(bundle)
  load.refresh_ui()
  if not (opts and opts.quiet) then
    util.notify("loaded " .. load.summary())
  end
end)

--- Explicit sync: list MRs for the current branch, pick one, load it.
M.sync = util.async(function()
  local branch, berr = util.git_branch()
  if not branch then
    util.err("could not determine git branch: " .. tostring(berr))
    return
  end

  local err, mrs = gitlab.list_mrs(branch)
  if err then
    util.err(err)
    return
  end
  if not mrs or #mrs == 0 then
    util.notify("no open MRs for branch '" .. branch .. "'")
    return
  end

  require("glab-review.picker").pick_mr(
    mrs,
    util.async(function(iid)
      local lerr, bundle = load.fetch(iid)
      if lerr then
        util.err(lerr)
        return
      end
      require("glab-review.stack").forget()
      load.set(bundle)
      require("glab-review.overview").open()
      load.refresh_ui()
      util.notify("loaded " .. load.summary())
    end)
  )
end)

--- Open (or focus) the overview buffer for the loaded MR.
function M.open_overview()
  if not state.is_loaded() then
    util.notify("no MR loaded — run sync first")
    return
  end
  require("glab-review.overview").open()
end

--- Toggle inline comment bodies (virtual text).
function M.toggle_inline()
  require("glab-review.inline").toggle()
end

--- Toggle whether resolved threads are shown at all — in the gutter, the
--- overview and the comment picker — so settled discussions stop taking up
--- room while reviewing.
function M.toggle_resolved()
  state.set_hide_resolved(not state.hide_resolved())
  require("glab-review.inline").refresh_all()
  require("glab-review.overview").refresh()
  if state.hide_resolved() then
    util.notify(("resolved threads hidden (%d)"):format(state.hidden_count()))
  else
    util.notify("resolved threads shown")
  end
end

--- Toggle the change-hint gutter signs.
function M.toggle_changes()
  require("glab-review.changes").toggle()
end

--- Toggle the lines removed by the MR, shown inline as virtual text.
function M.toggle_removed()
  require("glab-review.changes").toggle_removed()
end

--- Preview the MR diff hunk around the cursor (shows the removed lines).
function M.hunk()
  require("glab-review.changes").preview_hunk()
end

--- Jump to the next block of lines changed by the MR (wraps).
function M.next_hunk(count)
  require("glab-review.changes").goto_hunk(1, count or vim.v.count1)
end

--- Jump to the previous block of lines changed by the MR (wraps).
function M.prev_hunk(count)
  require("glab-review.changes").goto_hunk(-1, count or vim.v.count1)
end

--- fzf-lua picker over every comment; jump to its location on select.
function M.comments()
  if not state.is_loaded() then
    util.notify("no MR loaded — run sync first")
    return
  end
  require("glab-review.picker").pick_comment()
end

--- Picker over the MR's changed files: open them or send them to quickfix.
M.changed = util.async(function()
  local cur = state.get()
  if not cur then
    util.notify("no MR loaded — run sync first")
    return
  end
  local err, files = nil, cur.files
  if not files then
    err, files = gitlab.get_changes(cur.mr.iid)
  end
  if err then
    util.err(err)
    return
  end
  require("glab-review.picker").pick_changed_files(files or {})
end)

function M.stack(any)
  require("glab-review.stack").pick(any)
end

function M.next_mr()
  require("glab-review.stack").step(1)
end

function M.prev_mr()
  require("glab-review.stack").step(-1)
end

function M.toggle_split()
  require("glab-review.split").toggle()
end

--- React to the comment under the cursor (emoji picker / meta-command).
function M.react()
  require("glab-review.reactions").react_at_cursor()
end

--- Always create a new comment on the current line or selected range. `bang`
--- inverts the draft mode for this one comment.
function M.comment(line1, line2, bang)
  require("glab-review.inline").create_at_cursor(line1, line2, state.drafting(bang))
end

--- Reply to the thread under the cursor (overview thread or commented line).
function M.reply(bang)
  require("glab-review.inline").reply_at_cursor(state.drafting(bang))
end

--- Toggle the resolved state of the discussion under the cursor.
function M.resolve()
  require("glab-review.reactions").resolve_at_cursor()
end

--- Suggest a code change for the current line or selected range.
function M.suggest(line1, line2, bang)
  require("glab-review.suggest").suggest_at(line1, line2, state.drafting(bang))
end

--- Toggle whether new comments queue as drafts or post immediately.
function M.toggle_draft()
  state.set_draft_mode(not state.draft_mode())
  if not state.draft_mode() then
    util.notify("comments post immediately")
    return
  end
  util.notify("comments queue as drafts — :GlabReviewSubmit publishes them")
  -- Asking for drafting again is also asking to retry an endpoint that failed;
  -- the reload reports what is actually pending.
  if load.retry_drafts() and state.is_loaded() then
    M.reload()
  end
end

-- The pending draft the cursor is on: a line in the overview's pending section,
-- or a drafted line in a code buffer.
local function draft_at_cursor()
  local id = require("glab-review.overview").draft_at_cursor()
  if id then
    return id
  end
  local path = util.repo_relative(vim.api.nvim_buf_get_name(0))
  if not path then
    return nil
  end
  local line = vim.api.nvim_win_get_cursor(0)[1]
  for _, item in ipairs(state.drafts_for_path(path)) do
    if item.line == line then
      return item.draft.id
    end
  end
  return nil
end

--- Discard the pending draft under the cursor, or every one with `bang`.
M.discard = util.async(function(bang)
  local cur = state.get()
  if not cur then
    util.notify("no MR loaded — run sync first")
    return
  end
  local ids = {}
  if bang then
    if state.draft_count() == 0 then
      util.notify("no pending comments to discard")
      return
    end
    local question = ("Discard all %d pending comment(s)?"):format(state.draft_count())
    local choice = util.await(function(resume)
      vim.schedule(function()
        resume(vim.fn.confirm(question, "&Yes\n&No", 2))
      end)
    end)
    if choice ~= 1 then
      return
    end
    for _, d in ipairs(state.drafts()) do
      ids[#ids + 1] = d.id
    end
  else
    local id = draft_at_cursor()
    if not id then
      util.notify("no pending comment under the cursor")
      return
    end
    ids[1] = id
  end

  -- Keep going after a failure and reload regardless: stopping early would
  -- leave the drafts already deleted on the server showing in the UI.
  local done, failed, gone = 0, nil, {}
  for _, id in ipairs(ids) do
    local err = gitlab.delete_draft(cur.mr.iid, id)
    if err then
      failed = failed or err
    else
      done = done + 1
      gone[#gone + 1] = id
    end
  end
  require("glab-review.overview").forget_drafts(gone)
  if failed then
    util.err(("discarded %d of %d — %s"):format(done, #ids, failed))
  else
    util.notify(("discarded %d pending comment(s)"):format(done))
  end
  M.reload()
end)

--- Submit a review verdict: approve, request changes, or comment.
function M.submit()
  require("glab-review.submit").submit()
end

local function apply_keymaps()
  local km = config.get().keymaps
  if not km then
    return
  end
  local map = function(lhs, fn, desc)
    if lhs then
      vim.keymap.set("n", lhs, fn, { desc = desc, silent = true })
    end
  end
  map(km.sync, M.sync, "glab-review: sync MRs")
  map(km.overview, M.open_overview, "glab-review: open overview")
  map(km.toggle_inline, M.toggle_inline, "glab-review: toggle inline comments")
  map(km.toggle_resolved, M.toggle_resolved, "glab-review: toggle resolved threads")
  map(km.toggle_changes, M.toggle_changes, "glab-review: toggle change hints")
  map(km.toggle_removed, M.toggle_removed, "glab-review: toggle removed lines inline")
  map(km.hunk, M.hunk, "glab-review: preview MR diff hunk at cursor")
  map(km.next_hunk, M.next_hunk, "glab-review: next MR change")
  map(km.prev_hunk, M.prev_hunk, "glab-review: previous MR change")
  map(km.comments, M.comments, "glab-review: comment picker")
  map(km.changed, M.changed, "glab-review: changed files picker")
  map(km.react, M.react, "glab-review: react at cursor")
  map(km.comment, M.comment, "glab-review: new inline comment")
  map(km.reply, M.reply, "glab-review: reply to thread under cursor")
  map(km.resolve, M.resolve, "glab-review: resolve/unresolve thread under cursor")
  map(km.suggest, M.suggest, "glab-review: suggest change for current line")
  map(km.submit, M.submit, "glab-review: submit review verdict")
  map(km.toggle_draft, M.toggle_draft, "glab-review: toggle drafting of new comments")
  map(km.discard, M.discard, "glab-review: discard the pending comment at the cursor")
  map(km.stack, M.stack, "glab-review: pick an MR of the stack")
  map(km.next_mr, M.next_mr, "glab-review: next MR of the stack")
  map(km.prev_mr, M.prev_mr, "glab-review: previous MR of the stack")
  map(km.split, M.toggle_split, "glab-review: toggle side by side")
  for key, spec in pairs({
    claude_connect = { "", "connect to a Claude review" },
    claude_comment = { "Comment", "comment for Claude", range = true },
    claude_ask = { "Ask", "ask Claude", range = true },
    claude_send = { "Send", "send the queue to Claude" },
    claude_queue = { "Queue", "edit the queue for Claude" },
    claude_follow = { "Follow", "go where Claude points" },
    claude_agree = { "Agree", "agree with the finding" },
    claude_reject = { "Reject", "reject the finding" },
    claude_toggle = { "ToggleFindings", "toggle Claude's findings" },
    claude_findings = { "Findings", "pick a finding" },
    claude_next = { "NextFinding", "next finding" },
    claude_prev = { "PrevFinding", "previous finding" },
  }) do
    if km[key] then
      local command = "GlabReviewClaude" .. spec[1]
      local opts = { desc = "glab-review: " .. spec[2], silent = true }
      vim.keymap.set("n", km[key], "<cmd>" .. command .. "<cr>", opts)
      if spec.range then
        vim.keymap.set("x", km[key], ":" .. command .. "<cr>", opts)
      end
    end
  end
  -- Visual-mode: comment on / suggest a change for the selected range.
  if km.comment then
    vim.keymap.set("x", km.comment, ":GlabReviewComment<CR>", {
      desc = "glab-review: comment on selection",
      silent = true,
    })
  end
  if km.suggest then
    vim.keymap.set("x", km.suggest, ":GlabReviewSuggest<CR>", {
      desc = "glab-review: suggest change for selection",
      silent = true,
    })
  end
end

function M.setup(opts)
  config.setup(opts)
  state.set_hide_resolved(config.get().hide_resolved)
  state.set_draft_mode(config.get().draft)
  require("glab-review.inline").setup()
  require("glab-review.changes").setup()
  apply_keymaps()
end

return M
