local gitlab = require("glab-review.gitlab")
local load = require("glab-review.load")
local split = require("glab-review.split")
local state = require("glab-review.state")
local util = require("glab-review.util")

local M = {}

local PREFETCH_WORKERS = 6

local chain = {}
local bundles = {}
local active, pending

-- Above a fork there is no single order, so the chain ends there.
function M.chain(mrs, iid, default_branch)
  -- Nothing stacks on an MR from the default branch or from another project:
  -- others that target a branch of that name mean something else.
  local function branch_of(mr)
    local is_own = mr.source_project_id == mr.target_project_id
    return is_own and mr.source_branch ~= default_branch and mr.source_branch or nil
  end
  local function above_of(mr, by_target)
    local branch = branch_of(mr)
    return branch and by_target[branch] or {}
  end

  local by_source, by_target, start = {}, {}, nil
  for _, mr in ipairs(mrs) do
    if branch_of(mr) then
      by_source[mr.source_branch] = mr
    end
    by_target[mr.target_branch] = by_target[mr.target_branch] or {}
    table.insert(by_target[mr.target_branch], mr)
    if mr.iid == iid then
      start = mr
    end
  end
  if not start then
    return nil
  end

  local out, seen = { start }, { [start.iid] = true }
  local below = by_source[start.target_branch]
  while below and not seen[below.iid] do
    seen[below.iid] = true
    table.insert(out, 1, below)
    below = by_source[below.target_branch]
  end

  local above = above_of(start, by_target)
  while #above == 1 and not seen[above[1].iid] do
    seen[above[1].iid] = true
    out[#out + 1] = above[1]
    above = above_of(above[1], by_target)
  end
  return out, #above > 1 and above or {}
end

local function index_of(iid)
  for i, mr in ipairs(chain) do
    if mr.iid == iid then
      return i
    end
  end
end

function M.has(iid)
  return index_of(iid) ~= nil
end

function M.store(iid, bundle)
  if M.has(iid) then
    bundles[iid] = bundle
  end
end

function M.is_switching()
  return active ~= nil
end

function M.forget()
  chain, bundles, pending = {}, {}, nil
  if active then
    active.is_cancelled = true
  end
end

local function git(...)
  local cmd = { "git", ... }
  return util.await(function(resume)
    vim.system(cmd, { text = true }, vim.schedule_wrap(resume))
  end)
end

-- GitLab keeps this ref per MR even when the source branch is gone.
local function fetch_heads(iids)
  local refs = vim.tbl_map(function(iid)
    return ("refs/merge-requests/%d/head"):format(iid)
  end, iids)
  local out = git("fetch", "--quiet", "--no-tags", "origin", unpack(refs))
  return out.code ~= 0 and vim.trim(out.stderr) or nil
end

local function checkout(iid, sha)
  if vim.trim(git("rev-parse", "HEAD").stdout) == sha then
    return nil
  end
  if git("cat-file", "-e", sha .. "^{commit}").code ~= 0 then
    local err = fetch_heads({ iid })
    if err then
      return err
    end
  end
  local out = git("switch", "--quiet", "--detach", sha)
  return out.code ~= 0 and vim.trim(out.stderr) or nil
end

-- Without this, buffers keep the previous MR's text: nvim reloads only on
-- `:checktime`, and never drops the text of a file that is gone.
local function sync_buffers()
  local root = util.git_root()
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    local name = vim.api.nvim_buf_get_name(buf)
    local is_old_base = vim.b[buf].glab_review_base_path ~= nil
    local in_repo = vim.api.nvim_buf_is_loaded(buf)
      and vim.bo[buf].buftype == ""
      and not vim.bo[buf].modified
      and util.repo_relative(name, root)
    if in_repo and vim.uv.fs_stat(name) then
      vim.cmd("silent! checktime " .. buf)
    elseif in_repo or is_old_base then
      for _, win in ipairs(vim.fn.win_findbuf(buf)) do
        vim.api.nvim_win_call(win, vim.cmd.enew)
      end
      if vim.api.nvim_buf_is_valid(buf) then
        vim.api.nvim_buf_delete(buf, {})
      end
    end
  end
end

local function open_first_change()
  if vim.bo.buftype ~= "" then
    return
  end
  local here = util.repo_relative(vim.api.nvim_buf_get_name(0))
  if here and state.file(here) then
    return
  end
  for _, c in ipairs(state.get().files or {}) do
    if not c.deleted_file then
      local first = state.changes_for_path(c.new_path)[1]
      require("glab-review.picker").jump_to_inline(c.new_path, first and first.line or 1)
      return
    end
  end
end

local function announce(iid)
  local i = index_of(iid)
  if not i then
    return
  end
  local mr, below = chain[i], chain[i - 1]
  local msg = ("%d/%d %s\n%s"):format(i, #chain, mr.title, load.summary())
  local known = below and bundles[below.iid]
  local below_head = known and known.mr.diff_refs and known.mr.diff_refs.head_sha
    or below and below.sha
  if below and state.get().diff_refs.base_sha ~= below_head then
    util.notify(
      msg .. ("\nnot based on the head of !%d, needs a rebase"):format(below.iid),
      vim.log.levels.WARN
    )
  else
    util.notify(msg)
  end
end

local function prefetch(from)
  local todo, store = {}, bundles
  for i, mr in ipairs(chain) do
    if i ~= from then
      todo[#todo + 1] = { iid = mr.iid, distance = math.abs(i - from) }
    end
  end
  table.sort(todo, function(a, b)
    return a.distance < b.distance
  end)
  local worker = util.async(function()
    while #todo > 0 do
      local iid = table.remove(todo, 1).iid
      if not store[iid] then
        local _, bundle = load.fetch(iid)
        store[iid] = store[iid] or bundle
      end
    end
  end)
  for _ = 1, PREFETCH_WORKERS do
    worker()
  end
end

local function find_stack(iid)
  util.notify(("loading the stack of !%d"):format(iid))
  local err, mrs = gitlab.list_open()
  if err then
    return err
  end
  local perr, project = gitlab.get_project()
  if perr then
    return perr
  end
  local found, forks = M.chain(mrs, iid, project.default_branch)
  if not found then
    return ("!%d is not an open merge request"):format(iid)
  end
  if #forks > 0 then
    local names = vim.tbl_map(function(mr)
      return "!" .. mr.iid
    end, forks)
    util.notify(
      ("the stack splits above !%d into %s; load one of them to follow it"):format(
        found[#found].iid,
        table.concat(names, ", ")
      )
    )
  end
  return fetch_heads(vim.tbl_map(function(mr)
    return mr.iid
  end, found)), found
end

local function show(job)
  local split_win = split.close()
  local focused = vim.api.nvim_get_current_win()
  load.set(job.bundle)
  sync_buffers()
  load.refresh_ui()
  if split_win then
    vim.api.nvim_set_current_win(split_win)
  end
  if job.after then
    job.after()
  elseif not job.keeps_file then
    open_first_change()
  end
  if split_win then
    split.open()
    if not job.after and vim.api.nvim_win_is_valid(focused) then
      vim.api.nvim_set_current_win(focused)
    end
  end
  announce(job.iid)
end

local function run(job)
  local err, found
  if job.finds_stack then
    err, found = find_stack(job.iid)
    if err then
      return err
    end
  end
  local cached = not found and bundles[job.iid]
  job.bundle = cached
  if not cached then
    err, job.bundle = load.fetch(job.iid)
    if err then
      return err
    end
  end
  local refs = job.bundle.mr.diff_refs
  if not refs or not refs.head_sha then
    return ("!%d has no diff yet"):format(job.iid)
  end

  if pending or job.is_cancelled or job.may_switch and not job.may_switch() then
    return nil
  end
  if require("glab-review.overview").has_unsaved() then
    return "the overview has unsaved text; save it with :w or undo it first"
  end
  err = checkout(job.iid, refs.head_sha)
  if err then
    return err
  end

  if found then
    chain, bundles = found, {}
  end
  M.store(job.iid, job.bundle)
  show(job)
  if found then
    prefetch(index_of(job.iid))
  elseif cached then
    require("glab-review").reload({ quiet = true })
  end
end

-- Two checkouts at once would fight over git's index lock, so jobs run one by
-- one, and a newer job replaces those that have not checked anything out yet.
local request = util.async(function(job)
  pending = job
  if active then
    return
  end
  while pending do
    active, pending = pending, nil
    local ok, err = pcall(run, active)
    if not ok or err then
      util.err(("could not switch to !%d: %s"):format(active.iid, err))
    end
  end
  active = nil
end)

function M.switch(iid, opts)
  request(vim.tbl_extend("error", { iid = iid }, opts or {}))
end

function M.load(iid, opts)
  M.switch(iid, vim.tbl_extend("error", { finds_stack = true }, opts or {}))
end

function M.go(iid, opts)
  if M.has(iid) then
    M.switch(iid, opts)
  else
    M.load(iid, opts)
  end
end

function M.step(dir)
  local cur = state.get()
  if not cur then
    util.notify("no MR loaded — pick one with :GlabReviewStack")
    return
  end
  local target = pending or active
  local i = index_of(target and target.iid or cur.mr.iid)
  if not i then
    if target then
      util.notify(("still loading the stack of !%d"):format(target.iid))
    else
      M.load(cur.mr.iid, {
        after = function()
          M.step(dir)
        end,
      })
    end
    return
  end
  local mr = chain[i + dir]
  if not mr then
    util.notify(
      dir > 0 and "already at the top of the stack" or "already at the bottom of the stack"
    )
    return
  end
  M.switch(mr.iid)
end

M.pick = util.async(function(any)
  local picker = require("glab-review.picker")
  if #chain > 0 and not any then
    local cur = state.get()
    picker.pick_mr(chain, function(iid)
      M.go(iid)
    end, cur and cur.mr.iid)
    return
  end
  local err, mrs = gitlab.list_open()
  if err then
    util.err(err)
    return
  end
  picker.pick_mr(mrs, function(iid)
    M.load(iid)
  end)
end)

return M
