-- sepal.transport.acp — any agent with an Agent Client Protocol adapter (agentclientprotocol.com,
-- protocol version 1, checked 2026-12). sepal advertises no fs or terminal capability (neither
-- claude-agent-acp nor pi-acp would use them): the agent works in the worktree with its own tools,
-- and sepal's MCP server's (M.servers). A session per run; resume loads the old one when the
-- agent can (agentCapabilities.loadSession), else a new one starts. A model is set through the
-- session's "model" config option (session/set_config_option), else the unstable session/set_model.
-- Started warm (no o.cwd), the process and initialize run while its worktree is made, and its
-- session opens with handle.open(cwd) once there is one.

local M = {}
M.PROTOCOL = 1

local function texts(c)
  return type(c) == "table" and c.type == "text" and type(c.text) == "string" and c.text or nil
end
-- the values a select config option offers, flat or in groups
local function values(opt)
  local out = {}
  for _, x in ipairs(type(opt.options) == "table" and opt.options or {}) do
    if type(x) == "table" and x.value ~= nil then out[#out + 1] = x.value
    elseif type(x) == "table" then vim.list_extend(out, values(x)) end
  end
  return out
end
-- the entry of opt that has value v (in a group too)
local function entry(opt, v)
  for _, x in ipairs(type(opt.options) == "table" and opt.options or {}) do
    if type(x) == "table" and x.value == v then return x end
    local g = type(x) == "table" and x.value == nil and entry(x, v)
    if g then return g end
  end
end
local function paths(locs)
  local out = {}
  for _, l in ipairs(type(locs) == "table" and locs or {}) do
    if type(l) == "table" and type(l.path) == "string" then out[#out + 1] = l.path end
  end
  return out
end

-- sepal's own MCP server (sepal.transport.mcp) for a session in cwd: its tools save the agent reads
local DIR = vim.fs.dirname(debug.getinfo(1, "S").source:sub(2))
local MCP = vim.fs.joinpath(DIR, "mcp.lua")
-- bare: without the repo tools, only delegate if it has it; left_file: remaining tokens file for adapters without a native hook
function M.servers(cwd, delegate, bare, left_file)
  if bare and not delegate then return {} end
  local vars = { { name = "SEPAL_RTP", value = vim.o.runtimepath } }
  if delegate then vars[#vars + 1] = { name = "SEPAL_DELEGATE", value = delegate } end
  if bare then vars[#vars + 1] = { name = "SEPAL_MCP_TOOLS", value = "delegate" } end
  if left_file then vars[#vars + 1] = { name = "SEPAL_LEFT", value = left_file } end
  return { { name = "sepal", command = vim.v.progpath, args = { "--clean", "-l", MCP, cwd }, env = vars } }
end
-- Every model measured (Claude, Pi DeepSeek/Astra, Agy Helium) edits on fewer tokens with its own tools
-- (tests/mcp_cost.md): skip search tools on edits unless $SEPAL_MCP_TOOLS names them; keep them for read-only runs.
function M.bare(agent, readonly)
  if readonly or vim.env.SEPAL_MCP_TOOLS or (agent.env or {}).SEPAL_MCP_TOOLS then return false end
  return true
end
function M.is_agy(agent)
  local argv = require("sepal.transport").argv(agent and agent.cmd)
  return vim.fs.basename(argv[1] or "") == "agy"
end
-- agy's lazy MCP schemas cost ~500 tokens/turn, while dropping MCP on a lookup forces 800-line
-- built-in File reads on follow-ups (tests/mcp_cost.md): keep the server attached for agy.
function M.keep_mcp(agent) return M.is_agy(agent) end
-- pi-acp passes mcpServers on to pi untouched (it reads only its mcp.json, 2026-12): run pi through
-- pi/pi, a wrapper loading sepal's extension, which registers the server from $SEPAL_MCP. The
-- process starts before its session's cwd is known, so the cwd goes last (pi/sepal.ts appends it)
local WRAPPER = vim.fs.joinpath(DIR, "../../../pi/pi")
-- Agents are told what they have left (context window and, when known, plan quota): kept in a temp file
-- read by Claude's PostToolBatch hook, pi's tool_result extension, or MCP tool footers for other adapters,
-- and appended to subsequent session/prompt calls between turns. Opt out with SEPAL_TOKENS_LEFT=off (or
-- Claude Code's $CLAUDE_CODE_TOTAL_TOKENS_REMINDER for Claude, whose built-in counter starts at 15M and
-- stays at 0 after compaction).
local LEFT_ENV = "SEPAL_TOKENS_LEFT"
local OWN = "CLAUDE_CODE_TOTAL_TOKENS_REMINDER"
M.LEFT_NOTE = "After tool calls or turns you may be told the tokens left in your context window and, when known, in the plan."
  .. " Pace long work by them. A full context is compacted and you go on: never stop or cut work short for it."
  .. " A plan limit that runs out stops you: when one is nearly used up, get what you have working first."
local function claude(agent)
  for _, a in ipairs(require("sepal.transport").argv(agent and agent.cmd)) do -- npx's too: "@agentclientprotocol/claude-agent-acp"
    if vim.fs.basename(a):match("^claude%-agent%-acp") then return true end
  end
  return false
end
local function is_pi(agent)
  local argv = require("sepal.transport").argv(agent and agent.cmd)
  return vim.fs.basename(argv[1] or "") == "pi-acp"
end
local function left_off(v) return v == "off" or v == "0" or v == "false" end
function M.counted(agent)
  agent = agent or {}
  local v = (agent.env or {})[LEFT_ENV] or vim.env[LEFT_ENV]
  if left_off(v) then return false end
  if claude(agent) and ((agent.env or {})[OWN] or vim.env[OWN]) then return false end
  return true
end
-- the hooks that print file for Claude (SessionStart re-reminds after compaction; initial note is in contract.lua).
-- A subagent's calls (agent_id in the hook's input) have their own window: nothing for them
local function hooks(file)
  local function run(cmd) return { type = "command", command = cmd, timeout = 5 } end
  return { hooks = {
    SessionStart = { { matcher = "compact", hooks = { run("echo " .. vim.fn.shellescape(M.LEFT_NOTE)) } } },
    PostToolBatch = { { hooks = { run(([[grep '"agent_id":' >/dev/null || cat %s 2>/dev/null || true]]):format(vim.fn.shellescape(file))) } } },
  } }
end
-- remaining context and quota as a single plain line (nil when neither is known)
local function left(usage, quota)
  local out = {}
  if usage and type(usage.size) == "number" and type(usage.used) == "number" then
    out[1] = ("context: %d of %d tokens left"):format(math.max(usage.size - usage.used, 0), usage.size)
  end
  for _, p in ipairs(quota and type(quota.pools) == "table" and quota.pools or {}) do
    for _, m in ipairs(p.poolId ~= "extra_usage" and type(p.meters) == "table" and p.meters or {}) do
      if type(m.usedPercent) == "number" then
        out[#out + 1] = ("%s: %d%% left"):format(p.poolId == "plan" and m.label or p.label, math.max(100 - m.usedPercent, 0))
      end
    end
  end
  return #out > 0 and table.concat(out, " · ") or nil
end
-- the plan's session (5-hour) and week limits of a quota/status_update, for the panel
local WINDOWS = { five_hour = "session", seven_day = "week" }
local function limits(quota)
  local ev = { type = "quota" }
  for _, p in ipairs(type(quota.pools) == "table" and quota.pools or {}) do
    for _, m in ipairs(p.poolId == "plan" and type(p.meters) == "table" and p.meters or {}) do
      local k = WINDOWS[m.meterId]
      if k and type(m.usedPercent) == "number" then
        ev[k] = { used = m.usedPercent, resets = type(m.resetsAt) == "string" and m.resetsAt or nil }
      end
    end
  end
  return ev
end
local function env(agent, delegate, no_mcp, file)
  if claude(agent) then
    return M.counted(agent) and vim.tbl_extend("force", { [OWN] = "off" }, agent.env or {}) or agent.env
  end
  if not is_pi(agent) then return agent.env end
  return vim.tbl_extend("force", {
    PI_ACP_PI_COMMAND = WRAPPER,
    SEPAL_PI = vim.env.SEPAL_PI or vim.env.PI_ACP_PI_COMMAND or "pi", -- a nested sepal mustn't wrap itself
    SEPAL_MCP = no_mcp and not delegate and "" or vim.json.encode({ command = vim.v.progpath, args = { "--clean", "-l", MCP },
      env = { SEPAL_RTP = vim.o.runtimepath, SEPAL_DELEGATE = delegate, SEPAL_MCP_TOOLS = no_mcp and "delegate" or nil } }),
    SEPAL_LEFT = file or nil,
  }, agent.env or {})
end
-- a call of its tools (titled "sepal: outline_file" by claude-agent-acp, mcp__sepal__outline_file by its
-- name): a search of the worktree, except delegate which can edit it
-- agy names no server ("MCP Tool outline_file"): only our tools' names count there
local MINE = { outline_file = true, find_symbol = true, get_definition = true, search_code = true }
local function ours(title)
  if type(title) ~= "string" then return end
  local name = title:match("^sepal: ([%w_]+)$") or title:match("^mcp__sepal__([%w_]+)$") or title:match("^MCP Tool ([%w_]+)$")
  if name == "delegate" then return "edit" end
  if MINE[name] then return "search" end
end

function M.start(o)
  local emit, agent = o.on_event, o.agent
  local bare = M.bare(agent, o.readonly, o.model)
  local sid, ready, queued, loading, resumed, tools, pending = nil, false, {}, false, false, {}, {}
  local turns, cancelled = 0, false -- text outside a turn (an adapter's banner) is no reply
  local settle -- after a new session: called on each update until the adapter's startup ones stop
  local rpc, why
  local is_claude, pi_agent, is_counted = claude(agent), is_pi(agent), M.counted(agent)
  local file, usage, quota, last_left = is_counted and vim.fn.tempname() or nil, nil, nil, nil
  local mcp_left = file and not is_claude and not pi_agent and file or nil
  -- Only sepal can account for the workers it starts. Task is the old name of Claude's Agent tool. The others do nothing
  -- in a session that ends with its turn, works alone and shows no findings list: their schemas were 3200 tokens a turn (2026-12)
  local meta = is_claude and { claudeCode = { options = {
    disallowedTools = { "Agent", "Task", "ScheduleWakeup", "ReportFindings", "ListAgents", "SendMessage" }, settings = file and hooks(file),
  } } } or nil
  local function tell()
    if not file then return end
    local s = left(usage, quota)
    if not s or s == last_left then return end
    last_left = s
    local body = is_claude and vim.json.encode({ hookSpecificOutput = { hookEventName = "PostToolBatch", additionalContext = s } }) or s
    pcall(vim.fn.writefile, { body }, file)
  end
  local cwd, no_mcp, opened, opener = o.cwd, o.no_mcp -- the session's cwd: open() gives it on a warm start (o.spawn, o.cwd nil)
  -- session/new or session/load on a cwd, once there is one and initialize is answered
  local function open(at, skip_mcp)
    cwd = at or cwd
    if skip_mcp ~= nil then no_mcp = skip_mcp end
    if opened or not cwd or not opener then return end
    opened = true
    opener()
  end
  local function fail(msg)
    emit({ type = "turn_end", reason = "error", error = msg })
    if rpc then rpc.kill() end
  end
  local function prompt(text)
    if cancelled then return end
    if is_counted and not is_claude then
      local s = left(usage, quota)
      if s then text = text .. "\n\n" .. s end
    end
    turns = turns + 1
    rpc.request("session/prompt", { sessionId = sid, prompt = { { type = "text", text = text } } }, function(r, err)
      turns = turns - 1
      if err then return emit({ type = "turn_end", reason = "error", error = tostring(err.message) }) end
      emit({ type = "turn_end", reason = type(r) == "table" and r.stopReason or "end_turn" })
    end)
  end
  local function tool(u)
    local t = tools[u.toolCallId] or { id = u.toolCallId }
    tools[u.toolCallId] = t
    for _, k in ipairs({ "title", "kind", "status" }) do if type(u[k]) == "string" then t[k] = u[k] end end
    if u.locations then t.paths = paths(u.locations) end
    local kind = ours(t.title)
    if kind then t.kind, t.paths = kind, { cwd } end
    emit({ type = "tool", id = t.id, title = t.title or "tool", kind = t.kind or "other", status = t.status, paths = t.paths or {} })
  end
  local function update(u)
    if settle then settle() end
    if loading or type(u) ~= "table" then return end -- a loaded session replays its old turns: not this run's
    local k = u.sessionUpdate
    if k == "agent_message_chunk" and turns > 0 then
      local t = texts(u.content)
      if t then emit({ type = "message", text = t }) end
    elseif k == "agent_thought_chunk" and turns > 0 then -- agy thinks for seconds before it replies: shown meanwhile
      local t = texts(u.content)
      if t then emit({ type = "thought", text = t }) end
    elseif k == "tool_call" or k == "tool_call_update" then tool(u)
    elseif k == "usage_update" and type(u.used) == "number" then
      usage = u
      tell()
      emit({ type = "usage", used = u.used, size = u.size, cost = u.cost })
    end
  end
  rpc, why = require("sepal.transport.jsonrpc").start(require("sepal.transport").argv(agent.cmd), o.cwd or o.spawn, {
    on_notify = function(method, params)
      if method == "session/update" and type(params) == "table" then update(params.update)
      elseif method == "quota/status_update" and type(params) == "table" then
        quota = params
        tell()
        if is_claude then emit(limits(params)) end
      end
    end,
    on_request = function(method, params, reply)
      if method ~= "session/request_permission" or type(params) ~= "table" then
        return reply(nil, { code = -32601, message = "sepal doesn't offer " .. tostring(method) })
      end
      local tc = type(params.toolCall) == "table" and params.toolCall or {}
      local known = tools[tc.toolCallId] or {}
      local opts = {}
      for _, x in ipairs(type(params.options) == "table" and params.options or {}) do
        opts[#opts + 1] = { id = x.optionId, name = x.name, kind = x.kind }
      end
      pending[reply] = true -- kept till answered: a cancel answers the asks it leaves (ACP spec)
      local title = tc.title or known.title
      local kind = ours(title)
      emit({ type = "permission", title = title or "a tool", kind = kind or tc.kind or known.kind or "other",
        paths = kind and { cwd } or tc.locations and paths(tc.locations) or known.paths or {}, options = opts,
        respond = function(id) -- nil: cancelled
          pending[reply] = nil
          reply({ outcome = id and { outcome = "selected", optionId = id } or { outcome = "cancelled" } })
        end })
    end,
    on_exit = function(code, stderr)
      if file then os.remove(file) end
      emit({ type = "exit", code = code, stderr = stderr })
    end,
  }, env(agent, o.delegate, o.no_mcp or bare, file))
  if not rpc then return nil, "could not run " .. tostring((agent.cmd or {})[1] or agent.cmd) .. ": " .. tostring(why) end
  local function session(r)
    if type(r) == "table" and r.sessionId then sid = r.sessionId end
    if resumed and not usage and type(o.usage) == "table" and type(o.usage.used) == "number" then
      local size = type(o.usage.size) == "number" and o.usage.size or type(o.usage.limit) == "number" and o.usage.limit or nil
      if size then usage = { used = o.usage.used, size = size }; tell() end
    end
    r = type(r) == "table" and r or {}
    local models = type(r.models) == "table" and r.models or nil
    local opt, think
    for _, c in ipairs(type(r.configOptions) == "table" and r.configOptions or {}) do
      if type(c) == "table" then
        if not opt and (c.category == "model" or c.id == "model") then opt = c end
        if not think and (c.category == "thought_level" or c.id == "thought_level") then think = c end
      end
    end
    -- its model: set through the config option it lists ours in, else the unstable set_model (asked
    -- only for a listed modelId); a request it refuses leaves it on its current one, warned of in started
    local after, model = {}, opt and opt.currentValue or models and models.currentModelId
    local want, as, want_think = o.model, nil, nil -- as: the name of the one meant, what it then runs on and was asked for
    local vals = opt and values(opt) or {}
    local think_vals = think and values(think) or {}
    local agent_opts = type(agent.options) == "table" and agent.options or {}
    local model_changed = false
    local function match_model(w)
      if vim.tbl_contains(vals, w) then return w end
      -- pi-acp lists "devin/fusion": "fusion" is it when only one ends so
      local hits = vim.tbl_filter(function(v) return type(v) == "string" and vim.endswith(v, "/" .. w) end, vals)
      if #hits == 1 then return hits[1] end
      -- claude-agent-acp lists "haiku", named "Haiku 5.5": "claude-haiku-5-5" is it
      local id = w:lower():gsub("^claude%-", "")
      for _, v in ipairs(vals) do
        local x = entry(opt, v)
        if type(x.name) == "string" and x.name:lower():gsub("[ .]", "-") == id then return v, x.name end
      end
      -- agy lists "gemini-helium" / "gemini-4-hydrogen": "helium" / "hydrogen" is it when only one ends so
      local tail = "-" .. w:lower()
      hits = vim.tbl_filter(function(v) return type(v) == "string" and vim.endswith(v:lower(), tail) end, vals)
      if #hits == 1 then return hits[1] end
    end
    if want and opt then -- only one it offers: another would fail or be a different model
      local matched, name = match_model(want)
      -- split model + thought_level adapters (agy): "helium:high" or a listed models.availableModels id like "gemini-helium-low"
      if not matched and think then
        local base, lv = want:match("^(.-):([%a]+)$")
        if not base and models then
          for _, m in ipairs(type(models.availableModels) == "table" and models.availableModels or {}) do
            if type(m) == "table" and m.modelId == want then
              base, lv = want:match("^(.-)%-([%a]+)$")
              break
            end
          end
        end
        lv = lv and lv:lower()
        if base and lv and vim.tbl_contains(think_vals, lv) then
          matched, name = match_model(base)
          if matched then want_think = lv end
        end
      end
      if matched then
        want, as = matched, name
        model_changed = opt.currentValue ~= want
        if model_changed then
          after[#after + 1] = { "session/set_config_option", { sessionId = sid, configId = opt.id, value = want },
            function(err) if not err then model = as or want end end }
        else
          model = as or want
        end
      end
    elseif o.model and models then
      local avail = type(models.availableModels) == "table" and models.availableModels or nil
      local listed = not avail
      for _, m in ipairs(avail or {}) do
        if type(m) == "table" and m.modelId == o.model then listed = true end
      end
      if listed and models.currentModelId ~= o.model then
        after[#after + 1] = { "session/set_model", { sessionId = sid, modelId = o.model },
          function(err) if not err then model = o.model end end }
      elseif listed then
        model = o.model
      end
    end
    -- its mode: readonly_mode for read-only runs, mode for the others (e.g. Claude's acceptEdits, so
    -- it asks before anything else and `permissions` decides); only one it has
    local mode = o.readonly and agent.readonly_mode or not o.readonly and agent.mode or nil
    local has
    for _, m in ipairs(mode and type(r.modes) == "table" and r.modes.availableModes or {}) do
      if type(m) == "table" and m.id == mode then has = true end
    end
    local no_mode = mode and not has and mode or nil
    if has and r.modes.currentModeId ~= mode then
      after[#after + 1] = { "session/set_mode", { sessionId = sid, modeId = mode },
        function(err) if err then no_mode = mode end end } -- refused: on its default, warned of
    end
    -- its other config options (Claude's effort, agy's thought_level…): id -> value, set when it offers that value
    local no_opts, applied_think = {}, nil
    if want_think and think then
      if agent_opts[think.id] ~= nil then
        want_think = nil -- explicit agent.options wins
      elseif model_changed or think.currentValue ~= want_think then
        after[#after + 1] = { "session/set_config_option", { sessionId = sid, configId = think.id, value = want_think },
          function(err)
            if err then no_opts[#no_opts + 1] = think.id .. "=" .. want_think
            else applied_think = want_think end
          end }
      else
        applied_think = want_think
      end
    end
    local ids = vim.tbl_keys(agent_opts)
    table.sort(ids) -- one order every run
    for _, id in ipairs(ids) do
      local v, c = agent_opts[id], nil
      for _, x in ipairs(type(r.configOptions) == "table" and r.configOptions or {}) do
        if type(x) == "table" and x.id == id then c = x break end
      end
      if c and vim.tbl_contains(values(c), v) then
        if c.currentValue ~= v or (think and id == think.id and model_changed) then
          after[#after + 1] = { "session/set_config_option", { sessionId = sid, configId = id, value = v },
            function(err) if err then no_opts[#no_opts + 1] = id .. "=" .. tostring(v) end end }
        end
      else no_opts[#no_opts + 1] = id .. "=" .. tostring(v) end
    end
    local function flush()
      settle, ready = nil, true
      for _, t in ipairs(queued) do prompt(t) end
      queued = {}
    end
    -- every set_* answer is in: what it runs on is known
    local function started_()
      if cancelled then return end
      -- claude-agent-acp runs "default": its entry's description names the model it is (e.g. "Opus 5.5")
      local d = model == "default" and opt and entry(opt, model)
      if d and type(d.description) == "string" and d.description ~= "" then model = d.description end
      local wanted = as or want
      if want_think and applied_think then
        if type(model) == "string" and not model:find(":%a+$") then model = model .. ":" .. applied_think end
        if type(wanted) == "string" and not wanted:find(":%a+$") then wanted = wanted .. ":" .. applied_think end
      end
      emit({ type = "started", session_id = sid, resumed = resumed, model = type(model) == "string" and model or nil,
        wanted = wanted, no_mode = no_mode, no_options = #no_opts > 0 and table.concat(no_opts, ", ") or nil })
      if resumed then return flush() end
      -- pi-acp sends a banner as message text right after session/new: prompt once it's quiet
      -- (50ms without an update, 500ms at most), so the banner falls outside the turn
      local gen, t0 = 0, vim.uv.now()
      settle = function()
        gen = gen + 1
        local g = gen
        vim.defer_fn(function() if settle and g == gen then flush() end end, vim.uv.now() - t0 > 450 and 0 or 50)
      end
      settle()
    end
    -- the set_* requests all at once, not one per answer
    local function go()
      local left = #after
      local function answer(cb)
        return function(_, err)
          cb(err)
          left = left - 1
          if left == 0 then started_() end
        end
      end
      for _, a in ipairs(after) do rpc.request(a[1], a[2], answer(a[3])) end
      if left == 0 then started_() end
    end
    go()
  end
  rpc.request("initialize", { protocolVersion = M.PROTOCOL, clientInfo = { name = "sepal", version = "1" },
    clientCapabilities = { fs = { readTextFile = false, writeTextFile = false }, terminal = false } }, function(init, err)
    if err then return fail("initialize failed: " .. tostring(err.message)) end
    if type(init) ~= "table" or init.protocolVersion ~= M.PROTOCOL then
      return fail(("the agent speaks ACP %s, sepal %d"):format(tostring(type(init) == "table" and init.protocolVersion), M.PROTOCOL))
    end
    local caps = type(init.agentCapabilities) == "table" and init.agentCapabilities or {}
    local function fresh()
      rpc.request("session/new", { cwd = cwd, mcpServers = M.servers(cwd, o.delegate, no_mcp or bare, mcp_left), _meta = meta }, function(r, e)
        if e or type(r) ~= "table" or not r.sessionId then return fail("no session: " .. tostring(e and e.message)) end
        session(r)
      end)
    end
    opener = function()
      if o.resume and caps.loadSession then
        sid, loading = o.resume, true
        return rpc.request("session/load", { sessionId = o.resume, cwd = cwd, mcpServers = M.servers(cwd, o.delegate, no_mcp or bare, mcp_left), _meta = meta }, function(r, e)
          loading = false
          -- a session it can't load is gone on its side: start over (the task is sent again)
          if e then sid = nil; return fresh() end
          resumed = true
          session(r)
        end)
      end
      fresh()
    end
    open() -- started with a cwd: its session starts at once, as ever
  end)
  return {
    open = open,
    prompt = function(text) if ready then prompt(text) else queued[#queued + 1] = text end end,
    cancel = function()
      cancelled, settle, queued = true, nil, {}
      for reply in pairs(pending) do -- its unanswered asks get a cancelled outcome before the cancel
        pending[reply] = nil
        reply({ outcome = { outcome = "cancelled" } })
      end
      if turns == 0 then return rpc.kill() end
      rpc.notify("session/cancel", { sessionId = sid })
    end,
    close = rpc.kill,
  }
end

return M
