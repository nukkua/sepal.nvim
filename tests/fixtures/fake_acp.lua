-- a scripted ACP agent: nvim -l tests/fixtures/fake_acp.lua. Logs each method (with its modeId,
-- modelId or config value) to $SEPAL_T/acp, each session's cwd to $SEPAL_T/cwd and each prompt to $SEPAL_T/prompts.
-- A turn: a tool call on a.txt, $SEPAL_EDIT run in its cwd ($SEPAL_FIX instead in a loaded
-- session), usage, then its reply in two chunks: "Did it." and its assumptions.
-- $SEPAL_FAIL=start: "boom" and exit 1 before answering; =quit: exit 1 mid-turn.
-- $SEPAL_HOLD: after its tool call it waits for $SEPAL_T/go-<worktree basename>, or a session/cancel.
-- $SEPAL_ASK: asks to run a command outside its worktree first (needs you under "worktree").
-- $SEPAL_REPLY: a file whose text is its reply instead. $SEPAL_USAGE: a usage_update's JSON (none without it).
-- $SEPAL_QUOTA: a quota/status_update's JSON, as claude-agent-acp sends. session/new's _meta goes to $SEPAL_T/meta.
-- $SEPAL_COST: each turn adds this many USD to its session's cost and reports the session's total, as ACP's
-- usage_update does (kept in $SEPAL_T/cost: a loaded session goes on from it, a new one starts at 0).
-- $SEPAL_ACP_ASK=path: asks to edit path (relative: in its cwd) and writes it if allowed (the
-- outcome to $SEPAL_T/outcomes); read:path asks to read it. $SEPAL_ACP_ROGUE=path: writes path whatever it's allowed.
-- $SEPAL_ACP_TOOL=title: asks to run that tool (no paths, kind other). $SEPAL_ACP_RESULT: writes .sepal/result.md. $SEPAL_ACP_PLAN, $SEPAL_ACP_VERDICT: plan.json's,
-- verdict.json's text. $SEPAL_ACP_NOLOAD: no loadSession. $SEPAL_ACP_LOADFAIL: session/load
-- answers an error. $SEPAL_ACP_REFUSE=method: that method (a set_* request) answers an error.
-- $SEPAL_ACP_VERSION: the protocol version it answers. $SEPAL_ACP_NOMODELS: offers no model option
-- (none is set). $SEPAL_ACP_DELEGATE: arguments for a call to the session's real MCP delegate tool.
-- $SEPAL_ACP_SAY: text it says before its first tool call.
local env, T = os.getenv, os.getenv("SEPAL_T")
local stdout, stderr = io.stdout, io.stderr
local function log(name, s)
  local f = assert(io.open(T .. "/" .. name, "a"))
  f:write(s .. "\n")
  f:close()
end
local function put(p, s)
  vim.fn.mkdir(vim.fs.dirname(p), "p")
  local f = assert(io.open(p, "w"))
  f:write(s)
  f:close()
end
local function send(m)
  m.jsonrpc = "2.0"
  stdout:write(vim.json.encode(m) .. "\n")
  stdout:flush()
end
if env("SEPAL_FAIL") == "start" then
  stderr:write("boom\n")
  os.exit(1)
end

-- stdin read on the loop: a session/cancel is seen even mid-turn
local q, partial, eof, cancelled = {}, "", false, false
local stdin = vim.uv.new_pipe()
stdin:open(0)
stdin:read_start(function(_, data)
  if not data then eof = true; return end
  local s = partial .. data
  for l in s:gmatch("([^\n]*)\n") do
    local m = vim.json.decode(l, { luanil = { object = true, array = true } })
    if m.method == "session/cancel" then cancelled = true; log("acp", "session/cancel") else q[#q + 1] = m end
  end
  partial = s:match("[^\n]*$")
end)
local function recv()
  vim.wait(3600000, function() return #q > 0 or eof end, 5)
  if #q == 0 then os.exit(0) end
  return table.remove(q, 1)
end

local sid, cwd, nid, loaded = nil, nil, 100, false
local server
local function update(u) send({ method = "session/update", params = { sessionId = sid, update = u } }) end
-- asks permission for a tool call: the outcome
local function ask(title, kind, path)
  nid = nid + 1
  send({ id = nid, method = "session/request_permission", params = { sessionId = sid,
    toolCall = { toolCallId = "w" .. nid, title = title, kind = kind, locations = path and { { path = path } } or nil },
    options = { { optionId = "ok", name = "Allow", kind = "allow_once" }, { optionId = "no", name = "Reject", kind = "reject_once" } } } })
  while true do
    local m = recv()
    if m.id == nid and not m.method then return m.result.outcome end
  end
end
local function read(p)
  local f = io.open(p)
  if not f then return nil end
  local s = f:read("a")
  f:close()
  return s
end
local function turn(m)
  cancelled = false
  log("prompts", m.params.prompt[1].text .. "\n--")
  if env("SEPAL_ACP_SAY") then update({ sessionUpdate = "agent_message_chunk", content = { type = "text", text = env("SEPAL_ACP_SAY") } }) end
  -- like the real adapters: a bare tool name first, what it does in an update
  update({ sessionUpdate = "tool_call", toolCallId = "t1", title = "edit", kind = "edit", status = "pending" })
  update({ sessionUpdate = "tool_call_update", toolCallId = "t1", title = "Edit " .. cwd .. "/a.txt",
    locations = { { path = cwd .. "/a.txt" } } })
  if env("SEPAL_USAGE") then
    local usage = vim.json.decode(env("SEPAL_USAGE"))
    usage.sessionUpdate = "usage_update"
    update(usage)
  end
  if env("SEPAL_QUOTA") then send({ method = "quota/status_update", params = vim.json.decode(env("SEPAL_QUOTA")) }) end
  if env("SEPAL_COST") then
    local total = (tonumber(read(T .. "/cost")) or 0) + tonumber(env("SEPAL_COST"))
    put(T .. "/cost", tostring(total))
    update({ sessionUpdate = "usage_update", used = 1000, size = 200000, cost = { amount = total, currency = "USD" } })
  end
  if env("SEPAL_HOLD") then
    local release = T .. "/go-" .. vim.fs.basename(cwd)
    vim.wait(3600000, function() return cancelled or vim.uv.fs_stat(release) ~= nil end, 5)
    if not cancelled then assert(os.remove(release)) end
  end
  if cancelled then return send({ id = m.id, result = { stopReason = "cancelled" } }) end
  if env("SEPAL_FAIL") == "quit" then os.exit(1) end
  if env("SEPAL_ASK") then
    local o = ask("Bash: curl example.com", "execute")
    if cancelled then return send({ id = m.id, result = { stopReason = "cancelled" } }) end
    log("outcomes", o.optionId or o.outcome)
  end
  if env("SEPAL_ACP_ASK") then -- read:path asks to read it
    local kind, p = env("SEPAL_ACP_ASK"):match("^(read):(.*)$")
    p = p or env("SEPAL_ACP_ASK")
    p = p:sub(1, 1) == "/" and p or cwd .. "/" .. p
    local o = ask((kind and "Read " or "Write ") .. p, kind or "edit", p)
    log("outcomes", o.optionId or o.outcome)
    if o.optionId == "ok" and not kind then put(p, "asked\n") end
  end
  if env("SEPAL_ACP_TOOL") then
    local o = ask(env("SEPAL_ACP_TOOL"), "other")
    log("outcomes", o.optionId or o.outcome)
  end
  if env("SEPAL_ACP_ROGUE") then put(cwd .. "/" .. env("SEPAL_ACP_ROGUE"), "rogue\n") end
  local edit = loaded and env("SEPAL_FIX") or env("SEPAL_EDIT")
  if edit then os.execute("cd '" .. cwd .. "' && " .. edit) end
  if env("SEPAL_ACP_DELEGATE") and server then
    local vars = {}
    for _, v in ipairs(server.env) do vars[v.name] = v.value end
    if vars.SEPAL_DELEGATE then
      local call = { id = 1, method = "tools/call", params = { name = "delegate", arguments = vim.json.decode(env("SEPAL_ACP_DELEGATE")) } }
      local out = vim.system({ server.command, unpack(server.args) }, { env = vars, stdin = vim.json.encode(call) .. "\n" }):wait(8000)
      log("delegated", out.stdout .. out.stderr)
    end
  end
  if env("SEPAL_ACP_RESULT") then put(cwd .. "/.sepal/result.md", "Did it, from the file.\n- kept the old API\n- no new deps (a.txt:2)\n") end
  if env("SEPAL_ACP_PLAN") then put(cwd .. "/.sepal/plan.json", env("SEPAL_ACP_PLAN")) end
  if env("SEPAL_ACP_VERDICT") then put(cwd .. "/.sepal/verdict.json", env("SEPAL_ACP_VERDICT")) end
  update({ sessionUpdate = "tool_call_update", toolCallId = "t1", status = "completed" })
  local reply = env("SEPAL_REPLY") and read(env("SEPAL_REPLY")) or "Did it.\n\nAssumptions:\n- kept the old API\n- no new deps"
  local cut = math.floor(#reply / 2)
  update({ sessionUpdate = "agent_thought_chunk", content = { type = "text", text = "Thinking it\nover" } }) -- never the reply
  update({ sessionUpdate = "agent_message_chunk", content = { type = "text", text = reply:sub(1, cut) } })
  update({ sessionUpdate = "agent_message_chunk", content = { type = "text", text = reply:sub(cut + 1) } })
  send({ id = m.id, result = { stopReason = "end_turn" } })
end
local function session_result()
  local r = { sessionId = sid, modes = { currentModeId = "default",
    availableModes = { { id = "default", name = "Default" }, { id = "acceptEdits", name = "Accept edits" }, { id = "plan", name = "Plan" } } } }
  if env("SEPAL_ACP_SPLIT") then -- agy acp's split model + thought_level config options and full availableModels ids
    r.models = { currentModelId = "gemini-helium-high", availableModels = {
      { modelId = "gemini-helium-high", name = "Gemini Helium (High)" },
      { modelId = "gemini-helium-low", name = "Gemini Helium (Low)" },
      { modelId = "gemini-4-hydrogen-low", name = "Gemini Hydrogen (Low)" },
      { modelId = "gemini-4-hydrogen-xhigh", name = "Gemini Hydrogen (XHigh)" },
    } }
    r.modes = { currentModeId = "default", availableModes = {
      { id = "default", name = "Default" },
      { id = "accept-edits", name = "Accept edits" },
      { id = "plan", name = "Plan" },
    } }
    r.configOptions = {
      { id = "model", category = "model", type = "select", currentValue = "gemini-helium",
        options = { { value = "gemini-helium", name = "Gemini Helium" }, { value = "gemini-4-hydrogen", name = "Gemini Hydrogen" } } },
      { id = "thought_level", category = "thought_level", type = "select", currentValue = "high",
        options = { { value = "low" }, { value = "medium" }, { value = "high" }, { value = "xhigh" } } },
    }
  elseif not env("SEPAL_ACP_NOMODELS") then -- the model as a config option, like claude-agent-acp and pi-acp
    r.configOptions = { { id = "model", category = "model", type = "select", currentValue = "claude-opus-5-5[1m]",
      options = { { value = "claude-opus-5-5[1m]", name = "Opus" }, { group = "aliases", name = "Aliases",
        options = { { value = "opus" }, { value = "sonnet" }, { value = "haiku", name = "Haiku 5.5" }, { value = "devin/fusion" } } } } }, -- pi-acp's provider/id
      { id = "effort", category = "thought_level", type = "select", currentValue = "medium",
        options = { { value = "low" }, { value = "medium" }, { value = "high" } } } }
    if env("SEPAL_ACP_DEFAULT") then -- claude-agent-acp's "default" row, its model in the description
      r.configOptions[1].currentValue = "default"
      table.insert(r.configOptions[1].options, 1, { value = "default", name = "Default (recommended)", description = "Opus 5.5" })
    end
  end
  return r
end
while true do
  local m = recv()
  if m.method then
    local p = m.params or {}
    local arg = p.modeId or p.modelId or p.value
    log("acp", m.method .. (arg and " " .. arg or ""))
  end
  if m.method == "initialize" then
    log("startup", vim.uv.cwd()) -- where it was spawned: a warm start's repo, before its worktree
    log("pid", tostring(vim.uv.os_getpid()))
    if env("PI_ACP_PI_COMMAND") then log("pi", env("PI_ACP_PI_COMMAND") .. "|" .. tostring(env("SEPAL_PI")) .. "|" .. tostring(env("SEPAL_MCP"))) end
    if env("SEPAL_LEFT") then log("left", env("SEPAL_LEFT")) end
    log("countdown", env("CLAUDE_CODE_TOTAL_TOKENS_REMINDER") or "-")
    send({ id = m.id, result = { protocolVersion = tonumber(env("SEPAL_ACP_VERSION") or "1"),
      agentCapabilities = { loadSession = not env("SEPAL_ACP_NOLOAD") } } })
  elseif m.method == "session/new" then
    sid, cwd = "s1", m.params.cwd
    if m.params._meta then put(T .. "/meta", vim.json.encode(m.params._meta)) end
    os.remove(T .. "/cost")
    log("cwd", cwd)
    server = m.params.mcpServers and m.params.mcpServers[1]
    for _, s in ipairs(m.params.mcpServers or {}) do
      log("mcp", s.name)
      for _, v in ipairs(s.env or {}) do
        if v.name == "SEPAL_LEFT" then log("mcp_left", v.value) end
      end
    end
    send({ id = m.id, result = session_result() })
    update({ sessionUpdate = "agent_message_chunk", content = { type = "text", text = "fake v1 banner" } }) -- before any prompt
  elseif m.method == "session/load" then
    if env("SEPAL_ACP_LOADFAIL") then send({ id = m.id, error = { code = -32000, message = "no such session" } }) else
      sid, cwd, loaded = m.params.sessionId, m.params.cwd, true
      log("cwd", cwd)
      update({ sessionUpdate = "agent_message_chunk", content = { type = "text", text = "an old reply" } }) -- replayed history
      local r = session_result()
      r.sessionId = nil
      send({ id = m.id, result = r })
    end
  elseif m.method == "session/set_mode" or m.method == "session/set_config_option" or m.method == "session/set_model" then
    if m.method == env("SEPAL_ACP_REFUSE") or (env("SEPAL_ACP_REFUSE_OPT") and (m.params or {}).configId == env("SEPAL_ACP_REFUSE_OPT")) then
      send({ id = m.id, error = { code = -32000, message = "refused" } })
    else send({ id = m.id, result = vim.empty_dict() }) end
  elseif m.method == "session/prompt" then turn(m)
  elseif m.id and m.method then send({ id = m.id, error = { code = -32601, message = "no " .. m.method } })
  end
end
