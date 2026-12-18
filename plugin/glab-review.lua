-- User commands. Loading is lazy: requiring the module only happens when a
-- command runs, so merely having the plugin on the runtimepath is cheap.
if vim.g.loaded_glab_review then
  return
end
vim.g.loaded_glab_review = true

if vim.fn.has("nvim-0.10") == 0 then
  vim.notify("[glab-review] requires Neovim 0.10+", vim.log.levels.ERROR)
  return
end

local function cmd(name, fn, desc)
  vim.api.nvim_create_user_command(name, function()
    require("glab-review")[fn]()
  end, { desc = desc })
end

cmd("GlabReviewSync", "sync", "Sync MRs for the current branch and pick one")
cmd("GlabReviewOverview", "open_overview", "Open the MR overview (description + threads)")
cmd("GlabReviewToggleInline", "toggle_inline", "Toggle inline comment virtual text")
cmd("GlabReviewToggleResolved", "toggle_resolved", "Show/hide resolved threads everywhere")
cmd("GlabReviewToggleChanges", "toggle_changes", "Toggle change-hint gutter signs")
cmd("GlabReviewToggleRemoved", "toggle_removed", "Toggle the MR's removed lines shown inline")
cmd("GlabReviewHunk", "hunk", "Preview the MR diff hunk at the cursor (incl. removed lines)")

-- Count-aware motions: `:3GlabReviewNextHunk` skips ahead three changes.
local function motion(name, fn, desc)
  vim.api.nvim_create_user_command(name, function(o)
    require("glab-review")[fn](o.count > 0 and o.count or 1)
  end, { count = true, desc = desc })
end

motion("GlabReviewNextHunk", "next_hunk", "Jump to the next block of lines changed by the MR")
motion("GlabReviewPrevHunk", "prev_hunk", "Jump to the previous block of lines changed by the MR")

vim.api.nvim_create_user_command("GlabReviewStack", function(o)
  require("glab-review").stack(o.bang)
end, { bang = true, desc = "Pick an MR of the stack (! for any open MR)" })
cmd("GlabReviewNextMR", "next_mr", "Check out and show the next MR of the stack")
cmd("GlabReviewPrevMR", "prev_mr", "Check out and show the previous MR of the stack")
cmd("GlabReviewSplit", "toggle_split", "Toggle the file before the MR side by side")
cmd("GlabReviewComments", "comments", "Pick and jump to any MR comment")
cmd("GlabReviewChanged", "changed", "Pick changed files (open or send to quickfix)")
cmd("GlabReviewReact", "react", "React to the comment under the cursor")

-- Range-aware: a visual selection comments on the whole range (multi-line).
-- A bang inverts the draft mode for that one comment, which `:w` in the
-- overview buffer expresses with a `/draft` or `/post` line instead.
vim.api.nvim_create_user_command("GlabReviewComment", function(o)
  if o.range == 2 then
    require("glab-review").comment(o.line1, o.line2, o.bang)
  else
    require("glab-review").comment(nil, nil, o.bang)
  end
end, { range = true, bang = true, desc = "Create a new comment on the current line or selection" })

vim.api.nvim_create_user_command("GlabReviewReply", function(o)
  require("glab-review").reply(o.bang)
end, { bang = true, desc = "Reply to the thread under the cursor" })
cmd("GlabReviewResolve", "resolve", "Toggle resolved state of the discussion under the cursor")
cmd("GlabReviewSubmit", "submit", "Submit a review verdict: approve, request changes, or comment")
cmd("GlabReviewToggleDraft", "toggle_draft", "Toggle whether new comments queue as drafts")

vim.api.nvim_create_user_command("GlabReviewDiscard", function(o)
  require("glab-review").discard(o.bang)
end, { bang = true, desc = "Discard the pending comment at the cursor (! for all)" })

-- Range-aware: a visual selection suggests a replacement for the whole range.
vim.api.nvim_create_user_command("GlabReviewSuggest", function(o)
  if o.range == 2 then
    require("glab-review").suggest(o.line1, o.line2, o.bang)
  else
    require("glab-review").suggest(nil, nil, o.bang)
  end
end, { range = true, bang = true, desc = "Suggest a code change for the line or selection" })

local function claude(name, fn, desc, ...)
  local args = { ... }
  vim.api.nvim_create_user_command("GlabReviewClaude" .. name, function()
    require("glab-review.claude")[fn](unpack(args))
  end, { desc = desc })
end

claude("", "toggle_connection", "Connect to a Claude review, or disconnect")
claude("Send", "send", "Send the queued comments to Claude")
claude("Queue", "queue", "Edit or drop a queued comment")
claude("Answer", "answer", "Show the latest answer from Claude")
claude("Follow", "follow", "Go where Claude points")
claude("Findings", "findings", "Pick one of Claude's findings in the stack")
claude("ToggleFindings", "toggle_findings", "Show/hide Claude's findings")
claude("NextFinding", "step_finding", "Jump to the next finding", 1)
claude("PrevFinding", "step_finding", "Jump to the previous finding", -1)
claude("Agree", "judge", "Agree with the finding under the cursor", "agreed")
claude("Reject", "judge", "Reject the finding under the cursor", "rejected")

local function claude_range(name, fn, desc)
  vim.api.nvim_create_user_command("GlabReviewClaude" .. name, function(o)
    if o.range == 2 then
      require("glab-review.claude")[fn](o.line1, o.line2)
    else
      require("glab-review.claude")[fn]()
    end
  end, { range = true, desc = desc })
end

claude_range("Comment", "comment", "Queue a comment for Claude on the line or selection")
claude_range("Ask", "ask", "Ask Claude about the line or selection")
