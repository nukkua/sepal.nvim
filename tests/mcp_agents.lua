-- nvim -l tests/mcp_agents.lua [model] [runs] [arms] [tasks]  (from the repo root; it spends real tokens: about
-- $0.003 a run with haiku, 135 runs by default). arms and tasks are comma-separated: "none,HEAD" "rename,fix"
-- sepal's MCP tools as real agents use them: Claude Code gets tasks with a known answer about a fixed commit of
-- this repo, with no MCP ("none"), with the server and prompt of a git ref (HEAD: the last commit's) and with the work tree's ("now").
-- Prints what each arm costs and gets right: a change to the tools is a gain when "now" costs less and is right
-- as often. tests/mcp_bench.lua measures the answers alone, for free. $SEPAL_AGENTS_LOG: a directory that keeps each run's events.
-- Ordinary edits run solo unless the arm is split. Tasks marked auto or with a split may delegate: their cost is in "cost", "subs" counts them, but
-- "tokens" is only the caller's (ACP doesn't tell theirs): for "easy" and "parts", compare cost and seconds instead.
-- arms solo and split: the work tree's too, one never given delegate, the other told to use it (a task's split): when each is better
-- (tests/split_tasks.lua). "": only the work tree's.
-- "none,context,adaptive": no MCP, task-derived context alone, that context with fewer tools, and full MCP (no context).
-- No delegation in this comparison. All four see the same fixtures. Include context preparation in elapsed time.
-- Edits follow each ref's model exclusions (acp.lua's bare); 83feb2c predates them.
-- An arm named after tools ("find_symbol", "find_symbol+review_changes"): only those of the work tree's and a line on each,
-- even in an excluded model's edit. No "now" or delegation in them.
-- $SEPAL_AGENTS_TASKS: a Lua file returning { repo = path, commit = ref (nil: HEAD), tasks = { … } }, tasks as below,
-- to measure on another repo: find its answers with grep and by reading, not with sepal's tools.
local model, runs, ref, only = arg[1] or "haiku", tonumber(arg[2]) or 3, arg[3] or "none,HEAD", arg[4] and vim.split(arg[4], ",")
local HERE = vim.uv.cwd()
local other = vim.env.SEPAL_AGENTS_TASKS and dofile(vim.env.SEPAL_AGENTS_TASKS)
local REPO, COMMIT = HERE, "28a8eac" -- the code asked about: the answers below are its
if other then REPO, COMMIT = other.repo, other.commit or "HEAD" end
local T = vim.fn.tempname()
vim.fn.mkdir(T, "p")
local function sh(cmd, cwd)
  local r = vim.system({ "sh", "-c", cmd }, { cwd = cwd or HERE, text = true }):wait()
  assert(r.code == 0, cmd .. ": " .. (r.stderr or ""))
end

-- q: a question, its reply right when it has every pattern of has (one of them, for a list) and none of hasnt; edit: a change, right when check passes
local TASKS = other and other.tasks or {
  { name = "callers", q = "Which functions in lua/sepal/session.lua call git.remove_worktree? Reply with only their names, comma-separated.",
    has = { "finish", "launch", "check_swarm", "drop_many" }, hasnt = { "M%.land", "M%.run" } },
  { name = "sites", q = "A new required parameter is added to stat_bg of lua/sepal/git.lua. Which call sites, tests included, must change? Reply with only path:line of each, one per line.",
    has = { "session%.lua:324", "session%.lua:941", "run%.lua:545" }, hasnt = { "git%.lua:235" } },
  { name = "message", q = "Which function shows the user that a check still fails and the task was escalated to another model, and which function calls it? Reply with only the two function names, comma-separated.",
    has = { "escalate", "check" } },
  { name = "behavior", q = "In lua/sepal/git.lua, when a file keeps changing while plan_bg checks it, how many times at most does it start over, and what does cb get then? Reply with only that number and that value, comma-separated.",
    has = { "2", "nil" }, hasnt = { "3" } },
  { name = "error", q = "What JSON-RPC error code and message does a pending request get when the agent's process exits? Reply with only that code and that message, comma-separated.",
    has = { "%-32000", "the agent exited" } },
  { name = "queue", q = "Which function decides whether max_running is reached, and which functions call it? Reply with only their names, comma-separated, the decider first.",
    has = { "full", "launch", "_next", "entry" }, hasnt = { "check" } },
  { name = "writers", q = "Which functions of lua/sepal/inbox.lua change the variable roots_version? Reply with only their names, comma-separated.",
    has = { "list", { "_t", "reset" } }, hasnt = { "roots_ver%f[%W]" } },
  { name = "agy", q = "In lua/sepal/init.lua, which function gives an agy agent a mode when its entry has none, and which mode? Reply with only the function's name and the mode's, comma-separated.",
    has = { "_migrate", "auto" } },
  { name = "facts", q = "Which functions of lua/sepal/session.lua put facts(...) into a notification? Reply with only their names, comma-separated.",
    has = { "done", { "decide", "_bout_over" }, "land" }, hasnt = { "draw", "finish" } },
  { name = "default", edit = "Goal: raise the default of max_running from 3 to 4, everywhere that default is stated: code, README.md and doc/.",
    check = "test $(git grep -E 'max_running = 4,' -- lua README.md doc | wc -l) -eq 3 && git grep -q '4 by default' -- README.md && ! git grep -qE 'max_running = 3,' -- lua README.md doc" },
  { name = "fix", edit = "Goal: fix a bug in lua/sepal/transport/mcp.lua: when a tools/call names several items and its answer is full (M.TOTAL), a name"
      .. " left out of it (\"ask again for: ...\") gets \"unchanged since your last ...\" when it is asked for again, though it was never shown. Don't write a test.",
    check = [[cat > check.lua <<'X'
vim.opt.rtp:prepend(vim.uv.cwd())
local m = require("sepal.transport.mcp")
m.TOTAL, m.SAME = 5, 0
local function get(n) return m.handle({ id = 1, method = "tools/call", params = { name = "get_definition", arguments = { name = n } } }).result.content[1].text end
local first, again, twice = get("render_soon stat_bg"), get("stat_bg"), get("stat_bg")
os.exit(first:find("ask again for: stat_bg", 1, true) and again:find("function M.stat_bg", 1, true) and twice:find("unchanged", 1, true) and 0 or 1)
X
nvim --clean -l check.lua]] },
  { name = "rename", edit = "Goal: rename the function stat_bg of lua/sepal/git.lua to stats_bg, everywhere it is used, tests included.",
    check = "! git grep -qw stat_bg && test $(git grep -ow stats_bg -- lua tests | wc -l) -eq 4" },
  { name = "signature", edit = "Goal: swap the first two parameters of delete_refs_bg in lua/sepal/git.lua (prefixes first, then root) and update every caller.",
    check = "git grep -q 'function M.delete_refs_bg(prefixes, root, cb)' && git grep -q 'git.delete_refs_bg(prefixes, root)' && ! git grep -q 'delete_refs_bg(root'" },
  -- 19 uses in 5 files, some through M, many .find( that aren't it
  { name = "order", edit = "Goal: swap the two parameters of find in lua/sepal/inbox.lua (id first, then root) and update every caller, tests included.",
    check = [[git grep -q 'function M.find(id, root)' -- lua/sepal/inbox.lua && test $(git grep -ohE '(inbox|M)\.find\(' -- lua tests | wc -l) -eq 17]]
      .. [[ && ! git grep -qE '(inbox|M)\.find\((root|e\.root|r\[1\]|work|vim\.b)' -- lua tests]] },
  -- said without naming where
  { name = "tries", edit = "Goal: when a file keeps changing while sepal works out what a land would do to the work tree, it gives up after 3 tries. Make it 5, wherever the code or its comments say it.",
    check = "git grep -qE 'tries (>= 4|> 3)|tries \\+ 1 (>= 5|> 4)' -- lua/sepal/git.lua && ! git grep -q 'after 3 tries' -- lua && test $(git diff --name-only | wc -l) -eq 1" },
  -- independent but trivial: a subagent for each costs more than doing them
  { name = "easy", auto = true, edit = "Goal: three independent changes: M.MAX in lua/sepal/transport/mcp.lua goes from 60 to 70; M.TOTAL in the same file from 300 to 350;"
      .. " and the default of max_running in lua/sepal/init.lua from 3 to 5 (only there, not the docs).",
    check = "grep -q '^M.MAX = 70' lua/sepal/transport/mcp.lua && grep -q '^M.TOTAL = 350' lua/sepal/transport/mcp.lua && grep -q 'max_running = 5,' lua/sepal/init.lua" },
  -- independent and sizable
  { name = "parts", auto = true, edit = "Goal: three new, unrelated, pure Lua modules, each with all its edge cases handled. lua/sepal/csv.lua: parse(s) returns a list of rows,"
      .. " each a list of strings, per RFC 4180 (quoted fields with commas, newlines and doubled quotes, CRLF or LF, a last newline adds no row), and format(rows), its inverse."
      .. " lua/sepal/semver.lua: compare(a, b) returns -1, 0 or 1 per SemVer 2.0.0 precedence (prereleases, build metadata ignored), and satisfies(v, range) for space-separated"
      .. " comparators with >=, >, <, <=, =, ^ and ~. lua/sepal/template.lua: render(s, data) replaces {{a.b}} with data's value (missing: empty), {{#list}}...{{/list}} once per item,"
      .. " with the item's fields in scope ({{.}}: the item itself), and {{^x}}...{{/x}} when x is nil, false or empty; sections nest.",
    check = [[cat > check.lua <<'X'
vim.opt.rtp:prepend(vim.uv.cwd())
local csv, sem, tpl = require("sepal.csv"), require("sepal.semver"), require("sepal.template")
local rows = { { "a", 'b "q", c' }, { "", "x\ny" } }
assert(vim.deep_equal(csv.parse('a,"b ""q"", c"\r\n,"x\ny"\r\n'), rows))
assert(vim.deep_equal(csv.parse(csv.format(rows)), rows))
assert(sem.compare("1.0.0-alpha.2", "1.0.0-alpha.10") == -1 and sem.compare("1.0.0", "1.0.0-rc.1") == 1 and sem.compare("1.0.0+a", "1.0.0+b") == 0)
assert(sem.satisfies("1.9.0", "^1.2.3") and not sem.satisfies("0.3.0", "^0.2.3") and sem.satisfies("1.2.9", "~1.2.3") and not sem.satisfies("2.0.0", ">=1.0.0 <2.0.0"))
assert(tpl.render("{{a.b}}{{no}}{{#l}}<{{n}}{{#m}}{{.}}{{/m}}>{{/l}}{{^e}}none{{/e}}", { a = { b = 1 }, l = { { n = "x", m = { 1, 2 } }, { n = "y" } }, e = {} }) == "1<x12><y>none")
X
nvim --clean -l check.lua]] },
}

sh(("git clone -q '%s' '%s/base' && git -C '%s/base' checkout -q --detach %s"):format(REPO, T, T, COMMIT))
local ARMS, experiment, alone = {}, false, false
local USE = { outline_file = "outline_file for a directory, a long file or line ranges", find_symbol = "find_symbol for who uses a name",
  get_definition = "get_definition to read a name (no search first)", search_code = "search_code for other text",
  review_changes = "review_changes to find the uses left of a changed signature or a removed name" }
for _, r in ipairs(vim.split(ref, ",", { trimempty = true })) do
  local context = r == "context" or r == "adaptive"
  if context then experiment = true end
  local tools = vim.split(r, "+", { plain = true })
  if not USE[tools[1]] then tools = nil else alone = true end
  local dir = (tools or r == "solo" or r == "split" or r == "adaptive" or r == "full") and HERE or nil
  if not dir and r ~= "none" and not context then
    dir = T .. "/" .. r
    sh(("mkdir '%s' && git archive %s | tar -x -C '%s'"):format(dir, r, dir))
  end
  ARMS[#ARMS + 1] = { name = r, dir = dir, context = context, tools = tools }
end
if not experiment or not vim.iter(ARMS):any(function(a) return a.name == "full" end) then
  if not alone then ARMS[#ARMS + 1] = { name = experiment and "full" or "now", dir = HERE } end
end

-- what sepal of dir (nil: without the tools) tells an agent with the task; a check, as a real one has: without it, it tries to run
-- the tests, which isn't allowed here, and what that costs hides the tools' share
local function notes(dir, kind)
  for k in pairs(package.loaded) do if k:find("^sepal") then package.loaded[k] = nil end end
  local rtp = vim.o.runtimepath
  vim.opt.rtp:prepend(dir or HERE)
  local agent = { cmd = { "claude-agent-acp" }, model = model, transport = not dir and "term" or nil }
  local text = require("sepal.contract").notes({ kind = kind, check = "nvim -l tests/run.lua", agent = agent })
  local bare = dir and require("sepal.transport.acp").bare -- a ref from before it: nil
  vim.o.runtimepath = rtp
  return text, bare and bare(agent, kind == "btw") or false
end

local jobs, results = {}, {}
local plain = { q = notes(nil, "btw"), edit = notes(nil, "implement") }
for _, a in ipairs(ARMS) do
  assert(not experiment or a.name ~= "split", "context comparison runs solo")
  a.notes = { q = notes(a.dir, "btw"), auto = notes(a.dir, "auto") }
  a.notes.edit, a.bare = notes(a.dir, "implement")
  if a.tools then
    local use = " Prefer the sepal tools to a grep and reading whole files: " .. table.concat(vim.tbl_map(function(t) return USE[t] end, a.tools), ", ") .. "; several names, paths or ranges in one call."
    a.notes, a.bare = { q = plain.q .. use, edit = plain.edit .. use }, false
  end
  local file = (a.dir or HERE) .. "/lua/sepal/context.lua"
  if a.context or (not experiment and a.dir and a.name ~= "full" and not a.tools and not vim.env.SEPAL_MCP_TOOLS and vim.uv.fs_stat(file)) then a.lookup = dofile(file) end
end
vim.opt.rtp:prepend(HERE) -- sepal.delegate runs the subagents of every arm
-- a subagent's asks: reads, edits and searches only, no command that could reach out of the clone
local SAFE = { "git grep", "git diff", "git status", "grep", "rg", "ls", "cat", "head", "tail", "wc" }
local function answer(ev)
  local cmd = ev.title:gsub("^`(.*)`$", "%1")
  local safe = ev.kind ~= "fetch" and ev.kind ~= "other" and (ev.kind ~= "execute"
    or not cmd:find("[;&|$`<>\n]") and vim.iter(SAFE):any(function(c) return vim.startswith(cmd, c .. " ") end))
  for _, o in ipairs(ev.options) do if o.kind == (safe and "allow_once" or "reject_once") then return ev.respond(o.id) end end
  ev.respond()
end
-- Rotate the first arm: always going last can make one look cheaper on a warm prompt cache.
for i = 1, runs do
  for _, t in ipairs(TASKS) do
    if not only or vim.tbl_contains(only, t.name) then
      for k = 1, #ARMS do jobs[#jobs + 1] = { arm = ARMS[(k + i - 2) % #ARMS + 1], task = t, i = i } end
    end
  end
end
assert(#jobs > 0, "no benchmark tasks selected")

local function start(j, done)
  local name = ("%s-%s-%d"):format(j.arm.name:gsub("%W", "_"), j.task.name, j.i)
  local wt = j.task.edit and T .. "/" .. name or T .. "/base" -- questions share one: a big repo's copy each fills the disk
  if j.task.edit then sh(("cp -r --reflink=auto '%s/base' '%s'"):format(T, wt)) end
  if j.task.setup then sh(j.task.setup, wt) end
  local servers, stop, costs = vim.empty_dict(), nil, {} -- costs: subagent's worktree -> its cost so far
  local t0, task = vim.uv.hrtime(), j.task.q or j.task.edit
  local lookup = j.arm.lookup
  local symbol = lookup and (j.arm.context or j.task.q) and lookup.name(task)
  local context = symbol and lookup.find(wt, symbol)
  local adaptive = context and j.arm.name == "adaptive"
  local tools = adaptive and ("search_code,get_definition" .. (j.task.edit and ",review_changes" or ""))
  if j.arm.tools then tools = table.concat(j.arm.tools, ",") end
  local auto = not experiment and not j.arm.tools and j.task.edit and j.arm.name ~= "solo" and (j.task.auto or j.task.split or j.arm.name == "split")
  local bare = j.task.edit and j.arm.bare -- as sepal does it: only delegate, or no server
  if bare then tools = "delegate" end
  if j.arm.dir and (not context or adaptive) and (not bare or auto) then
    servers.sepal = { command = vim.v.progpath, args = { "--clean", "-l", j.arm.dir .. "/lua/sepal/transport/mcp.lua", wt }, env = { SEPAL_RTP = vim.o.runtimepath } }
    if tools then servers.sepal.env.SEPAL_MCP_TOOLS = tools
    elseif j.task.q then servers.sepal.env.SEPAL_MCP_READONLY = "1" end
    if auto then
      local socket = vim.fn.tempname()
      servers.sepal.env.SEPAL_DELEGATE = socket
      stop = require("sepal.delegate").listen(socket, { root = wt, cwd = wt, model = model, agent = { cmd = { "claude-agent-acp" }, mode = "acceptEdits" },
        reserve = function(n) return math.min(n, 3) end, -- max_running's default
        event = function(ev, dir)
          costs[dir] = ev.type == "usage" and ev.cost and ev.cost.amount or costs[dir] or 0
          if ev.type == "permission" then answer(ev) end
        end })
    end
  end
  local prompt = (context and plain or j.arm.notes)[j.task.q and "q" or auto and "auto" or "edit"]
  if adaptive then prompt = prompt .. "\n- For missing details prefer sepal: " .. tools .. "." end
  if j.arm.name == "split" then task = task .. "\n" .. (j.task.split or "Call sepal's delegate, a task per part.") end
  local allowed = "Read,mcp__sepal" .. (j.task.edit and ",Edit,Write" or "")
  for _, c in ipairs({ "git grep", "git diff", "git status", "grep", "rg", "ls", "cat", "head", "tail", j.task.edit and "sed" or "sed -n", "wc", "mkdir", "printf", "echo" }) do allowed = allowed .. (",Bash(%s:*)"):format(c) end
  vim.system({ "claude", "-p", "--model", model, "--output-format", "stream-json", "--verbose", "--setting-sources", "", "--strict-mcp-config",
    "--mcp-config", vim.json.encode({ mcpServers = servers }), "--disable-slash-commands", "--no-session-persistence", "--permission-mode", j.task.edit and "acceptEdits" or "default",
    "--tools", "Read,Edit,Write,Bash", "--allowedTools", allowed, "--max-budget-usd", "1" },
    { cwd = wt, text = true, timeout = 600000, stdin = task .. (context or "") .. "\n" .. prompt }, function(out)
    vim.schedule(function()
      if stop then stop() end
      local r = { arm = j.arm.name, task = j.task.name, group = j.task.q and "questions" or "edits", secs = (vim.uv.hrtime() - t0) / 1e9, subs = 0, calls = 0, bytes = 0, cost = 0, tokens = 0, requests = 0, out = 0, used = {} }
      local messages = {} -- parallel calls share one model request, not necessarily one Claude Code turn
      for l in (out.stdout or ""):gmatch("[^\n]+") do
        local ok, m = pcall(vim.json.decode, l, { luanil = { object = true, array = true } })
        local id = ok and m.type == "assistant" and m.message and m.message.id
        if id and not messages[id] then messages[id], r.requests = true, r.requests + 1 end
        for _, c in ipairs(ok and m.message and type(m.message.content) == "table" and m.message.content or {}) do
          if c.type == "tool_use" then r.calls = r.calls + 1; r.used[#r.used + 1] = c.name:gsub("^mcp__sepal__", "") end
          if c.type == "tool_result" then r.bytes = r.bytes + (type(c.content) == "string" and #c.content or #vim.json.encode(c.content or "")) end
        end
        if ok and m.type == "result" then
          local u = m.usage or {}
          r.reply, r.cost, r.out = m.result, m.total_cost_usd or 0, u.output_tokens or 0
          r.tokens = (u.input_tokens or 0) + (u.cache_creation_input_tokens or 0) + (u.cache_read_input_tokens or 0) + r.out
          r.error = m.is_error
        end
      end
      for _, c in pairs(costs) do
        if c == 0 then r.unpriced = true end
        r.subs, r.cost = r.subs + 1, r.cost + c
      end
      r.right = r.reply ~= nil and not r.error
      for _, w in ipairs(j.task.has or {}) do
        r.right = r.right and vim.iter(type(w) == "table" and w or { w }):any(function(x) return r.reply:find(x) ~= nil end)
      end
      for _, w in ipairs(j.task.hasnt or {}) do r.right = r.right and not r.reply:find(w) end
      if j.task.check then
        local c = vim.system({ "sh", "-c", j.task.check }, { cwd = wt, text = true }):wait()
        r.right = r.right and c.code == 0
        local n, of = c.stdout:match("^(%d+)/(%d+)\n$") -- a check that counts: its share
        if n then r.share, r.right = r.right and n / of or 0, r.right and n == of end
      end
      if j.task.edit then vim.fn.delete(wt, "rf") end
      if vim.env.SEPAL_AGENTS_LOG then vim.fn.writefile(vim.split(out.stdout or "", "\n"), vim.env.SEPAL_AGENTS_LOG .. "/" .. name .. ".jsonl") end
      results[#results + 1] = r
      print(("%s %-34s %7d tokens %2d calls %6d bytes $%.4f %4ds %d subs  %s%s"):format(r.right and "ok  " or "MISS", name, r.tokens, r.calls, r.bytes, r.cost, r.secs, r.subs, table.concat(r.used, " "),
        r.right and "" or "\n     " .. vim.inspect((r.reply or out.stderr or ""):sub(1, 300))))
      done()
    end)
  end)
end

local left, nextjob = #jobs, 0
local function more()
  nextjob = nextjob + 1
  if jobs[nextjob] then start(jobs[nextjob], function() left = left - 1; more() end) end
end
for _ = 1, 5 do more() end -- at once: they wait on the API, about 300 MB each, and so does each subagent
assert(vim.wait(3600000, function() return left == 0 end, 100), "incomplete benchmark")

print(("\n%-10s %-10s %7s %9s %5s %6s %8s %8s %8s %6s %5s"):format("task", "arm", "right", "tokens", "reqs", "calls", "answers", "output", "cost", "secs", "subs"))
local function row(task, arm, group)
  local n, s = 0, { right = 0, tokens = 0, requests = 0, calls = 0, bytes = 0, out = 0, cost = 0, secs = 0, subs = 0 }
  local complete = true
  for _, r in ipairs(results) do
    if r.arm == arm and (not task or r.task == task) and (not group or r.group == group) then
      n = n + 1
      if r.tokens == 0 or r.cost == 0 or r.unpriced or r.error then complete = false end
      for k in pairs(s) do s[k] = s[k] + (k == "right" and (r.share or r.right and 1 or 0) or k ~= "right" and r[k]) end
    end
  end
  if n == 0 then return end
  print(("%-10s %-10s %4.1f/%-2d %9.0f %5.1f %6.1f %8.0f %8.0f  $%.5f %6.0f %5.1f"):format(task or group or "all", arm, s.right, n, s.tokens / n, s.requests / n, s.calls / n, s.bytes / n, s.out / n, s.cost / n, s.secs / n, s.subs / n))
  s.complete = complete
  return s
end
for _, t in ipairs(TASKS) do for _, a in ipairs(ARMS) do row(t.name, a.name) end end
local function compare(group)
  local totals = {}
  for _, a in ipairs(ARMS) do totals[a.name] = row(nil, a.name, group) end
  local base = totals.none
  if not base then return end
  for _, name in ipairs({ "now", "full", "context", "adaptive" }) do
    local s = totals[name]
    if s and base.complete and s.complete then
      local tokens = s.subs > 0 and "caller tokens" or "tokens"
      local half = s.cost <= base.cost / 2 and s.right > 0 and s.right >= base.right
      print(("  %s vs none: $%.5f vs $%.5f total (%+.1f%%), %s %+.1f%%; half cost without losing accuracy: %s"):format(
        name, s.cost, base.cost, 100 * (s.cost / base.cost - 1), tokens, 100 * (s.tokens / base.tokens - 1), half and "yes" or "no"))
    elseif s then print("  no comparison: failed run or missing usage") end
  end
end
if vim.iter(results):any(function(r) return r.group ~= results[1].group end) then
  compare("questions")
  compare("edits")
end
compare()
vim.fn.delete(T, "rf")
