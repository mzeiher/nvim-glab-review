local state = require("glab-review.state")
local text = require("glab-review.claude.text")
local util = require("glab-review.util")

local M = {}

local ns = vim.api.nvim_create_namespace("glab-review-claude")
local flash_ns = vim.api.nvim_create_namespace("glab-review-claude-flash")

local SEVERITY_HL = {
  blocker = "DiagnosticError",
  question = "DiagnosticWarn",
  nit = "DiagnosticHint",
  note = "DiagnosticInfo",
}
local STATUS_MARK = { proposed = "", agreed = "✓ ", posted = "↑ " }

local show = true

-- The code is looked up by its text because a push or a rebase moves it.
function M.locate(lines, item)
  local want = vim.split(item.code, "\n", { plain = true })
  local function matches(at)
    for i, l in ipairs(want) do
      if lines[at + i - 1] ~= l then
        return false
      end
    end
    return true
  end
  for distance = 0, math.max(item.line, #lines) do
    for _, at in ipairs({ item.line - distance, item.line + distance }) do
      if at >= 1 and matches(at) then
        return at, at + #want - 1, false
      end
    end
  end
  local first = math.min(item.line, #lines)
  return first, math.min(first + #want - 1, #lines), true
end

local function finding_lines(f, width, hl)
  local out = {}
  for _, l in ipairs(text.wrap(f.body, width)) do
    out[#out + 1] = { { "   " .. l, "Comment" } }
  end
  local footer = ("   %s · %s"):format(f.id, f.status)
  out[#out + 1] = { { f.note and ("%s: %s"):format(footer, f.note) or footer, hl } }
  return out
end

local function place(buf, path, side, items)
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local width = math.max(40, math.min(100, vim.o.columns - 20))
  local function mark(first, last, sign, hl, label, below)
    for row = first, last do
      vim.api.nvim_buf_set_extmark(buf, ns, row - 1, 0, {
        sign_text = row == first and sign or "│",
        sign_hl_group = hl,
        priority = 210,
        virt_text = row == first and { { "  " .. label, hl } } or nil,
        virt_lines = row == last and below or nil,
      })
    end
  end
  for _, f in ipairs(show and items.findings or {}) do
    if f.path == path and f.side == side then
      local first, last, gone = M.locate(lines, f)
      local hl = SEVERITY_HL[f.severity]
      local label = ("● %s%s%s"):format(
        STATUS_MARK[f.status],
        f.title,
        gone and " (code changed)" or ""
      )
      mark(first, last, "●", hl, label, finding_lines(f, width, hl))
    end
  end
  for _, c in ipairs(items.comments) do
    if c.path == path and c.side == side then
      local first, last = M.locate(lines, c)
      mark(first, last, "✎", "DiagnosticInfo", "✎ " .. c.text, nil)
    end
  end
end

function M.target(buf, root)
  local base = vim.b[buf].glab_review_base_path
  if base then
    return base, "old"
  end
  local path = util.repo_relative(vim.api.nvim_buf_get_name(buf), root)
  return path, path and "new"
end

function M.render(items)
  local root = state.is_loaded() and util.git_root()
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) then
      local path, side
      if root then
        path, side = M.target(buf, root)
      end
      if path then
        place(buf, path, side, items)
      else
        vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
      end
    end
  end
end

function M.toggle()
  show = not show
  return show
end

function M.flash(first, last)
  local buf = vim.api.nvim_get_current_buf()
  last = math.min(last, vim.api.nvim_buf_line_count(buf))
  for row = first, last do
    vim.api.nvim_buf_set_extmark(buf, flash_ns, row - 1, 0, { line_hl_group = "Visual" })
  end
  vim.defer_fn(function()
    if vim.api.nvim_buf_is_valid(buf) then
      vim.api.nvim_buf_clear_namespace(buf, flash_ns, 0, -1)
    end
  end, 1500)
end

function M.float(title, body, keys)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].filetype = "markdown"
  local width = math.min(100, vim.o.columns - 8)
  local height = math.min(24, vim.o.lines - 8)
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = height,
    col = math.floor((vim.o.columns - width) / 2),
    row = math.floor((vim.o.lines - height) / 2) - 1,
    border = "rounded",
    title = (" %s "):format(title),
    footer = keys.hint,
  })
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  M.set_float(buf, body)
  vim.keymap.set("n", "q", "<cmd>close<cr>", { buffer = buf, nowait = true })
  for lhs, fn in pairs(keys.map) do
    vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = true })
  end
  return buf
end

function M.set_float(buf, body)
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(body, "\n", { plain = true }))
  vim.bo[buf].modifiable = false
end

return M
