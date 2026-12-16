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

-- the task that item i of e's plan becomes: its own text, e's check when it has none, and the
-- plan's other tasks, so it sticks to its part
function M.subtask(e, i)
  local plan = e.plan
  local t = plan[i].task
  if e.check and not ("\n" .. t):match("\n%s*Done when:") then t = t .. "\n\nDone when: " .. e.check end
  if #plan > 1 then
    local after = plan[i].after
    local o = { "", ("Part of a plan, task %d of %d (%s: do only this one):"):format(i, #plan, after
      and "it starts once tasks " .. table.concat(after, ", ") .. " have landed, their changes are in your worktree" or "the others run in parallel") }
    for k, p in ipairs(plan) do o[#o + 1] = ("%d. %s"):format(k, p.title) end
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
-- landed, from your work tree (their changes in it), landing like the swarm was sent
function M.cascade(t)
  for _, e in ipairs(inbox.list(t.root)) do
    if e.status == "swarmed" and vim.tbl_contains(e.swarm or {}, t.id) then
      local idx = {}
      for i, p in ipairs(e.plan or {}) do
        local ready = e.swarm[i] == false and vim.iter(p.after or {}):all(function(k)
          local x = e.swarm[k] and inbox.find(e.root, e.swarm[k])
          return x ~= nil and x.status == "landed"
        end)
        if ready then idx[#idx + 1] = i end
      end
      if #idx == 0 then return end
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

-- G (:Sepal graph): e's plan as a graph in a tab of its own: a column per step, each task after the
-- ones it needs; side by side in a column they're separable. Redrawn as its tasks move, q closes
local GHL = { landed = "SepalOk", ready = "SepalOk", running = "SepalAccent", checking = "SepalAccent", queued = "SepalAccent",
  failed = "SepalError", error = "SepalError", needs = "SepalWarn", waiting = "SepalDim", planned = "SepalDim" }
local W = 30 -- a box's width
local function draw(b, e)
  local plan, depth, cols = e.plan or {}, {}, {}
  for i, p in ipairs(plan) do
    depth[i] = 1
    for _, k in ipairs(p.after or {}) do depth[i] = math.max(depth[i], (depth[k] or 0) + 1) end
    cols[depth[i]] = cols[depth[i]] or {}
    table.insert(cols[depth[i]], i)
  end
  local function fit(s) -- s cut or padded to the inside of a box
    s = vim.fn.strcharpart(s, 0, W - 4)
    return s .. (" "):rep(W - 4 - vim.fn.strdisplaywidth(s))
  end
  local lines, hls = {}, {}
  local chained = #vim.tbl_filter(function(p) return p.after end, plan)
  local head = { ("%s · %s"):format(e.title, plan_summary(plan)),
    ("%d separable, %d after others · %s · q closes"):format(#plan - chained, chained, e.status) }
  for c, col in ipairs(cols) do
    for r, i in ipairs(col) do
      local p, id = plan[i], e.swarm and e.swarm[i]
      local t = id and inbox.find(e.root, id)
      local st = t and t.status or id == false and "waiting" or id and "gone" or "planned"
      local box = { "╭─ " .. i .. " " .. ("─"):rep(W - 5 - #tostring(i)) .. "╮", "│ " .. fit(p.title) .. " │",
        "│ " .. fit((p.model or "default") .. " · " .. st) .. " │",
        "│ " .. fit(p.after and "after " .. table.concat(p.after, ", ") or "separable") .. " │", "╰" .. ("─"):rep(W - 2) .. "╯" }
      for k, l in ipairs(box) do
        local row = #head + 1 + (r - 1) * 6 + k
        local pre = c == 1 and "" or (k == 3 and p.after and " ──▶ " or "     ")
        local cur = lines[row] or ""
        cur = cur .. (" "):rep((c == 1 and 0 or (c - 1) * (W + 5) - 5) - vim.fn.strdisplaywidth(cur))
        hls[#hls + 1] = { row - 1, #cur + #pre, #cur + #pre + #l, GHL[st] or "SepalDim" }
        lines[row] = cur .. pre .. l
      end
    end
  end
  for k = 1, #head + 1 do lines[k] = head[k] or "" end
  for k = 1, #lines do lines[k] = lines[k] or "" end
  vim.bo[b].modifiable = true
  vim.api.nvim_buf_set_lines(b, 0, -1, false, lines)
  vim.bo[b].modifiable = false
  local ns = vim.api.nvim_create_namespace("sepal.graph")
  vim.api.nvim_buf_clear_namespace(b, ns, 0, -1)
  vim.api.nvim_buf_set_extmark(b, ns, 0, 0, { end_col = #lines[1], hl_group = "SepalTitle" })
  vim.api.nvim_buf_set_extmark(b, ns, 1, 0, { end_col = #lines[2], hl_group = "SepalDim" })
  for _, h in ipairs(hls) do vim.api.nvim_buf_set_extmark(b, ns, h[1], h[2], { end_col = h[3], hl_group = h[4] }) end
end
function M.graph(e)
  if e.kind ~= "orchestrate" or #(e.plan or {}) == 0 then return notify("only a swarm with a plan has a graph") end
  vim.cmd.tabnew()
  local b = vim.api.nvim_get_current_buf()
  vim.bo[b].buftype, vim.bo[b].bufhidden, vim.bo[b].swapfile, vim.bo[b].filetype = "nofile", "wipe", false, "sepal-graph"
  vim.wo.wrap, vim.wo.number, vim.wo.relativenumber, vim.wo.list = false, false, false, false
  draw(b, e)
  local au = vim.api.nvim_create_autocmd("User", { pattern = "SepalChanged", callback = function()
    if not vim.api.nvim_buf_is_valid(b) then return true end
    draw(b, inbox.find(e.root, e.id) or e)
  end })
  vim.api.nvim_create_autocmd("BufWipeout", { buffer = b, once = true, callback = function() pcall(vim.api.nvim_del_autocmd, au) end })
  vim.keymap.set("n", "q", "<cmd>tabclose<cr>", { buffer = b, nowait = true, desc = "Close the graph" })
  return b
end

-- v: the planner checks what each swarmed task did against what it asked of it, in its own chat
-- (read-only, in a throwaway worktree), on the verify model (see model). The plan stays swarmed.
-- On a ready or landed feat: a btw on the model you pick (an agent's model runs on that agent) reviews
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
        ("Read its changes with `git diff %s %s`; change nothing. Say ok or what's wrong or missing."):format(e.base0 or e.landed and e.landed.from or e.base, e.result),
        "", "---", "", e.task }, "\n")
      local _, why = session().start(text, e.root, nil, nil, "btw", a)
      if why then notify(why, ERROR) end
    end
    local v = (C().models or {}).verify -- set: no question each time
    if v then return run(v) end
    return require("sepal").pick_model(e.title .. " verify model", e.verify_model, run)
  end
  if e.kind ~= "orchestrate" or e.status ~= "swarmed" then return notify("only a swarmed plan or a ready or landed task verifies") end
  local p = { "Verify the tasks your plan was swarmed into: did each do what you asked of it, and do they fit together?",
    "Read each one's changes with the git diff under it; change nothing. For each task, say ok or what's wrong or missing,"
      .. " then what to ask of it to fix that.", "" }
  for i, id in ipairs(e.swarm or {}) do
    local t, item = id and inbox.find(e.root, id), (e.plan or {})[i] or {}
    if t and session().running(t) then return notify("its tasks are still running: v once they're over") end
    local ck = t and t.check and t.checked ~= nil and (" · `%s` %s"):format(t.check, t.checked and "passes" or "fails") or ""
    p[#p + 1] = ("%d. %s · %s%s"):format(i, item.title or t and t.title or "task", t and t.status or id and "gone from the inbox" or "not started: what it's after hasn't landed", ck)
    if item.task then p[#p + 1] = (item.task:gsub("[^\n]+", "   %0")) end
    if t and t.result then p[#p + 1] = ("   Changes: git diff %s %s"):format(t.base0 or t.base, t.result) end
  end
  p[#p + 1] = contract.notes_for("verify")
  e.verifying, e.error, e.time = true, nil, os.time()
  session()._launch(e, table.concat(p, "\n"))
end


return M
