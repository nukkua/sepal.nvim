-- sepal.health — :checkhealth sepal: Neovim, git, the configured agents and optional plugins.
local M = {}

local function argv(v) return type(v) == "table" and type(v[1]) == "string" end

function M.check()
  local h = vim.health
  local C = require("sepal").config()

  h.start("sepal")
  if vim.fn.has("nvim-0.12") == 1 then h.ok("Neovim " .. tostring(vim.version())) else h.error("Neovim 0.12+ is required") end
  if vim.fn.executable("git") == 1 then h.ok("git found") else h.error("git not found: tasks run in git worktrees") end
  -- an agent: its command runs, and an ACP one answers initialize (5s at most)
  local function agent(a, label)
    local c = a.cmd
    if not argv(c) and type(c) ~= "string" then return h.error(label .. ": cmd must be an argv list, e.g. { \"claude-agent-acp\" }") end
    c = require("sepal.transport").argv(c)
    local tp = a.transport or "acp"
    if not require("sepal.transport").NAMES[tp] then return h.error(("%s: transport %s: acp or term"):format(label, vim.inspect(tp))) end
    if vim.fn.executable(c[1]) == 0 then return h.error(("%s: %s is not executable"):format(label, c[1])) end
    local name = ("%s: %s over %s%s"):format(label, table.concat(c, " "), tp, a.model and " · " .. a.model or "")
    if tp ~= "acp" then return h.ok(name) end
    local got
    local rpc = require("sepal.transport.jsonrpc").start(c, vim.fn.getcwd(), { on_notify = function() end,
      on_request = function(_, _, reply) reply(nil, { code = -32601, message = "no" }) end,
      on_exit = function(code) got = got or { err = "exited (" .. code .. ")" } end }, a.env)
    if not rpc then return h.error(name .. ": could not run it") end
    local acp = require("sepal.transport.acp")
    rpc.request("initialize", { protocolVersion = acp.PROTOCOL, clientCapabilities = { fs = { readTextFile = false, writeTextFile = false }, terminal = false } },
      function(r, err) got = err and { err = tostring(err.message) } or { r = r } end)
    vim.wait(5000, function() return got ~= nil end, 20)
    rpc.kill()
    if not got then return h.warn(name .. ": no answer to initialize in 5s") end
    if got.err then return h.error(name .. ": initialize failed: " .. got.err) end
    local r = type(got.r) == "table" and got.r or {}
    if r.protocolVersion ~= acp.PROTOCOL then
      return h.error(("%s: it speaks ACP %s, sepal %d"):format(name, tostring(r.protocolVersion), acp.PROTOCOL))
    end
    local caps = type(r.agentCapabilities) == "table" and r.agentCapabilities or {}
    h.ok(name .. " · ACP " .. acp.PROTOCOL .. (caps.loadSession and " · resumes sessions" or " · a next turn starts a new session"))
  end
  agent({ cmd = C.cmd }, "cmd")
  local perm = C.permissions or "worktree"
  if perm ~= "worktree" and perm ~= "ask" and perm ~= "allow" then h.error("permissions must be \"worktree\", \"ask\" or \"allow\"")
  else h.ok("permissions (ACP agents): " .. perm) end
  if C.check == nil then h.info("check not set: tasks without a `Done when:` line aren't checked")
  elseif type(C.check) ~= "string" then h.error("check must be a shell command, e.g. \"make test\"")
  else h.ok("check: " .. C.check) end
  local root = vim.fs.root(vim.fn.getcwd(), ".git")
  if C.format == nil then
    local f = require("sepal.formatters")
    h.info("format not set: " .. (root and f.names(f.list(root)) or "no formatter") .. " found for this repo")
  elseif C.format == false then h.ok("format: off")
  elseif type(C.format) ~= "string" or vim.trim(C.format) == "" then h.error("format must be a shell command, e.g. \"stylua\", or false")
  else h.ok("format: " .. C.format) end
  if type(C.retries) ~= "number" or C.retries < 0 then h.error("retries must be a number, 0 or more") end
  if C.escalate == nil then h.info("escalate not set: a task whose check still fails after its retries is failed")
  elseif type(C.escalate) ~= "string" or C.escalate == "" then h.error("escalate must be a model, or an agents entry's key or name")
  else h.ok("escalate: a failing task runs once more on " .. C.escalate) end
  if C.land ~= "auto" and C.land ~= "manual" then h.error("land must be \"auto\" or \"manual\"")
  else h.ok("land: " .. C.land) end
  if C.prepare ~= nil and type(C.prepare) ~= "string" then h.error("prepare must be a shell command") end
  h.info("worktrees and the inbox: " .. tostring(C.worktrees))
  for _, k in ipairs({ "timeout", "budget" }) do
    if C[k] ~= nil and (type(C[k]) ~= "number" or C[k] <= 0) then h.error(k .. " must be a number over 0") end
  end
  if C.max_running == nil then h.info("max_running not set: every task runs at once")
  elseif type(C.max_running) ~= "number" or C.max_running < 1 then h.error("max_running must be a number, 1 or more")
  else h.ok("max_running: " .. C.max_running .. " at once, the rest wait") end
  if type(C.models) ~= "table" then h.error("models must be a table: { implement = \"opus\", ask = \"sonnet\" }")
  else h.ok(("models: implement %s, ask %s, orchestrate %s, verify %s"):format(C.models.implement or "the agent's default",
    C.models.ask or "the agent's default", C.models.orchestrate or "the agent's default", C.models.verify or "the planner's")) end
  local pm = require("sepal").plan_models()
  if #pm == 0 then h.info("a swarm's tasks run on the default model: give your agents a model to pick from")
  else h.ok("a swarm picks its tasks' models from your agents': " .. table.concat(pm, ", ")) end
  if C.agents then
    if type(C.agents) ~= "table" then h.error("agents must be a list: { { cmd = { \"pi-acp\" }, model = \"devin/fusion\" } }") end
    for _, a in ipairs(type(C.agents) == "table" and C.agents or {}) do
      if type(a) ~= "table" then h.error("agents: each one is a table with a cmd") else agent(a, "agent " .. (a.name or a.key or "?")) end
    end
  end
  local pw = C.panel_width
  if (type(pw) == "number" and pw > 0) or (type(pw) == "string" and pw:match("^%s*[%d.]+%s*%%%s*$")) then
    h.ok(("panel_width: %s (%d columns now)"):format(pw, require("sepal.panel").width(pw)))
  else h.error("panel_width must be columns (46), a fraction (0.3) or a percent (\"30%\")") end
  h.ok(C.sakura and "sakura: blossom pinks for sepal's accents" or "sakura off: your colorscheme's colors")
  if type(C.highlights) ~= "table" then h.error("highlights must be a table: { SepalOk = { fg = \"#a3be8c\" } }") end
  if type(C.icons) ~= "table" then h.error("icons must be a table: { landed = \"✔\" }") end
  if pcall(require, "fidget") then h.ok("fidget.nvim found: progress spinners") else h.info("fidget.nvim not found: plain notifications") end
  if pcall(require, "fff") then h.ok("fff.nvim found: <c-c><c-f> in a task picks files with it") else h.info("fff.nvim not found: <c-c><c-f> in a task prompts for a path") end
  local ss = C.task_sharpen
  if ss == nil then
    h.info("task_sharpen not set: <c-c><c-s> in a task does nothing")
  elseif not argv(ss) then
    h.error("task_sharpen must be an argv list, e.g. { \"claude\", \"-p\", \"...\" }")
  elseif vim.fn.executable(ss[1]) == 0 then
    h.error("task_sharpen: " .. ss[1] .. " is not executable")
  else
    h.ok("task_sharpen: " .. ss[1])
  end
end

return M
