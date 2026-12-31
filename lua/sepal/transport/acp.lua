-- sepal.transport.acp — any agent with an Agent Client Protocol adapter (agentclientprotocol.com,
-- protocol version 1, checked 2026-12). sepal advertises no fs or terminal capability: the agent
-- works in the worktree with its own tools.
-- A session per run; resume loads the old one when the
-- agent can (agentCapabilities.loadSession), else a new one starts. A model is set through the
-- session's "model" config option (session/set_config_option), else the unstable session/set_model.
-- Started warm (no o.cwd), the process and initialize run while its worktree is made, and its
-- session opens with handle.open(cwd) once there is one.

local M = {}
M.PROTOCOL = 1
local QUIET, QUIET_MAX = 15, 200 -- ms without a banner chunk before a new session's first prompt, at most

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
local function paths(locs)
  local out = {}
  for _, l in ipairs(type(locs) == "table" and locs or {}) do
    if type(l) == "table" and type(l.path) == "string" then out[#out + 1] = l.path end
  end
  return out
end

-- Remaining context and plan quota are appended to subsequent session/prompt calls when known.
-- Opt out with SEPAL_TOKENS_LEFT=off.
local LEFT_ENV = "SEPAL_TOKENS_LEFT"
M.LEFT_NOTE = "After turns you may be told the tokens left in your context window and, when known, in the plan."
  .. " Pace long work by them. A full context is compacted and you go on: never stop or cut work short for it."
  .. " A plan limit that runs out stops you: when one is nearly used up, get what you have working first."
local function left_off(v) return v == "off" or v == "0" or v == "false" end
function M.counted(agent)
  agent = agent or {}
  local v = (agent.env or {})[LEFT_ENV] or vim.env[LEFT_ENV]
  return not left_off(v)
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

function M.start(o)
  local emit, agent = o.on_event, o.agent
  local sid, ready, queued, loading, resumed, tools, pending = nil, false, {}, false, false, {}, {}
  local turns, cancelled = 0, false -- text outside a turn (an adapter's banner) is no reply
  local settle -- after a new session: called on each chunk of the adapter's banner until they stop
  local rpc, why
  local is_counted = M.counted(agent)
  local usage, quota
  local cwd, opened, opener = o.cwd -- the session's cwd: open() gives it on a warm start (o.spawn, o.cwd nil)
  -- session/new or session/load on a cwd, once there is one and initialize is answered
  local function open(at)
    cwd = at or cwd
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
    if is_counted then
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
    emit({ type = "tool", id = t.id, title = t.title or "tool", kind = t.kind or "other", status = t.status, paths = t.paths or {} })
  end
  local function update(u)
    if loading or type(u) ~= "table" then return end -- a loaded session replays its old turns: not this run's
    local k = u.sessionUpdate
    if settle and (k == "agent_message_chunk" or k == "agent_thought_chunk") then settle() end
    if k == "agent_message_chunk" and turns > 0 then
      local t = texts(u.content)
      if t then emit({ type = "message", text = t }) end
    elseif k == "agent_thought_chunk" and turns > 0 then
      local t = texts(u.content)
      if t then emit({ type = "thought", text = t }) end
    elseif k == "tool_call" or k == "tool_call_update" then tool(u)
    elseif k == "usage_update" and type(u.used) == "number" then
      usage = u
      emit({ type = "usage", used = u.used, size = u.size, cost = u.cost })
    end
  end
  rpc, why = require("sepal.transport.jsonrpc").start(require("sepal.transport").argv(agent.cmd), o.cwd or o.spawn, {
    on_notify = function(method, params)
      if method == "session/update" and type(params) == "table" then update(params.update)
      elseif method == "quota/status_update" and type(params) == "table" then
        quota = params
        local ev = limits(params)
        if ev.session or ev.week then emit(ev) end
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
      emit({ type = "permission", title = title or "a tool", kind = tc.kind or known.kind or "other",
        paths = tc.locations and paths(tc.locations) or known.paths or {}, options = opts,
        respond = function(id) -- nil: cancelled
          pending[reply] = nil
          reply({ outcome = id and { outcome = "selected", optionId = id } or { outcome = "cancelled" } })
        end })
    end,
    on_exit = function(code, stderr)
      emit({ type = "exit", code = code, stderr = stderr })
      emit = function(_) end -- its last event: the errors of what it left unanswered would end the run that replaced it
    end,
  }, agent.env)
  if not rpc then return nil, "could not run " .. tostring((agent.cmd or {})[1] or agent.cmd) .. ": " .. tostring(why) end
  local function session(r)
    if type(r) == "table" and r.sessionId then sid = r.sessionId end
    if resumed and not usage and type(o.usage) == "table" and type(o.usage.used) == "number" then
      local size = type(o.usage.size) == "number" and o.usage.size or type(o.usage.limit) == "number" and o.usage.limit or nil
      if size then usage = { used = o.usage.used, size = size } end
    end
    r = type(r) == "table" and r or {}
    local models = type(r.models) == "table" and r.models or nil
    local opt
    for _, c in ipairs(type(r.configOptions) == "table" and r.configOptions or {}) do
      if type(c) == "table" and not opt and (c.category == "model" or c.id == "model") then opt = c end
    end
    -- its model: exact match in the model config option, else the unstable set_model (only for a
    -- listed modelId); a request it refuses leaves it on its current one, warned of in started
    local after, model = {}, opt and opt.currentValue or models and models.currentModelId
    local want = o.model
    local vals = opt and values(opt) or {}
    local agent_opts = type(agent.options) == "table" and agent.options or {}
    local model_changed = false
    if want and opt and vim.tbl_contains(vals, want) then
      model_changed = opt.currentValue ~= want
      if model_changed then
        after[#after + 1] = { "session/set_config_option", { sessionId = sid, configId = opt.id, value = want },
          function(err) if not err then model = want end end }
      else
        model = want
      end
    elseif want and models then
      local avail = type(models.availableModels) == "table" and models.availableModels or nil
      local listed = not opt and not avail
      for _, m in ipairs(avail or {}) do
        if type(m) == "table" and m.modelId == want then listed = true break end
      end
      if listed then
        model_changed = models.currentModelId ~= want
        if model_changed then
          after[#after + 1] = { "session/set_model", { sessionId = sid, modelId = want },
            function(err) if not err then model = want end end }
        else
          model = want
        end
      end
    end
    -- its mode: readonly_mode for read-only runs, mode for the others; only one it has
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
    -- its other config options (effort, thought_level…): id -> value, set when it offers that value
    local no_opts = {}
    local ids = vim.tbl_keys(agent_opts)
    table.sort(ids) -- one order every run
    for _, id in ipairs(ids) do
      local v, c = agent_opts[id], nil
      for _, x in ipairs(type(r.configOptions) == "table" and r.configOptions or {}) do
        if type(x) == "table" and x.id == id then c = x break end
      end
      if c and vim.tbl_contains(values(c), v) then
        if c.currentValue ~= v or (c.category == "thought_level" and model_changed) then
          after[#after + 1] = { "session/set_config_option", { sessionId = sid, configId = id, value = v },
            function(err) if err then no_opts[#no_opts + 1] = id .. "=" .. tostring(v) end end }
        end
      else no_opts[#no_opts + 1] = id .. "=" .. tostring(v) end
    end
    -- some adapters send a startup banner right after session/new: prompt once it's quiet, so the
    -- banner falls outside the turn. The wait runs along with the set_* requests
    local quiet, set = resumed, false
    local function flush()
      if not (quiet and set) or cancelled then return end
      settle, ready = nil, true
      for _, t in ipairs(queued) do prompt(t) end
      queued = {}
    end
    if not resumed then
      local gen, t0 = 0, vim.uv.now()
      settle = function()
        gen, quiet = gen + 1, false
        local g = gen
        vim.defer_fn(function()
          if settle and g == gen then quiet = true; flush() end
        end, math.max(math.min(QUIET, t0 + QUIET_MAX - vim.uv.now()), 0))
      end
      settle()
    end
    -- every set_* answer is in: what it runs on is known
    local function started_()
      if cancelled then return end
      emit({ type = "started", session_id = sid, resumed = resumed, model = type(model) == "string" and model or nil,
        wanted = want, no_mode = no_mode, no_options = #no_opts > 0 and table.concat(no_opts, ", ") or nil })
      set = true
      flush()
    end
    -- the set_* requests all at once, not one per answer
    local function go()
      local left_n = #after
      local function answer(cb)
        return function(_, err)
          cb(err)
          left_n = left_n - 1
          if left_n == 0 then started_() end
        end
      end
      for _, a in ipairs(after) do rpc.request(a[1], a[2], answer(a[3])) end
      if left_n == 0 then started_() end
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
      rpc.request("session/new", { cwd = cwd, mcpServers = {} }, function(r, e)
        if e or type(r) ~= "table" or not r.sessionId then return fail("no session: " .. tostring(e and e.message)) end
        session(r)
      end)
    end
    opener = function()
      if o.resume and caps.loadSession then
        sid, loading = o.resume, true
        return rpc.request("session/load", { sessionId = o.resume, cwd = cwd, mcpServers = {} }, function(r, e)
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
