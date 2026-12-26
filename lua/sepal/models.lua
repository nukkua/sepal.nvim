-- sepal.models — the agents option as an editable buffer (:Sepal models, M in the inbox): one
-- line an agent, `key name cmd provider model transport` (- for what it hasn't). :w checks every
-- line, then saves the list to the config and to agents.json where the inboxes live, which
-- setup() reads over the agents option (delete it to go back).

local M = {}

local function cfg() return require("sepal").config() end
local function file() return vim.fs.joinpath(cfg().worktrees, "agents.json") end
local NS = vim.api.nvim_create_namespace("sepal.models")
local COLS = { "key", "name", "cmd", "provider", "model", "transport" }

-- what a line shows of an agent; a model's provider is its part before the first /
local function row(a)
  local cmd = type(a.cmd) == "table" and a.cmd[1] or tostring(a.cmd or ""):match("^%S+")
  local provider, model = "-", "-"
  if type(a.model) == "string" and a.model ~= "" then
    local p, m = a.model:match("^([^/]+)/(.+)$")
    if p then provider, model = p, m else model = a.model end
  end
  local name = a.name or "-"
  if name:find("%s") or name:sub(1, 1) == '"' then name = vim.json.encode(name) end
  return { a.key or "-", name, cmd or "-", provider, model, a.transport or "-" }
end

local mbuf -- kept, not searched for, like the inbox's
local function buf() return mbuf and vim.api.nvim_buf_is_valid(mbuf) and mbuf or nil end

-- the buffer's own writes are no change of yours: u never undoes them
local function quiet(b, f)
  local ul = vim.bo[b].undolevels
  vim.bo[b].undolevels = -1
  f()
  vim.bo[b].undolevels, vim.bo[b].modified = ul, false
end

local function render(b)
  local rows = {}
  for _, a in ipairs(cfg().agents or {}) do rows[#rows + 1] = row(a) end
  local wid = {}
  for c = 1, 6 do wid[c] = #COLS[c] end
  for _, r in ipairs(rows) do
    for c = 1, 6 do wid[c] = math.max(wid[c], vim.api.nvim_strwidth(r[c])) end
  end
  local function fmt(r)
    local parts = {}
    for c = 1, 6 do
      parts[c] = r[c] .. (c < 6 and (" "):rep(wid[c] - vim.api.nvim_strwidth(r[c])) or "")
    end
    return table.concat(parts, " ")
  end
  local lines = {}
  for _, r in ipairs(rows) do lines[#lines + 1] = fmt(r) end
  quiet(b, function() vim.api.nvim_buf_set_lines(b, 0, -1, false, lines) end)
  vim.api.nvim_buf_clear_namespace(b, NS, 0, -1)
  vim.api.nvim_buf_set_extmark(b, NS, 0, 0, { virt_lines_above = true, virt_lines = {
    { { fmt(COLS), "SepalDim" } },
    { { "key: picks it in a task  cmd: its executable  provider/model: devin fusion  transport: acp (-) or term  -: none", "SepalDim" } },
    { { ":w saves  q close", "SepalDim" } },
  } })
end

local TRANSPORTS = { acp = true, term = true }

local function quoted_name(line, start)
  local pos = start + 1
  while true do
    local at = line:find('["\\]', pos)
    if not at then return end
    if line:sub(at, at) == '"' then
      if line:sub(at + 1, at + 1):match("%S") then return end
      local ok, name = pcall(vim.json.decode, line:sub(start, at))
      if ok then return name, at + 1 end
      return
    end
    pos = at + 2
  end
end

-- :w: parse every line back into an agent; on any error nothing is saved and the buffer
-- stays modified, so u brings the old lines back
function M.write(b)
  local sepal, rows = require("sepal"), {}
  for n, l in ipairs(vim.api.nvim_buf_get_lines(b, 0, -1, false)) do
    if vim.trim(l) ~= "" then
      local function bad(why) sepal.notify(("line %d: %s"):format(n, why), vim.log.levels.ERROR) end
      local f, pos = {}, 1
      while true do
        local start, last = l:find("%S+", pos)
        if not start then break end
        if #f == 1 and l:sub(start, start) == '"' then
          f[2], pos = quoted_name(l, start)
          if not pos then return bad("invalid quoted name") end
        else
          f[#f + 1], pos = l:sub(start, last), last + 1
        end
      end
      if #f > 6 then return bad("too many fields: key name cmd provider model transport") end
      for i = 1, 6 do if f[i] == "-" then f[i] = nil end end
      local key, name, cmd, provider, model, transport = f[1], f[2], f[3], f[4], f[5], f[6]
      if not cmd then return bad("no cmd") end
      if transport and not TRANSPORTS[transport] then return bad("transport must be acp or term (- : acp)") end
      if provider and not model then return bad("a provider needs a model") end
      rows[#rows + 1] = { key = key, name = name, cmd = cmd, provider = provider, model = model, transport = transport }
    end
  end
  local old, used, list = cfg().agents or {}, {}, {}
  for _, r in ipairs(rows) do
    local a = { key = r.key, name = r.name, cmd = r.cmd, transport = r.transport,
      model = r.provider and r.provider .. "/" .. r.model or r.model }
    -- keep the old agent's other fields (env, term patterns…) and the rest of a table cmd, matched
    -- by name (first unused), else by cmd[1]+model; shortcut: one you rename and re-model at once
    -- matches neither and starts fresh (its other fields don't carry over)
    local j
    for k, o in ipairs(old) do if not used[k] and o.name == a.name then j = k break end end
    if not j then
      for k, o in ipairs(old) do
        local c1 = type(o.cmd) == "table" and o.cmd[1] or tostring(o.cmd or ""):match("^%S+")
        if not used[k] and c1 == a.cmd and o.model == a.model then j = k break end
      end
    end
    if j then
      used[j] = true
      for _, k in ipairs(require("sepal.session").AGENT_FIELDS) do
        if a[k] == nil and k ~= "model" and k ~= "transport" then a[k] = old[j][k] end
      end
      if type(old[j].cmd) == "table" then a.cmd = vim.list_extend({ a.cmd }, vim.list_slice(old[j].cmd, 2)) end
    end
    list[#list + 1] = sepal._migrate(a) -- a claude/pi cmd typed without a transport runs as its ACP adapter
  end
  vim.fn.mkdir(cfg().worktrees, "p")
  local f, err = io.open(file(), "w")
  if not f then return sepal.notify("agents not saved: " .. err, vim.log.levels.ERROR) end
  f:write(vim.json.encode(list)); f:close()
  cfg().agents = list
  vim.bo[b].modified = false
  render(b)
  sepal.notify(("agents saved: %d"):format(#list))
end

function M.open()
  local b = buf()
  if not b then
    b = vim.api.nvim_create_buf(false, true)
    mbuf = b
    vim.bo[b].bufhidden = "hide"
    vim.bo[b].filetype, vim.bo[b].buftype = "sepal-models", "acwrite"
    vim.api.nvim_buf_set_name(b, "sepal://models")
    vim.api.nvim_create_autocmd("BufWriteCmd", { buffer = b, callback = function() M.write(b) end })
    vim.keymap.set("n", "q", function() require("sepal").close() end, { buffer = b, nowait = true, desc = "Close the models" })
  end
  if not vim.bo[b].modified then render(b) end
  local w = vim.fn.bufwinid(b)
  if w == -1 then
    w = vim.api.nvim_open_win(b, true, { split = "below", win = -1, height = math.min(12, math.max(3, #(cfg().agents or {}) + 3)) })
  end
  vim.api.nvim_set_current_win(w)
  vim.wo[w].wrap, vim.wo[w].cursorline = false, true
  vim.wo[w].number, vim.wo[w].relativenumber, vim.wo[w].signcolumn, vim.wo[w].foldcolumn = false, false, "no", "0"
  vim.wo[w].fillchars = "eob: "
  vim.fn.winrestview({ topline = 1, topfill = 3 }) -- lines above line 1 only show with topfill
end

return M
