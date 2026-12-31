-- sepal.swarm — a swarm: a planner reads your repo and plans the work as tasks (sepal.contract
-- reads its plan), you edit the plan in the inbox, s starts each task with its model, v has the
-- planner check what they did. Also :Sepal qf (the quickfix list as a plan) and v on a feat.

local M = {}
local inbox = require("sepal.inbox")
local contract = require("sepal.contract")
local function session() return require("sepal.session") end
local function sepal() return require("sepal") end
local function C() return require("sepal").config() end
local function notify(...) return sepal().notify(...) end
local ERROR = vim.log.levels.ERROR
local function plural(n, word) return ("%d %s%s"):format(n, word, n == 1 and "" or "s") end

-- "3 tasks: 2 opus, 1 sonnet"
local function plan_summary(plan)
  local n, order = {}, {}
  for _, p in ipairs(plan) do
    local m = p.model or "default"
    if not n[m] then order[#order + 1] = m end
    n[m] = (n[m] or 0) + 1
  end
  return plural(#plan, "task") .. ": " .. table.concat(vim.tbl_map(function(m) return n[m] .. " " .. m end, order), ", ")
end
M.plan_summary = plan_summary

-- e's request as the goal its tasks share: without its Done when and Files, nor a pasted Selection: block, cut when
-- huge so it doesn't ride in every task's prompt
local GOAL_MAX = 600
local function overall(task)
  local out, files, sel = {}, false, 0
  for l in vim.gsplit(task, "\n") do
    if sel == 1 then sel = l:match("^%s*```") and 2 or 1
    elseif sel == 2 then sel = l:match("^%s*```%s*$") and 0 or 2
    elseif l:match("^%s*Selection:") then sel = 1
    elseif l:match("^%s*Files:%s*$") then files = true
    elseif not (files and l:match("^%s*[-*]%s")) then
      files = false
      if not l:match("^%s*Done when:") then out[#out + 1] = l end
    end
  end
  local s = vim.trim(table.concat(out, "\n"))
  return vim.fn.strchars(s) > GOAL_MAX and vim.fn.strcharpart(s, 0, GOAL_MAX - 1) .. "…" or s
end

-- the task that item i of e's plan becomes: its own text, e's check when it has none, the plan's
-- request as context and its other tasks, so it sticks to its part
function M.subtask(e, i)
  local plan = e.plan
  local t = plan[i].task
  if e.check and not ("\n" .. t):match("\n%s*Done when:") then t = t .. "\n\nDone when: " .. e.check end
  if #plan > 1 then
    local after = plan[i].after
    local o = { "", ("Part of a plan, task %d of %d (%s: do only this one):"):format(i, #plan, after
      and "it starts once tasks " .. table.concat(after, ", ") .. " have landed, their changes are in your worktree" or "the others run in parallel") }
    for k, p in ipairs(plan) do o[#o + 1] = ("%d. %s"):format(k, p.title) end
    local goal = e.task and overall(e.task) or ""
    if goal ~= "" then vim.list_extend(o, { "", "The overall goal, only as context (do only your part):", goal }) end
    t = t .. "\n" .. table.concat(o, "\n")
  end
  return t
end


-- :Sepal qf: the quickfix list as a planned orchestrate, one task per file (siblings never collide
-- when landing), no planner. The entry, or nil, why
function M.plan_from_qf(cwd)
  local root = require("sepal.git").root(cwd)
  if not root then return nil, "not in a git repository: a task runs in a git worktree" end
  local by, order = {}, {}
  for _, it in ipairs(vim.fn.getqflist()) do
    if it.bufnr > 0 and vim.api.nvim_buf_is_valid(it.bufnr) then
      local name = vim.api.nvim_buf_get_name(it.bufnr)
      local rel = vim.fs.relpath(root, name) or name
      if not by[rel] then by[rel] = {}; order[#order + 1] = rel end
      table.insert(by[rel], ("%d: %s"):format(it.lnum, vim.trim(it.text)))
    end
  end
  if #order == 0 then return nil, "the quickfix list is empty" end
  local items = vim.tbl_map(function(rel)
    local l = by[rel]
    return { title = ("fix %s: %s"):format(rel, plural(#l, "item")), model = nil,
      task = "Goal: fix these in " .. rel .. "\n" .. table.concat(l, "\n") .. "\nFiles:\n- @" .. rel }
  end, order)
  local e = session()._entry(("Fix the quickfix list (%d files)"):format(#order), root, nil, "orchestrate")
  e.plan, e.status, e.check = items, "planned", C().check or (sepal().find_check(root))
  inbox.changed(e)
  notify(("◇ plan ready: %s · %s · s in :Sepal inbox makes the tasks, m sets a model"):format(e.title, plan_summary(e.plan)))
  return e
end

-- item i of e's plan as a start_many spec: its task, run by the agent with the item's model (agents
-- option), else by the orchestrate's agent with that model
local function spec(e, i)
  local p, a = e.plan[i], nil
  for _, x in ipairs(p.model and C().agents or {}) do if x.model == p.model then a = vim.deepcopy(x); break end end
  a = a or vim.tbl_extend("force", e.agent or {}, { model = p.model }) -- no model: the agent's, else models.implement
  return { text = M.subtask(e, i), agent = next(a) and a or nil }
end

-- s: a planned orchestrate becomes its tasks, one per item of its plan, each run by the agent with
-- the item's model (agents option), else by the orchestrate's agent with that model; they land like the orchestrate was sent (<c-c><c-c> by themselves, <c-c><c-w> on L)
function M.swarm(e)
  if e.kind ~= "orchestrate" then return notify("only a swarm has a plan to swarm") end
  if session().running(e) then return notify("it's still planning") end
  if e.status == "swarmed" then return notify("already swarmed: its tasks are in the inbox") end
  if e.status ~= "planned" or #(e.plan or {}) == 0 then return notify("it has no plan to swarm: r asks for one") end
  local specs, now = {}, {} -- the items after none start now, the rest once theirs land (see cascade)
  for i, p in ipairs(e.plan) do
    if not p.after then specs[#specs + 1], now[#now + 1] = spec(e, i), i end
  end
  local es, why = session().start_many(specs, e.root, e.land, function(why)
    e.status, e.swarm = "planned", nil
    inbox.changed(e)
    notify(why, ERROR)
  end)
  if not es then return notify(why, ERROR) end
  e.status, e.swarm = "swarmed", {}
  for i = 1, #e.plan do e.swarm[i] = false end -- false: waiting for the tasks it's after
  for n, i in ipairs(now) do e.swarm[i] = es[n].id end
  inbox.changed(e)
  local waiting = #e.plan - #now
  notify(("swarm: %s · %s started%s"):format(e.title, plan_summary(e.plan), waiting > 0 and (", %d after them"):format(waiting) or ""))
end

-- t landed: in the swarm it's part of, each task waiting for it starts once all it's after have
-- landed, from your work tree (their changes in it), landing like the swarm was sent; once all
-- have landed, the swarm's check runs on them together (session.check_swarm)
function M.cascade(t)
  for _, e in ipairs(inbox.list(t.root)) do
    if (e.status == "swarmed" or e.status == "needs") and vim.tbl_contains(e.swarm or {}, t.id) then
      local idx = {}
      for i, p in ipairs(e.plan or {}) do
        local ready = e.swarm[i] == false and vim.iter(p.after or {}):all(function(k)
          local x = e.swarm[k] and inbox.find(e.root, e.swarm[k])
          return x ~= nil and x.status == "landed"
        end)
        if ready then idx[#idx + 1] = i end
      end
      if #idx == 0 then
        local all = vim.iter(e.swarm):all(function(id)
          local x = id and inbox.find(e.root, id)
          return x and x.status == "landed" or false
        end)
        return all and session().check_swarm(e)
      end
      local es, why = session().start_many(vim.tbl_map(function(i) return spec(e, i) end, idx), e.root, e.land, function(why)
        for _, i in ipairs(idx) do e.swarm[i] = false end
        inbox.changed(e)
        notify(why, ERROR)
      end)
      if not es then return notify(why, ERROR) end
      for n, i in ipairs(idx) do e.swarm[i] = es[n].id end
      inbox.changed(e)
      return notify(("swarm: %s · %s landed, %s started"):format(e.title, t.title, plural(#idx, "task")))
    end
  end
end

-- a plan task's text as a verify reads it: its Goal and Done when, not its Files:/Context:/Shared: blocks
local function brief(task)
  local out, skip = {}, false
  for l in vim.gsplit(task, "\n") do
    local f = l:match("^(%u[%w ]*)[:(]")
    if f then f = vim.trim(f); skip = f == "Files" or f == "Context" or f == "Shared" end
    if not skip and vim.trim(l) ~= "" then out[#out + 1] = l end
  end
  return table.concat(out, "\n")
end

-- what a passing check can't tell, for every verify
local BEYOND = "A passing check isn't proof: say so too if it weakened a test or a check to pass, or changed anything its task didn't ask for."

-- v (or once all have landed, see session's second_look): the planner checks what each swarmed task did against what it asked of it, in its own chat
-- (read-only, in a throwaway worktree), on the verify model (see model). A task it rejects: the swarm needs you.
-- On a ready or landed feat: an ask on the model you pick (an agent's model runs on that agent) reviews
-- its changes against its task, in a chat of its own; the feat stays as it is
function M.verify(e)
  if session().running(e) then return notify("it's still verifying") end
  if (e.status == "ready" or e.status == "landed") and e.result then
    local function run(m)
      e.verify_model = m
      inbox.changed(e)
      local a
      for _, x in ipairs(C().agents or {}) do if m and x.model == m then a = x break end end
      a = a or vim.tbl_extend("force", e.agent and session().agent_of(e.agent) or {}, { model = m })
      local text = table.concat({ "Goal: verify " .. e.title,
        "Another agent did the task below. Did it do all the task asked, and is it right?",
        ("Read its changes with `git diff %s %s`; change nothing. Say ok, or what's wrong or missing, in a few lines."):format(e.base0 or e.landed and e.landed.from or e.base, e.result),
        BEYOND,
        "", "---", "", e.task }, "\n")
      local _, why = session().start(text, e.root, nil, nil, "ask", a)
      if why then notify(why, ERROR) end
    end
    local v = (C().models or {}).verify -- set: no question each time
    if v then return run(v) end
    return require("sepal").pick_model(e.title .. " verify model", e.verify_model, run)
  end
  if e.kind ~= "orchestrate" or e.status ~= "swarmed" and e.status ~= "needs" then return notify("only a swarmed plan or a ready or landed task verifies") end
  local p = { "Verify the tasks your plan was swarmed into: did each do what you asked of it, and do they fit together?",
    "Read each one's changes with the git diff under it; change nothing. For each task say ok or what's wrong or missing,"
      .. " and what to ask of it then. Be concise: one short line per task, no preamble or summary.", BEYOND, "" }
  for i, id in ipairs(e.swarm or {}) do
    local t, item = id and inbox.find(e.root, id), (e.plan or {})[i] or {}
    if t and session().running(t) then return notify("its tasks are still running: v once they're over") end
    local ck = t and t.check and t.checked ~= nil and (" · `%s` %s"):format(t.check, t.checked and "passes" or "fails") or ""
    p[#p + 1] = ("%d. %s · %s%s"):format(i, item.title or t and t.title or "task", t and t.status or id and "gone from the inbox" or "not started: what it's after hasn't landed", ck)
    local text = item.task and brief(item.task)
    if text and vim.trim(text) ~= "" then p[#p + 1] = (text:gsub("[^\n]+", "   %0")) end
    if t and t.result then p[#p + 1] = ("   Changes: git diff %s %s"):format(t.base0 or t.base, t.result) end
  end
  p[#p + 1] = contract.notes_for("verify")
  e.verifying, e.error, e.time = true, nil, os.time()
  session()._launch(e, table.concat(p, "\n"))
end


return M
