local M = {}

function M.location(item)
  if item.thread then
    return ("!%d thread %s"):format(item.iid, item.thread)
  end
  local lines = tostring(item.line)
  if item.end_line and item.end_line ~= item.line then
    lines = lines .. "-" .. item.end_line
  end
  local where = ("!%d %s:%s"):format(item.iid, item.path, lines)
  return item.side == "old" and where .. " (version before the MR)" or where
end

local function fenced(code, lang)
  local longest = 2
  for run in code:gmatch("`+") do
    longest = math.max(longest, #run)
  end
  local fence = ("`"):rep(longest + 1)
  return ("%s%s\n%s\n%s"):format(fence, lang or "", code, fence)
end

function M.comments(list)
  local out = {
    "Review comments from the user, written in nvim. They are input for our discussion, not a go to post anything.",
  }
  for i, c in ipairs(list) do
    out[#out + 1] = ("%d. %s\n\n%s\n\n%s"):format(i, M.location(c), fenced(c.code), c.text)
  end
  return table.concat(out, "\n\n")
end

function M.ask(q)
  local out = {
    "A side question from the user, asked in nvim. Answer it directly and briefly in Markdown."
      .. " You have no tools here: if the answer needs code you have not read, say which.",
    M.location(q) .. "\n\n" .. fenced(q.code),
    "Around it:\n\n" .. fenced(q.around),
  }
  if q.hunk then
    out[#out + 1] = "The MR's change there:\n\n" .. fenced(q.hunk, "diff")
  end
  out[#out + 1] = "Question: " .. q.text
  return table.concat(out, "\n\n")
end

function M.wrap(text, width)
  local out = {}
  for _, paragraph in ipairs(vim.split(text, "\n", { plain = true })) do
    local line = paragraph:match("^%s*")
    local empty = true
    for word in paragraph:gmatch("%S+") do
      if not empty and vim.fn.strdisplaywidth(line .. " " .. word) > width then
        out[#out + 1] = line
        line, empty = word, false
      else
        line = empty and line .. word or line .. " " .. word
        empty = false
      end
    end
    out[#out + 1] = line
  end
  return out
end

return M
