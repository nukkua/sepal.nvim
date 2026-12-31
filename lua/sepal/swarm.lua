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
-- option), else by the orchestrate's agent with that model; a swarm of its own when the plan says so
local function spec(e, i)
  local p, a = e.plan[i], nil
  for _, x in ipairs(p.model and C().agents or {}) do if x.model == p.model then a = vim.deepcopy(x); break end end
  a = a or vim.tbl_extend("force", e.agent or {}, { model = p.model }) -- no model: the agent's, else models.implement
  return { text = M.subtask(e, i), agent = next(a) and a or nil, kind = p.swarm and "orchestrate" or nil }
end

-- the swarm e is a task of
function M.parent(e)
  for _, s in ipairs(inbox.list(e.root)) do if vim.tbl_contains(s.swarm or {}, e.id) then return s end end
end
-- the same, when it lands as a whole (e.whole): each task that's done is merged into the swarm's own result
-- (e.parts, folded on e.base0), where those after it start, and only that result lands. One of several tasks sent
-- to wait for L, one inside another swarm, and one a feat's work was split into (S). The others' tasks land one by one
function M.whole_of(e)
  local s = M.parent(e)
  return s and s.whole and s.status ~= "planned" and s or nil
end

-- the tasks of swarm e still in the inbox, in the plan's order
local function tasks(e)
  local out = {}
  for _, id in ipairs(e.swarm or {}) do out[#out + 1] = id and inbox.find(e.root, id) or nil end
  return out
end
-- those at work, also inside its swarms
function M.at_work(e)
  local out = {}
  for _, t in ipairs(tasks(e)) do
    if session().running(t) then out[#out + 1] = t end
    vim.list_extend(out, M.at_work(t))
  end
  return out
end
local function part(e, id)
  for i, p in ipairs(e.parts or {}) do if p.id == id then return i end end
end
-- whether e, landing as a whole, has a task at work or done but not in its result yet
function M.late(e)
  return #M.at_work(e) > 0 or vim.iter(tasks(e)):any(function(t) return t.status == "ready" end)
end

-- the items idx of e's plan as tasks. False when they couldn't start
local function start(e, idx, on_fail)
  local es, why = session().start_many(vim.tbl_map(function(i) return spec(e, i) end, idx), e.root, e.whole and "manual" or e.land,
    on_fail or function(why)
      for _, i in ipairs(idx) do e.swarm[i] = false end
      inbox.changed(e)
      notify(why, ERROR)
    end, e.whole and e or nil)
  if not es then notify(why, ERROR); return false end
  for n, i in ipairs(idx) do e.swarm[i] = es[n].id end
  inbox.changed(e)
  return true
end

-- each task a verify rejected gets what it asked of it, as its next turn
local function send_back(e)
  local asks = e.rejected
  e.rejected, e.why, e.status = nil, nil, "swarmed"
  inbox.changed(e)
  for _, a in ipairs(asks) do
    local id = (e.swarm or {})[a[1]]
    local t = id and inbox.find(e.root, id)
    if not t then notify(("task %d is gone from the inbox: %s"):format(a[1], a[2]))
    elseif t.kind then notify(("%s is a swarm, reply to its task: %s"):format(t.title, a[2]))
    else session().continue(t, "Another agent checked your change against its task and asks this of it:\n" .. a[2]) end
  end
end

-- s: a planned orchestrate becomes its tasks, one per item of its plan, each run by the agent with
-- the item's model (agents option), else by the orchestrate's agent with that model; they land like the orchestrate was sent
-- (<c-c><c-c> by themselves, <c-c><c-w> all together on L). On one a verify rejected tasks of: sends them back
function M.swarm(e)
  if e.kind ~= "orchestrate" then return notify("only a swarm has a plan to swarm") end
  if session().running(e) then return notify("it's still planning") end
  if e.status == "needs" and e.rejected then return send_back(e) end
  if e.status == "swarmed" then return notify("already swarmed: its tasks are in the inbox") end
  if e.status ~= "planned" or #(e.plan or {}) == 0 then return notify("it has no plan to swarm: r asks for one") end
  if session()._t.landing[e.id] then return notify("a moment: it's " .. session()._t.landing[e.id]) end
  if e.landed then return notify("it landed already: U takes it back first") end
  if #M.at_work(e) > 0 then return notify("the tasks of its last plan are running: x stops them first") end
  -- planned again: only what it had before its first plan (S) stays
  local had = e.swarm and vim.tbl_filter(function(p) return not p.id end, e.parts or {})
    or e.result and { { from = e.base0 or e.base, to = e.result } } or {}
  e.parts, e.result = had[1] and had or nil, had[1] and had[1].to or nil
  e.whole = e.nested or e.parts ~= nil or (e.land or C().land) == "manual" and #e.plan > 1 or nil
  local function go()
    local now = {} -- the items after none start now, the rest once theirs are done (see advance)
    for i, p in ipairs(e.plan) do if not p.after then now[#now + 1] = i end end
    e.status, e.swarm = "swarmed", {}
    for i = 1, #e.plan do e.swarm[i] = false end -- false: waiting for the tasks it's after
    local function back() e.status, e.swarm = "planned", nil; inbox.changed(e) end
    if not start(e, now, function(why) back(); notify(why, ERROR) end) then return back() end
    local waiting = #e.plan - #now
    notify(("swarm: %s · %s started%s"):format(e.title, plan_summary(e.plan), waiting > 0 and (", %d after them"):format(waiting) or ""))
  end
  if not e.whole then return go() end
  session().start_whole(e, function(ok)
    if not ok then return notify("could not save your work tree (git add / write-tree failed)", ERROR) end
    if e.status == "planned" then go() end
  end)
end

-- a task of e (t) is done: each one waiting starts once all it's after are, from your work tree (or e's result)
-- with their changes in it; once all are, the swarm's check runs on them together (session.check_swarm)
local function advance(e, t)
  local function over(k)
    local id = e.swarm[k]
    local x = id and inbox.find(e.root, id)
    if not x then return id and part(e, id) ~= nil end -- dropped, its change is in
    return x.status == "nochange" or x.status == (e.whole and "merged" or "landed")
  end
  local idx = {}
  for i, p in ipairs(e.plan or {}) do
    if e.swarm[i] == false and vim.iter(p.after or {}):all(over) then idx[#idx + 1] = i end
  end
  if #idx > 0 then
    if start(e, idx) and t then
      notify(("swarm: %s · %s %s, %s started"):format(e.title, t.title, e.whole and "merged" or "landed", plural(#idx, "task")))
    end
    return
  end
  for k in ipairs(e.swarm) do if not over(k) then return end end
  if not e.whole then return session().check_swarm(e) end
  local landing = session()._t.landing
  e.result = e.result or e.base
  landing[e.id] = "being merged"
  require("sepal.git").stat_bg(e.root, e.base, e.result, function(st)
    landing[e.id], e.stat = nil, st
    session().check_swarm(e)
  end)
end

-- the tasks of e, landing as a whole, that are done go into its result one at a time, then it goes on (advance).
-- The result is folded again from all of them, so a task a reply changed takes the place of what it was
function M.merge(e, last)
  local S = session()
  local landing = S._t.landing
  if landing[e.id] or S.running(e) then return end -- it looks again when that's over
  local t
  for _, x in ipairs(tasks(e)) do if x.status == "ready" and not landing[x.id] then t = x; break end end
  if not t then return advance(e, last) end
  local parts, k = vim.deepcopy(e.parts or {}), part(e, t.id)
  parts[k or #parts + 1] = { id = t.id, from = t.base, to = t.result }
  landing[e.id], landing[t.id] = "being merged", "being merged"
  require("sepal.git").rebase_base_bg(e.root, "", e.base0, S._ref(e, "result"), parts, function(result)
    landing[e.id], landing[t.id] = nil, nil
    if t.status ~= "ready" or t.result ~= parts[k or #parts].to then return M.merge(e, last) end -- replied to meanwhile
    if result then
      e.parts, e.result, e.status, e.why, e.checked = parts, result, "swarmed", nil, nil
      t.status, t.why = "merged", nil
      inbox.batch(function() inbox.changed(t); inbox.changed(e) end)
      last = t
    else S.clash(t, e, k ~= nil) end
    M.merge(e, last)
  end)
end

-- t landed, or had nothing to change: the swarm it's part of goes on
function M.cascade(t)
  local e = M.parent(t)
  if not e then return end
  if e.whole then
    if e.status ~= "planned" then M.merge(e) end
  elseif e.status == "swarmed" or e.status == "needs" then advance(e, t) end
end

-- c on a swarm: its tasks that were cut short go on; none was: its own merge or check does
function M.go_on(e)
  local cut = vim.tbl_filter(function(t) return vim.tbl_contains({ "interrupted", "stopped", "error" }, t.status) end, tasks(e))
  for _, t in ipairs(cut) do session().resume(t) end
  if #cut > 0 then return end
  if #M.at_work(e) > 0 then return notify("its tasks are still at work") end
  if e.whole and not e.landed then return M.merge(e) end
  if e.in_check then return session().check_swarm(e) end
  notify("nothing of it was cut short")
end

-- act(task, next) on each of list, the next one once it's done with the one before: it stops at the first that can't
local function each(list, act, on_done)
  local function go(i)
    if list[i] then return act(list[i], function() go(i + 1) end) end
    if on_done then on_done() end
  end
  go(1)
end

-- L on a swarm or on a task of one, for session.land: true when it isn't a result that lands by itself
function M.land(e)
  local s = M.whole_of(e)
  if s then -- it's fine as it is: into the swarm's result
    local busy = session()._t.landing[e.id] or session()._t.landing[s.id]
    if e.status == "merged" then notify("it's in its swarm's result: L on " .. s.title .. " lands it")
    elseif not e.result then notify("nothing to land")
    elseif busy then notify("a moment: it's " .. busy)
    elseif session().running(s) then notify("a moment: its swarm is being checked")
    else
      e.status, e.why = "ready", nil
      inbox.changed(e)
      M.merge(s)
    end
    return true
  end
  if not e.swarm or e.status == "planned" then return false end
  if e.whole then
    if not M.late(e) then return false end
    if #M.at_work(e) > 0 then notify("its tasks are still at work") else M.merge(e) end -- done but not in it: a quit came first
    return true
  end
  local list = vim.tbl_filter(function(t)
    return t.result and not session().running(t) and vim.tbl_contains({ "ready", "needs", "undone" }, t.status)
      and not (t.landed and t.landed.to == t.result)
  end, tasks(e))
  if #list == 0 then notify("none of its tasks waits to land"); return true end
  if e.status == "undone" then e.status = "swarmed"; inbox.changed(e) end
  each(list, function(t, next_) session().land(t, false, next_) end)
  return true
end

-- U on a swarm whose tasks landed one by one: all of them out, the last ones first. False: it has its own result
function M.undo(e, on_done)
  if not e.swarm or e.whole or e.status == "planned" then return false end
  local list = {}
  for _, t in ipairs(tasks(e)) do if t.landed then table.insert(list, 1, t) end end
  local unsaved = session().unsaved(list)
  if #list == 0 then notify("none of its tasks has landed")
  elseif #M.at_work(e) > 0 or session().running(e) then notify("its tasks are still at work: x stops them first")
  elseif #unsaved > 0 then notify("save these first: " .. table.concat(unsaved, ", "), vim.log.levels.WARN)
  else
    each(list, function(t, next_) session().undo(t, next_) end, function()
      e.status, e.why, e.rejected = "undone", nil, nil
      inbox.changed(e)
      if on_done then on_done() end
    end)
  end
  return true
end

-- B on a swarm whose tasks land one by one: one branch of all their changes. False: it has its own result
function M.branch_all(e)
  if not e.swarm or e.whole or e.status == "planned" then return false end
  local parts = {}
  for _, t in ipairs(tasks(e)) do
    if t.result then parts[#parts + 1] = { from = t.base0 or t.base, to = t.result } end
  end
  if #parts == 0 then notify("nothing to branch"); return true end
  if #M.at_work(e) > 0 then notify("its tasks are still at work"); return true end
  require("sepal.git").rebase_base_bg(e.root, "", parts[1].from, session()._ref(e, "branch"), parts, function(result)
    if not result then return notify("no branch: " .. e.title .. ": its tasks' changes conflict", vim.log.levels.WARN) end
    session().branch(e, parts[1].from, result)
  end)
  return true
end

-- the feat that changed path last in e: e itself, unless it's a swarm (nil: none of its tasks)
function M.owner(e, path)
  if not e.swarm then return e end
  local list = tasks(e)
  for i = #list, 1, -1 do
    local t = list[i]
    if vim.tbl_contains(t.stat and t.stat.paths or {}, path) then return M.owner(t, path) end
  end
end

-- S: a feat too big for one agent becomes a swarm: a planner splits what's left of it, and what it did so far is
-- where its tasks start. A running one is stopped first. In a swarm it stays that swarm's task, and starts by itself
function M.split(e)
  local S = session()
  if e.kind or e.bout then return notify("only a feat splits into a swarm") end
  if inbox.foreign(e) then return notify("it runs in another Neovim") end
  if e.landed then return notify("it landed already: U takes it back first") end
  if S._t.landing[e.id] then return notify("a moment: it's " .. S._t.landing[e.id]) end
  if S.running(e) then
    local j = S._t.jobs[e.id]
    if j then j.after = function() M.split(e) end end
    S.stop(e)
    if j then return end
  end
  local s, had = M.parent(e), e.result and e.stat and e.stat.files > 0
  local prompt = had and ("\n\nPart of it is done, each task starts with it: `git diff %s %s`. Plan only what's left."):format(e.base0 or e.base, e.result) or ""
  if not had then e.result, e.stat = nil, nil end
  e.kind, e.nested, e.start = "orchestrate", s ~= nil or nil, not had and s and s.whole and e.base or nil
  for _, k in ipairs({ "session", "model", "checked", "check_out", "why", "error", "summary", "assumptions", "redo", "in_check", "same_way",
    "format", "format_left", "usage" }) do e[k] = nil end
  e.attempts, e.time = 0, os.time()
  S._launch(e, e.task .. prompt .. "\n" .. contract.notes(e))
  notify("splitting into a swarm: " .. e.title)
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
  if not e.kind and (e.status == "ready" or e.status == "landed") and e.result then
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
  if e.kind ~= "orchestrate" or not e.swarm or not vim.tbl_contains({ "swarmed", "needs", "ready", "landed" }, e.status) then return notify("only a swarmed plan or a ready or landed task verifies") end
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
