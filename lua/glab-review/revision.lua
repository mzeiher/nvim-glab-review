local gitlab = require("glab-review.gitlab")
local util = require("glab-review.util")

local M = {}

local function git(...)
  local cmd = { "git", ... }
  return util.await(function(resume)
    vim.system(cmd, { text = true }, vim.schedule_wrap(resume))
  end)
end

local function renames_in(stdout)
  local map, fields = {}, vim.split(stdout, "\0", { plain = true })
  for i = 1, #fields - 2, 3 do
    map[fields[i + 1]] = fields[i + 2]
  end
  return map
end

-- Only an exact rename keeps every line where it was.
function M.exact_renames(from, to)
  local cmd = { "git", "diff", "--name-status", "-z", "-M100%", "--diff-filter=R", from, to }
  local out = vim.system(cmd, { text = true }):wait()
  return out.code == 0 and renames_in(out.stdout) or {}
end

function M.rename(from, to, path)
  local out = git("diff", "--name-status", "-z", "-M", "--diff-filter=R", from, to)
  return out.code == 0 and renames_in(out.stdout)[path] or nil
end

function M.read(sha, path)
  if git("cat-file", "-e", sha .. "^{commit}").code ~= 0 then
    git("fetch", "--quiet", "--no-tags", "origin", sha)
  end
  local out = git("show", sha .. ":" .. path)
  local text = out.code == 0 and out.stdout or nil
  if not text then
    local err
    err, text = gitlab.file_at(sha, path)
    if err then
      return ("%s at %s is not available: %s"):format(path, sha:sub(1, 8), err)
    end
  end
  return nil, vim.split((text:gsub("\n$", "")), "\n", { plain = true })
end

function M.existing(name)
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(b) and vim.api.nvim_buf_get_name(b) == name then
      return b
    end
  end
end

function M.scratch(name, lines, path)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(buf, name)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].modifiable = false
  vim.bo[buf].filetype = vim.filetype.match({ filename = path, buf = buf }) or ""
  return buf
end

return M
