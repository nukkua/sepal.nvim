-- sepal.delegate — a swarm inside one task. Independent parts share a snapshot, not a chat
-- or checkout. A dependent part starts from the caller's worktree after its prerequisites merge.
local M = {}
local git = require("sepal.git")

local function run(o, base, part, reply)
  local task, edit, agent = part.task, part.edit, part.agent or o.agent
  local dir = o.cwd .. "-sub-" .. vim.uv.hrtime()
  local child, over, checking_out
  local function finish(text, err)
    if over then return end
    over = true
    if child then child.close() end
    if not checking_out and vim.uv.fs_stat(dir) then git.remove_worktree(o.root, dir) end
    -- The caller can't follow an absolute path into a checkout that no longer exists.
    local function relative(s) return s and s:gsub(vim.pesc(dir .. "/"), ""):gsub(vim.pesc(dir), ".") end
    reply(relative(text), relative(err))
  end
  local function merge(base, text)
    git.result(o.root, dir, base, nil, nil, function(result)
      if over then return end
      if not result then return finish(nil, "could not save the subagent's changes") end
      git.plan_bg(o.cwd, base, result, function(changes, err)
        if over then return end
        if not changes then return finish(nil, err or "your files kept changing") end
        for _, c in ipairs(changes) do
          if c.conflict then return finish(nil, "overlap in " .. c.rel .. ": nothing applied") end
        end
        local ok, why = pcall(git.apply, changes)
        if not ok then return finish(nil, "could not apply all changes: " .. tostring(why)) end
        finish(("Applied changes to %d files.\n"):format(#changes) .. text)
        git.stat_bg(o.root, base, result, function(stat) o.state(part, { stat = stat }) end)
      end)
    end)
  end
  local answer, tools, stale = "", {}, false
  local function event(ev)
    if over or not child then return end
    if ev.type == "started" then
      o.event(ev, dir, not edit, part)
      child.prompt(task .. "\n\n---\nYou are a subagent in a temporary worktree. "
        .. (edit and "Edit only what was requested, here. Don't commit, push or switch branches. The parent checks the combined result."
          or "Read only. Don't edit anything.") .. " Reply briefly with findings, relative paths and anything unfinished. No delegation.")
    elseif ev.type == "message" then
      if stale then answer, stale = "", false end -- what it said before its last tool call is narration, not the answer
      if #answer <= 4000 then answer = answer .. ev.text end -- MCP clips the last chunk at a character
    elseif ev.type == "exit" then finish(nil, "subagent exited before finishing")
    elseif ev.type == "turn_end" then
      child.close(); child = nil
      if ev.reason ~= "end_turn" then return finish(nil, ev.error or ev.reason or "subagent failed") end
      local text = vim.trim(answer)
      if edit then merge(base, text)
      elseif text == "" then finish(nil, "subagent gave no answer")
      else finish(text) end
    else
      if ev.type == "tool" and not tools[ev.id] then tools[ev.id], stale = true, true end
      o.event(ev, dir, not edit)
    end
  end
  -- warm, like a task's agent: it initializes while its worktree is made. A mapped agent without a model runs on its own default
  local err
  child, err = require("sepal.transport").start("acp", { spawn = o.root, agent = agent, model = agent.model or not part.agent and o.model or nil,
    readonly = not edit, on_event = event })
  if not child then finish(nil, err); return function() end end
  checking_out = true
  local started, why = pcall(git.add_worktree, o.root, dir, base, function(ok, failed)
    checking_out = false
    if over then
      if vim.uv.fs_stat(dir) then git.remove_worktree(o.root, dir) end
      return
    end
    if not ok then return finish(nil, failed) end
    child.open(dir)
  end)
  if not started then checking_out = false; finish(nil, tostring(why)) end
  return function() finish(nil, "cancelled") end
end

-- Validate the whole request before starting anything. In particular, never accept an agent or
-- command from the socket, and don't silently turn an invalid dependency into parallel work.
local function plan(a)
  if type(a) ~= "table" then return nil, "expected a task or tasks" end
  if a.tasks ~= nil and (type(a.tasks) ~= "table" or vim.tbl_count(a) ~= 1) then return nil, "use task or tasks, not both" end
  local parts = a.tasks or { a }
  if type(parts) ~= "table" or not vim.islist(parts) or #parts < 1 or #parts > 16 then return nil, "expected 1 to 16 tasks" end
  for i, p in ipairs(parts) do
    if type(p) ~= "table" or type(p.task) ~= "string" or not p.task:find("%S") or (p.edit ~= nil and type(p.edit) ~= "boolean")
      or p.difficulty ~= nil and not vim.tbl_contains({ "easy", "medium", "hard" }, p.difficulty) then return nil, "invalid task " .. i end
    for k in pairs(p) do
      if k ~= "task" and k ~= "edit" and k ~= "difficulty" and k ~= "after" then return nil, "unknown task field " .. k end
    end
    if p.after ~= nil then
      if type(p.after) ~= "table" or not vim.islist(p.after) then return nil, "after must be a list" end
      for _, k in ipairs(p.after) do
        if type(k) ~= "number" or k % 1 ~= 0 or k < 1 or k >= i then return nil, "task " .. i .. " can only follow earlier tasks" end
      end
    end
    local agent, err = require("sepal").delegate_agent(p.difficulty)
    if err then return nil, err end
    if agent and agent.transport and agent.transport ~= "acp" then return nil, "delegation requires an ACP agent" end
    p.agent = agent
  end
  return parts
end

local function batch(o, parts, reply)
  o.plan(parts)
  local results, cancel, started, running, stopped = {}, {}, {}, 0, false
  -- run each part as soon as a slot and what it needs are there: one that ends starts the next, without waiting for the others
  local function fill()
    local ready = {}
    for i, p in ipairs(parts) do
      if not started[i] and not results[i] then
        local wait = false
        for _, k in ipairs(p.after or {}) do
          if not results[k] then wait = true
          elseif results[k].error then
            results[i] = { error = "skipped: task " .. k .. " failed" }
            o.state(p, { status = "skipped" })
            break
          end
        end
        if not wait and not results[i] then ready[#ready + 1] = i end
      end
    end
    local now = vim.list_slice(ready, 1, o.reserve(running + #ready) - running)
    if #now == 0 then return running == 0 and reply(results) end
    for _, i in ipairs(now) do
      started[i] = true
      o.state(parts[i], { status = "running" })
    end
    running = running + #now
    git.snapshot(o.cwd, nil, function(base)
      if stopped then return end
      for _, i in ipairs(now) do
        local function done(text, err)
          if stopped then return end
          results[i], cancel[i], running = { text = text, error = err }, nil, running - 1
          o.state(parts[i], { status = err and "error" or "done", title = err })
          fill()
        end
        if base then cancel[i] = run(o, base, parts[i], done)
        else done(nil, "could not snapshot your worktree") end
      end
    end)
  end
  fill()
  return function()
    stopped = true
    for _, stop in pairs(cancel) do stop() end
    for i, p in ipairs(parts) do if not results[i] then o.state(p, { status = "stopped" }) end end
    o.reserve(0)
  end
end

-- A private socket per turn, not the editor's RPC socket. One JSON line in, one answer out.
function M.listen(path, o)
  local server, active, cancel = vim.uv.new_pipe(), nil, nil
  local function close()
    if active then active:close(); active = nil end
    if cancel then cancel(); cancel = nil end
  end
  if not server:bind(path) or not server:listen(1, function(err)
    if err then return end
    local client, line = vim.uv.new_pipe(), ""
    server:accept(client)
    if active then return client:close() end
    active = client
    local function reply(results, why)
      if active ~= client then return end
      active, cancel = nil, nil
      client:write(vim.json.encode({ results = results, error = why }), function() client:close() end)
    end
    client:read_start(vim.schedule_wrap(function(_, data)
      if active ~= client then return end
      if not data or cancel or #line + #data > 65536 then return close() end
      line = line .. data
      if not line:find("\n", 1, true) then return end
      local ok, a = pcall(vim.json.decode, line)
      if not ok then return reply(nil, "invalid request") end
      local parts, why = plan(a)
      if not parts then return reply(nil, why) end
      cancel = batch(o, parts, reply)
    end))
  end) then server:close(); return end
  return function()
    if not server:is_closing() then server:close(); os.remove(path) end
    close()
  end
end

return M
