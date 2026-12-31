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

-- e's request as the goal its tasks share: without its Done when and Files, each task has its own
local function overall(task)
  local out, files = {}, false
  for l in vim.gsplit(task, "\n") do
    if l:match("^%s*Files:%s*$") then files = true
    elseif not (files and l:match("^%s*[-*]%s")) then
      files = false
      if not l:match("^%s*Done when:") then out[#out + 1] = l end
    end
  end
  return vim.trim(table.concat(out, "\n"))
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

-- O on any task (:Sepal graph; o too on a swarm): the stages it goes through, the one it's at marked, under its
-- box. A swarm with a plan: its plan as a graph in a tab of its own, centered: the planner's box on top (its
-- logo, model and status), a rail from it to each task of the first column, then a column per step,
-- each task after the ones it needs; side by side in a column they're separable. A box says what its
-- agent will do, with its logo, model and status. Redrawn as its tasks move and on resize, q closes.
-- The planner sits above rather than in a column of its own: three columns of boxes don't fit in 80
local GHL = { landed = "SepalOk", ready = "SepalOk", swarmed = "SepalOk", running = "SepalAccent", formatting = "SepalAccent", checking = "SepalAccent", queued = "SepalAccent",
  failed = "SepalError", error = "SepalError", needs = "SepalWarn", waiting = "SepalDim", planned = "SepalDim" }
local SHL = { planned = "SepalReady", waiting = "SepalWarn", gone = "SepalWarn" } -- a status word where its box is dim
local W, H, R = 36, 7, 3 -- a box's width and height, the rail's width
local SW, DW = 20, 56 -- a stage's width, its detail's
local function cut(s, w) -- s cut to w columns, with … when it was longer
  if vim.fn.strdisplaywidth(s) <= w then return s end
  while vim.fn.strdisplaywidth(s) > w - 1 do s = vim.fn.strcharpart(s, 0, vim.fn.strchars(s) - 1) end
  return s .. "…"
end
local function fit(s) -- s cut or padded to the inside of a box
  s = cut(s, W - 4)
  return s .. (" "):rep(W - 4 - vim.fn.strdisplaywidth(s))
end
local function wrap(s, n) -- s's words in at most n lines of a box's inside
  local out = { "" }
  for word in s:gmatch("%S+") do
    local l = out[#out]
    if l ~= "" and vim.fn.strdisplaywidth(l .. " " .. word) > W - 4 then
      if #out == n then out[n] = l .. " " .. word break end
      out[#out + 1] = word
    else
      out[#out] = l == "" and word or l .. " " .. word
    end
  end
  for k = 1, n do out[k] = fit(out[k] or "") end
  return out
end
-- the row and its marks from col: the logo, the model in its provider's color (else bold), the status in its own color
local function model_row(logo, lhl, mhl, m, st)
  m = cut(m, W - 8 - vim.fn.strdisplaywidth(logo .. st))
  local a = #"│ " + #logo + 1
  return "│ " .. fit(logo .. " " .. m .. " · " .. st) .. " │", function(row, col)
    return { { row, col + #"│ ", col + a - 1, lhl, 200 }, { row, col + a, col + a + #m, mhl or "SepalPanelTitle", 200 },
      { row, col + a + #m + #" · ", col + a + #m + #" · " + #st, SHL[st] or GHL[st] or "SepalDim", 200 } }
  end
end
-- a stage's label once it's done and while it's to come, where the status it's at reads wrong
local DONE = { running = "ran", formatting = "formatted", checking = "checked" }
local TODO = { running = "run", formatting = "format", checking = "check", landed = "land", answered = "answer", planned = "plan" }
-- a task's stages, one a row on the rail: done, the one it's at (or where it was cut short), those to come
local function stage_body(e)
  local conf, st, at = C(), e.status, nil
  local S = setmetatable({}, { __index = function(_, s) return inbox.STATUS[s] or { "?", s, "Normal" } end }) -- a newer version's
  local list = { "running" }
  if not contract.readonly(e.kind) then
    table.insert(list, 1, "queued")
    if st ~= "nochange" or e.checked ~= nil then -- no changes: neither ran
      if e.format or st == "formatting" or e.in_check == "formatting" then list[#list + 1] = "formatting" end
      if e.check then list[#list + 1] = "checking" end
    end
  end
  list[#list + 1] = e.kind == "orchestrate" and "planned" or contract.readonly(e.kind) and "answered" or (e.land or conf.land) == "auto" and "landed" or "ready"
  local where = st == "failed" and "checking"
    or (st == "error" or st == "stopped" or st == "interrupted") and (e.in_check == "formatting" and "formatting" or e.in_check and "checking" or "running") or st
  for i, s in ipairs(list) do if s == where then at = i end end
  if not at then at = #list; list[at] = st end -- it ended another way: needs you, undone, no changes
  local over = at == #list
  local detail = {
    running = { (e.attempts or 0) > 0 and ("try %d/%d"):format(e.attempts + 1, (conf.retries or 0) + 1) or nil, st == "running" and e.activity or nil },
    formatting = { e.format_left or e.format },
    checking = { e.check },
    [list[#list]] = { over and e.stat and e.stat.files > 0 and ("%s +%d −%d"):format(plural(e.stat.files, "file"), e.stat.add, e.stat.del) or nil },
  }
  local body, hls = {}, {}
  for i, s in ipairs(list) do
    local icon, hl = "○", "SepalDim"
    if i == at then icon, hl = require("sepal").icon(st, S[st][1]), S[st][3] elseif i < at then icon, hl = "✔", "SepalOk" end
    local d = vim.tbl_values(detail[s] or {})
    if i == at and s ~= st then table.insert(d, 1, S[st][2]) end
    if i == at and (e.error or e.why) then d[#d + 1] = e.error or e.why end
    local rail = i == #list and "╰─▶ " or "├─▶ "
    local head = rail .. icon .. " " .. (i < at and DONE[s] or i > at and TODO[s] or S[s][2])
    body[i] = head .. (" "):rep(SW - vim.fn.strdisplaywidth(head)) .. cut(table.concat(d, " · "):gsub("%s+", " "), DW)
    hls[#hls + 1] = { i, 0, #body[i], "SepalDim" }
    hls[#hls + 1] = { i, #rail, i == at and #head or #rail + #icon, hl, 200 }
  end
  return body, hls, { e.title, S[st][2] .. " · q closes" }
end
local function plan_body(e)
  local panel = require("sepal.panel")
  local plan, depth, cols = e.plan or {}, {}, {}
  for i, p in ipairs(plan) do
    depth[i] = 1
    for _, k in ipairs(p.after or {}) do depth[i] = math.max(depth[i], (depth[k] or 0) + 1) end
    cols[depth[i]] = cols[depth[i]] or {}
    table.insert(cols[depth[i]], i)
  end
  local body, hls, n = {}, {}, 0
  local last = (#(cols[1] or {}) - 1) * (H + 1) + 5 -- the first column's last model row, where the rail ends
  local function rail(row) -- row's start: the rail from the planner, an arrow into each model row of the first column
    if body[row] then return body[row] end
    local r = row > last and "" or (row - 5) % (H + 1) == 0 and row >= 5 and (row == last and "╰─▶" or "├─▶") or "│  "
    if r ~= "" then hls[#hls + 1] = { row, 0, #r, "SepalDim" } end
    body[row] = r
    return r
  end
  local chained = #vim.tbl_filter(function(p) return p.after end, plan)
  local head = { ("%s · %s"):format(e.title, plan_summary(plan)),
    ("%d separable, %d after others · %s · q closes"):format(#plan - chained, chained, e.status) }
  for c, col in ipairs(cols) do
    for r, i in ipairs(col) do
      local p, id = plan[i], e.swarm and e.swarm[i]
      local t = id and inbox.find(e.root, id)
      local st = t and t.status or id == false and "waiting" or id and "gone" or "planned"
      -- what it will do: its task's text without the labels, under its title
      local does = (p.task or ""):gsub("%f[%w]Goal:%s*", ""):gsub("%f[%w]Done when:", "· done when:"):gsub("%-%-%-", " ")
      if vim.trim(does) == vim.trim(p.title or "") then does = "" end
      local logo, lhl, mhl = panel.logo(p.model or "default")
      local label = cut(i .. " · " .. (p.title or ""), W - 6)
      local box = { "╭─ " .. label .. " " .. ("─"):rep(W - 5 - vim.fn.strdisplaywidth(label)) .. "╮" }
      for _, l in ipairs(wrap(does, 3)) do box[#box + 1] = "│ " .. l .. " │" end
      local mrow, mmarks = model_row(logo, lhl, mhl, p.model and panel.model(p.model) or "default", st)
      box[#box + 1] = mrow
      box[#box + 1] = "│ " .. fit(p.after and "after " .. table.concat(p.after, ", ") or "separable") .. " │"
      box[#box + 1] = "╰" .. ("─"):rep(W - 2) .. "╯"
      for k, l in ipairs(box) do
        local row = (r - 1) * (H + 1) + k
        local pre = c == 1 and "" or (k == 5 and p.after and " ──▶ " or "     ")
        local cur = rail(row)
        cur = cur .. (" "):rep(R + (c == 1 and 0 or (c - 1) * (W + 5) - 5) - vim.fn.strdisplaywidth(cur))
        local s = #cur + #pre
        hls[#hls + 1] = { row, s, s + #l, GHL[st] or "SepalDim" }
        if k == 5 then vim.list_extend(hls, mmarks(row, s)) end
        body[row], n = cur .. pre .. l, math.max(n, row)
      end
    end
  end
  for k = 1, n do rail(k) end
  return body, hls, head
end
local function planned(e) return e.kind == "orchestrate" and #(e.plan or {}) > 0 end
local shown = {} -- buffer -> the lines and marks it has
local function draw(b, e)
  local body, hls, head = (planned(e) and plan_body or stage_body)(e)
  -- the planner (or the task): its title, logo, model and status, the rail leaving from the middle of its bottom
  local plogo, plhl, pname, pmhl = require("sepal.panel").who(e, C())
  local label = cut(e.title or "", W - 6)
  local prow, pmarks = model_row(plogo, plhl, pmhl, pname, e.status)
  local pbox = { "╭─ " .. label .. " " .. ("─"):rep(W - 5 - vim.fn.strdisplaywidth(label)) .. "╮", prow,
    "╰" .. ("─"):rep(W / 2 - 1) .. "┬" .. ("─"):rep(W / 2 - 2) .. "╯" }
  -- centered in its window: each header line, the boxes as one block, all of it top to bottom
  local w = vim.fn.bufwinid(b)
  local ww, wh = w ~= -1 and vim.api.nvim_win_get_width(w) or 0, w ~= -1 and vim.api.nvim_win_get_height(w) or 0
  local bw = planned(e) and 0 or SW + DW -- stages: always the widest they get, or the graph moves with each command the agent runs
  for _, l in ipairs(body) do bw = math.max(bw, vim.fn.strdisplaywidth(l)) end
  local function pad(width) return (" "):rep(math.max(0, math.floor((ww - width) / 2))) end
  local top = math.max(0, math.floor((wh - #head - 1 - #pbox - 1 - #body) / 2))
  local lines = {}
  for _ = 1, top do lines[#lines + 1] = "" end
  local marks = {}
  for k, l in ipairs(head) do
    local p = pad(vim.fn.strdisplaywidth(l))
    lines[#lines + 1] = p .. l
    marks[#marks + 1] = { #lines - 1, #p, #p + #l, k == 1 and "SepalTitle" or "SepalDim" }
  end
  lines[#lines + 1] = ""
  local bp = pad(bw)
  local px = math.max(0, math.floor((bw - W) / 2))
  local ind = bp .. (" "):rep(px)
  for k, l in ipairs(pbox) do
    lines[#lines + 1] = ind .. l
    marks[#marks + 1] = { #lines - 1, #ind, #ind + #l, GHL[e.status] or "SepalDim" }
    if k == 2 then vim.list_extend(marks, pmarks(#lines - 1, #ind)) end
  end
  local cn = "╭" .. ("─"):rep(px + W / 2 - 1) .. "╯"
  lines[#lines + 1] = bp .. cn
  marks[#marks + 1] = { #lines - 1, #bp, #bp + #cn, "SepalDim" }
  local at = #lines
  for _, l in ipairs(body) do lines[#lines + 1] = l == "" and l or bp .. l end
  for _, h in ipairs(hls) do marks[#marks + 1] = { at + h[1] - 1, #bp + h[2], #bp + h[3], h[4], h[5] } end
  local now = { lines, marks }
  if vim.deep_equal(shown[b], now) then return end
  shown[b] = now
  vim.bo[b].modifiable = true
  vim.api.nvim_buf_set_lines(b, 0, -1, false, lines)
  vim.bo[b].modifiable = false
  local ns = vim.api.nvim_create_namespace("sepal.graph")
  vim.api.nvim_buf_clear_namespace(b, ns, 0, -1)
  for _, h in ipairs(marks) do vim.api.nvim_buf_set_extmark(b, ns, h[1], h[2], { end_col = h[3], hl_group = h[4], priority = h[5] }) end
end
local graphs = {} -- buffer -> its task: open graphs
function M.redraw() -- on every inbox render: a stage changes without the counts (User SepalChanged) moving
  for b, e in pairs(graphs) do
    if vim.fn.bufwinid(b) ~= -1 then draw(b, inbox.find(e.root, e.id) or e) end -- in another tab: drawn on TabEnter
  end
end
function M.graph(e)
  sepal().tabnew()
  local b = vim.api.nvim_get_current_buf()
  vim.bo[b].buftype, vim.bo[b].bufhidden, vim.bo[b].swapfile, vim.bo[b].filetype = "nofile", "wipe", false, "sepal-graph"
  vim.wo.wrap, vim.wo.number, vim.wo.relativenumber, vim.wo.list = false, false, false, false
  draw(b, e)
  graphs[b] = e
  local au = vim.api.nvim_create_autocmd({ "VimResized", "WinResized", "TabEnter" }, { callback = function() M.redraw() end })
  vim.api.nvim_create_autocmd("BufWipeout", { buffer = b, once = true, callback = function() graphs[b], shown[b] = nil, nil; pcall(vim.api.nvim_del_autocmd, au) end })
  vim.keymap.set("n", "q", "<cmd>tabclose<cr>", { buffer = b, nowait = true, desc = "Close the graph" })
  return b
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
        ("Read its changes with `git diff %s %s`; change nothing. Say ok or what's wrong or missing."):format(e.base0 or e.landed and e.landed.from or e.base, e.result),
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
    "Read each one's changes with the git diff under it; change nothing. For each task, say ok or what's wrong or missing,"
      .. " then what to ask of it to fix that.", BEYOND, "" }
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
