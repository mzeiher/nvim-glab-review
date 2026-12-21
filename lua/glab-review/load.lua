local gitlab = require("glab-review.gitlab")
local state = require("glab-review.state")
local util = require("glab-review.util")

local M = {}

-- Only a 404 sets this: an instance without the endpoint never grows one,
-- while a request that merely failed is tried again on the next load.
local drafts_unavailable = false

function M.fetch(iid)
  local err, mr = gitlab.get_mr(iid)
  if err then
    return err
  end
  local derr, discussions = gitlab.get_discussions(iid)
  if derr then
    return derr
  end
  local cerr, changes = gitlab.get_changes(iid)
  if cerr then
    util.notify("could not load diffs for change hints: " .. cerr, vim.log.levels.WARN)
    changes = nil
  end

  local drafts
  if not drafts_unavailable then
    local perr
    perr, drafts = gitlab.get_drafts(iid)
    if perr then
      drafts = nil
      if gitlab.endpoint_missing(perr) then
        drafts_unavailable = true
        state.set_draft_mode(false)
        local msg = "this instance has no draft notes — comments will post immediately"
        util.notify(msg, vim.log.levels.WARN)
      else
        util.notify("could not load pending drafts: " .. perr, vim.log.levels.WARN)
      end
    end
  end

  return nil, { mr = mr, discussions = discussions or {}, changes = changes, drafts = drafts }
end

function M.set(bundle)
  state.load(bundle.mr, bundle.discussions, bundle.changes, bundle.drafts)
end

function M.refresh_ui()
  require("glab-review.overview").refresh()
  require("glab-review.inline").refresh_all()
  require("glab-review.changes").refresh_all()
  require("glab-review.claude").refresh()
end

function M.retry_drafts()
  local was = drafts_unavailable
  drafts_unavailable = false
  return was
end

function M.summary()
  local cur = state.get()
  local n_inline = 0
  for _, list in pairs(cur.by_file) do
    n_inline = n_inline + #list
  end
  local hidden = state.hidden_count()
  local pending = state.draft_count()
  return ("!%d — %d threads, %d inline, %d outdated, %d unmapped%s%s"):format(
    cur.mr.iid,
    #cur.general,
    n_inline,
    #cur.outdated,
    #cur.unmapped,
    hidden > 0 and (" (%d resolved hidden)"):format(hidden) or "",
    pending > 0 and (", %d pending"):format(pending) or ""
  )
end

return M
