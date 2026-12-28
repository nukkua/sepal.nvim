-- sepal.why — :Sepal why, a blame for what git blame can't say: the landed task that wrote the line
-- under the cursor, what it was asked and what it decided, in a float. It compares contents (your
-- buffer, unsaved edits too, against each task's result), so it still answers once you commit

local M = {}

local function notify(...) return require("sepal").notify(...) end

-- the line of old that line l of new is, nil when new added or changed it
local function origin(old, new, l)
  local shift = 0
  for _, h in ipairs(vim.text.diff(old, new, { result_type = "indices" })) do
    local first, last = h[3], h[3] + h[4] - 1
    if h[4] == 0 then last = first end -- only deleted: after line `first`
    if l <= last then
      if h[4] > 0 and l >= first then return nil end
      break
    end
    shift = shift + h[2] - h[4]
  end
  return l + shift
end

-- a blob as a buffer's lines joined: LF, with one at its end
local function text(blob)
  local s = (blob or ""):gsub("\r\n", "\n")
  return (s == "" or s:sub(-1) == "\n") and s or s .. "\n"
end

local function show(e)
  local inbox = require("sepal.inbox")
  local facts = { inbox.STATUS[e.status][2], inbox.ago(e.time) }
  if e.model then facts[#facts + 1] = require("sepal.panel").model(e.model) end
  if e.check and e.checked ~= nil then facts[#facts + 1] = "`" .. e.check .. "` " .. (e.checked and "✔" or "✘") end
  local out = { table.concat(facts, " · "), "", vim.split(e.task, "\n%s*\n")[1] }
  if e.summary then vim.list_extend(out, { "", e.summary }) end
  if e.assumptions and e.assumptions[1] then out[#out + 1] = "" end
  for _, a in ipairs(e.assumptions or {}) do out[#out + 1] = "- " .. a end
  vim.list_extend(out, { "", "`<CR>` diff  `o` chat  `r` reply  `q` close" })
  local b, w = vim.lsp.util.open_floating_preview(vim.split(table.concat(out, "\n"), "\n"), "markdown",
    { focus_id = "sepal.why", max_width = 90, max_height = 20 })
  local agent = require("sepal.agent")
  for k, f in pairs({ ["<CR>"] = require("sepal.review").show, o = agent.open, r = agent.reply }) do
    vim.keymap.set("n", k, function()
      vim.api.nvim_win_close(w, true)
      f(e)
    end, { buffer = b, nowait = true })
  end
end

-- list: the tasks of the repo at root, newest first
function M.line(root, list)
  local buf, l = vim.api.nvim_get_current_buf(), vim.fn.line(".")
  local name = vim.api.nvim_buf_get_name(buf)
  local path = vim.bo[buf].buftype == "" and name ~= "" and vim.fs.relpath(root, name)
  if not path then return notify("open a file in this repo first", vim.log.levels.WARN) end
  local landed, specs = {}, {}
  for _, e in ipairs(list) do
    if e.landed then -- all it landed, replies too
      landed[#landed + 1] = e
      vim.list_extend(specs, { (e.base0 or e.landed.from) .. ":" .. path, e.landed.to .. ":" .. path })
    end
  end
  if #landed == 0 then return notify("no landed task to ask: undone and dropped ones are forgotten") end
  local tick = vim.api.nvim_buf_get_changedtick(buf)
  require("sepal.git").files_bg(root, specs, function(blobs)
    -- you went on meanwhile: no float over something else
    if vim.api.nvim_get_current_buf() ~= buf or vim.fn.line(".") ~= l or vim.api.nvim_buf_get_changedtick(buf) ~= tick then return end
    local now = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n") .. "\n"
    for i, e in ipairs(landed) do
      local before, after = blobs[2 * i - 1], blobs[2 * i]
      if after and after ~= before then
        local at = origin(text(after), now, l)
        if at and not origin(text(before), text(after), at) then return show(e) end
      end
    end
    notify("no landed task wrote this line")
  end)
end

M._origin = origin

return M
