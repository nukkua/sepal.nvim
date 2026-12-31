-- sepal.contract — what sepal asks of an agent besides the task (notes), and what it gets back:
-- files the agent writes in its worktree's .sepal/ instead of sepal parsing its prose — result.md
-- (a summary line, then a "- " line per decision), plan.json (a swarm planner's tasks),
-- verdict.json (a verify's). .sepal/ never lands (see git.result). Each reader returns nil when
-- its file is missing: the caller falls back to the agent's last reply, read by the prose parsers.

local M = {}
M.DIR = ".sepal"
local function sepal() return require("sepal") end

-- a btw (a question), a guide and an orchestrate (a swarm) read your repo and change nothing
function M.readonly(kind) return kind == "btw" or kind == "guide" or kind == "orchestrate" end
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

-- plan.json: { { title, model, task, after } } as sepal.agent.plan makes them, or nil, why. context:
-- the lines the planner read, as a Context section a feat's notes say to start from. after:
-- the earlier tasks (their numbers) it starts after, a later or unknown one is dropped: no cycles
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
      after = #after > 0 and after or nil }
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
  local s = read(path(wt, "verdict.json"))
  local ok, t = pcall(vim.json.decode, s or "", { luanil = { object = true, array = true } })
  if not ok or type(t) ~= "table" or type(t.tasks) ~= "table" then return nil end
  local out, bad = {}, {}
  for i, x in ipairs(t.tasks) do
    if type(x) == "table" then
      local ok_, id = x.ok == true, tostring(x.id or i)
      out[#out + 1] = ("%s. %s"):format(id, ok_ and "ok" or "✘ " .. tostring(x.ask or "not ok"))
      if not ok_ then bad[#bad + 1] = id end
    end
  end
  if #out == 0 then return nil end
  return table.concat(out, "\n"), #bad > 0 and bad or nil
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
    return SOLO .. '\n- Write your verdict to .sepal/verdict.json: { "tasks": [ { "id": <its number>, "ok": true|false, "ask": "<what to ask of it>" } ] }.'
  end
  return "- Write .sepal/result.md (relative to your cwd; it never lands): its first line a one-line summary, then a \"- \" line"
    .. " per decision the task left open (ending in (path:line) when it is about one line)."
    .. " In the same command as your last edit or check, not a turn of its own; don't read it back." -- its fallback: the last notes
end

-- a guide's notes: the guideme skill, so the human writes the code from its answer
local GUIDE = [[

---
How to answer this (from sepal, not part of the request): produce an implementation guide, not an
implementation. The human writes the code; you draw the map and explain the terrain, as a well-written
onboarding ticket for a senior engineer new to this codebase, not a tutorial.

]] .. SOLO .. [[ Don't create, edit or write code, config or tests.
Anchor every point to the real code (path +
function, lines when stable); explain architecture, intent, trade-offs and coupling, not syntax. If the
request is too vague to scope, ask up to 3 sharp questions and stop.

Answer in exactly this form (markdown):
# Guide: <short title of the change>
## TL;DR
<one sentence: what changes and why; one: the core approach>
## Mental model
<the minimum about how this part works today: the flow, the convention to follow, the constraint that matters>
## Change plan
### Step N — <imperative summary>
- **Where:** `path/to/file` → `function` (lines ~A–B)
- **What:** change behavior from **X** to **Y**
- **Why:** what it enables or prevents, the trade-off chosen
- **Watch out:** non-obvious coupling, edge case, what silently breaks
(steps ordered so the code stays coherent; name the load-bearing step vs the mechanical follow-ons)
## Verification
- <tests to run or add, manual checks, what done looks like>
## Open decisions
- **<decision>:** <options> — *Recommended: X, because <reason>.*]]

-- an ACP agent has sepal's MCP tools (sepal.transport.mcp); unasked, it never calls them (haiku, 2026-12).
-- Inline parameter shapes keep agy from spending an entire turn reading its lazy schema .json files.
local function tools(e)
  local session, acp, ro = require("sepal.session"), require("sepal.transport.acp"), M.readonly(e.kind)
  if session.transport(e) ~= "acp" or acp.bare(e.agent or {}, ro, session.model_name(e)) then return "" end
  local direct = acp.is_agy(e.agent or {}) and "call directly, skip schema files; " or ""
  return " Prefer the sepal tools (" .. direct .. "batch space-separated names/paths) to grep and reading whole files:"
    .. " get_definition({name,path?,callers?}) reads source+callers (no search first), find_symbol({name,path?,code?}) lists uses,"
    .. " search_code({pattern,path?,code?,context?}) greps with fn, outline_file({path}) maps dir/file or file:a-b."
end

local function left_note(e)
  local session, acp = require("sepal.session"), require("sepal.transport.acp")
  if session.transport(e) ~= "acp" or not acp.counted(e.agent) then return nil end
  return acp.LEFT_NOTE
end

-- what sepal tells the agent besides the task; again: its chat already has them (a reply, a resume)
function M.notes(e, again, no_mcp)
  if again then return "\n---\n(from sepal: same rules as before, and end the same way)" end
  local ln = left_note(e)
  if e.kind == "btw" then
    local n = { "", "---", "How to answer this (from sepal, not part of the question):",
      "- " .. SOLO .. " A question, not a change: answer from the code as it is now. Read what you need; don't edit files or ask to." .. (no_mcp and "" or tools(e)) }
    if ln then n[#n + 1] = "- " .. ln end
    return table.concat(n, "\n")
  end
  if e.kind == "guide" then
    local t = not no_mcp and tools(e) or ""
    local out = t ~= "" and GUIDE .. "\n" .. vim.trim(t) or GUIDE
    return ln and out .. "\n" .. ln or out
  end
  if e.kind == "orchestrate" then
    local models = sepal().plan_models()
    local n = { "", "---", "How to plan this (from sepal, not part of the task):",
      "- " .. SOLO .. " Sepal runs the plan. Change nothing: read only what you need to plan (search before you open files: each task's agent reads its own"
        .. " details) and plan the work as tasks for other agents. Each runs alone in its own git worktree, in parallel,"
        .. " blind to the others' changes: each must stand on its own." .. tools(e),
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
      "2. [model] short title", "   ...",
      "- Either way, your final reply is only this list (after the Plan: if you wrote one), no intro or summary: the plan"
        .. " is shown, so list at most 3 decisions the user might want to change:",
      "Assumptions:\n- <one per line>\n(or \"Assumptions: none\")" }
    if ln then table.insert(n, 7, "- " .. ln) end
    return table.concat(n, "\n")
  end
  local n = { "", "---", "How to work on this (from sepal, not part of the task):",
    "- You're in a git worktree: edit here, decide instead of asking. Don't commit, push or switch branches.",
    "- Your shell starts in the worktree: never `cd` to its path.",
    "- Read only what the task needs: search before you open files, open the parts you need, don't reread what you've seen."
      .. " A Context: section's lines are already found: read them, don't search for them again." .. tools(e),
    "- Every turn sends the whole chat again: make calls that don't need each other's answers in one turn.",
    "- The same edit in several places: one sed over the files, not a read and an edit each.",
    "- Match the codebase: its structure, conventions and comment density. The smallest change that fully does the task:"
      .. " no option, abstraction or \"for later\" code nobody asked for. Other work you notice: list it at the end, leave it alone." }
  if require("sepal.session").delegates(e) then
    -- measured in Go, Python and JavaScript repos (tests/split_tasks.lua, 2026-12): what pays for a subagent's start is the reading
    -- it keeps out of your context, which every later call pays for again. Not how many parts there are, nor how much there is to write
    table.insert(n, 4, "- Never launch your own subagents. Work alone unless you'd have to read about 10,000 lines or more and that reading splits into"
      .. " 2 to 4 independent shares. If it may be that much, count first (wc -l), don't guess. Then use only sepal's delegate MCP tool (mcp__sepal__delegate) before"
      .. " reading them: one tasks array, small parts grouped into shares of similar size, each self-contained, with edit: true for changes and its difficulty; other files in each."
      .. " Review the diff, don't read it all again. If delegate is unavailable or fails, do the remaining work yourself.")
  else
    table.insert(n, 4, "- " .. SOLO)
  end
  n[#n + 1] = M.notes_for()
  if e.format then n[#n + 1] = ("- sepal runs `%s` on the files you changed when you end: don't format them yourself."):format(e.format) end
  if e.check then n[#n + 1] = ("- Done when `%s` passes. sepal runs it when you end and sends you its failures:"
    .. " don't run it yourself; try your change with the narrowest test of it at most."):format(e.check)
  else n[#n + 1] = "- Run the tests for what you changed, once." end
  n[#n + 1] = "- Don't benchmark or rerun what passed, unless the task asks for it or is risky (a migration, a bug that's hard to reproduce)."
  local limit = sepal().config().timeout
  if limit then n[#n + 1] = ("- You have %g minutes, then sepal stops you: get it working first, then refine."):format(limit) end
  if ln then n[#n + 1] = "- " .. ln end
  n[#n + 1] = "- End with only what the user must know, no summary; Assumptions only if you couldn't write .sepal/result.md (they'd repeat it):"
  n[#n + 1] = "Not done:\n- <left undone or unchecked, other work you noticed; drop if nothing>"
  n[#n + 1] = "Assumptions:\n- <a decision the task left open, one per line; end it with (path:line) when it is about one line>\n(or \"Assumptions: none\")"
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

-- a model as written in a plan line: "" and "default" are the agent's own (nil)
function M.model_of(s)
  s = vim.trim(s or "")
  return s ~= "" and s:lower() ~= "default" and s or nil
end

-- the "Plan:" list at the end of an orchestrate's reply, in order: { { title, model, task, after } }.
-- An item is "1. [model] title" (or "- [model] title"), the lines indented under it are its task;
-- an "After: 1, 2" line among them is its after (earlier tasks only, like read_plan)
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
    local after = {}
    it.body = vim.tbl_filter(function(l)
      local a = l:match("^%s*After:%s*(.-)%s*$")
      for k in (a or ""):gmatch("%d+") do
        k = tonumber(k)
        if k < n and not vim.tbl_contains(after, k) then after[#after + 1] = k end
      end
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
      after = #after > 0 and after or nil }
  end, items)
end


return M
