-- A review session on disk. nvim and Claude each append to a log of their own,
-- so neither can overwrite the other; the current state is both logs replayed.
local M = {}

local LISTS = { finding = "findings", comment = "comments", ask = "asks" }

local function root()
  return vim.fs.normalize(vim.env.XDG_STATE_HOME or "~/.local/state") .. "/glab-review"
end

local function path(name, file)
  return ("%s/%s/%s"):format(root(), name, file)
end

local function read_file(file)
  local f = io.open(file, "r")
  if not f then
    return nil
  end
  local text = f:read("*a")
  f:close()
  return text
end

local function write_file(file, text, mode)
  local f = assert(io.open(file, mode))
  f:write(text)
  f:close()
end

-- By rename, because a watcher may read the file at any moment.
local function replace_file(file, text)
  local tmp = ("%s.%d"):format(file, vim.uv.os_getpid())
  write_file(tmp, text, "w")
  assert(os.rename(tmp, file))
end

function M.valid_name(name)
  return name:match("^%w[%w._-]*$") ~= nil
end

function M.new_id(prefix)
  return ("%s%02x%02x%02x%02x"):format(prefix, vim.uv.random(4):byte(1, 4))
end

function M.session(name)
  local text = read_file(path(name, "session.json"))
  return text and vim.json.decode(text) or nil
end

function M.write_session(session)
  vim.fn.mkdir(root() .. "/" .. session.name, "p")
  replace_file(path(session.name, "session.json"), vim.json.encode(session))
end

function M.project()
  local out = vim.system({ "git", "remote", "get-url", "origin" }, { text = true }):wait()
  if out.code ~= 0 then
    return nil
  end
  local url = vim.trim(out.stdout):gsub("/$", ""):gsub("%.git$", "")
  local rest = url:match("^%w+://(.+)$")
  if rest then
    return (rest:gsub("^[^/@]*@", ""))
  end
  return (url:gsub("^[^/@]*@", ""):gsub(":", "/", 1))
end

function M.sessions()
  local out = {}
  for name, kind in vim.fs.dir(root()) do
    local session = kind == "directory" and M.session(name)
    if session and not session.ended then
      out[#out + 1] = session
    end
  end
  table.sort(out, function(a, b)
    return a.started > b.started
  end)
  return out
end

-- The open session of a running Claude Code. Its session id survives a restart
-- and its process id survives a `/clear`, so either one identifies it.
function M.bound_to(claude_session, claude_pid)
  local sessions = M.sessions()
  for _, session in ipairs(sessions) do
    if session.claude_session == claude_session then
      return session
    end
  end
  for _, session in ipairs(sessions) do
    if claude_pid and session.claude_pid == claude_pid then
      return session
    end
  end
end

function M.append(name, side, event)
  local now = vim.uv.clock_gettime("realtime")
  event.t = now.sec * 1000 + math.floor(now.nsec / 1e6)
  write_file(path(name, side .. ".jsonl"), vim.json.encode(event) .. "\n", "a")
end

function M.replay(events)
  local out = { findings = {}, comments = {}, asks = {} }
  -- Items first: with equal timestamps a change can sort before its item.
  local by_id = {}
  for _, e in ipairs(events) do
    local list = LISTS[e.op]
    if list then
      by_id[e.id] = e
      table.insert(out[list], e)
    end
  end
  local function item(id)
    return by_id[id] or {}
  end
  for _, e in ipairs(events) do
    if e.op == "status" then
      item(e.id).status = e.status
      item(e.id).discussion = e.discussion or item(e.id).discussion
      item(e.id).note = e.note or item(e.id).note
    elseif e.op == "edit" then
      item(e.id).text = e.text
    elseif e.op == "answer" then
      item(e.id).answer = e.text
    elseif e.op == "returned" then
      for _, id in ipairs(e.ids) do
        item(id).send = nil
      end
    elseif e.op == "drop" or e.op == "send" or e.op == "delivered" then
      for _, id in ipairs(e.ids) do
        item(id)[e.op] = e.t
      end
    end
  end
  out.comments = vim.tbl_filter(function(c)
    return not c.drop
  end, out.comments)
  return out
end

function M.read(name)
  local events = {}
  for _, side in ipairs({ "claude", "nvim" }) do
    for line in (read_file(path(name, side .. ".jsonl")) or ""):gmatch("([^\n]+)\n") do
      events[#events + 1] = vim.json.decode(line, { luanil = { object = true } })
      events[#events].seq = #events
    end
  end
  table.sort(events, function(a, b)
    if a.t ~= b.t then
      return a.t < b.t
    end
    return a.seq < b.seq
  end)
  return M.replay(events)
end

function M.address(name)
  return read_file(path(name, "nvim"))
end

function M.set_address(name, address)
  if address then
    replace_file(path(name, "nvim"), address)
  else
    os.remove(path(name, "nvim"))
  end
end

function M.set_listener(name, pid)
  replace_file(path(name, "listener"), tostring(pid))
end

function M.has_listener(name)
  local pid = tonumber(read_file(path(name, "listener")) or "")
  return pid ~= nil and vim.uv.kill(pid, 0) == 0
end

return M
