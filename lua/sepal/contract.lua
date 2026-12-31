-- sepal.contract — what sepal asks of an agent besides the task (notes), and what it gets back:
-- files the agent writes in its worktree's .sepal/ instead of sepal parsing its prose — result.md
-- (a summary line, then a "- " line per decision), plan.json (a swarm planner's tasks),
-- verdict.json (a verify's). .sepal/ never lands (see git.result). Each reader returns nil when
-- its file is missing: the caller falls back to the agent's last reply, read by the prose parsers.

local M = {}
M.DIR = ".sepal"
local function sepal() return require("sepal") end

-- an ask (a question) and an orchestrate (a swarm) read your repo and change nothing
function M.readonly(kind) return kind == "ask" or kind == "orchestrate" end
-- the first non-empty line of s, cut to n characters
local function first(s, n)
  local l
  if type(s) == "string" then
    for x in s:gmatch("[^\n]+") do
      x = vim.trim(x)
      if x ~= "" then l = x; break end
    end
  end
  if l and vim.fn.strchars(l) > n then l = vim.fn.strcharpart(l, 0, n - 1) .. "…" end
  return l
end

local function path(wt, name) return vim.fs.joinpath(wt, M.DIR, name) end
local function read(p)
  local f = io.open(p)
  if not f then return nil end
  local s = f:read("a")
  f:close()
  return s
end

-- before a turn: last turn's files (a retry, a reply) don't answer this one
function M.clear(wt)
  for _, n in ipairs({ "result.md", "plan.json", "verdict.json" }) do os.remove(path(wt, n)) end
end

-- result.md: summary, decisions, all of it as written
function M.read_result(wt)
  local s = read(path(wt, "result.md"))
  if not s then return nil end
  local summary, decisions = nil, {}
  for l in s:gmatch("[^\n]+") do
    local d = l:match("^%s*[-*]%s+(.+)$")
    if d then decisions[#decisions + 1] = vim.trim(d)
    elseif not summary and vim.trim(l) ~= "" then summary = vim.trim((l:gsub("^#+%s*", ""))) end
  end
  return summary, decisions, vim.trim(s)
end

-- plan.json: { { title, model, task, after, swarm } } as sepal.agent.plan makes them, or nil, why. context:
-- the lines the planner read, as a Context section a feat's notes say to start from. after:
-- the earlier tasks (their numbers) it starts after, a later or unknown one is dropped: no cycles. swarm: it's planned and swarmed itself
function M.read_plan(wt)
  local s = read(path(wt, "plan.json"))
  if not s then return nil end
  local ok, t = pcall(vim.json.decode, s, { luanil = { object = true, array = true } })
  if not ok or type(t) ~= "table" or not vim.islist(t) or #t == 0 then return nil, ".sepal/plan.json isn't a list of tasks" end
  local out = {}
  for i, x in ipairs(t) do
    if type(x) ~= "table" or type(x.goal) ~= "string" or vim.trim(x.goal) == "" then
      return nil, (".sepal/plan.json: task %d has no goal"):format(i)
    end
    local task = { "Goal: " .. vim.trim(x.goal) }
    if type(x.done_when) == "string" and vim.trim(x.done_when) ~= "" then task[#task + 1] = "Done when: " .. vim.trim(x.done_when) end
    local files = vim.tbl_filter(function(f) return type(f) == "string" end, type(x.files) == "table" and x.files or {})
    if #files > 0 then
      task[#task + 1] = "Files:"
      for _, f in ipairs(files) do task[#task + 1] = "- @" .. f:gsub("^@", "") end
    end
    local context = vim.tbl_filter(function(c) return type(c) == "string" and vim.trim(c) ~= "" end, type(x.context) == "table" and x.context or {})
    if #context > 0 then
      task[#task + 1] = "Context (the planner read these; start here, don't search for them again):"
      for _, c in ipairs(context) do task[#task + 1] = "- " .. vim.trim(c) end
    end
    local shared = type(x.shared) == "string" and { x.shared } or type(x.shared) == "table" and x.shared or {}
    shared = vim.tbl_filter(function(c) return type(c) == "string" and vim.trim(c) ~= "" end, shared)
    if #shared > 0 then
      task[#task + 1] = "Shared (other tasks rely on these: keep them exactly):"
      for _, c in ipairs(shared) do task[#task + 1] = "- " .. vim.trim(c) end
    end
    local title = type(x.title) == "string" and vim.trim(x.title) ~= "" and vim.trim(x.title) or vim.trim(x.goal)
    local after = vim.tbl_filter(function(k) return type(k) == "number" and k >= 1 and k < i and k % 1 == 0 end, type(x.after) == "table" and x.after or {})
    out[i] = { title = title, model = M.model_of(type(x.model) == "string" and x.model or nil), task = table.concat(task, "\n"),
      after = #after > 0 and after or nil, swarm = x.swarm == true or nil }
  end
  return out
end

-- a plan's models against your agents' (agents option), in place: a case slip takes their spelling,
-- one that isn't theirs runs on the default. Why, per model dropped (none without agents: any goes)
function M.known_models(plan)
  local by, why = {}, {}
  for _, m in ipairs(sepal().plan_models()) do by[m:lower()] = m end
  if next(by) == nil then return why end
  for i, p in ipairs(plan) do
    if sepal().config().models.delegate then
      local a, err = sepal().delegate_agent(p.model and p.model:lower())
      p.model = a and a.model
      if err then why[#why + 1] = err end
    end
    if p.model and not by[p.model:lower()] then
      why[#why + 1] = ("task %d's model %s isn't one of your agents': it runs on the default"):format(i, p.model)
    end
    p.model = p.model and by[p.model:lower()]
  end
  return why
end

-- verdict.json, as text for the inbox: "1. ok" / "2. ✘ <what to ask of it>", and the numbers of the
-- tasks it doesn't pass (only a literal true does), nil when it passes all
function M.read_verdict(wt)
  local out, bad = {}, {}
  for _, x in ipairs(M.verdicts(wt)) do
    out[#out + 1] = ("%s. %s"):format(x.id, x.ok and "ok" or "✘ " .. x.ask)
    if not x.ok then bad[#bad + 1] = x.id end
  end
  if #out == 0 then return nil end
  return table.concat(out, "\n"), #bad > 0 and bad or nil
end
-- each task in it: { id, ok, ask, n (its number in the plan) }
function M.verdicts(wt)
  local ok, t = pcall(vim.json.decode, read(path(wt, "verdict.json")) or "", { luanil = { object = true, array = true } })
  local out = {}
  for i, x in ipairs(ok and type(t) == "table" and type(t.tasks) == "table" and t.tasks or {}) do
    if type(x) == "table" then
      out[#out + 1] = { id = tostring(x.id or i), n = tonumber(x.id) or i, ok = x.ok == true, ask = tostring(x.ask or "not ok") }
    end
  end
  return out
end

-- the rules of root: what you told an agent in a "Rule: …" line (session.feedback), in every later task's notes.
-- A markdown list you can edit (:Sepal rules), beside the inbox and not in your repo
function M.rules_path(root) return vim.fs.joinpath(sepal().config().worktrees, require("sepal.inbox").key(root) .. ".rules.md") end
local function rules(root)
  return vim.tbl_filter(function(l) return vim.trim(l) ~= "" end, vim.split(root and read(M.rules_path(root)) or "", "\n"))
end
-- false: it's there already, or it couldn't be written
function M.add_rule(root, rule)
  if vim.tbl_contains(rules(root), "- " .. rule) then return false end
  vim.fn.mkdir(sepal().config().worktrees, "p")
  local f, err = io.open(M.rules_path(root), "a")
  if not f then sepal().notify("could not keep the rule: " .. err, vim.log.levels.ERROR); return false end
  f:write("- " .. rule .. "\n")
  f:close()
  return true
end

local SOLO = "Work alone. Do not launch subagents."

-- the files the prompt asks for, by kind (feat, orchestrate, verify); a reply in the form after it is the fallback
function M.notes_for(kind)
  if kind == "orchestrate" then
    return "- Write the plan to .sepal/plan.json (relative to your cwd; it isn't part of the work): a JSON list of"
      .. ' { "title", "goal", "done_when", "model", "files", "context", "shared", "after" } objects, one per task ("context": the'
      .. ' definitions and lines you already looked up that it needs, as "path:start-end what is there" strings, so its'
      .. ' agent reads those lines instead of searching; "shared": the signatures, names and formats it shares with other'
      .. ' tasks and must keep exactly, as strings, omit it when none; "after": the numbers of earlier tasks it needs, omit it when none).'
      .. ' sepal checks it: don\'t validate it yourself.'
  elseif kind == "verify" then
    return SOLO .. '\n- Write your verdict to .sepal/verdict.json: { "tasks": [ { "id": <its number>, "ok": true|false, "ask": "<what to ask of it>" } ] },'
      .. " then end with a single short line."
  end
  return "- Write .sepal/result.md (relative to your cwd; it never lands): its first line a one-line summary, then a \"- \" line"
    .. " per decision the task left open (ending in (path:line) when it is about one line)." -- its fallback: the last notes
end

local function left_note(e)
  local session, acp = require("sepal.session"), require("sepal.transport.acp")
  if session.transport(e) ~= "acp" or not acp.counted(e.agent) then return nil end
  return acp.LEFT_NOTE
end

-- what sepal tells the agent besides the task; again: its chat already has them (a reply, a resume)
function M.notes(e, again)
  if again then return "\n---\n(from sepal: same rules as before, and end the same way)" end
  local ln = left_note(e)
  local kept = rules(e.root)
  if #kept > 0 then kept = { "- The user's rules, from earlier tasks (follow them):\n  " .. table.concat(kept, "\n  ") } end
  if e.kind == "ask" then
    local n = { "", "---", "How to answer this (from sepal, not part of the question):",
      "- " .. SOLO .. " A question, not a change: answer from the code as it is now. Don't edit files or ask to.",
      "- Answer directly, in as few words as it takes: no preamble, no summary of what you read.",
      "- Then, if code answers it, the places to read, in order, exactly as:",
      "Places:\n- path:line what happens there" }
    if ln then n[#n + 1] = "- " .. ln end
    return table.concat(vim.list_extend(n, kept), "\n")
  end
  if e.kind == "orchestrate" then
    local models = sepal().plan_models()
    local n = { "", "---", "How to plan this (from sepal, not part of the task):", "- " .. SOLO,
      "- Change nothing: read only what you need to plan, and stop once you know each file's boundaries and line ranges"
        .. " (each task's agent reads its own details). Plan as tasks for other agents: each runs alone in its own git"
        .. " worktree, in parallel, blind to the others' changes, so each must stand on its own." }
    if ln then n[#n + 1] = "- " .. ln end
    if not e.nested then
      n[#n + 1] = "- Too big for one agent: \"swarm\": true (or \"Swarm: yes\") splits it again."
    end
    vim.list_extend(n, kept)
    vim.list_extend(n, {
      "- As few tasks as the work needs, separable ones: split only into independent parts (other files or areas) that"
        .. " run side by side. Try hard to keep them separable: give one task both halves of a change rather than chaining"
        .. " two. Only a task that can't do without another's changes (an API it adds) lists it in \"after\": it starts"
        .. " once those have landed, with their changes.",
      sepal().config().models.delegate and "- In each task's model field (or brackets), rate difficulty only: easy, medium or hard. Sepal picks the agent."
        or "- Each task's model: the cheapest that will do it well" .. (#models > 0
        and (", only from these: %s (or default: the agent's own)"):format(table.concat(models, ", ")) or "") .. ".",
      "- Each task: what to change and where (Goal), a shell command proving it (Done when"
        .. (e.check and (", `%s` if nothing narrower fits"):format(e.check) or "") .. "), its files.",
      M.notes_for("orchestrate"),
      "- Only if you couldn't write it, end with the plan in exactly this form instead (it would repeat the file):",
      "Plan:", "1. [model] short title", "   Goal: ...", "   Done when: <command>", "   After: <numbers of earlier tasks it needs; omit when none>", "   Files:", "   - @path",
      "   Context: <optional: lines you read that it needs>", "   - path:start-end what is there",
      "- Either way, your final reply is only this list (after the Plan: if you wrote one), no intro or summary: the plan"
        .. " is shown, so list at most 3 decisions the user might want to change:",
      "Assumptions:\n- <one per line>\n(or \"Assumptions: none\")" })
    return table.concat(n, "\n")
  end
  local n = { "", "---", "How to work on this (from sepal, not part of the task):", "- " .. SOLO,
    "- You're in a git worktree: edit here, decide instead of asking. Don't commit, push or switch branches.",
    "- Match the codebase: its structure, conventions and comment density. The smallest change that fully does the task:"
      .. " no option or abstraction nobody asked for. Other work you notice: list it at the end, leave it alone." }
  n[#n + 1] = M.notes_for()
  vim.list_extend(n, kept)
  if e.format then n[#n + 1] = ("- sepal runs `%s` on the files you changed when you end: don't format them yourself."):format(e.format) end
  if e.check then n[#n + 1] = ("- Done when `%s` passes. sepal runs it when you end and sends you its failures:"
    .. " don't run it yourself; try your change with the narrowest test of it at most."):format(e.check)
  else n[#n + 1] = "- Run the tests for what you changed, once." end
  local limit = sepal().config().timeout
  if limit then n[#n + 1] = ("- You have %g minutes, then sepal stops you: get it working first, then refine."):format(limit) end
  if ln then n[#n + 1] = "- " .. ln end
  n[#n + 1] = "- End with one short line, no summary: the user reads .sepal/result.md. A Not done: line only if something's left."
  n[#n + 1] = "- Only if you couldn't write it, end with these instead:"
  n[#n + 1] = "Not done:\n- <left undone or unchecked; drop if nothing>"
  n[#n + 1] = "Assumptions:\n- <one per line, the form result.md asks for>\n(or \"Assumptions: none\")"
  return table.concat(n, "\n")
end

-- the "Assumptions:" list at the end of a reply
function M.assumptions(reply)
  if type(reply) ~= "string" then return {} end
  local lines, at = vim.split(reply, "\n"), nil
  for i, l in ipairs(lines) do if l:match("^[%s%*#_]*Assumptions[%*_]*:") then at = i end end
  if not at then return {} end
  local out = {}
  local inline = vim.trim((lines[at]:gsub("^[%s%*#_]*Assumptions[%*_]*:[%*_]*", "")))
  if inline ~= "" and not inline:lower():match("^none") then out[#out + 1] = inline end
  for i = at + 1, #lines do
    local b = lines[i]:match("^%s*[-*•]%s+(.+)$")
    if b then out[#out + 1] = vim.trim(b) elseif vim.trim(lines[i]) ~= "" then break end
  end
  return out
end

-- the (path:line) an assumption ends with: path, lnum
function M.where(a)
  local p, l = a:match("%(([^%s():]+):(%d+)%)%s*$")
  return p, tonumber(l)
end

-- the "Places:" list at the end of an ask's answer, in its order: { { path, lnum, text } }
function M.places(answer)
  local out, on = {}, false
  for l in vim.gsplit(answer or "", "\n") do
    if l:match("^[%s%*#_]*Places[%*_]*:?[%*_]*%s*$") then out, on = {}, true
    elseif on then
      local p, n, text = l:match("^%s*[-*%d.)]+%s+`?([^`]-):(%d+)[%d:,-]*`?(.*)$")
      if p then out[#out + 1] = { path = p, lnum = tonumber(n), text = vim.fn.substitute(vim.trim(text), "^[-—–:[:space:]]*", "", "") } end
    end
  end
  return out
end

-- a model as written in a plan line: "" and "default" are the agent's own (nil)
function M.model_of(s)
  s = vim.trim(s or "")
  return s ~= "" and s:lower() ~= "default" and s or nil
end

-- the "Plan:" list at the end of an orchestrate's reply, in order: { { title, model, task, after, swarm } }.
-- An item is "1. [model] title" (or "- [model] title"), the lines indented under it are its task;
-- an "After: 1, 2" line among them is its after (earlier tasks only, like read_plan), a "Swarm: yes" one its swarm
function M.plan(reply)
  if type(reply) ~= "string" then return {} end
  local lines, at = vim.split(reply, "\n"), nil
  for i, l in ipairs(lines) do if l:match("^[%s%*#_]*Plan[%*_]*:[%*_]*%s*$") then at = i end end
  if not at then return {} end
  local items, cur = {}, nil
  for i = at + 1, #lines do
    local l = lines[i]
    local ind = #l:match("^%s*")
    local m, title = l:match("^%s*%d+[.)]%s+%[([^%]]*)%]%s*(.-)%s*$")
    if not m then m, title = l:match("^%s*[-*]%s+%[([^%]]*)%]%s*(.-)%s*$") end
    if m and (not cur or ind <= cur.ind) then
      cur = { model = M.model_of(m), title = (title:gsub("^%*%*(.-)%*%*$", "%1")), body = {}, ind = ind }
      items[#items + 1] = cur
    elseif cur and (vim.trim(l) == "" or ind > cur.ind) then cur.body[#cur.body + 1] = l
    elseif cur then break end -- past the plan: Assumptions:
  end
  local n = 0
  return vim.tbl_map(function(it)
    n = n + 1
    local after, nested = {}, nil
    it.body = vim.tbl_filter(function(l)
      local a = l:match("^%s*After:%s*(.-)%s*$")
      for k in (a or ""):gmatch("%d+") do
        k = tonumber(k)
        if k < n and not vim.tbl_contains(after, k) then after[#after + 1] = k end
      end
      if l:match("^%s*Swarm:%s*yes") then nested = true; return false end
      return not a
    end, it.body)
    while #it.body > 0 and vim.trim(it.body[#it.body]) == "" do it.body[#it.body] = nil end
    local cut = math.huge
    for _, l in ipairs(it.body) do if vim.trim(l) ~= "" then cut = math.min(cut, #l:match("^%s*")) end end
    local body = vim.tbl_map(function(l)
      l = l:sub(cut + 1)
      return (l:gsub("^(%s*Done when:%s*)`(.-)`%s*$", "%1%2")) -- run by sh: backticks would be a substitution
    end, it.body)
    local task = table.concat(body, "\n")
    if not task:match("^%s*Goal:") and not task:match("\n%s*Goal:") then task = "Goal: " .. it.title .. (task ~= "" and "\n" .. task or "") end
    return { title = it.title ~= "" and it.title or (first(task:gsub("^%s*Goal:%s*", ""), 40) or "task"), model = it.model, task = task,
      after = #after > 0 and after or nil, swarm = nested }
  end, items)
end


return M
