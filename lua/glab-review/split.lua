local state = require("glab-review.state")
local util = require("glab-review.util")

local M = {}

local augroup = vim.api.nvim_create_augroup("glab-review-split", { clear = true })

local code_win, base_win

function M.base_buf(path)
  local cur = state.get()
  local change = state.file(path)
  local sha = cur.diff_refs.base_sha
  local old_path = change and change.old_path or path
  local name = ("glab-review://base/%s/%s"):format(sha:sub(1, 8), old_path)
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(b) and vim.api.nvim_buf_get_name(b) == name then
      return b
    end
  end

  local lines = {}
  if not (change and change.new_file) then
    local out = vim.system({ "git", "show", sha .. ":" .. old_path }, { text = true }):wait()
    if out.code ~= 0 then
      util.err(vim.trim(out.stderr))
      return nil
    end
    lines = vim.split((out.stdout:gsub("\n$", "")), "\n", { plain = true })
  end
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(buf, name)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].modifiable = false
  vim.bo[buf].filetype = vim.filetype.match({ filename = old_path, buf = buf }) or ""
  vim.b[buf].glab_review_base_path = path
  return buf
end

function M.show_base(path)
  local buf = M.base_buf(path)
  if buf then
    vim.api.nvim_win_set_buf(0, buf)
  end
  return buf ~= nil
end

local function is_open()
  return base_win ~= nil and vim.api.nvim_win_is_valid(base_win)
end

function M.is_base_win(win)
  return is_open() and win == base_win
end

function M.close()
  vim.api.nvim_clear_autocmds({ group = augroup })
  local was = is_open()
  -- The last window cannot be closed, so it gets an empty buffer instead.
  if was and not pcall(vim.api.nvim_win_close, base_win, true) then
    vim.api.nvim_win_call(base_win, function()
      vim.cmd.diffoff()
      vim.cmd.enew()
    end)
  end
  if code_win and vim.api.nvim_win_is_valid(code_win) then
    vim.api.nvim_win_call(code_win, vim.cmd.diffoff)
  end
  local win = code_win
  code_win, base_win = nil, nil
  if was then
    return vim.api.nvim_win_is_valid(win) and win or vim.api.nvim_get_current_win()
  end
end

function M.open()
  local path = state.is_loaded() and util.repo_relative(vim.api.nvim_buf_get_name(0))
  if not path then
    util.notify("no MR loaded, or the current buffer is not a file of the repo")
    return
  end
  local buf = M.base_buf(path)
  if not buf then
    return
  end
  code_win = vim.api.nvim_get_current_win()
  vim.cmd("leftabove vsplit")
  base_win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(base_win, buf)
  vim.cmd.diffthis()
  vim.api.nvim_set_current_win(code_win)
  vim.cmd.diffthis()

  vim.api.nvim_create_autocmd("BufWinEnter", {
    group = augroup,
    callback = function(ev)
      local follows = vim.api.nvim_get_current_win() == code_win
        and vim.bo[ev.buf].buftype == ""
        and util.repo_relative(vim.api.nvim_buf_get_name(ev.buf)) ~= path
      if follows then
        vim.schedule(function()
          if M.close() then
            M.open()
          end
        end)
      end
    end,
  })
end

function M.toggle()
  if not M.close() then
    M.open()
  end
end

return M
