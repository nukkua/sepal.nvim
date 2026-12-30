-- nvim -l tests/run.lua  (from the repo root)
-- the whole suite is split over several nvims, each with its own temp repo; SEPAL_TEST and SEPAL_PROFILE run in this one
local shard = vim.env.SEPAL_SHARD -- a directory they share: a test is run by the one that makes its file there
vim.env.SEPAL_SHARD = nil -- not for the nvims the tests start
if not shard and not vim.env.SEPAL_TEST and not vim.env.SEPAL_PROFILE then
  local procs, passed, total, failed, dir = {}, 0, 0, false, vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  local count = math.min(8, vim.uv.available_parallelism())
  for i = 1, count do
    procs[i] = vim.system({ vim.v.progpath, "-l", "tests/run.lua" }, { env = { SEPAL_SHARD = dir }, text = true })
  end
  for i, p in ipairs(procs) do
    local r = p:wait()
    local out, ok, of = r.stdout:match("^(.-)(%d+)/(%d+) passed%s*$")
    if (out or r.stdout) ~= "" then print(vim.trim(out or r.stdout)) end
    if r.code ~= 0 or not ok then
      failed = true
      print(("nvim %d/%d exited %d\n%s"):format(i, count, r.code, ok and "" or r.stderr)) -- it died before its count
    end
    passed, total = passed + (tonumber(ok) or 0), total + (tonumber(of) or 0)
  end
  vim.fn.delete(dir, "rf")
  print(("%d/%d passed"):format(passed, total))
  os.exit(failed and 1 or 0)
end
local REPO = vim.fn.getcwd()
local FIXTURES = REPO .. "/tests/fixtures"
vim.opt.rtp:prepend(vim.fn.getcwd())
vim.cmd.runtime("plugin/sepal.lua")

local sepal = require("sepal")
local agent = require("sepal.agent")
local inbox = require("sepal.inbox")
-- SEPAL_PROFILE=<file>: LuaJIT's sampling profile of the run (the main loop's hot functions, by line) written there
if vim.env.SEPAL_PROFILE then require("jit.p").start("Fl2m1", vim.env.SEPAL_PROFILE) end

-- everything runs in a fresh git repo; worktrees and the inbox go to a temp dir too
local T = vim.fn.tempname()
local work = vim.fs.joinpath(T, "work")
vim.fn.mkdir(work, "p")
vim.fn.mkdir(T .. "/bin", "p")
vim.fn.chdir(work)
local function sh(cmd) return vim.system({ "sh", "-c", cmd }, { cwd = work, text = true }):wait() end
sh("git init -q && printf 'one\\ntwo\\nthree\\n' > a.txt && git add a.txt && git -c user.name=t -c user.email=t@t commit -qm init")
vim.env.SEPAL_T = T
vim.env.CLAUDE_CONFIG_DIR = vim.fs.joinpath(T, "claude") -- user skills are looked up there
vim.env.PI_CODING_AGENT_DIR = vim.fs.joinpath(T, "pi")
for _, k in ipairs({ "SEPAL_FAIL", "SEPAL_HOLD", "SEPAL_EDIT" }) do vim.env[k] = nil end

-- the agent: a scripted ACP agent (tests/fixtures/fake_acp.lua, its env vars there), run by this nvim
local FAKE = { vim.v.progpath, "--clean", "-l", FIXTURES .. "/fake_acp.lua" }

sepal.setup({ cmd = FAKE, worktrees = vim.fs.joinpath(T, "state") })

local fails, n, group, mine = 0, 0, 0, true
local isolate
-- follows: it goes on from what the test above left, so it runs in the same nvim, right after it
local function test(name, fn, follows)
  if shard and not follows then
    group = group + 1
    local fd = vim.uv.fs_open(shard .. "/" .. group, "wx", 420) -- fails when another nvim made it
    mine = fd ~= nil
    if fd then vim.uv.fs_close(fd) end
  end
  if not mine then return end
  if vim.env.SEPAL_TEST and not name:find(vim.env.SEPAL_TEST, 1, true) then return end -- SEPAL_TEST=<part of a name>: just those
  n = n + 1
  if not follows then isolate() end
  local ok, err = pcall(fn)
  if not ok then
    fails = fails + 1
    print("FAIL " .. name .. "\n  " .. tostring(err))
  end
end
local function eq(a, b, msg)
  if not vim.deep_equal(a, b) then error((msg or "") .. "\n  expected: " .. vim.inspect(b) .. "\n  got: " .. vim.inspect(a), 2) end
end
local function read(p)
  local f = io.open(p)
  if not f then return nil end
  local s = f:read("a")
  f:close()
  return s
end
-- the ACP methods the fake was sent since reset(), one a line ("session/set_mode plan")
local function acp() return read(T .. "/acp") or "" end
local function prompts() return read(T .. "/prompts") or "" end
local function reset()
  for _, f in ipairs({ "acp", "prompts", "cwd", "outcomes", "startup", "pid", "mcp", "pi", "countdown", "meta", "cost", "delegated" }) do os.remove(T .. "/" .. f) end
  for _, f in ipairs(vim.fn.glob(T .. "/go-*", false, true)) do os.remove(f) end
  for _, k in ipairs({ "SEPAL_EDIT", "SEPAL_FIX", "SEPAL_HOLD", "SEPAL_FAIL", "SEPAL_ASK", "SEPAL_REPLY", "SEPAL_USAGE", "SEPAL_QUOTA",
    "SEPAL_ACP_ASK", "SEPAL_ACP_TOOL", "SEPAL_ACP_DELEGATE", "SEPAL_ACP_SAY", "SEPAL_ACP_ROGUE", "SEPAL_ACP_RESULT", "SEPAL_ACP_PLAN", "SEPAL_ACP_VERDICT", "SEPAL_ACP_NOLOAD",
    "SEPAL_ACP_VERSION", "SEPAL_ACP_NOMODELS", "SEPAL_ACP_LOADFAIL", "SEPAL_ACP_REFUSE", "SEPAL_COST" }) do vim.env[k] = nil end
  local last = require("sepal")._last
  last.kind, last.agent, last.draft = nil, nil, nil
end
-- release only this task's paused agent or check, then wait for it to consume the signal
local function go(e)
  local release = T .. "/go-" .. e.id
  local w = assert(io.open(release, "w"))
  w:close()
  assert(vim.wait(10000, function() return vim.uv.fs_stat(release) == nil end, 10), e.title .. ": the fake never went")
end
local function idle()
  assert(vim.wait(10000, function() return next(agent._t.jobs) == nil and #agent._t.queue == 0 and next(agent._t.landing) == nil end, 10), "the task never finished")
end
-- an explicit land/undo finishes: its plan ran off the main loop
local function settled() assert(vim.wait(10000, function() return next(agent._t.landing) == nil end, 10), "never landed") end
-- notifications while fn runs: { msg, level }
local function notified(fn)
  local got, notify = {}, vim.notify
  vim.notify = function(msg, lvl)
    if not msg:match("^task: <c%-c><c%-c> sends it") then got[#got + 1] = { msg, lvl or vim.log.levels.INFO } end -- the keys hint
  end
  local ok, err = pcall(fn, got)
  vim.notify = notify
  if not ok then error(err, 0) end
  return got
end
local function msgs(got) return vim.tbl_map(function(g) return g[1] end, got) end
-- the key :Sepal task's picker reads (getcharstr reads stdin under nvim -l)
local function key(...)
  local ks, g = { ... }, vim.fn.getcharstr
  vim.fn.getcharstr = function() local k = table.remove(ks, 1); if #ks == 0 then vim.fn.getcharstr = g end; return k end
end
-- the floating picker while it waits for each key in keys (a function key errors, like <c-c>)
local function picker_shots(keys)
  local shots, ks, g = {}, vim.list_extend({}, keys), vim.fn.getcharstr
  vim.fn.getcharstr = function()
    for _, w in ipairs(vim.api.nvim_list_wins()) do
      local b = vim.api.nvim_win_get_buf(w)
      if vim.b[b].sepal_choose then
        local cfg, all, marks = vim.api.nvim_win_get_config(w), vim.api.nvim_buf_get_lines(b, 0, -1, false), {}
        -- rows past the header line and its blank one, as the items
        for _, m in ipairs(vim.api.nvim_buf_get_extmarks(b, -1, 0, -1, { details = true })) do
          marks[#marks + 1] = { m[2] - 2, m[3], m[4].end_col, m[4].hl_group }
        end
        shots[#shots + 1] = { win = w, buf = b, config = cfg, wrap = vim.wo[w].wrap, title = all[1],
          width = vim.api.nvim_win_get_width(w), height = vim.api.nvim_win_get_height(w),
          lines = vim.list_slice(all, 3), marks = marks }
      end
    end
    local k = table.remove(ks, 1)
    if #ks == 0 then vim.fn.getcharstr = g end
    if type(k) == "function" then return k() end
    return k
  end
  return shots
end
local function marked_texts(shot, row, hl)
  local out = {}
  for _, m in ipairs(shot.marks) do
    if m[1] == row and (not hl or m[4] == hl) then out[#out + 1] = shot.lines[row + 1]:sub(m[2] + 1, m[3]) end
  end
  return out
end
local function picker_closed(shot)
  eq({ vim.api.nvim_win_is_valid(shot.win), vim.api.nvim_buf_is_valid(shot.buf) }, { false, false })
end
local function task_buf()
  for _, b in ipairs(vim.api.nvim_list_bufs()) do if vim.b[b].sepal_task then return b end end
end
-- write a task and send it with <c-c><c-c> (or key)
local function send(lines, key)
  sepal.task()
  vim.api.nvim_buf_set_lines(task_buf(), 0, -1, false, lines)
  vim.api.nvim_feedkeys(vim.keycode(key or "<c-c><c-c>"), "tx", false)
end
-- send a task and wait for it; the notifications it made
local function run(lines, key) return msgs(notified(function() send(lines, key); idle() end)) end
local function file(p) return read(vim.fs.joinpath(work, p)) end
local function put(p, s) if not vim.startswith(p, "/") then p = vim.fs.joinpath(work, p) end; local f = assert(io.open(p, "w")); f:write(s); f:close() end
local function newest() return inbox.list(work)[1] end
-- what a -> b would change, from the async plan_bg
local function plan(root, a, b)
  local done, out
  require("sepal.git").plan_bg(root, a, b, function(c) done, out = true, c end)
  assert(vim.wait(10000, function() return done end, 10), "plan never came back")
  return out
end
local function clean() -- back to the first commit, nothing in the inbox
  sh("git checkout -q -- . && git clean -qfd")
  for _, e in ipairs(vim.list_slice(inbox.list(work), 1)) do agent.drop(e) end
end
local defaults = vim.deepcopy(sepal.config())
-- what a test left (windows, buffers, config, tasks) must not reach the next one: which one that is depends on the split
function isolate()
  vim.cmd("silent! tabonly! | silent! only! | enew! | silent! %bwipeout!")
  local C = sepal.config()
  for k in pairs(C) do C[k] = nil end
  for k, v in pairs(vim.deepcopy(defaults)) do C[k] = v end
  clean(); reset()
end

-- the slowest one goes first: last, the other nvims would wait for it
test("mcp: every function this repo's outlines list is found by get_definition at its line", function()
  local mcp = require("sepal.transport.mcp")
  local cwd, short = mcp.cwd, mcp.SHORT
  mcp.cwd, mcp.SHORT = REPO, 0
  local missed, n = {}, 0
  for _, f in ipairs(vim.fn.glob(REPO .. "/lua/sepal/**/*.lua", false, true)) do
    local rel = f:sub(#REPO + 2)
    for row, name in (mcp.outline(rel) or ""):gmatch("\n(%d+)[%d-]*: [%a ]-function ([%a_][%w_.:]*)%(") do
      n = n + 1
      if not (mcp.definition(name, { path = rel }) or ""):find(("%s:%d-"):format(rel, row), 1, true) then missed[#missed + 1] = ("%s %s:%s"):format(name, rel, row) end
    end
  end
  mcp.cwd, mcp.SHORT = cwd, short
  eq({ missed, n > 100 }, { {}, true })
end)

test("a repo root ending in whitespace still starts tasks", function()
  reset()
  local git = require("sepal.git")
  local root = vim.fs.joinpath(T, "trailing space ")
  local sub = vim.fs.joinpath(root, "sub")
  vim.fn.mkdir(sub, "p")
  eq(git.run(root, { "init", "-q" }).code, 0)
  local found, returned
  git.root_bg(sub, function(r) found, returned = r, true end)
  assert(vim.wait(10000, function() return returned end, 10))
  vim.env.SEPAL_EDIT = "echo edited > a.txt"
  local reason
  local e = assert(agent.start("Goal: edit in a repo with a trailing space", root, "manual", function(why) reason = why end))
  idle()
  assert(not reason, reason)
  eq(e.status, "ready")
  eq(e.root, root)
  eq(found, root)
  agent.drop(e)
end)

test("/name in a task sends the skill along: a SKILL.md path as a pointer to it, or its text", function()
  reset()
  local skill = vim.fs.joinpath(T, "SKILL.md")
  local f = assert(io.open(skill, "w")); f:write("---\nname: how\n---\n\n# How\nExplore it.\n"); f:close()
  sepal.setup({ skills = { how = skill, why = "Ask why." } })
  vim.env.SEPAL_ACP_ASK = "read:" .. T .. "/SKILL.md"
  local open, reads = io.open, 0
  rawset(io, "open", function(path, mode)
    if path == skill then reads = reads + 1 end
    return open(path, mode)
  end)
  local ok, err = pcall(run, { "Goal: /how does a.txt load", "", "Files:", "- @src/how" })
  rawset(io, "open", open)
  sepal.setup({ skills = {} })
  assert(ok, err)
  eq(reads, 0)
  local p = prompts()
  assert(p:find("Skill /how: read " .. skill .. " first and follow it; paths in it are relative to " .. T .. "/", 1, true), p)
  assert(not p:find("Explore it.", 1, true) and not p:find("Ask why.", 1, true), p)
  eq(vim.trim(read(T .. "/outcomes")), "ok") -- it can read the skill's folder
end)

test("/name finds Claude Code's and Pi's user skills by name; the skills option wins", function()
  reset()
  local function put(dir, text)
    vim.fn.mkdir(dir, "p")
    local f = assert(io.open(vim.fs.joinpath(dir, "SKILL.md"), "w")); f:write(text); f:close()
  end
  put(vim.fs.joinpath(T, "pi", "skills", "reframe"), "---\nname: reframe\n---\nReframe it.\n")
  put(vim.fs.joinpath(T, "claude", "skills", "tidy"), "Tidy up.\n")
  sepal.setup({ skills = { tidy = "Tidy mine." } })
  local p = sepal.skills("Goal: /reframe and /tidy")
  local words = vim.tbl_map(function(i) return i.word end, sepal.complete_skills(0, "/"))
  sepal.setup({ skills = {} })
  vim.fn.delete(vim.fs.joinpath(T, "pi", "skills"), "rf")
  vim.fn.delete(vim.fs.joinpath(T, "claude", "skills"), "rf")
  assert(p:find("Skill /reframe: read " .. vim.fs.joinpath(T, "pi", "skills", "reframe", "SKILL.md"), 1, true), p)
  assert(p:find("Skill /tidy:\nTidy mine.", 1, true) and not p:find("Reframe it.", 1, true), p)
  assert(vim.deep_equal(words, { "/reframe", "/tidy" }), vim.inspect(words))
end)

test("/ in a task completes the skills' names", function()
  local skill = vim.fs.joinpath(T, "complete.md")
  local f = assert(io.open(skill, "w")); f:write("---\nname: how\n---\n\n# How\nComplete it.\n"); f:close()
  sepal.setup({ skills = { how = skill, why = "Ask why." } })
  vim.cmd("new")
  vim.api.nvim_set_current_line("Goal: fix /wh")
  vim.api.nvim_win_set_cursor(0, { 1, 13 })
  local start = sepal.complete_skills(1, "")
  local words = vim.tbl_map(function(i) return i.word end, sepal.complete_skills(0, "/wh"))
  local all = sepal.complete_skills(0, "/")
  vim.api.nvim_set_current_line("a/b")
  local none = sepal.complete_skills(1, "")
  vim.cmd("bwipe!")
  sepal.setup({ skills = {} })
  assert(start == 10, start)
  assert(vim.deep_equal(words, { "/why" }), vim.inspect(words))
  assert(#all == 2 and all[1].word == "/how", vim.inspect(all))
  assert(all[1].info == "# How\nComplete it.", vim.inspect(all[1]))
  assert(none == -3, none)
end)

test("blink resolves skill completion documentation lazily", function()
  local skill = vim.fs.joinpath(T, "blink.md")
  local f = assert(io.open(skill, "w")); f:write("---\nname: blinkhow\n---\n\n# Blink\nUse the body.\n"); f:close()
  sepal.setup({ skills = { blinkhow = skill, why = "Ask why." } })
  local old_cfg, old_types, old_blink = package.loaded["blink.cmp.config"], package.loaded["blink.cmp.types"], package.loaded["sepal.blink"]
  package.loaded["blink.cmp.config"] = { sources = { transform_items = function(_, items) return items end } }
  package.loaded["blink.cmp.types"] = { CompletionItemKind = { Keyword = 1 } }
  package.loaded["sepal.blink"] = nil
  local ok, err = pcall(function()
    local blink = require("sepal.blink")
    local source = blink.new()
    vim.cmd("new")
    vim.api.nvim_set_current_line("Goal: fix /wh")
    vim.api.nvim_win_set_cursor(0, { 1, 13 })
    local out
    source:get_completions({ bufnr = vim.api.nvim_get_current_buf(), line = vim.api.nvim_get_current_line(), cursor = { 1, 13 } }, function(r) out = r end)
    vim.cmd("bwipe!")
    assert(out and #out.items == 2, vim.inspect(out))
    local item = out.items[1]
    assert(item.label == "/blinkhow" and item.data and item.data.sepal and item.data.skill == "blinkhow", vim.inspect(item))
    assert(item.documentation == nil, vim.inspect(item))
    local resolved
    source:resolve(item, function(x) resolved = x end)
    eq(resolved.documentation, { kind = "markdown", value = "# Blink\nUse the body." })
    assert(not resolved.documentation.value:find(skill, 1, true) and not resolved.documentation.value:find("name: blinkhow", 1, true), resolved.documentation.value)
    local inline
    source:resolve(out.items[2], function(x) inline = x end)
    eq(inline.documentation, { kind = "markdown", value = "Ask why." })
  end)
  package.loaded["blink.cmp.config"], package.loaded["blink.cmp.types"], package.loaded["sepal.blink"] = old_cfg, old_types, old_blink
  sepal.setup({ skills = {} })
  if not ok then error(err, 0) end
end)

test("a task runs in a worktree and lands as unstaged changes, with what the agent assumed", function()
  reset()
  vim.env.SEPAL_EDIT = [[printf 'one\nTWO\nthree\n' > a.txt; printf 'new\n' > b.txt]]
  local got = run({ "Goal: shout two", "", "Constraints:", "- ", "", "Done when: ", "", "Files:", "- @a.txt" })
  eq(got, { "working on it: shout two · :Sepal open watches", "landed: shout two · 2 files +2 −1\n· kept the old API\n· no new deps" })
  eq(file("a.txt"), "one\nTWO\nthree\n")
  eq(file("b.txt"), "new\n")
  eq(sh("git diff --cached --name-only").stdout, "", "something was staged")
  local cwd = vim.trim(read(T .. "/cwd"))
  assert(cwd ~= work and vim.startswith(cwd, vim.fs.joinpath(T, "state")), "the agent ran in " .. cwd)
  eq(vim.uv.fs_stat(cwd), nil, "the worktree was left behind")
  eq(acp(), "initialize\nsession/new\nsession/prompt\n")
  local p = prompts()
  assert(p:find("Goal: shout two\n\nFiles:\n- @a.txt\n\n---\n", 1, true), p) -- no empty Constraints: or Done when:
  assert(p:find("Assumptions:", 1, true), "no assumptions asked for")
  local e = newest()
  eq({ e.status, e.session, e.assumptions }, { "landed", "s1", { "kept the old API", "no new deps" } })
end)

test("weigh checks isolated hunks, caches the result, and cleans up on success, failure and cancel", function()
  local root = vim.fs.joinpath(T, "weigh")
  vim.fn.mkdir(root, "p")
  local function shell(cmd)
    local r = vim.system({ "sh", "-ec", cmd }, { cwd = root, text = true }):wait()
    eq(r.code, 0, r.stderr)
    return vim.trim(r.stdout)
  end
  local base = shell([[git init -q; printf 'old\nkeep\nold\n' > a
git add a; git -c user.name=t -c user.email=t@t commit -qm base; git rev-parse HEAD]])
  local result = shell([[printf 'required\nkeep\noptional\n' > a; echo new > b
git add a b; git -c user.name=t -c user.email=t@t commit -qm result; git rev-parse HEAD]])
  local old_ribbons, old_progress, decorate, refreshed = package.loaded.diff_ribbons, sepal.progress, nil, 0
  local summary
  sepal.progress = function() return function(msg) summary = msg or "ended" end, function() end end
  local function hunk(start, before, after)
    return { before = { start = start, count = before }, after = { start = start, count = after } }
  end
  local first, last, added = hunk(0, 1, 1), hunk(2, 1, 1), hunk(0, 0, 1)
  package.loaded.diff_ribbons = {
    attach = function(_, _, opts) decorate = opts.decorate end,
    get_hunks = function(before)
      return #before == 0 and { added } or { first, last }
    end,
    refresh = function() refreshed = refreshed + 1 end,
  }
  local e = { id = "weigh-test", root = root, base = base, result = result, title = "weigh test",
    check = [[test ! -e .artifact && touch .artifact && head -n1 a | grep -qx required]] }
  local function check_message(expected)
    return function() return summary == expected end
  end
  local function is_clean()
    eq(#vim.split(shell("git worktree list"), "\n"), 1, "scratch worktree left behind")
    eq(shell("git status --porcelain"), "", "main worktree was touched")
  end
  require("sepal.review").show(e)
  vim.cmd("Sepal weigh")
  assert(vim.wait(10000, check_message("2 of 3 hunks not needed by the check"), 10), tostring(summary))
  eq(refreshed, 1)
  local function status(h)
    local query = vim.deepcopy(h)
    query.after.buf = vim.api.nvim_get_current_buf()
    return decorate(query)
  end
  eq(status(first), nil)
  eq(status(last), { faded = true })
  vim.cmd.lnext()
  eq(status(added), { faded = true })
  is_clean()
  vim.cmd.tabclose()
  require("sepal.review").show(e)
  eq(status(last), { faded = true })
  local got = notified(function() vim.cmd("Sepal weigh") end)
  eq(msgs(got), { "2 of 3 hunks not needed by the check" })
  eq(refreshed, 1)
  vim.cmd.tabclose()
  e.check = "false"
  require("sepal.review").show(e)
  local log = notified(function()
    summary = nil
    vim.cmd("Sepal weigh")
    assert(vim.wait(10000, check_message("ended"), 10))
  end)
  assert(vim.tbl_contains(msgs(log), "The check failed on the full result; no ribbons were faded"))
  eq(status(last), nil)
  vim.cmd.tabclose()
  e.check = "touch " .. vim.fn.shellescape(vim.fs.joinpath(T, "weigh-check-started")) .. "; sleep 30"
  require("sepal.review").show(e)
  vim.api.nvim_feedkeys("gW", "x", false)
  assert(vim.wait(10000, function() return vim.uv.fs_stat(vim.fs.joinpath(T, "weigh-check-started")) end, 10))
  vim.api.nvim_feedkeys("gW", "x", false)
  assert(vim.wait(2000, check_message("Hunk weighing cancelled"), 10), tostring(summary))
  is_clean()
  vim.cmd.tabclose()
  package.loaded.diff_ribbons, sepal.progress = old_ribbons, old_progress
end)

test("best of n: a test file's hunks aren't unneeded, nor changed lines that count against it", function()
  local root = vim.fs.joinpath(T, "weigh-tests")
  vim.fn.mkdir(root, "p")
  local function shell(cmd)
    local r = vim.system({ "sh", "-ec", cmd }, { cwd = root, text = true }):wait()
    eq(r.code, 0, r.stderr)
    return vim.trim(r.stdout)
  end
  local base = shell([[git init -q; echo old > a
git add a; git -c user.name=t -c user.email=t@t commit -qm base; git rev-parse HEAD]])
  -- the check passes without the new test: it was weighed as a hunk not needed
  local result = shell([[echo new > a; mkdir tests; echo 'grep -qx new a' > tests/a_test.sh
git add a tests; git -c user.name=t -c user.email=t@t commit -qm result; git rev-parse HEAD]])
  local n = "pending"
  require("sepal.weigh").unneeded({ id = "weigh-tests", root = root, base = base, result = result,
    check = "grep -qx new a", stat = { paths = { "a", "tests/a_test.sh" } } }, function(c) n = c end)
  assert(vim.wait(10000, function() return n ~= "pending" end, 10), "never weighed")
  eq(n, 0)
  eq(#vim.split(shell("git worktree list"), "\n"), 1, "scratch worktree left behind")
  -- +2 in a.lua and +8 of tests beats +4 in a.lua with none
  local tested = { stat = { files = 2, add = 10, del = 0, list = { "a.lua +2 −0", "spec/a_spec.lua +8 −0" }, paths = { "a.lua", "spec/a_spec.lua" } } }
  local untested = { stat = { files = 2, add = 4, del = 0, list = { "a.lua +4 −0", "logo.png binary" }, paths = { "a.lua", "logo.png" } } }
  eq({ require("sepal.session")._better(tested, untested), require("sepal.session")._better(untested, tested) }, { true, false })
end)

test("<CR> shows the file before | after in diff mode, its files in a location list; ]q next, gf the real one", function()
  vim.env.SEPAL_EDIT = [[printf 'one\nTWO\nthree\n' > a.txt; printf 'new\n' > b.txt]]
  run({ "Goal: shout two" })
  local e = newest()
  require("sepal.review").show(e)
  local wins = vim.api.nvim_tabpage_list_wins(0)
  local function names() return vim.tbl_map(function(w) return vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(w)):match("[^/]+/[^/]+$") or vim.bo[vim.api.nvim_win_get_buf(w)].buftype end, wins) end
  local function bars()
    return vim.tbl_map(function(w)
      return vim.trim(vim.api.nvim_eval_statusline(vim.wo[w].winbar, { winid = w, use_winbar = true }).str)
    end, { wins[1], wins[2] })
  end
  eq(names(), { "base/a.txt", "result/a.txt", "quickfix" })
  eq(bars(), { "base · a.txt", "result · a.txt" })
  eq({ #vim.fn.getqflist(), #vim.fn.getloclist(wins[2]) }, { 0, 2 }) -- the global list is left alone
  eq(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(wins[3]), 0, -1, false), { "a.txt +1 −1", "b.txt +1 −0" })
  eq({ vim.wo[wins[1]].diff, vim.wo[wins[2]].diff }, { true, true })
  eq({ vim.api.nvim_get_current_win(), vim.fn.line(".") }, { wins[2], 2 }) -- at the first change
  eq(vim.api.nvim_buf_get_lines(0, 0, -1, false), { "one", "TWO", "three" })
  vim.api.nvim_set_current_win(wins[1])
  vim.api.nvim_feedkeys("]q", "x", false) -- from the before side too
  eq(names(), { "base/b.txt", "result/b.txt", "quickfix" })
  eq(bars(), { "base · b.txt", "result · b.txt" })
  eq(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(wins[1]), 0, -1, false), { "" }) -- added: nothing before
  vim.api.nvim_feedkeys("[q", "x", false)
  eq(names(), { "base/a.txt", "result/a.txt", "quickfix" })
  local review, tabs = vim.api.nvim_get_current_tabpage(), vim.fn.tabpagenr("$")
  vim.api.nvim_set_current_win(wins[2])
  vim.api.nvim_win_set_cursor(0, { 2, 0 })
  vim.api.nvim_feedkeys("gf", "x", false)
  eq({ vim.api.nvim_buf_get_name(0), vim.fn.line(".") }, { vim.fs.joinpath(work, "a.txt"), 2 })
  vim.cmd.tabclose()
  vim.api.nvim_set_current_tabpage(review)
  vim.api.nvim_feedkeys("q", "x", false)
  eq(vim.fn.tabpagenr("$"), tabs - 1)
  eq(#vim.tbl_filter(function(b) return vim.api.nvim_buf_get_name(b):match("^sepal://.*/result/") end, vim.api.nvim_list_bufs()), 0, "result buffers left")

  local old_ribbons, attached, actions, copied, border = package.loaded.diff_ribbons
  package.loaded.diff_ribbons = {
    attach = function(before, after, opts)
      attached, actions = { before, after }, opts.actions
      vim.schedule(function() border = vim.o.winborder end) -- when it opens its float
    end,
    copy_hunk = function(hunk, buf, reverse) copied = { hunk, vim.api.nvim_buf_get_name(buf), reverse }; return true end,
  }
  vim.o.winborder = "rounded"
  require("sepal.review").show(e)
  vim.wait(1000, function() return border and vim.o.winborder ~= "" end, 5)
  eq({ border, vim.o.winborder }, { "", "rounded" }, "the ribbon gutter got a border, or the user's is gone")
  vim.o.winborder = ""
  local diff_wins = vim.tbl_filter(function(w) return vim.wo[w].diff end, vim.api.nvim_tabpage_list_wins(0))
  eq(attached, diff_wins)
  eq(#vim.fn.getloclist(attached[2]), 2)
  eq(vim.api.nvim_get_current_win(), attached[2])
  local hunk = { after = { buf = vim.api.nvim_win_get_buf(attached[2]) } }
  actions.apply(hunk)
  eq(copied, { hunk, vim.fs.joinpath(work, "a.txt"), false })
  actions.revert(hunk)
  eq(copied, { hunk, vim.fs.joinpath(work, "a.txt"), true })
  local local_buf, review_tab = vim.fn.bufnr(copied[2]), vim.api.nvim_get_current_tabpage()
  local disk = vim.fn.readfile(copied[2])
  vim.api.nvim_buf_set_lines(local_buf, 0, -1, true, { "unsaved hunk" })
  vim.api.nvim_feedkeys("gf", "x", false)
  eq(vim.api.nvim_get_current_buf(), local_buf)
  eq(vim.api.nvim_buf_get_lines(local_buf, 0, -1, true), { "unsaved hunk" })
  eq(vim.fn.readfile(copied[2]), disk)
  vim.cmd("tabclose!")
  vim.api.nvim_buf_call(local_buf, function() vim.cmd("edit!") end)
  vim.api.nvim_set_current_tabpage(review_tab)
  vim.cmd.lnext()
  hunk.after.buf = vim.api.nvim_win_get_buf(attached[2])
  copied = nil
  actions.revert(hunk)
  eq(copied, nil, "whole-file creation or removal is not a buffer hunk action")
  vim.cmd.tabclose()
  sepal.setup({ diff_ribbons = false })
  attached = nil
  require("sepal.review").show(e)
  eq(attached, nil, "review opened a gutter despite diff_ribbons=false")
  vim.cmd.tabclose()
  sepal.setup({ diff_ribbons = true })
  package.loaded.diff_ribbons = old_ribbons
end)

test("review hunk actions normalize tracked CRLF and refuse final newline changes", function()
  clean(); reset()
  local git = require("sepal.git")
  local function snapshot()
    local ref
    git.snapshot(work, nil, function(id) ref = id end)
    assert(vim.wait(10000, function() return ref ~= nil end, 10))
    return ref
  end
  put("a-crlf.txt", "one\r\nold\r\n")
  put("b-empty.txt", "")
  put("c-eof.txt", "before\n")
  local base = snapshot()
  put("a-crlf.txt", "one\r\nnew\r\n")
  put("b-empty.txt", "first\n")
  put("c-eof.txt", "after")
  local result = snapshot()
  put("a-crlf.txt", "one\r\nold\r\n")
  put("b-empty.txt", "")
  put("c-eof.txt", "before\n")
  local old_ribbons, change, win, actions = package.loaded.diff_ribbons
  package.loaded.diff_ribbons = {
    attach = function(_, after, opts) win, actions = after, opts.actions end,
    copy_hunk = function(hunk, target)
      change = vim.b[hunk.after.buf].sepal_path
      if change == "a-crlf.txt" then
        eq(vim.bo[target].fileformat, "dos")
        eq(vim.api.nvim_buf_get_lines(hunk.after.buf, 0, -1, true), { "one", "new" })
      end
      return true
    end,
  }
  require("sepal.review").show({ id = "line-endings", root = work, base = base, result = result })
  local function apply()
    change = nil
    actions.apply({ after = { buf = vim.api.nvim_win_get_buf(win) } })
    return change
  end
  eq(apply(), "a-crlf.txt")
  vim.cmd.lnext()
  eq(apply(), "b-empty.txt")
  vim.cmd.lnext()
  eq(apply(), nil)
  vim.cmd.tabclose()
  package.loaded.diff_ribbons = old_ribbons
end)

test("review preserves non-ASCII and escaped filenames and their first changed lines", function()
  clean(); reset()
  local git = require("sepal.git")
  local paths = { "日本語.txt", 'quote"tab\tback\\slash.txt', "with space.txt", "a\nnewline.txt", "100%.txt" }
  local before, after = {}, {}
  for i, path in ipairs(paths) do
    before[path], after[path] = "one\nbefore " .. i .. "\n", "one\nafter " .. i .. "\n"
    put(path, before[path])
  end
  local base
  git.snapshot(work, nil, function(c) base = c end)
  assert(vim.wait(10000, function() return base ~= nil end, 10))
  for _, path in ipairs(paths) do put(path, after[path]) end
  local result
  git.snapshot(work, nil, function(c) result = c end)
  assert(vim.wait(10000, function() return result ~= nil end, 10))
  local st, first = git.review(work, base, result, function() end)
  eq(st.files, #paths)
  local e = { id = "quoted", root = work, title = "quoted", task = "Goal: quoted", status = "ready", base = base, result = result, stat = st }
  inbox.add(e)
  inbox.open(work)
  assert(table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n"):find("a\\nnewline.txt", 1, true))
  vim.cmd.close()
  for _, path in ipairs(paths) do
    assert(vim.tbl_contains(st.paths, path), "quoted path in review: " .. vim.inspect(st.paths))
    eq(first[path], 2)
    eq(git.files(work, { result .. ":" .. path })[1], after[path])
  end
  local contents = git.files(work, { result .. ":missing\nfile", result .. ":" .. paths[4], result .. ":" .. paths[1] })
  eq(contents[1], nil)
  eq(contents[2], after[paths[4]])
  eq(contents[3], after[paths[1]])
  local async
  git.stat_bg(work, base, result, function(s) async = s end)
  assert(vim.wait(10000, function() return async ~= nil end, 10))
  eq(async, st)
  local empty = git.review(work, base, base, function() end)
  eq(empty.files, 0)
  local missing = git.review(work, "refs/sepal/missing", result, function() end)
  eq(missing.files, 0)
  require("sepal.review").show(e)
  for i = 1, #paths do
    local path = vim.b.sepal_path
    eq(vim.api.nvim_buf_get_lines(0, 0, -1, false), vim.split(vim.trim(after[path]), "\n"))
    if path == "100%.txt" then
      eq(vim.trim(vim.api.nvim_eval_statusline(vim.wo.winbar, { use_winbar = true }).str), "result · 100%.txt")
    end
    local wins = vim.api.nvim_tabpage_list_wins(0)
    eq(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(wins[1]), 0, -1, false), vim.split(vim.trim(before[path]), "\n"))
    if i < #paths then vim.cmd.lnext() end
  end
  vim.cmd.tabclose()
end)

test("manual landing and undo preserve executable modes", function()
  clean(); reset()
  put("script.sh", "#!/bin/sh\necho old\n")
  vim.env.SEPAL_EDIT = [[chmod +x script.sh; printf '#!/bin/sh\necho new\n' > added.sh; chmod +x added.sh]]
  run({ "Goal: executable scripts" }, "<c-c><c-w>")
  local e = newest()
  notified(function() agent.land(e); settled() end)
  eq(vim.fn.executable(work .. "/script.sh"), 1, "mode-only change was lost")
  eq(vim.fn.executable(work .. "/added.sh"), 1, "new executable mode was lost")
  eq(file("added.sh"), "#!/bin/sh\necho new\n")
  eq(plan(work, e.base, e.result), {})
  notified(function() agent.undo(e); settled() end)
  eq(vim.fn.executable(work .. "/script.sh"), 0)
  eq(file("added.sh"), nil)
end)

test("chmod land and undo keep local edits without merge-file", function()
  clean(); reset()
  vim.env.SEPAL_EDIT = "chmod +x a.txt"
  run({ "Goal: make executable" }, "<c-c><c-w>")
  local e = newest()
  local system, merges = vim.system, 0
  vim.system = function(argv, ...)
    if vim.tbl_contains(argv, "merge-file") then merges = merges + 1 end
    return system(argv, ...)
  end
  put("a.txt", "local\n")
  notified(function() agent.land(e); settled() end)
  local landed, executable = file("a.txt"), vim.fn.executable(work .. "/a.txt")
  put("a.txt", "edited again\n")
  notified(function() agent.undo(e); settled() end)
  vim.system = system
  eq(landed, "local\n")
  eq(executable, 1)
  eq(file("a.txt"), "edited again\n")
  eq(vim.fn.executable(work .. "/a.txt"), 0)
  eq(merges, 0)
end)

test("landing does not delete a file whose executable bit you changed", function()
  clean(); reset()
  local contents = "#!/bin/sh\necho keep\n"
  put("script.sh", contents)
  vim.env.SEPAL_EDIT = "rm script.sh"
  run({ "Goal: remove script" }, "<c-c><c-w>")
  local e = newest()
  eq(e.status, "ready")
  assert(vim.uv.fs_chmod(work .. "/script.sh", 493))
  notified(function() agent.land(e, true); settled() end)
  eq(file("script.sh"), contents, "auto-land deleted a locally modified file")
  eq(e.status, "needs")
  notified(function() agent.land(e); settled() end)
  eq(file("script.sh"), contents)
  eq(vim.fn.executable(work .. "/script.sh"), 1)
  eq(e.conflicts, { "script.sh" })
end)

test("manual landing and undo create, change and delete links without touching targets", function()
  clean(); reset()
  put("target", "original\n")
  put("regular", "regular\n")
  assert(vim.uv.fs_symlink("target", work .. "/link"))
  assert(vim.uv.fs_symlink("target", work .. "/removed"))
  assert(vim.uv.fs_symlink("target", work .. "/to-file"))
  vim.env.SEPAL_EDIT = [[rm link removed to-file regular; ln -s elsewhere link; ln -s target added; ln -s target regular; printf 'plain\n' > to-file]]
  run({ "Goal: update links" }, "<c-c><c-w>")
  local e = newest()
  notified(function() agent.land(e); settled() end)
  eq(vim.uv.fs_readlink(work .. "/link"), "elsewhere", "link was not landed as a link")
  eq(vim.uv.fs_readlink(work .. "/added"), "target")
  eq(vim.uv.fs_readlink(work .. "/regular"), "target")
  eq(vim.uv.fs_lstat(work .. "/removed"), nil)
  eq(vim.uv.fs_lstat(work .. "/to-file").type, "file")
  eq(file("to-file"), "plain\n")
  eq(file("target"), "original\n")
  notified(function() agent.undo(e); settled() end)
  eq(vim.uv.fs_readlink(work .. "/link"), "target")
  eq(vim.uv.fs_readlink(work .. "/removed"), "target")
  eq(vim.uv.fs_readlink(work .. "/to-file"), "target")
  eq(vim.uv.fs_lstat(work .. "/added"), nil)
  eq(file("regular"), "regular\n")
  eq(file("target"), "original\n")
end)

test("a conflicting symlink is reported and left untouched on manual land", function()
  clean(); reset()
  put("target", "original\n")
  put("mine", "my target\n")
  assert(vim.uv.fs_symlink("target", work .. "/link"))
  vim.env.SEPAL_EDIT = [[rm link; ln -s elsewhere link]]
  run({ "Goal: conflicting link" }, "<c-c><c-w>")
  assert(vim.uv.fs_unlink(work .. "/link"))
  assert(vim.uv.fs_symlink("mine", work .. "/link"))
  local e = newest()
  notified(function() agent.land(e); settled() end)
  eq(file("mine"), "my target\n", "land wrote through the conflicting symlink")
  eq(file("target"), "original\n")
  eq(vim.uv.fs_readlink(work .. "/link"), "mine")
  eq(e.conflicts, { "link" })
end)

test("manual landing never writes through a symlinked parent directory", function()
  clean(); reset()
  vim.fn.mkdir(work .. "/dir", "p")
  vim.fn.mkdir(work .. "/mine", "p")
  put("dir/file", "original\n")
  put("mine/file", "original\n")
  vim.env.SEPAL_EDIT = [[printf 'agent\n' > dir/file]]
  run({ "Goal: edit nested file" }, "<c-c><c-w>")
  vim.fn.delete(work .. "/dir", "rf")
  assert(vim.uv.fs_symlink("mine", work .. "/dir"))
  local e = newest()
  notified(function() agent.land(e); settled() end)
  eq(file("mine/file"), "original\n", "land wrote through a parent symlink")
  eq(vim.uv.fs_readlink(work .. "/dir"), "mine")
  eq(e.conflicts, { "dir/file" })
end)

test("landing runs off the main loop: the file is yours until the plan is checked fresh", function()
  clean(); reset()
  vim.env.SEPAL_EDIT = [[echo landed-async > a.txt]]
  run({ "Goal: async" }, "<c-c><c-w>")
  local e = newest()
  notified(function() agent.land(e) end)
  eq(agent._t.landing[e.id], "being landed")
  eq(file("a.txt"), "one\ntwo\nthree\n", "land wrote before its plan came back")
  settled()
  eq(file("a.txt"), "landed-async\n")
  eq(e.status, "landed")
end)

test("a second land, or a drop, while landing is told to wait and doesn't run", function()
  clean(); reset()
  vim.env.SEPAL_EDIT = [[echo once > a.txt]]
  run({ "Goal: once" }, "<c-c><c-w>")
  local e = newest()
  local got = notified(function()
    agent.land(e)
    agent.land(e) -- already planning: told, not run again
    agent.drop(e) -- dropping deletes the refs the plan reads
    settled()
  end)
  eq(msgs(got), { "a moment: it's being landed", "a moment: it's being landed",
    "landed: once · 1 file +1 −3\n· kept the old API\n· no new deps" })
  eq(newest().status, "landed")
  eq(#inbox.list(work), 1)
end)

test("an edit made while landing is kept: the freshness check re-plans instead of overwriting", function()
  clean(); reset()
  put("a.txt", "one\ntwo\nthree\nfour\nfive\n")
  vim.env.SEPAL_EDIT = [[printf 'one\ntwo\nthree\nfour\nAGENT\n' > a.txt]]
  run({ "Goal: merge race" }, "<c-c><c-w>")
  put("a.txt", "ONE\ntwo\nthree\nfour\nfive\n") -- your line 1 meanwhile: landing needs a merge
  local e = newest()
  local system, fired = vim.system, false
  vim.system = function(argv, o, cb)
    if not fired and vim.tbl_contains(argv, "merge-file") then
      fired = true
      put("a.txt", "ONE\ntwo\nTWO\nfour\nfive\n") -- your line 3 too, while the merge runs
    end
    return system(argv, o, cb)
  end
  notified(function() agent.land(e); settled() end)
  vim.system = system
  eq(file("a.txt"), "ONE\ntwo\nTWO\nfour\nAGENT\n") -- your lines 1 and 3, its line 5
  eq(e.status, "landed")
end)

test("undoing runs off the main loop too", function()
  clean(); reset()
  vim.env.SEPAL_EDIT = [[echo landed > a.txt]]
  run({ "Goal: async undo" })
  local e = newest()
  eq(e.status, "landed")
  notified(function() agent.undo(e) end)
  eq(agent._t.landing[e.id], "being taken back")
  eq(file("a.txt"), "landed\n", "undo wrote before its plan came back")
  settled()
  eq(file("a.txt"), "one\ntwo\nthree\n")
  eq(e.status, "undone")
end)

test("a land or undo whose commits git can't read writes nothing and says so, not landed or taken back", function()
  clean(); reset()
  vim.env.SEPAL_EDIT = [[echo gone > a.txt]]
  run({ "Goal: pruned" }, "<c-c><c-w>")
  local e = newest()
  local function prune(commit) -- its refs dropped elsewhere, then a gc
    sh("git for-each-ref --format='delete %(refname)' refs/sepal/" .. e.id .. " | git update-ref --stdin && git prune --expire=now")
    eq(sh("git cat-file -e " .. commit).code ~= 0, true, "the commit is still there")
  end
  prune(e.result)
  local got = msgs(notified(function() agent.land(e); settled() end))
  eq(file("a.txt"), "one\ntwo\nthree\n")
  eq(e.status, "ready")
  assert(got[1]:find("^not landed: pruned: fatal: bad object %x+$"), vim.inspect(got))

  sh("git checkout -q -- .")
  vim.env.SEPAL_EDIT = [[echo landed > a.txt]]
  run({ "Goal: pruned after landing" })
  e = newest()
  eq(e.status, "landed")
  prune(e.landed.to)
  got = msgs(notified(function() agent.undo(e); settled() end))
  eq(file("a.txt"), "landed\n")
  eq(e.status, "landed")
  assert(got[1]:find("^not taken back: pruned after landing: fatal: bad object"), vim.inspect(got))
end)

test("a submodule pointer the agent moved is left alone, not read as a missing blob", function()
  clean(); reset()
  local sub = T .. "/sub"
  vim.fn.mkdir(sub, "p")
  local function at(dir, cmd) return vim.system({ "sh", "-c", cmd }, { cwd = dir, text = true }):wait() end
  at(sub, "git init -q && echo 1 > s && git add s && git -c user.name=t -c user.email=t@t commit -qm 1 && echo 2 > s && git -c user.name=t -c user.email=t@t commit -qam 2")
  local one = vim.trim(at(sub, "git rev-parse HEAD~").stdout)
  local two = vim.trim(at(sub, "git rev-parse HEAD").stdout)
  vim.fn.mkdir(work .. "/mod", "p")
  sh("git update-index --add --cacheinfo 160000," .. one .. ",mod")
  vim.env.SEPAL_EDIT = "git update-index --cacheinfo 160000," .. two .. ",mod; echo also > a.txt"
  run({ "Goal: bump the submodule" }, "<c-c><c-w>")
  local e = newest()
  notified(function() agent.land(e); settled() end)
  eq(e.status, "landed")
  eq(file("a.txt"), "also\n")
  eq(e.conflicts, { "mod" })
  sh("git rm -q --cached mod"); vim.fn.delete(work .. "/mod", "d")
end)

test("your edits since the task started are kept; u takes the task back out", function()
  clean(); reset()
  vim.env.SEPAL_HOLD, vim.env.SEPAL_EDIT = "1", [[printf 'one\ntwo\nTHREE\n' > a.txt]]
  notified(function()
    send({ "Goal: shout three" })
    assert(vim.wait(5000, function() return newest().activity ~= nil end, 5), "the agent never started")
    put("a.txt", "ONE\ntwo\nthree\n") -- you, meanwhile
    go(newest())
    idle()
  end)
  eq(file("a.txt"), "ONE\ntwo\nTHREE\n")
  eq(msgs(notified(function() vim.cmd("Sepal undo"); settled() end)), { "took back: shout three" })
  eq(file("a.txt"), "ONE\ntwo\nthree\n")
  eq(newest().status, "undone")
end)

test("sepal runs the check itself; when it fails the agent gets the output and tries again", function()
  clean(); reset()
  vim.env.SEPAL_EDIT, vim.env.SEPAL_FIX = [[echo broken > a.txt]], [[echo fixed > a.txt]]
  local got = run({ "Goal: fix it", "Done when: grep -q fixed a.txt" })
  eq(got[#got], "landed: fix it · 1 file +1 −3 · grep -q fixed a.txt ✔\n· kept the old API\n· no new deps")
  assert(prompts():find("never `cd` to its path", 1, true), prompts())
  eq(acp(), "initialize\nsession/new\nsession/prompt\ninitialize\nsession/load\nsession/prompt\n") -- the retry resumes its session
  assert(prompts():find("`grep -q fixed a.txt` failed (exit 1)", 1, true), "the agent never got the failure")
  assert(prompts():find("(fix 1 of ", 1, true), "the agent never saw its tries left")
  eq(file("a.txt"), "fixed\n")
end)

test("cost: a retry resumes its session, whose cost ACP reports so far: counted once; kept over a restart", function()
  clean(); reset()
  vim.env.SEPAL_EDIT, vim.env.SEPAL_FIX, vim.env.SEPAL_COST = [[echo broken > a.txt]], [[echo fixed > a.txt]], "0.25"
  run({ "Goal: costly", "Done when: grep -q fixed a.txt" })
  local e = newest()
  eq({ e.status, e.cost, e.attempts, e.checked }, { "landed", 0.5, 1, true }) -- 0.25 + 0.5 would count the first turn twice
  assert(type(e.duration) == "number" and e.model, vim.inspect(e))
  inbox._t.reset()
  e = newest()
  eq({ e.cost, e.attempts, e.checked, type(e.duration), type(e.model) }, { 0.5, 1, true, "number", "string" })
  clean()
end)

test("cost: r on a resumed session adds only what's new, a new session (no load) adds its own", function()
  clean(); reset()
  vim.env.SEPAL_EDIT, vim.env.SEPAL_COST = [[echo one > a.txt]], "0.25"
  run({ "Goal: replied" })
  local e = newest()
  eq(e.cost, 0.25)
  agent.continue(e, "more")
  idle()
  eq(e.cost, 0.5) -- the session's 0.5, not 0.25 + 0.5
  vim.env.SEPAL_ACP_NOLOAD = "1"
  agent.continue(e, "again")
  idle()
  eq(e.cost, 0.75) -- a new session reports 0.25 of its own
  clean()
end)

test("cost: an agent that reports none has none", function()
  clean(); reset()
  vim.env.SEPAL_EDIT, vim.env.SEPAL_USAGE = [[echo one > a.txt]], '{"used":1000,"size":200000}'
  run({ "Goal: free" })
  local e = newest()
  eq(e.cost, nil)
  assert(e.duration, "no duration")
  clean()
end)

test("a task whose check keeps failing doesn't land", function()
  clean(); reset()
  vim.env.SEPAL_EDIT = [[echo broken > a.txt]]
  local got = notified(function() send({ "Goal: never", "Done when: echo nope; exit 1" }); idle() end)
  eq(got[#got], { "✘ never: `echo nope; exit 1` still fails after 2 tries · :Sepal inbox", vim.log.levels.WARN })
  eq(file("a.txt"), "one\ntwo\nthree\n")
  local e = newest()
  eq({ e.status, e.checked, vim.trim(e.check_out) }, { "failed", false, "nope" })
  eq(select(2, acp():gsub("session/prompt", "")), 2)
end)

test("a retry that fails the same way ends the retries early", function()
  clean(); reset()
  sepal.config().retries = 2
  vim.env.SEPAL_EDIT = [[echo broken > a.txt]]
  local got = notified(function() send({ "Goal: same noise", "Done when: printf 'noise\\nnoise\\nnoise\\n'; exit 1" }); idle() end)
  sepal.config().retries = 1
  local e = newest()
  eq({ e.status, e.attempts }, { "failed", 1 }) -- one retry, not two
  eq(vim.trim(e.check_out), "noise (×3)") -- the run of the same line folded
  eq(got[#got], { "✘ same noise: `printf 'noise\\nnoise\\nnoise\\n'; exit 1` fails the same way after 2 tries · :Sepal inbox", vim.log.levels.WARN })
  eq(select(2, acp():gsub("session/prompt", "")), 2)
  -- carriage-return progress frames keep only what overwrote them before folding
  reset()
  sepal.config().retries = 0
  vim.env.SEPAL_EDIT = [[echo broken2 > a.txt]]
  notified(function() send({ "Goal: cr noise", "Done when: printf '10%%\\r50%%\\rdone\\n'; exit 1" }); idle() end)
  sepal.config().retries = 1
  eq(vim.trim(newest().check_out), "done")
end)

test("a long check output goes to .sepal/check.log", function()
  clean(); reset()
  vim.env.SEPAL_EDIT = [[echo broken > a.txt]]
  vim.env.SEPAL_FIX = "cp .sepal/check.log " .. T .. "/log"
  send({ "Goal: long check", "Done when: seq 1 100; exit 1" }); idle()
  assert(prompts():find(".sepal/check.log", 1, true), prompts())
  local log = vim.trim(read(T .. "/log") or "")
  eq({ #vim.split(log, "\n"), log:match("[^\n]*$") }, { 100, "100" })
  -- cut, it starts with the first lines that say what failed and the two after each, then its end: 40 lines in all
  reset()
  vim.env.SEPAL_EDIT = [[echo broken > a.txt]]
  sepal.config().retries = 0
  send({ "Goal: failures first", "Done when: echo start; echo 'FAIL one'; echo '  expected 1'; seq 1 100; echo 'Error: two'; seq 201 300; exit 1" }); idle()
  sepal.config().retries = 1
  local out = vim.split(newest().check_out, "\n")
  eq({ vim.list_slice(out, 1, 9), #out, out[#out] }, { { "FAIL one", "  expected 1", "1", "…", "Error: two", "201", "202", "…", "267" }, 42, "300" })
  clean()
end)

test("a short check output doesn't name .sepal/check.log", function()
  clean(); reset()
  vim.env.SEPAL_EDIT = [[echo broken > a.txt]]
  send({ "Goal: short check", "Done when: echo nope; exit 1" }); idle()
  assert(not prompts():find(".sepal/check.log", 1, true), prompts())
  clean()
end)

test("a task that changes nothing ends without running its check", function()
  clean(); reset()
  local got = run({ "Goal: already there", "Done when: touch $SEPAL_T/checked; exit 1" })
  eq(got[#got], "no changes: already there: Did it.")
  local e = newest()
  eq({ e.status, e.checked, (vim.uv.fs_stat(T .. "/checked")) }, { "nochange" })
  eq(select(2, acp():gsub("session/prompt", "")), 1) -- no retry either
end)

test("check: the default for tasks without Done when:", function()
  clean(); reset()
  sepal.setup({ check = "true" })
  vim.env.SEPAL_EDIT = [[echo x > a.txt]]
  local got = run({ "Goal: default check" })
  sepal.config().check = nil
  eq(got[1], "working on it: default check · done when `true` passes · :Sepal open watches")
  eq(newest().checked, true)
end)

test("a task that overlaps your edits waits for you; L lands it with conflict markers", function()
  clean(); reset()
  vim.env.SEPAL_HOLD, vim.env.SEPAL_EDIT = "1", [[printf 'one\nAGENT\nthree\n' > a.txt]]
  local got = notified(function()
    send({ "Goal: overlap" })
    assert(vim.wait(5000, function() return newest().activity ~= nil end, 5), "the agent never started")
    put("a.txt", "one\nMINE\nthree\n")
    go(newest())
    idle()
  end)
  eq(got[#got][2], vim.log.levels.WARN)
  assert(got[#got][1]:find("it overlaps your edits in a.txt", 1, true), got[#got][1])
  eq(file("a.txt"), "one\nMINE\nthree\n")
  eq(newest().status, "needs")
  notified(function() vim.cmd("Sepal land"); settled() end)
  assert(file("a.txt"):find("<<<<<<< yours\nMINE\n=======\nAGENT\n>>>>>>> sepal", 1, true), file("a.txt"))
  eq(newest().conflicts, { "a.txt" })
end)

test("a file with unsaved changes in a buffer isn't landed on", function()
  clean(); reset()
  vim.cmd.edit("a.txt")
  vim.api.nvim_buf_set_lines(0, 0, 1, false, { "unsaved" })
  vim.env.SEPAL_EDIT = [[echo agent > a.txt]]
  local got = run({ "Goal: unsaved" })
  assert(got[#got]:find("unsaved changes in a.txt", 1, true), got[#got])
  eq(file("a.txt"), "one\ntwo\nthree\n")
  vim.cmd("silent edit!")
  notified(function() vim.cmd("Sepal land"); settled() end)
  eq(vim.api.nvim_buf_get_lines(0, 0, -1, false), { "agent" }, "the buffer wasn't reloaded")
  vim.cmd("bwipeout!")
end)

test("land = manual: a task started without a choice waits in the inbox until :Sepal land", function()
  clean(); reset()
  sepal.setup({ land = "manual" })
  vim.env.SEPAL_EDIT = [[echo manual > a.txt]]
  local got = msgs(notified(function() agent.start("Goal: by hand", work); idle() end))
  sepal.setup({ land = "auto" })
  eq(got[#got], "● ready to land: by hand · 1 file +1 −3 · :Sepal inbox\n· kept the old API\n· no new deps")
  eq(file("a.txt"), "one\ntwo\nthree\n")
  notified(function() vim.cmd("Sepal land"); settled() end)
  eq(file("a.txt"), "manual\n")
end)

test("a reply continues the task's chat from what it did, and lands only what's new", function()
  vim.env.SEPAL_EDIT = [[echo manual > a.txt]]
  run({ "Goal: by hand" })
  local e = newest()
  reset()
  vim.env.SEPAL_FIX = [[printf 'manual\nmore\n' > a.txt]]
  put("a.txt", "manual\n")
  local got = notified(function() agent.continue(e, "add a line"); idle() end)
  assert(acp():find("session/load", 1, true), acp())
  assert(vim.startswith(prompts(), "add a line\n"), prompts())
  assert(prompts():find("same rules as before", 1, true) and not prompts():find("How to work on this", 1, true), prompts()) -- its chat has them
  eq(file("a.txt"), "manual\nmore\n")
  eq(msgs(got)[1]:match("^landed"), "landed")
end)

test("gc in the review comments a line; gC sends the comments to the agent's chat", function()
  vim.env.SEPAL_EDIT = [[printf 'manual\nmore\n' > a.txt]] -- line 2 changes
  run({ "Goal: commented" })
  local e = newest()
  reset()
  require("sepal.review").show(e)
  local input = vim.ui.input
  vim.ui.input = function(o, cb) eq(o.prompt, "a.txt:2: "); cb("say more") end
  vim.api.nvim_win_set_cursor(0, { 2, 0 })
  vim.api.nvim_feedkeys("gc", "x", false)
  vim.ui.input = input
  notified(function() vim.api.nvim_feedkeys("gC", "x", false); idle() end)
  assert(acp():find("session/load", 1, true), acp())
  assert(prompts():find("Review comments on your changes (path:line: comment), address each one:\n- a.txt:2: say more\n", 1, true), prompts())
  eq(#vim.api.nvim_list_tabpages(), 1, "the review stayed open")
end)

test("B makes a branch of a task's result: one commit on the HEAD it started from", function()
  local e = newest()
  local said
  notified(function()
    local n = vim.notify
    vim.notify = function(msg) said = msg end
    agent.branch(e)
    assert(vim.wait(10000, function() return said end, 10), "no branch made")
    vim.notify = n
  end)
  eq(said, "branch sepal/" .. e.id .. ": " .. e.title)
  eq(vim.trim(sh("git log -1 --format=%s sepal/" .. e.id).stdout), e.title)
  eq(vim.trim(sh("git rev-parse sepal/" .. e.id .. "~1").stdout), vim.trim(sh("git rev-parse HEAD").stdout))
  eq(sh(("git diff --quiet sepal/%s %s"):format(e.id, e.result)).code, 0)
  sh("git branch -qD sepal/" .. e.id)
end, true)

test("without prepare, your ignored deps are linked into the worktree and aren't the agent's work", function()
  reset()
  clean()
  sh("mkdir node_modules && echo x > node_modules/m && echo 'node_modules/' > .git/info/exclude")
  vim.env.SEPAL_EDIT = [[test -L node_modules && cat node_modules/m > c.txt]]
  local got = run({ "Goal: use deps" })
  sh("rm -rf node_modules c.txt && : > .git/info/exclude")
  eq(got[#got]:match("^[^\n]*"), "landed: use deps · 1 file +1 −0")
end)

test("<c-c><c-w> sends a task that waits in the inbox; <c-c><c-c> lands even with land = manual", function()
  clean(); reset()
  vim.env.SEPAL_EDIT = [[echo waits > a.txt]]
  local got = run({ "Goal: wait" }, "<c-c><c-w>")
  eq(got[#got], "● ready to land: wait · 1 file +1 −3 · :Sepal inbox\n· kept the old API\n· no new deps")
  eq(file("a.txt"), "one\ntwo\nthree\n")
  clean(); reset()
  sepal.setup({ land = "manual" })
  vim.env.SEPAL_EDIT = [[echo now > a.txt]]
  got = run({ "Goal: now" })
  sepal.setup({ land = "auto" })
  eq(file("a.txt"), "now\n")
end)

test("no changes, an agent that quits, one that never started, and one that asks for something", function()
  clean(); reset()
  eq(run({ "Goal: nothing" }), { "working on it: nothing · :Sepal open watches", "no changes: nothing: Did it." })
  vim.env.SEPAL_FAIL = "quit"
  local got = notified(function() send({ "Goal: quits" }); idle() end)
  eq(got[2], { "✘ quits: the agent quit before it was done (exit 1) · :Sepal inbox", vim.log.levels.ERROR })
  vim.env.SEPAL_FAIL = "start"
  got = notified(function() send({ "Goal: no start" }); idle() end)
  eq(got[2], { "✘ no start: the agent didn't start: boom · :Sepal inbox", vim.log.levels.ERROR })
  vim.env.SEPAL_FAIL, vim.env.SEPAL_ASK = nil, "1"
  got = notified(function()
    send({ "Goal: asks" })
    assert(vim.wait(10000, function() return agent.asking(newest()) end, 10), "it never asked")
  end)
  eq(got[2], { "▲ asks: Bash: curl example.com · a in :Sepal inbox answers", vim.log.levels.WARN })
  eq(newest().activity, "needs you")
  local select = vim.ui.select
  vim.ui.select = function(items, o, cb) eq(o.prompt, "asks: Bash: curl example.com"); cb(items[1]) end
  notified(function() agent.answer(newest()); idle() end)
  vim.ui.select = select
  eq({ newest().status, vim.trim(read(T .. "/outcomes")) }, { "nochange", "ok" })
end)

test("max_running: the tasks past it wait in a queue and start when one is done", function()
  clean(); reset()
  sepal.setup({ max_running = 1 })
  vim.env.SEPAL_HOLD, vim.env.SEPAL_EDIT = "1", [[echo x > "$(basename "$PWD").txt"]]
  local got = msgs(notified(function()
    send({ "Goal: first" })
    local first = newest()
    assert(vim.wait(5000, function() return newest().activity ~= nil end, 5), "the agent never started")
    vim.env.SEPAL_HOLD = nil -- only the first one holds; it was already started
    send({ "Goal: second" })
    eq(newest().status, "queued")
    go(first)
    idle()
  end))
  sepal.setup({ max_running = 2 })
  eq(vim.list_slice(got, 1, 2), { "working on it: first · :Sepal open watches", "queued: second · it starts when a running task is done" })
  eq({ inbox.list(work)[1].status, inbox.list(work)[2].status }, { "landed", "landed" })
end)

test("outside a git repo the task comes back in its buffer", function()
  local other = vim.fs.joinpath(T, "plain")
  vim.fn.mkdir(other, "p")
  vim.fn.chdir(other)
  local got = notified(function() send({ "Goal: no repo" }) end)
  vim.fn.chdir(work)
  eq(got, { { "not in a git repository: a task runs in a git worktree\nthe task is back in its buffer", vim.log.levels.ERROR } })
  eq(vim.api.nvim_buf_get_lines(task_buf(), 0, -1, false), { "Goal: no repo" })
  vim.api.nvim_buf_delete(task_buf(), { force = true })
end)

test("a work tree that can't be saved: the task leaves the inbox and comes back in its buffer", function()
  local before = #inbox.list(work)
  sh("printf x > locked.txt && chmod 000 locked.txt") -- git add -A can't read it
  local got = notified(function() send({ "Goal: unreadable" }); idle() end)
  sh("rm -f locked.txt")
  eq(got[#got], { "could not save your work tree (git add / write-tree failed)\nthe task is back in its buffer", vim.log.levels.ERROR })
  eq(#inbox.list(work), before)
  eq(vim.api.nvim_buf_get_lines(task_buf(), 0, -1, false), { "Goal: unreadable" })
  vim.api.nvim_buf_delete(task_buf(), { force = true })
end)

test(":Sepal stop stops a running task", function()
  clean(); reset()
  vim.env.SEPAL_HOLD, vim.env.SEPAL_EDIT = "1", [[echo late > a.txt]]
  local got = notified(function()
    send({ "Goal: long" })
    assert(vim.wait(5000, function() return newest().activity ~= nil end, 5), "the agent never started")
    vim.cmd("Sepal stop")
    idle()
  end)
  eq(msgs(got), { "working on it: long · :Sepal open watches", "stopped: long" })
  eq(newest().status, "stopped")
  eq(file("a.txt"), "one\ntwo\nthree\n")
end)

test("timeout: an agent past it is stopped and what it did is kept", function()
  clean(); reset()
  sepal.setup({ timeout = 0.002 }) -- ~120ms
  vim.env.SEPAL_HOLD = "1"
  local got = notified(function() send({ "Goal: slow" }); idle() end)
  sepal.config().timeout = nil
  eq(newest().status, "stopped")
  assert(msgs(got)[2]:match("^▲ slow: still running after 0%.002 min %(timeout%): stopped"), msgs(got)[2])
end)

test("budget: a turn spending past it is stopped", function()
  clean(); reset()
  sepal.setup({ budget = 0.5 })
  vim.env.SEPAL_HOLD = "1"
  vim.env.SEPAL_USAGE = '{"used":1000,"size":200000,"cost":{"amount":0.75,"currency":"USD"}}'
  local got = notified(function() send({ "Goal: pricey" }); idle() end)
  sepal.config().budget = nil
  eq(newest().status, "stopped")
  eq(msgs(got)[2], "▲ pricey: spent $0.75, over budget ($0.50): stopped, what it did is kept · c continues")
  assert(acp():find("session/cancel", 1, true), acp())
end)

test("a warning while nvim isn't focused is a desktop notification too", function()
  local sys, ex, sent = vim.system, vim.fn.executable, {}
  vim.system = function(argv) sent[#sent + 1] = argv end
  vim.fn.executable = function(x) return x == "notify-send" and 1 or 0 end
  notified(function()
    sepal._focus(false)
    sepal.notify("needs you", vim.log.levels.WARN)
    sepal.notify("fyi")
    sepal._focus(true)
    sepal.notify("again", vim.log.levels.WARN)
  end)
  vim.system, vim.fn.executable = sys, ex
  eq(sent, { { "notify-send", "sepal", "needs you" } })
end)

test("the inbox lists the tasks and survives a restart", function()
  clean(); reset()
  vim.env.SEPAL_EDIT = [[echo x > a.txt]]
  run({ "Goal: listed" })
  vim.cmd("Sepal inbox")
  local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
  assert(lines[3]:match("^✔ listed%s+landed%s+%+1 −3  now$"), lines[3])
  eq(vim.list_slice(lines, 4), { "    · kept the old API", "    · no new deps", "      a.txt +1 −3" })
  vim.api.nvim_win_set_cursor(0, { 4, 0 })
  eq(inbox.current().title, "listed")
  vim.api.nvim_exec_autocmds("CursorMoved", { buffer = 0 })
  local hint = vim.api.nvim_buf_get_extmarks(0, vim.api.nvim_create_namespace("sepal.inbox.keys"), 0, 0, { details = true })[1]
  assert(hint[4].virt_text[1][1]:match("^<CR> diff  U undo  r reply  o chat  g%? all keys%s*$"), hint[4].virt_text[1][1]) -- a landed task's keys only
  vim.cmd("close")
  newest().status = "running" -- as if nvim quit while it ran
  inbox.changed(newest())
  inbox._t.reset()
  eq(newest().status, "interrupted")
  eq(newest().title, "listed")
end)

test("inbox keys are vim.fn.sha256's, without its first-call self-test", function()
  for _, s in ipairs({ "", "abc", "/home/me/repo", ("x"):rep(55), ("y"):rep(56), ("z"):rep(64), ("é/ü"):rep(50) }) do
    eq(inbox._t.sha256(s), vim.fn.sha256(s))
  end
end)

test("inbox keys isolate roots and read only their own legacy entries", function()
  local a, b = T .. "/foo-bar", T .. "/foo_bar"
  local state = sepal.config().worktrees
  vim.fn.mkdir(state, "p")
  local legacy = vim.fs.joinpath(state, (a:gsub("[^%w]", "-")) .. ".json")
  local f = assert(io.open(legacy, "w"))
  f:write(vim.json.encode({
    { id = "legacy-a", root = a, status = "ready", spec = "Goal: legacy A" },
    { id = "legacy-b", root = b, status = "ready", task = "Goal: legacy B" },
  }))
  f:close()
  eq(#inbox.list(a), 1, "legacy entries leaked across roots")
  eq(inbox.list(a)[1].task, "Goal: legacy A")
  eq(inbox.list(b)[1].task, "Goal: legacy B")
  assert(inbox.key(a) ~= inbox.key(b), "storage keys collide")
  inbox.add({ id = "new-a", root = a, status = "ready", task = "Goal: new A" })
  inbox.save(b)
  inbox._t.reset()
  eq(#inbox.list(a), 2)
  eq(#inbox.list(b), 1)
  eq(inbox.list(b)[1].id, "legacy-b")
  local fresh = T .. "/missing-inbox"
  eq(inbox.list(fresh), {})
  put("../state/" .. inbox.key(fresh) .. ".json", "invalid JSON")
  inbox._t.reset()
  local got = notified(function() eq(inbox.list(fresh), {}) end)
  assert(got[1] and got[1][1]:find("damaged, kept as", 1, true), vim.inspect(got))
  inbox.add({ id = "after", root = fresh, status = "ready", task = "Goal: after" })
  local bad = vim.fn.glob(vim.fs.joinpath(state, inbox.key(fresh) .. ".json.bad-*"), false, true)
  eq({ #bad, read(bad[1]) }, { 1, "invalid JSON" }) -- the save after it didn't replace it
end)

test("two Neovims on one repo keep each other's tasks; one that runs there is shown, not interrupted or dropped", function()
  local root = T .. "/shared"
  local path = vim.fs.joinpath(sepal.config().worktrees, inbox.key(root) .. ".json")
  local function other(code) -- another nvim, with this inbox: what it prints
    local r = vim.system({ vim.v.progpath, "--clean", "--headless", "--cmd", "set rtp^=" .. REPO, "-c", ("lua local root = %q; require('sepal').setup({ worktrees = %q }); local inbox = require('sepal.inbox'); %s")
      :format(root, sepal.config().worktrees, code), "-c", "qa!" }, { text = true }):wait(10000)
    eq(r.code, 0, r.stderr)
    return r.stderr .. r.stdout
  end
  local function shown() return vim.tbl_map(function(e) return e.id .. " " .. e.status end, inbox.list(root)) end
  inbox.add({ id = "1", root = root, status = "running", task = "a" })
  local out = other([[local e = inbox.list(root)[1]
    io.write(e.status, ' ', tostring(require('sepal.agent').running(e)))
    require('sepal.agent').drop(e)
    inbox.add({ id = '2', root = root, status = 'ready', task = 'b' })
    inbox.add({ id = '3', root = root, status = 'running', task = 'c' })]])
  assert(out:find("running true", 1, true), out)
  eq(shown(), { "1 running" })
  inbox.changed(inbox.list(root)[1]) -- a save takes the other's in; it quit, so what it ran is cut short
  eq(shown(), { "3 interrupted", "2 ready", "1 running" })
  local mine = inbox.list(root)[2]
  other("inbox.remove(inbox.find(root, '3')); local e = inbox.find(root, '2'); e.status = 'landed'; inbox.changed(e)")
  assert(vim.wait(5000, function() return mine.status == "landed" end, 20), "never took in the other's change")
  eq(shown(), { "2 landed", "1 running" })
  inbox.remove(mine)
  eq(#vim.json.decode(read(path)), 1)
  -- one killed with a task under way: its owner is gone
  local l = vim.json.decode(read(path))
  l[1].owner = "999999999:1"
  put(path, vim.json.encode(l))
  inbox._t.reset()
  eq(shown(), { "1 interrupted" })
  -- one that runs in a live nvim: the unchanged file is read again only once that one is gone
  local p = vim.system({ "sleep", "60" })
  local s = read("/proc/" .. p.pid .. "/stat")
  l[1].owner = p.pid .. ":" .. (s and vim.split(s:match(".*%) (.*)"), " ")[20] or "")
  put(path, vim.json.encode(l))
  inbox._t.reset()
  eq(shown(), { "1 running" })
  local decode, reads = vim.json.decode, 0
  vim.json.decode = function(...) reads = reads + 1; return decode(...) end
  inbox.sync(root)
  local quiet = reads
  p:kill(9); p:wait()
  inbox.sync(root)
  vim.json.decode = decode
  eq({ quiet, reads, shown()[1] }, { 0, 1, "1 interrupted" })
  eq(vim.uv.fs_stat(path .. ".lock"), nil)
end)

test(":qa with a task running is refused and says so; :qa! quits", function()
  local r = vim.system({ vim.v.progpath, "--clean", "--headless", "--cmd", "set rtp^=" .. REPO, "-c", "lua require('sepal.agent')._t.jobs.x = {}",
    "-c", "qa", "-c", "lua vim.wait(100); io.write('STILL ' .. #vim.api.nvim_list_wins())", "-c", "qa!" }, { text = true }):wait(10000)
  local out = r.stdout .. r.stderr
  eq(r.code, 0, out)
  assert(out:find("sepal://1 task running", 1, true) and out:find("STILL 1", 1, true), out)
end)

test("a task started with unsaved changes says the agent won't see them", function()
  clean(); reset()
  vim.cmd("edit a.txt")
  vim.api.nvim_buf_set_lines(0, 0, 1, false, { "unsaved" })
  local got = run({ "Goal: look" }, "<c-c><c-w>")
  vim.cmd("bwipe!")
  eq(got[1], "▲ unsaved changes in a.txt: the agent gets the saved version")
end)

test("r while the agent works: the reply is its next turn, before the check; it stays through a save", function()
  clean(); reset()
  vim.env.SEPAL_HOLD, vim.env.SEPAL_EDIT, vim.env.SEPAL_FIX = "1", "echo one > a.txt", "echo two > a.txt"
  notified(function()
    send({ "Goal: steer", "Done when: grep -q two a.txt" }, "<c-c><c-w>")
    local e = newest()
    assert(vim.wait(5000, function() return e.activity ~= nil end, 5), "the agent never started")
    for _, text in ipairs({ "say two", "and be quick" }) do
      agent.reply(e)
      vim.api.nvim_buf_set_lines(0, 0, -1, false, { text })
      vim.api.nvim_feedkeys(vim.keycode("<c-c><c-c>"), "tx", false)
    end
    eq(vim.json.decode(read(vim.fs.joinpath(T, "state", inbox.key(work) .. ".json")))[1].next_reply, "say two\n\nand be quick")
    go(e) -- the first turn ends
    assert(vim.wait(5000, function() return select(2, acp():gsub("session/prompt", "")) == 2 end, 10), "the reply was never sent")
    go(e)
    idle()
    eq({ e.status, e.checked, e.attempts, e.next_reply }, { "ready", true, 0, nil })
  end)
  assert(prompts():find("\nsay two\n\nand be quick\n", 1, true), prompts())
end)

test("x in a check stops what the check started too", function()
  clean(); reset()
  notified(function()
    vim.env.SEPAL_EDIT = "echo x > a.txt"
    send({ "Goal: server", "Done when: sleep 300 & echo $! > $SEPAL_T/server; wait" }, "<c-c><c-w>")
    local pid
    assert(vim.wait(5000, function() pid = tonumber(read(T .. "/server") or ""); return pid end, 10), "never checked")
    eq(vim.uv.kill(pid, 0), 0)
    vim.cmd("Sepal stop")
    idle()
    assert(vim.wait(2000, function() return vim.uv.kill(pid, 0) ~= 0 end, 10), "the check's process is still running")
  end)
end)

test("a task saved by an older inbox (as spec) can still be dropped", function()
  clean(); reset()
  vim.env.SEPAL_EDIT = [[echo x > a.txt]]
  run({ "Goal: old" })
  local e = newest()
  e.spec, e.task = e.task, nil
  inbox.save(work)
  inbox._t.reset()
  eq(newest().task, e.spec)
  sepal.clean()
  eq(#inbox.list(work), 0)
end)

test("every task line in the inbox is the same width", function()
  clean(); reset()
  vim.env.SEPAL_EDIT = [[echo x > a.txt]]
  run({ "Goal: one" })
  local e = newest()
  inbox.add(vim.tbl_extend("force", e, { id = "b", title = "many", stat = { files = 12, add = 100, del = 2 } }))
  inbox.add(vim.tbl_extend("force", e, { id = "c", title = "none", stat = { files = 0, add = 0, del = 0 } }))
  vim.cmd("Sepal inbox")
  local w = {}
  for _, l in ipairs(vim.api.nvim_buf_get_lines(0, 0, -1, false)) do
    if not l:match("^    ") and l:find("now") then w[#w + 1] = vim.fn.strdisplaywidth(l) end
  end
  eq({ #w, w[1], w[1] }, { 3, w[2], w[3] })
  vim.cmd("close")
end)

test("a multi-line title, error or assumption opens the inbox", function()
  clean(); reset()
  vim.env.SEPAL_EDIT = [[echo x > a.txt]]
  run({ "Goal: one" })
  inbox.add(vim.tbl_extend("force", newest(), { id = "m", title = "two\nlines", error = "boom\nat x", assumptions = { "a\nb" } }))
  vim.cmd("Sepal inbox")
  local text = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
  assert(text:find("two lines", 1, true) and text:find("    at x", 1, true) and text:find("    b", 1, true), text)
  vim.cmd("close")
end)

test(":Sepal panel with no tasks shows an empty state that says how to start", function()
  clean(); reset()
  vim.cmd("Sepal panel")
  local lines = vim.api.nvim_buf_get_lines(vim.fn.bufnr("sepal://panel"), 0, -1, false)
  eq(vim.trim(lines[7]), "no tasks yet")
  eq(vim.trim(lines[8]), "start one with :Sepal task")
  assert(lines[7]:match("^%s%s%s+no"), lines[7]) -- centered
  vim.cmd("Sepal panel")
end)

test("panel_width: the panel's width in columns, or a percent of the editor's that follows it", function()
  clean(); reset()
  local cols = vim.o.columns
  vim.o.columns = 200
  local function width()
    vim.cmd("Sepal panel")
    return vim.api.nvim_win_get_width(vim.fn.bufwinid("sepal://panel"))
  end
  eq(width(), 46) -- the default
  vim.cmd("Sepal panel")
  sepal.setup({ panel_width = 60 })
  eq(width(), 60)
  vim.cmd("Sepal panel")
  sepal.setup({ panel_width = "40%" })
  eq(width(), 80)
  vim.o.columns = 150
  vim.api.nvim_exec_autocmds("VimResized", {})
  eq(vim.api.nvim_win_get_width(vim.fn.bufwinid("sepal://panel")), 60) -- follows the editor
  vim.cmd("Sepal panel")
  sepal.setup({ panel_width = 0.5 })
  eq(width(), 75)
  vim.cmd("Sepal panel")
  local panel = require("sepal.panel")
  eq({ panel.width(5), panel.width("nope"), panel.width(1000) }, { 20, 46, 130 }) -- at least 20, room beside it
  sepal.setup({ panel_width = 46 })
  vim.o.columns = cols
end)

test(":Sepal panel shows each task as a card at the right, and redraws with the inbox", function()
  clean(); reset()
  vim.env.SEPAL_EDIT = [[echo x > a.txt]]
  run({ "Goal: carded" })
  local cur = vim.api.nvim_get_current_win()
  vim.cmd("Sepal panel")
  eq(vim.api.nvim_get_current_win(), cur) -- it's for looking at: the cursor stays
  local b = vim.fn.bufnr("sepal://panel")
  local lines = vim.api.nvim_buf_get_lines(b, 0, -1, false)
  assert(lines[2]:match("1 landed"), lines[2])
  assert(not lines[1]:find("▐", 1, true) and lines[1]:match("^ %S+ sepal"), lines[1]) -- no mascot: the title at the cards' indent
  assert(lines[5]:match("^ ✔ carded%s+now$"), lines[5])
  eq(lines[6], "   ✻ opus 5.5") -- the model and its provider's logo, between the name and the status
  assert(lines[7]:match("^   landed  in your work tree · %d+s$"), lines[7]) -- how long its run took
  eq(lines[8], "   1 file +1 −3")
  eq(lines[9], "   Did it.")
  eq(lines[10], "   · 2 decisions to read")
  local e = newest()
  local m0, a0 = e.model, e.agent
  for _, case in ipairs({ -- Devin models on Pi: provider logo and the model as it is read
    { "devin/fusion", "   ❖ fusion" },
    { "devin/fusion:high", "   ❖ fusion high" },
    { "devin/swe-2", "   ❖ swe 2" },
    { "devin/claude-opus-5-5", "   ✻ opus 5.5" },
    { "devin/gpt-5", "   ֎ gpt 5" },
    { "devin/deepseek-v4-pro", "   🐋 deepseek-v4-pro" },
    { "helium:high", "   ⋀ helium high" }, -- Antigravity's
    { "hydrogen:low", "   ⋀ hydrogen low" },
    { "fusion-claude-opus-5-5-medium-sidekick-swe-2-high", "   ❖ opus 5.5 medium + swe 2 high" },
    { "devin/fusion-claude-opus-5-5-medium-sidekick-swe-2-high", "   ❖ opus 5.5 medium + swe 2 high" },
  }) do
    e.model = case[1]
    inbox.changed(e)
    lines = vim.api.nvim_buf_get_lines(b, 0, -1, false)
    eq(lines[6], case[2])
  end
  e.model, e.agent = nil, { cmd = "pi" } -- Pi without a model: its agent's logo instead
  inbox.changed(e)
  lines = vim.api.nvim_buf_get_lines(b, 0, -1, false)
  eq(lines[6], "   π pi")
  e.agent = { cmd = { "agy", "acp" } } -- Antigravity's ACP server, by its CLI
  inbox.changed(e)
  eq(vim.api.nvim_buf_get_lines(b, 5, 6, false)[1], "   ⋀ agy")
  e.model, e.agent = m0, a0
  inbox.changed(e)
  e.status, e.activity, e.summary = "running", "Edit a.txt", nil
  inbox.changed(e)
  lines = vim.api.nvim_buf_get_lines(b, 0, -1, false)
  assert(lines[2]:match("1 running"), lines[2])
  assert(vim.tbl_contains(lines, "   → Edit a.txt"), vim.inspect(lines))
  assert(lines[5]:match("^ ⠋ carded"), lines[5]) -- it spins, and so does the inbox
  vim.wait(350, function() return not vim.api.nvim_buf_get_lines(b, 4, 5, false)[1]:match("⠋") end)
  assert(not vim.api.nvim_buf_get_lines(b, 4, 5, false)[1]:match("⠋"), "the panel's spinner moves on its own")
  assert(vim.api.nvim_buf_get_lines(b, 4, 5, false)[1]:match("^ %S+ carded%s+now$"), "a tick rewrites only the spinner")
  local anim = vim.api.nvim_create_namespace("sepal.panel.anim")
  local function lit() return vim.inspect(vim.tbl_map(function(m) return { m[2], m[3] } end, vim.api.nvim_buf_get_extmarks(b, anim, 0, -1, {}))) end
  vim.wait(1500, function() return lit() ~= "{}" end)
  local l0 = lit()
  assert(l0 ~= "{}", "its label lights up while it runs")
  vim.wait(350, function() return lit() ~= l0 end)
  assert(lit() ~= l0, "and the light moves")
  vim.cmd("Sepal inbox")
  local ib = vim.api.nvim_get_current_buf()
  local f0 = inbox.spin()
  assert(vim.api.nvim_buf_get_lines(ib, 2, 3, false)[1]:match("^" .. f0 .. " carded"))
  vim.wait(350, function() return not vim.startswith(vim.api.nvim_buf_get_lines(ib, 2, 3, false)[1], f0) end)
  assert(not vim.startswith(vim.api.nvim_buf_get_lines(ib, 2, 3, false)[1], f0), "the inbox's spinner moves")
  assert(vim.api.nvim_buf_get_lines(ib, 2, 3, false)[1]:match("^%S+ carded%s+running%s.-now"), "a tick rewrites only the spinner")
  vim.cmd("close")
  e.status = "landed"; inbox.changed(e)
  eq(lit(), "{}") -- done: the light is off
  vim.cmd("Sepal panel") -- a toggle
  eq(vim.fn.bufwinid(b), -1)
end)

test(":Sepal panel nests a swarm's tasks under its swarmer card", function()
  clean(); reset()
  inbox.batch(function()
    inbox.add({ id = "sub-b", root = work, title = "two", task = "Goal: two", status = "landed", model = "gpt-5",
      stat = { files = 1, add = 3, del = 1, paths = { "lua/x.lua" }, list = { "lua/x.lua +3 −1" } } })
    inbox.add({ id = "sub-a", root = work, title = "one", task = "Goal: one", status = "ready", model = "claude-opus-5-5:high" })
    inbox.add({ id = "boss", root = work, title = "plan", task = "Goal: plan", status = "swarmed", kind = "orchestrate",
      swarm = { "sub-a", "sub-b", "gone" } })
  end)
  vim.cmd("Sepal panel")
  local lines = vim.api.nvim_buf_get_lines(vim.fn.bufnr("sepal://panel"), 0, -1, false)
  local text = table.concat(lines, "\n")
  assert(text:find("swarmer  its tasks below", 1, true), text)
  local a, b = text:find("├ %S+ ✻ opus 5.5 high%s+ready\n[^\n]*│   one"), text:find("└ %S+ ֎ gpt 5%s+landed\n[^\n]*x%.lua %+3 −1")
  assert(a and b and a < b, text) -- its model, then its files (else its title), in the plan's order, under it
  local _, cards = text:gsub("\n\n", "")
  eq(cards, 1) -- not as their own cards
  vim.cmd("Sepal panel")
end)

test("inbox tasks are folds: j/k move over closed ones", function()
  clean(); reset()
  vim.env.SEPAL_EDIT = [[echo x > a.txt]]
  run({ "Goal: first" })
  run({ "Goal: second" })
  vim.cmd("Sepal inbox")
  vim.api.nvim_win_set_cursor(0, { 3, 0 })
  vim.cmd("normal j")
  eq(vim.api.nvim_win_get_cursor(0)[1], 6) -- rows 4-5 are second's assumptions
  eq(inbox.current().title, "first")
  vim.cmd("normal j") -- the last task: stays
  eq(vim.api.nvim_win_get_cursor(0)[1], 6)
  vim.cmd("normal k")
  eq(vim.api.nvim_win_get_cursor(0)[1], 3)
  eq(vim.fn.foldclosed(3), 3) -- tasks start folded
  eq(vim.fn.foldclosedend(3), 5)
  vim.cmd("normal za") -- unfolds second's lines, and that stays through a redraw
  eq(vim.fn.foldclosed(3), -1)
  inbox.render()
  eq(vim.fn.foldclosed(3), -1)
  eq(vim.fn.foldclosed(6), 6)
  vim.cmd("normal j") -- plain j: onto second's first open line
  eq(vim.api.nvim_win_get_cursor(0)[1], 4)
  eq(inbox.current().title, "second")
  vim.cmd("normal kza")
  eq(vim.fn.foldclosed(3), 3)
  vim.cmd("close")
end)

test("inbox tasks stay folded when lines come under them, swarms unfolded", function()
  clean(); reset()
  inbox.add({ id = "fold-swarm", root = work, title = "swarm", task = "swarm", status = "swarmed", kind = "orchestrate",
    swarm = {}, plan = { { title = "implement" } } })
  local e = { id = "fold-feat", root = work, title = "feat", task = "feat", status = "landed" }
  inbox.add(e)
  inbox.add({ id = "fold-top", root = work, title = "top", task = "top", status = "landed", assumptions = { "x" } })
  local function closed(title)
    for row, l in ipairs(vim.api.nvim_buf_get_lines(0, 0, -1, false)) do
      if l:match("^%S+ " .. title) then return vim.fn.foldclosed(row) == row end
    end
  end
  inbox.open(work)
  e.assumptions = { "one", "two" } -- it had no fold: that's not one you opened
  inbox.changed(e)
  eq({ closed("top"), closed("feat"), closed("swarm") }, { true, true, false })
  vim.cmd("close")
  inbox.open(work) -- a new window
  eq({ closed("top"), closed("feat"), closed("swarm") }, { true, true, false })
  vim.api.nvim_win_set_cursor(0, { 3, 0 })
  vim.cmd("normal dd")
  vim.cmd("write") -- the rows moved up: each keeps its own fold
  eq({ closed("top"), closed("feat"), closed("swarm") }, { nil, true, false })
  vim.cmd("close")
end)

test("the inbox cursor stays on its task when a new one comes on top", function()
  clean(); reset()
  local e = { id = "cur-old", root = work, title = "old", task = "old", status = "landed", assumptions = { "one", "two" } }
  inbox.add(e)
  inbox.open(work)
  vim.cmd("normal! zo")
  inbox.add({ id = "cur-new", root = work, title = "new", task = "new", status = "landed" })
  eq({ inbox.current().title, vim.api.nvim_win_get_cursor(0)[1], vim.fn.foldclosed(4) }, { "old", 4, -1 })
  vim.api.nvim_win_set_cursor(0, { 6, 0 }) -- on its last line, which goes
  e.assumptions = { "one" }
  inbox.changed(e)
  eq({ inbox.current().title, vim.api.nvim_win_get_cursor(0)[1] }, { "old", 5 })
  vim.cmd("close")
end)

test("inbox :w saves multiple plan edits and a drop once", function()
  clean(); reset()
  for _, id in ipairs({ "one", "two" }) do
    inbox.add({ id = id, root = work, title = id, task = id, status = "planned", kind = "orchestrate",
      plan = { { title = "implement", model = "opus" } } })
  end
  inbox.add({ id = "gone", root = work, title = "gone", task = "gone", status = "landed" })
  inbox.open(work)
  vim.cmd("3delete")
  vim.cmd("%s/\\[opus\\]/[sonnet]/g")
  local encode, saves = vim.json.encode, 0
  vim.json.encode = function(...) saves = saves + 1; return encode(...) end
  local ok, err = pcall(vim.cmd, "write")
  vim.json.encode = encode
  assert(ok, err)
  vim.cmd("close")
  eq(saves, 1)
  local saved = vim.json.decode(read(vim.fs.joinpath(T, "state", inbox.key(work) .. ".json")))
  eq(vim.tbl_map(function(e) return e.plan[1].model end, saved), { "sonnet", "sonnet" })
end)

test("the inbox is edited like oil: dd drops on :w, u takes it back, yyp opens a copy to add to", function()
  clean(); reset()
  vim.env.SEPAL_EDIT = [[echo x > a.txt]]
  run({ "Goal: first" })
  run({ "Goal: second" })
  vim.cmd("Sepal inbox")
  local b = vim.api.nvim_get_current_buf()
  vim.api.nvim_win_set_cursor(0, { 3, 0 })
  vim.cmd("normal dd") -- second's closed fold: its line and the lines under it
  assert(vim.bo[b].modified)
  vim.cmd("normal u")
  vim.cmd("normal zodd") -- open, too: not left behind for :w to read as first's
  eq(vim.api.nvim_buf_get_lines(b, 2, 3, false)[1]:match("first") ~= nil, true)
  vim.cmd("normal u")
  eq(vim.bo[b].modified, false)
  eq(vim.api.nvim_win_get_cursor(0)[1], 3)
  vim.cmd("normal dd")
  eq(inbox.current().title, "first") -- rows moved: still the task under the cursor
  vim.cmd("write")
  eq(vim.tbl_map(function(e) return e.title end, inbox.list(work)), { "first" })
  eq(vim.bo[b].modified, false)
  vim.api.nvim_win_set_cursor(0, { 3, 0 })
  vim.cmd("normal yyp")
  vim.cmd("write")
  assert(vim.wait(1000, function() return task_buf() ~= nil end, 10), "no draft opened")
  eq(#inbox.list(work), 1) -- the copy is a draft, not a task yet
  eq(vim.api.nvim_buf_get_lines(task_buf(), 0, -1, false), vim.split(newest().task, "\n"))
  eq(vim.api.nvim_get_current_buf(), task_buf()) -- focused, to change it
  eq(vim.wo.wrap, true) -- not the inbox's nowrap: a long line would scroll sideways as you type
  vim.o.splitbelow = true -- closing the draft would focus the window above, not the inbox
  vim.api.nvim_feedkeys(vim.keycode("<c-c><c-k>"), "x", false) -- discard it
  vim.o.splitbelow = false
  assert(vim.wait(1000, function() return vim.api.nvim_get_current_buf() == b end, 10), "the inbox lost focus")
  vim.cmd("close")
end)

test("a task's chat is saved as soon as it starts: o and r still work after a quit mid-run", function()
  clean(); reset()
  vim.env.SEPAL_HOLD = "1"
  notified(function()
    send({ "Goal: cut short" })
    assert(vim.wait(2000, function() return newest().activity ~= nil end, 20), "the agent never started")
    inbox._t.reset() -- as if nvim quit now: read back what's on disk
    eq({ newest().status, newest().session }, { "interrupted", "s1" })
    vim.cmd("Sepal stop")
    idle()
  end)
  inbox._t.reset()
end)

test("q in the agent's last window shows another buffer instead of E444, and the agent keeps working", function()
  clean(); reset()
  vim.env.SEPAL_HOLD = "1"
  notified(function()
    send({ "Goal: last window" })
    assert(vim.wait(5000, function() return newest().activity ~= nil end, 5), "the agent never started")
    vim.cmd("silent! tabonly | silent! only")
    vim.cmd("Sepal open")
    vim.cmd.stopinsert()
    local agent_buf = vim.api.nvim_get_current_buf()
    vim.api.nvim_feedkeys("q", "tx", false)
    eq(vim.api.nvim_get_current_buf() ~= agent_buf, true, "q left the agent shown")
    eq(newest().status, "running")
    vim.cmd("Sepal open") -- a toggle: back in, then out again
    eq(vim.api.nvim_get_current_buf(), agent_buf)
    vim.cmd.stopinsert()
    vim.cmd("Sepal open")
    eq(vim.api.nvim_get_current_buf() ~= agent_buf, true, ":Sepal open didn't leave the agent")
    go(newest())
    idle()
  end)
end)

test(":Sepal open toggles the agent's chat when it's the only window of a fresh nvim", function()
  clean(); reset()
  local function fresh() -- one tab, one window, one empty buffer
    vim.cmd("silent! tabonly | silent! only | enew")
  end
  local function toggled(what)
    vim.cmd.stopinsert()
    local shown = vim.api.nvim_get_current_buf()
    eq(vim.b[shown].sepal_agent, true, what .. ": not shown")
    local ok, err = pcall(vim.cmd, "Sepal open")
    eq(ok, true, what .. ": leaving failed: " .. tostring(err))
    eq(vim.b.sepal_agent == true, false, what .. ": still shown after the toggle")
    vim.cmd("Sepal open")
    vim.wait(1000, function() return vim.b.sepal_agent == true end) -- a chat shows once it's printed
    eq(vim.b.sepal_agent, true, what .. ": not shown again")
    vim.cmd.stopinsert()
  end
  vim.env.SEPAL_HOLD = "1"
  notified(function()
    send({ "Goal: toggled" })
    assert(vim.wait(5000, function() return newest().activity ~= nil end, 5), "the agent never started")
    fresh()
    vim.cmd("Sepal open")
    toggled("running agent")
    vim.cmd("Sepal open") -- hidden: it finishes on its own
    go(newest())
    idle()
  end)
  fresh()
  vim.cmd("Sepal open") -- done: the same chat, kept
  eq({ vim.b.sepal_agent, vim.bo.buftype }, { true, "nofile" })
  local chat = vim.api.nvim_get_current_buf()
  toggled("chat")
  eq(vim.api.nvim_get_current_buf(), chat, "toggling the chat made another one")
end)

test("while its worktree is being made, :Sepal open says so and :Sepal stop stops it cleanly", function()
  clean(); reset()
  vim.env.SEPAL_EDIT = [[echo late > a.txt]]
  local got = notified(function()
    send({ "Goal: early" }) -- the worktree is made in the background: nothing has run yet
    eq(newest().status, "running")
    vim.cmd("Sepal open")
    vim.cmd("Sepal stop")
    idle()
  end)
  eq(msgs(got), { "working on it: early · :Sepal open watches", "it's starting: making its worktree", "stopped: early" })
  eq(newest().status, "stopped")
  eq(file("a.txt"), "one\ntwo\nthree\n")
  eq(vim.fn.glob(vim.fs.joinpath(T, "state", inbox.key(work), newest().id)), "", "its worktree was left behind")
  eq(read(T .. "/prompts"), nil, "the agent ran")
end)

test(":Sepal open shows the agent's chat at work, and keeps it once it's done", function()
  clean(); reset()
  vim.env.SEPAL_HOLD = "1"
  local id, file
  notified(function()
    send({ "Goal: watched" })
    -- its first tool_call is the bare tool name ("edit"), the update with its path may come a batch later
    assert(vim.wait(5000, function() return newest().activity == "Edit a.txt" end, 5), "the agent never started")
    id = newest().id
    eq(newest().activity, "Edit a.txt") -- its tool call, the worktree's path cut
    vim.cmd("silent! only | enew")
    file = vim.api.nvim_get_current_win()
    vim.wo.number, vim.wo.signcolumn = true, "yes"
    vim.o.winborder = "rounded"
    vim.cmd("Sepal inbox")
    vim.cmd("Sepal open")
    vim.o.winborder = ""
    eq({ vim.bo.buftype, vim.api.nvim_buf_get_name(0) }, { "nofile", "sepal://chat/" .. id })
    eq({ vim.wo.number, vim.wo.signcolumn }, { true, "yes" }, "the chat doesn't look like the user's windows")
    eq(vim.fn.win_screenpos(0), { 1, 1 })
    eq(vim.api.nvim_win_get_width(0), vim.o.columns, "a border on the chat")
    assert(vim.tbl_contains({ "none", "nil" }, tostring(vim.api.nvim_win_get_config(0).border)), "a border on the chat")
    local bar = vim.api.nvim_eval_statusline(vim.wo.winbar, { winid = 0, use_winbar = true }).str; eq(bar:match("^ watched · Edit a%.txt · .* · q hides$") ~= nil, true, bar)
    go(newest())
    idle()
  end)
  eq(#vim.api.nvim_list_tabpages(), 1, "the agent's tab stayed open")
  eq(vim.api.nvim_buf_get_name(0), "sepal://chat/" .. id, "watching it to its end took you out of it")
  local text = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
  assert(text:find("› Goal: watched", 1, true) and text:find("● Edit a.txt", 1, true) and text:find("- no new deps", 1, true), text)
  sepal.close()
  vim.wo[file].number, vim.wo[file].signcolumn = false, "auto"
end)

test("a task that ends while you're elsewhere doesn't open its chat", function()
  clean(); reset()
  notified(function()
    send({ "Goal: unseen" })
    idle()
  end)
  eq(vim.b.sepal_agent == true, false, "never opened, its chat opened")
  vim.env.SEPAL_EDIT = "echo left > a.txt" -- no changes: no check
  notified(function()
    send({ "Goal: left", [[Done when: release="$SEPAL_T/go-${PWD##*/}"; while [ ! -f "$release" ]; do sleep 0.01; done; rm "$release"]] })
    assert(vim.wait(5000, function() return newest().activity ~= nil end, 5), "the agent never started")
    vim.cmd("Sepal open")
    vim.cmd.stopinsert()
    vim.wait(2000, function() return newest().status == "checking" end)
    vim.cmd("enew") -- left the spinner during the check, still in its float
    go(newest())
    idle()
  end)
  eq(vim.b.sepal_agent == true, false, "left during the check, its chat opened")
  vim.cmd("silent! only")
end)

test("chat coalesces", function()
  local chat = require("sepal.chat")
  local id = "coalesced"
  chat.add(id, "one\ntwo")
  local b = chat.get(id) -- written: a read right after add sees it
  vim.api.nvim_win_set_buf(0, b)
  vim.api.nvim_win_set_cursor(0, { vim.api.nvim_buf_line_count(b), 0 })
  local chunks = { "\nthree", "four", "\nfive\nsix", "seven", "\n", "eight" }
  for _, c in ipairs(chunks) do chat.add(id, c) end
  eq(table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false), "\n"), "one\ntwo", "written before the tick")
  local want = "one\ntwo" .. table.concat(chunks)
  vim.wait(1000, function() return table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false), "\n") == want end)
  eq(table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false), "\n"), want)
  eq(vim.api.nvim_win_get_cursor(0)[1], vim.api.nvim_buf_line_count(b), "its window didn't follow the end")
  chat.forget(id)
end)

test(":Sepal clean drops the tasks that are over", function()
  notified(function() vim.cmd("Sepal clean") end)
  eq(inbox.list(work), {})
  -- the refs go with a background for-each-ref + update-ref
  assert(vim.wait(10000, function() return sh("git for-each-ref refs/sepal").stdout == "" end, 20), "refs left behind")
end)

test("assumptions are read from the end of a reply", function()
  eq(agent.assumptions("ok\n\n**Assumptions:**\n- a\n* b\n\nthe end"), { "a", "b" })
  eq(agent.assumptions("ok\nAssumptions: none"), {})
  eq(agent.assumptions("ok\nAssumptions: the cache is per user"), { "the cache is per user" })
  eq(agent.assumptions("no list"), {})
end)

test("a decision ending in (path:line) shows on that line of the review; an edited · goes to the same chat", function()
  eq({ agent.where("uses X (a.txt:3)") }, { "a.txt", 3 })
  eq({ agent.where("uses X") }, {})
  clean(); reset()
  local reply = vim.fs.joinpath(T, "decide.txt")
  put(reply, "Did it.\n\nAssumptions:\n- uses X (a.txt:3)\n- no new deps")
  vim.env.SEPAL_REPLY, vim.env.SEPAL_EDIT = reply, [[printf 'one\ntwo\nTHREE\n' > a.txt]]
  run({ "Goal: decide" })
  local e = newest()
  eq(e.assumptions, { "uses X (a.txt:3)", "no new deps" })
  require("sepal.review").show(e)
  local ns = vim.api.nvim_create_namespace("sepal.decisions")
  local marks = vim.api.nvim_buf_get_extmarks(0, ns, 0, -1, { details = true })
  eq(#marks, 1)
  eq({ marks[1][2], marks[1][4].virt_lines[1][1][1] }, { 2, "· uses X (a.txt:3)" })
  vim.cmd.tabclose()
  vim.cmd("Sepal inbox")
  local b = vim.api.nvim_get_current_buf()
  local lines = vim.api.nvim_buf_get_lines(b, 0, -1, false)
  for i, l in ipairs(lines) do
    if l == "    · uses X (a.txt:3)" then vim.api.nvim_buf_set_lines(b, i - 1, i, false, { "    · uses Y (a.txt:3)" }) end
  end
  reset()
  vim.env.SEPAL_FIX = [[printf 'one\ntwo\nY\n' > a.txt]]
  notified(function() vim.cmd("write"); idle() end)
  local p = prompts()
  assert(p:find("Change these decisions", 1, true) and p:find("now: uses Y (a.txt:3)", 1, true), p)
  eq(vim.tbl_contains({ "ready", "landed" }, newest().status), true, newest().status)
  vim.cmd("close")
end)

test("a removed worktree's path is free at once; the checkout and git's record of it go in the background", function()
  local git, wt = require("sepal.git"), vim.fs.joinpath(T, "wt-rm")
  local made
  git.add_worktree(work, wt, "HEAD", function(ok) made = ok end)
  assert(vim.wait(10000, function() return made ~= nil end, 10) and made, "no worktree")
  git.remove_worktree(work, wt)
  eq(vim.uv.fs_stat(wt), nil)
  assert(vim.wait(5000, function()
    return #vim.fn.glob(wt .. ".old-*", true, true) == 0 and not sh("git worktree list").stdout:find("wt-rm", 1, true) and true
  end, 20), "the old checkout or its record is still there")
end)

test(":Sepal completes subcommands", function()
  eq(vim.fn.getcompletion("Sepal s", "cmdline"), { "stop", "status" })
end)

test("checkhealth runs", function() require("sepal.health").check() end)

local suggest = { "sh", "-c", [[sleep 0.2; printf '```\nScope: from the idea\n'; sed 's/^/- got: /'; printf '```\n']] }

test("with task_sharpen a feat keeps its fields; a swarm starts as the idea", function()
  sepal.setup({ task_sharpen = suggest })
  sepal.task()
  eq(vim.api.nvim_buf_get_lines(task_buf(), 0, 3, false), { "Goal: ", "", "Done when: " })
  vim.api.nvim_feedkeys(vim.keycode("<c-c><c-k>"), "tx", false)
  sepal.task(nil, nil, "orchestrate")
  local b = task_buf()
  eq(vim.api.nvim_buf_get_lines(b, 0, -1, false), { "", "", "Files:" })
  vim.api.nvim_buf_set_lines(b, 0, 1, false, { "graceful shutdown" })
  vim.api.nvim_feedkeys(vim.keycode("<c-c><c-s>"), "tx", false)
  assert(vim.wait(5000, function() return vim.api.nvim_buf_get_lines(b, 0, 1, false)[1] == "Scope: from the idea" end, 20), "task not written")
  -- the idea goes under sepal's prompt for writing a swarm's task
  local got = vim.api.nvim_buf_get_lines(b, 0, -1, false)
  eq(vim.list_slice(got, #got - 3), { "- got: The idea:",
    "- got: graceful shutdown", "- got: ", "- got: Files:" })
  vim.api.nvim_feedkeys(vim.keycode("<c-c><c-k>"), "tx", false)
end)

test("<c-c><c-s> shows a spinner in the task's keys while it sharpens", function()
  sepal.setup({ task_sharpen = suggest })
  local function top(b)
    local m = vim.api.nvim_buf_get_extmarks(b, -1, 0, 0, { details = true, type = "virt_lines" })[1]
    return table.concat(vim.tbl_map(function(c) return c[1] end, m[4].virt_lines[1]))
  end
  sepal.task(nil, { "Goal: retry flaky uploads", "", "Constraints:", "- ", "", "Done when: ", "", "Files:", "- @a.lua" })
  local b = task_buf()
  vim.api.nvim_feedkeys(vim.keycode("<c-c><c-s>"), "tx", false)
  assert(top(b):find("sharpening the task…", 1, true), top(b))
  local first = top(b)
  assert(vim.wait(1000, function() return top(b) ~= first end, 20), "the spinner doesn't turn")
  assert(vim.wait(5000, function() return vim.api.nvim_buf_get_lines(b, 0, 1, false)[1] == "Scope: from the idea" end, 20), "not sharpened")
  assert(not top(b):find("sharpening", 1, true), top(b))
  vim.api.nvim_feedkeys(vim.keycode("<c-c><c-k>"), "tx", false)
end)

test("<c-c><c-s> sharpens a feat's filled-in fields; a swarm's idea is written as a task", function()
  sepal.setup({ task_sharpen = suggest })
  sepal.task(nil, { "Goal: retry flaky uploads", "", "Constraints:", "- ", "", "Done when: ", "", "Files:", "- @a.lua" })
  local b = task_buf()
  vim.api.nvim_feedkeys(vim.keycode("<c-c><c-s>"), "tx", false)
  assert(vim.wait(5000, function() return vim.api.nvim_buf_get_lines(b, 0, 1, false)[1] == "Scope: from the idea" end, 20), "not sharpened")
  local got = vim.api.nvim_buf_get_lines(b, 0, -1, false)
  eq(vim.list_slice(got, #got - 4), { "- got: The task:",
    "- got: Goal: retry flaky uploads", "- got: ", "- got: Files:" , "- got: - @a.lua" })
  vim.api.nvim_feedkeys(vim.keycode("<c-c><c-k>"), "tx", false)
  sepal.task(nil, { "big idea", "", "Files:" }, "orchestrate")
  b = task_buf()
  vim.api.nvim_feedkeys(vim.keycode("<c-c><c-s>"), "tx", false)
  assert(vim.wait(5000, function() return vim.api.nvim_buf_get_lines(b, 0, 1, false)[1] == "Scope: from the idea" end, 20), "not written")
  got = vim.api.nvim_buf_get_lines(b, 0, -1, false)
  eq(vim.list_slice(got, #got - 3), { "- got: The idea:",
    "- got: big idea", "- got: ", "- got: Files:" })
  assert(not table.concat(got, "\n"):find("Rewrite this task", 1, true), "a swarm got the feat's prompt")
  vim.api.nvim_buf_delete(b, { force = true })
end)

test("an empty idea line shows a hint that goes away when you type", function()
  sepal.setup({ task_sharpen = suggest })
  local ns = vim.api.nvim_create_namespace("sepal.hint")
  local function marks(b) return #vim.api.nvim_buf_get_extmarks(b, ns, 0, -1, {}) end
  sepal.task() -- a feat keeps its fields: no hint, and "Goal: " is not the idea line
  eq(marks(task_buf()), 0)
  eq(vim.api.nvim_buf_get_lines(task_buf(), 0, 1, false), { "Goal: " })
  vim.api.nvim_feedkeys(vim.keycode("<c-c><c-k>"), "tx", false)
  sepal.task(nil, nil, "orchestrate")
  local b = task_buf()
  eq(marks(b), 1)
  local tick = vim.b[b].changedtick
  vim.api.nvim_buf_set_lines(b, 0, 1, false, { "idea" })
  vim.api.nvim_exec_autocmds("TextChanged", { buffer = b })
  eq(marks(b), 0)
  vim.api.nvim_buf_set_lines(b, 0, 1, false, { "" })
  vim.api.nvim_exec_autocmds("TextChanged", { buffer = b })
  eq(marks(b), 1)
  eq(vim.b[b].changedtick, tick + 2, "the hint changed changedtick")
  eq(vim.api.nvim_buf_get_lines(b, 0, -1, false), { "", "", "Files:" })
  vim.api.nvim_feedkeys(vim.keycode("<c-c><c-s>"), "tx", false) -- still "write the idea first", nothing runs
  vim.api.nvim_feedkeys(vim.keycode("<c-c><c-k>"), "tx", false)
  sepal.config().task_sharpen = nil -- setup({ task_sharpen = nil }) is a no-op: nil keys vanish
  sepal.task()
  eq(marks(task_buf()), 0)
  vim.api.nvim_feedkeys(vim.keycode("<c-c><c-k>"), "tx", false)
  sepal.setup({ task_sharpen = suggest })
end)

test("<c-c><c-s> keeps what you typed while it was writing", function()
  sepal.setup({ task_sharpen = suggest })
  sepal.task()
  local b = task_buf()
  vim.api.nvim_buf_set_lines(b, 0, 1, false, { "Goal: idea" })
  vim.api.nvim_feedkeys(vim.keycode("<c-c><c-s>"), "tx", false)
  vim.api.nvim_buf_set_lines(b, 0, 1, false, { "Goal: idea, edited" })
  local got, notify = {}, vim.notify
  vim.notify = function(msg) got[#got + 1] = msg end
  local ok = vim.wait(5000, function() return #got > 0 end, 10)
  vim.notify = notify
  assert(ok, "the sharpen never finished")
  eq(got, { "the task changed while it was being written, <c-c><c-s> again" })
  eq(vim.api.nvim_buf_get_lines(b, 0, 1, false), { "Goal: idea, edited" })
  vim.api.nvim_feedkeys(vim.keycode("<c-c><c-k>"), "tx", false)
end)

test("<c-c><c-s> with a failing task_sharpen leaves the buffer as it was", function()
  sepal.setup({ task_sharpen = { "sh", "-c", "echo boom >&2; exit 3" } })
  sepal.task()
  local b = task_buf()
  vim.api.nvim_buf_set_lines(b, 0, 1, false, { "Goal: idea" })
  local got = {}
  local notify = vim.notify
  vim.notify = function(msg) got[#got + 1] = msg end
  vim.api.nvim_feedkeys(vim.keycode("<c-c><c-s>"), "tx", false)
  local ok = vim.wait(3000, function() return #got > 0 end, 20)
  vim.notify = notify
  assert(ok, "no error")
  eq(got, { "task_sharpen failed (exit 3)\nboom" })
  eq(vim.api.nvim_buf_get_lines(b, 0, 1, false), { "Goal: idea" })
  vim.api.nvim_feedkeys(vim.keycode("<c-c><c-k>"), "tx", false)
  sepal.config().task_sharpen = nil -- setup({ task_sharpen = nil }) is a no-op: nil keys vanish
end)

test("task <c-c><c-k> discards it", function()
  sepal.task()
  vim.api.nvim_feedkeys(vim.keycode("<c-c><c-k>"), "tx", false)
  eq(task_buf(), nil)
end)

test("fidget's window hides while the panel is open: the panel shows the same", function()
  local got = {}
  package.loaded["fidget.notification"] = { suppress = function(v) got[#got + 1] = v end }
  vim.cmd("Sepal panel")
  vim.cmd("Sepal panel")
  package.loaded["fidget.notification"] = nil
  eq(got, { true, false })
end)

test("fidget's window hides inside the inbox", function()
  local got = {}
  package.loaded["fidget.notification"] = { suppress = function(v) got[#got + 1] = v end }
  vim.cmd("Sepal inbox")
  require("sepal").fidget()
  vim.cmd("enew")
  require("sepal").fidget()
  package.loaded["fidget.notification"] = nil
  eq(got, { true, false })
end)

test("notify: info goes to fidget, warnings to vim.notify", function()
  local got = {}
  package.loaded.fidget = { notify = function(msg, lvl, o) got[#got + 1] = { "fidget", msg, lvl, o.annote } end }
  local notify = vim.notify
  vim.notify = function(msg, lvl, o) got[#got + 1] = { "notify", msg, lvl, o.title } end -- a notifier plugin
  sepal.notify("task sent")
  sepal.notify("the task is empty", vim.log.levels.WARN)
  vim.notify, package.loaded.fidget = notify, nil
  eq(got, { { "fidget", "task sent", vim.log.levels.INFO, "sepal" }, { "notify", "the task is empty", vim.log.levels.WARN, "sepal" } })
end)

test("notify: held while in the agent, shown once you leave it", function()
  local got, notify = {}, vim.notify
  vim.notify = function(msg) got[#got + 1] = msg end -- a notifier plugin
  local back = vim.api.nvim_get_current_buf()
  local b = vim.api.nvim_create_buf(false, true)
  vim.b[b].sepal_agent = true
  vim.api.nvim_set_current_buf(b)
  sepal.notify("one")
  sepal.notify("two", vim.log.levels.WARN)
  eq(got, {})
  vim.api.nvim_set_current_buf(back)
  vim.notify = notify
  vim.api.nvim_buf_delete(b, { force = true })
  eq(got, { "one", "two" })
end)

test("notify: the builtin vim.notify gets a colored echo", function()
  vim.cmd.messages("clear")
  sepal.notify("the agent is the only window", vim.log.levels.WARN)
  eq(vim.trim(vim.fn.execute("messages")), "▲ sepal the agent is the only window")
end)

test("a task shows its keys on top, like the inbox", function()
  local function help() -- the wrapped lines joined back, from the first key (past who works on it)
    local m = vim.api.nvim_buf_get_extmarks(0, -1, 0, 0, { details = true, type = "virt_lines" })[1]
    local text = table.concat(vim.tbl_map(function(l)
      return table.concat(vim.tbl_map(function(c) return c[1] end, l))
    end, vim.tbl_filter(function(l) return l[1][1] ~= "" end, m[4].virt_lines)), "  ")
    return { m[2], text:match("<c%-c>.*"), vim.fn.winsaveview().topfill == #m[4].virt_lines }
  end
  reset() -- no closed draft: its key only shows when there's one
  sepal.task()
  local a = help()
  sepal.config().task_sharpen = suggest
  sepal.task() -- the draft again
  local b = help()
  sepal.config().task_sharpen = nil
  vim.api.nvim_buf_delete(task_buf(), { force = true })
  eq({ a, b }, { { 0, "<c-c><c-c> send  <c-c><c-w> wait  <c-c><c-a> model  <c-c><c-f> file  <c-c><c-p> image  <c-c><c-k> discard", true },
    { 0, "<c-c><c-c> send  <c-c><c-w> wait  <c-c><c-s> sharpen  <c-c><c-a> model  <c-c><c-f> file  <c-c><c-p> image  <c-c><c-k> discard", true } })
end)

test("a draft in a narrow window wraps its keys into lines that fit", function()
  sepal.config().task_sharpen = suggest
  sepal.task()
  local b = task_buf()
  vim.cmd("vsplit")
  vim.api.nvim_win_set_width(0, 40)
  vim.api.nvim_exec_autocmds("WinResized", {})
  local m = vim.api.nvim_buf_get_extmarks(b, -1, 0, 0, { details = true, type = "virt_lines" })[1]
  local lines = vim.tbl_map(function(l)
    return table.concat(vim.tbl_map(function(c) return c[1] end, l))
  end, vim.tbl_filter(function(l) return l[1][1] ~= "" end, m[4].virt_lines))
  local width = math.huge -- the narrowest window's text width, as keys() measures it
  for _, w in ipairs(vim.fn.win_findbuf(b)) do
    width = math.min(width, vim.api.nvim_win_get_width(w) - vim.fn.getwininfo(w)[1].textoff)
  end
  assert(#lines > 1, "the keys did not wrap")
  for _, s in ipairs(lines) do assert(vim.fn.strdisplaywidth(s) <= width, s) end
  local joined = table.concat(lines, "  ")
  for _, k in ipairs({ "<c-c><c-c> send", "<c-c><c-w> wait", "<c-c><c-s> sharpen",
    "<c-c><c-a> model", "<c-c><c-f> file", "<c-c><c-p> image", "<c-c><c-k> discard" }) do
    assert(joined:find(k, 1, true), k .. " was cut off")
  end
  eq(vim.fn.winsaveview().topfill, #m[4].virt_lines)
  vim.api.nvim_buf_delete(b, { force = true })
  vim.cmd("silent! only")
  sepal.config().task_sharpen = nil
end)

test("<c-c><c-a> picks the model a draft runs on, from the list or typed", function()
  clean(); reset()
  sepal.setup({ models = {} })
  sepal.task()
  local function who()
    local m = vim.api.nvim_buf_get_extmarks(task_buf(), -1, 0, 0, { details = true, type = "virt_lines" })[1]
    local l = m[4].virt_lines[1]
    return { l[1][1], l[1][2], l[2][1] }
  end
  local shots = picker_shots({ "1" })
  vim.api.nvim_feedkeys(vim.keycode("<c-c><c-a>"), "tx", false)
  eq(#shots, 1)
  eq(shots[1].lines, { "  1  ✻ sonnet", "", "  d    default  ●", "  o    other…" })
  eq(shots[1].title, "sepal · feat model")
  picker_closed(shots[1])
  eq(who(), { "✻", "SepalClaude", " sonnet" })
  vim.env.SEPAL_EDIT = [[echo x > a.txt]]
  vim.api.nvim_buf_set_lines(task_buf(), 0, -1, false, { "Goal: modelled" })
  notified(function()
    vim.api.nvim_feedkeys(vim.keycode("<c-c><c-c>"), "tx", false)
    idle()
  end)
  assert(acp():find("session/set_config_option sonnet", 1, true), acp())
  eq(newest().agent.model, "sonnet")
  sepal.task()
  shots = picker_shots({ "o" })
  local input = vim.ui.input
  vim.ui.input = function(opts, cb)
    eq(opts.prompt, "model: ")
    cb("haiku")
  end
  vim.api.nvim_feedkeys(vim.keycode("<c-c><c-a>"), "tx", false)
  vim.ui.input = input
  eq(who()[3], " haiku")
  vim.api.nvim_buf_delete(task_buf(), { force = true })
end)

test("<c-c><c-p> pastes the clipboard's image, the agent may read just that", function()
  clean(); reset()
  local bin = vim.fs.joinpath(T, "bin")
  vim.fn.mkdir(bin, "p")
  vim.fn.writefile({ "#!/bin/sh", "printf png" }, vim.fs.joinpath(bin, "wl-paste"))
  vim.fn.setfperm(vim.fs.joinpath(bin, "wl-paste"), "rwxr-xr-x")
  local path, wl = vim.env.PATH, vim.env.WAYLAND_DISPLAY
  vim.env.PATH, vim.env.WAYLAND_DISPLAY = bin .. ":" .. path, "t"
  sepal.task()
  vim.api.nvim_feedkeys(vim.keycode("<c-c><c-p>"), "tx", false)
  vim.env.PATH, vim.env.WAYLAND_DISPLAY = path, wl
  local lines = vim.api.nvim_buf_get_lines(task_buf(), 0, -1, false)
  local img = lines[#lines]:match("^%- @(.*paste%-%d+%.png)$")
  assert(img, lines[#lines])
  eq(vim.fn.readfile(img, "b"), { "png" })
  vim.api.nvim_feedkeys(vim.keycode("<c-c><c-k>"), "tx", false)
  vim.env.SEPAL_ACP_ASK = "read:" .. img
  run({ "Goal: match the mockup", "", "Files:", "- @" .. img, "- @a.txt" })
  eq(vim.trim(read(T .. "/outcomes")), "ok") -- read outside its worktree: allowed, it's listed
  -- a discarded draft's image, over a day old, goes on the next paste; the task's stays until it's dropped
  local old = vim.fs.joinpath(agent.PASTES, "paste-1.png")
  vim.fn.writefile({ "png" }, old)
  vim.uv.fs_utime(old, os.time() - 2 * 86400, os.time() - 2 * 86400)
  vim.uv.fs_utime(img, os.time() - 2 * 86400, os.time() - 2 * 86400)
  agent.sweep_pastes()
  eq({ vim.uv.fs_stat(old) == nil, vim.uv.fs_stat(img) ~= nil }, { true, true })
  agent.drop(newest())
  eq(vim.uv.fs_stat(img), nil)
end)

test("task opens the template above, <c-c><c-f> adds files with fff", function()
  sepal.task()
  local b = task_buf()
  eq(vim.api.nvim_get_current_buf(), b)
  eq(vim.api.nvim_buf_get_lines(b, 0, -1, false), { "Goal: ", "", "Done when: ", "", "Files:" })
  package.loaded.fff = { find_files = function(o) o.on_submit({}, { relative_path = "src/pool.cpp" }) end }
  vim.api.nvim_feedkeys(vim.keycode("<c-c><c-f>"), "tx", false)
  package.loaded.fff.find_files = function(o) o.on_submit({}, { relative_path = "src/pool.h" }) end
  vim.api.nvim_feedkeys(vim.keycode("<c-c><c-f>"), "tx", false)
  package.loaded.fff = nil
  local lines = vim.api.nvim_buf_get_lines(b, 0, -1, false)
  eq(vim.list_slice(lines, #lines - 2), { "Files:", "- @src/pool.cpp", "- @src/pool.h" })
  vim.api.nvim_feedkeys(vim.keycode("<c-c><c-k>"), "tx", false)
end)

test(":SepalConfig edits only the commands, not the rest of AGENTS.md; empty disables both", function()
  put("AGENTS.md", "# Rules\n\n* Test: run `old` from the root\n- Format files: `fmt` only changed files\n")
  put("CLAUDE.md", "- Tests: `fallback`\n- Format files: `other`\n")
  vim.cmd("SepalConfig")
  eq(vim.api.nvim_buf_get_lines(0, 0, -1, false), { "Format: fmt", "Done when: old" })
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "Format: fmt -w", "Done when: test 10% = 10%" })
  vim.cmd.write()
  eq(file("AGENTS.md"), "# Rules\n\n* Test: run `test 10% = 10%` from the root\n- Format files: `fmt -w` only changed files\n")
  eq(sepal.find_check(work), "test 10% = 10%")
  eq(require("sepal.formatters").list(work)[1].cmd, "fmt -w")
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "Format:", "Done when: " })
  vim.cmd("wq")
  eq(sepal.find_check(work), nil)
  eq(require("sepal.formatters").list(work), {})
  vim.cmd("SepalConfig")
  eq(vim.api.nvim_buf_get_lines(0, 0, -1, false), { "Format: off", "Done when: off" })
end)

test(":SepalConfig from a subdirectory suggests the root check and appends only missing fields", function()
  put("Makefile", "test:\n\ttrue\n")
  put("AGENTS.md", "# Commands\r\n- Format files: `fmt`\r\n")
  vim.fn.mkdir(work .. "/sub")
  vim.cmd.lcd("sub")
  vim.cmd("SepalConfig")
  eq(vim.api.nvim_buf_get_lines(0, 0, -1, false), { "Format: fmt", "Done when: make test" })
  local b = vim.api.nvim_get_current_buf()
  vim.cmd("SepalConfig")
  eq(vim.api.nvim_get_current_buf(), b)
  vim.cmd("wq")
  vim.cmd.lcd("..")
  eq(file("AGENTS.md"), "# Commands\r\n- Format files: `fmt`\r\n- Tests: `make test`\r\n")
end)

test(":SepalConfig refuses invalid fields, unsaved edits and a stale file", function()
  put("AGENTS.md", "# Rules\n")
  vim.cmd.edit("AGENTS.md")
  local b = vim.api.nvim_get_current_buf()
  vim.cmd("SepalConfig")
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "Format: fmt", "Done when: `test`" })
  assert(not pcall(vim.cmd.write))
  vim.api.nvim_buf_set_lines(0, 1, 2, false, { "Done when: true" })
  vim.api.nvim_buf_set_lines(b, 0, 1, false, { "unsaved" })
  assert(not pcall(vim.cmd.write))
  eq(file("AGENTS.md"), "# Rules\n")
  eq(vim.api.nvim_buf_get_lines(b, 0, -1, false), { "unsaved" })
  vim.api.nvim_buf_call(b, function() vim.cmd("edit!") end)
  put("AGENTS.md", "newer\n")
  assert(not pcall(vim.cmd.write))
  eq(file("AGENTS.md"), "newer\n")
  eq(vim.bo.modified, true)
end)

test("a new task's Done when: is the project's test command, found and said so; dd sends no check", function()
  put("AGENTS.md", "# x\n\n- Tests: `grep -q one a.txt` from the repo root\n")
  sepal.task()
  local b = task_buf()
  eq(vim.api.nvim_buf_get_lines(b, 2, 3, false), { "Done when: grep -q one a.txt" })
  local hint = vim.api.nvim_buf_get_extmarks(b, vim.api.nvim_create_namespace("sepal.check"), 0, -1, { details = true })[1]
  local text = table.concat(vim.tbl_map(function(c) return c[1] end, hint[4].virt_text))
  eq({ hint[2], text }, { 2, "  ✔ green lands  ✘ red goes back to the agent  · found in AGENTS.md, dd: no check" })
  vim.api.nvim_feedkeys(vim.keycode("<c-c><c-k>"), "tx", false)
  os.remove(vim.fs.joinpath(work, "AGENTS.md"))
  put("Makefile", "all:\n\ttrue\ntest:\n\ttrue\n")
  eq(sepal.find_check(work), nil) -- a Makefile only suggests a check in :SepalConfig
  os.remove(vim.fs.joinpath(work, "Makefile"))
  eq(sepal.find_check(work), nil)
  reset()
  local got = run({ "Goal: no check", "" }) -- the line deleted
  eq(newest().check, nil)
  eq(got[1], "working on it: no check · :Sepal open watches")
  clean()
end)

test("status_counts: running, ready and needs for the repo you're in, nil until the inbox is loaded", function()
  clean(); reset()
  eq(sepal.status_counts(), { running = 0, ready = 0, needs = 0 })
  local loaded = package.loaded["sepal.inbox"]
  package.loaded["sepal.inbox"] = nil
  eq(sepal.status_counts(), nil)
  package.loaded["sepal.inbox"] = loaded
  for _, s in ipairs({ "running", "ready", "needs" }) do inbox.add({ id = "counts-" .. s, root = work, status = s, task = "Goal: " .. s }) end
  inbox.save(work)
  eq(sepal.status_counts(), { running = 1, ready = 1, needs = 1 })
  vim.fn.mkdir(work .. "/sub", "p")
  vim.fn.chdir(work .. "/sub")
  eq(sepal.status_counts(), { running = 1, ready = 1, needs = 1 }, "a subdirectory counts its repo's")
  vim.fn.chdir(work)
  clean()
  eq(sepal.status_counts(), { running = 0, ready = 0, needs = 0 })
end)

test(":Sepal status says the counts, or that there are none", function()
  clean(); reset()
  eq(msgs(notified(function() vim.cmd("Sepal status") end)), { "no sepal tasks here" })
  for _, s in ipairs({ "running", "ready", "needs" }) do inbox.add({ id = "cmd-" .. s, root = work, status = s, task = "Goal: " .. s }) end
  inbox.save(work)
  eq(msgs(notified(function() vim.cmd("Sepal status") end)), { "running 1, ready 1, needs 1" })
  clean()
end)

test("status: what's running, ready and needs you, for the statusline; User SepalChanged only when it moves", function()
  reset()
  clean()
  eq(sepal.status(), "")
  local renders, events = 0, 0
  local panel = require("sepal.panel")
  local prender = panel.render
  panel.render = function(...) renders = renders + 1; return prender(...) end -- draw calls it each render
  local au = vim.api.nvim_create_autocmd("User", { pattern = "SepalChanged", callback = function() events = events + 1 end })
  vim.env.SEPAL_HOLD = "1"
  vim.env.SEPAL_EDIT = [[printf 'one\nTWO\nthree\n' > a.txt]]
  local seen = {}
  notified(function()
    send({ "Goal: count me" }, "<c-c><c-w>")
    assert(vim.wait(5000, function() seen[sepal.status()] = true; return seen["~1"] or seen["✻1"] end, 5), "never ran")
    go(newest())
    vim.wait(5000, function() seen[sepal.status()] = true; return next(agent._t.jobs) == nil end, 5)
    idle()
  end)
  vim.api.nvim_del_autocmd(au)
  panel.render = prender
  eq(seen["~1"] or seen["✻1"], true, vim.inspect(seen)) -- "~" until its model is known, then its logo
  eq(sepal.status(), "●1")
  print(("  measured: %d renders, %d SepalChanged"):format(renders, events))
  assert(events < renders and events <= 4, events .. " events for " .. renders .. " renders")
  newest().status = "needs"
  inbox.changed(newest())
  eq(sepal.status(), "▲1")
  clean()
  eq(sepal.status(), "")
end)

test(":'<,'>Sepal task puts the selected lines in the task and lists the file", function()
  sepal.config().task_sharpen = nil
  vim.cmd.edit("tests/pool.lua")
  vim.bo.filetype = "lua"
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "local a = 1", "local b = a", "-", "return b" })
  key("f")
  vim.cmd("2,3Sepal task")
  local b = task_buf()
  eq(vim.api.nvim_buf_get_lines(b, 0, -1, false), { "Goal: ", "", "Done when: ", "",
    "Selection: tests/pool.lua:2-3", "```lua", "local b = a", "-", "```", "", "Files:", "- @tests/pool.lua" })
end)

test("a selection joins the open draft, its file listed once", function()
  vim.cmd.wincmd("j")
  vim.cmd("4Sepal task")
  local lines = vim.api.nvim_buf_get_lines(task_buf(), 0, -1, false)
  eq(vim.list_slice(lines, 11), { "Selection: tests/pool.lua:4", "```lua", "return b", "```", "", "Files:", "- @tests/pool.lua" })
end, true)

test("code in a selection is sent as it is, even a line that is just -", function()
  reset()
  vim.api.nvim_set_current_win(vim.fn.bufwinid(task_buf()))
  vim.api.nvim_buf_set_lines(task_buf(), 0, 1, false, { "Goal: keep the code" })
  notified(function() vim.api.nvim_feedkeys(vim.keycode("<c-c><c-c>"), "tx", false); idle() end)
  local got = vim.split(prompts(), "\n")
  eq(vim.tbl_contains(got, "-"), true, "the - code line was dropped")
  eq(vim.tbl_contains(got, "- "), false, "the empty bullet was sent")
  vim.cmd("bwipeout! tests/pool.lua")
end, true)

test("<c-c><c-c> sends nothing and says so when the goal or the whole task is empty", function()
  for _, want in ipairs({ "the goal is empty, nothing sent", "the task is empty, nothing sent" }) do
    sepal.task()
    if want:find("goal") then vim.api.nvim_buf_set_lines(task_buf(), 0, -1, false, { "Goal: ", "", "Constraints:", "- small" }) end
    local got = notified(function() vim.api.nvim_feedkeys(vim.keycode("<c-c><c-c>"), "tx", false) end)
    eq(msgs(got), { want })
    assert(task_buf(), "the task buffer was closed")
    vim.api.nvim_buf_delete(task_buf(), { force = true })
  end
  eq(sepal.tidy({ "Goal:", "fix it", "", "Files:" }), { "Goal:", "fix it" }) -- text under a field counts
end)

test("closing the task window drops the draft: :Sepal task starts a new one", function()
  sepal.task()
  vim.api.nvim_buf_set_lines(task_buf(), 0, 1, false, { "Goal: old" })
  vim.cmd.close()
  eq(task_buf(), nil)
  sepal.task()
  eq(vim.api.nvim_buf_get_lines(task_buf(), 0, 1, false), { "Goal: " })
  vim.api.nvim_buf_delete(task_buf(), { force = true })
end)

test("<c-c><c-r> brings back the last draft closed unsent, not a sent or untouched one", function()
  clean(); reset()
  local function restore() vim.api.nvim_feedkeys(vim.keycode("<c-c><c-r>"), "tx", false) end
  sepal.task()
  vim.api.nvim_buf_set_lines(task_buf(), 0, -1, false, { "Goal: a long one", "it took a while" })
  vim.cmd.close()
  sepal.task()
  vim.cmd.close() -- untouched: it doesn't take the old one's place
  sepal.task()
  restore()
  eq(vim.api.nvim_buf_get_lines(task_buf(), 0, -1, false), { "Goal: a long one", "it took a while" })
  vim.api.nvim_feedkeys(vim.keycode("<c-c><c-c>"), "tx", false)
  idle()
  sepal.task()
  eq(msgs(notified(restore)), { "no closed draft to bring back" })
  eq(vim.api.nvim_buf_get_lines(task_buf(), 0, 1, false), { "Goal: " })
  vim.api.nvim_buf_delete(task_buf(), { force = true })
  clean()
end)

test(":Sepal why shows the landed task that wrote a line, past your edits and a commit, not on your lines", function()
  clean(); reset()
  vim.env.SEPAL_EDIT = "printf 'one\\nTWO\\nnew\\nthree\\n' > a.txt"
  run({ "Goal: shout two" })
  local e = newest()
  eq(e.status, "landed")
  sh("git -c user.name=t -c user.email=t@t commit -qam landed")
  vim.cmd("edit! " .. vim.fs.joinpath(work, "a.txt"))
  local src, buf = vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf()
  vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "mine" }) -- unsaved: every line moves down
  local function float() local w = vim.b[buf].lsp_floating_preview; return w and vim.api.nvim_win_is_valid(w) and w or nil end
  local function why(l)
    if float() then vim.api.nvim_win_close(float(), true) end
    vim.api.nvim_win_set_cursor(src, { l, 0 })
    return msgs(notified(function(got)
      vim.cmd("Sepal why")
      assert(vim.wait(3000, function() return got[1] or float() end, 10), "no answer")
    end))
  end
  for _, l in ipairs({ 1, 2, 5 }) do eq(why(l), { "no landed task wrote this line" }, "line " .. l) end
  for _, l in ipairs({ 3, 4 }) do
    eq(why(l), {}, "line " .. l)
    local shown = table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(float()), 0, -1, false), "\n")
    assert(shown:find("Goal: shout two", 1, true) and shown:find(e.assumptions[1], 1, true), shown)
  end
  vim.cmd("Sepal why") -- again: into the float, whose <CR> is the task's diff
  assert(vim.wait(3000, function() return vim.api.nvim_get_current_win() == float() end, 10), "not in the float")
  vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)
  eq({ float(), vim.b.sepal_path }, { nil, "a.txt" })
  vim.cmd.tabclose()
  vim.cmd("bwipe! " .. buf)
  sh("git reset -q --hard HEAD^")
  clean()
end)

test("why: a line's origin across added, changed and deleted lines", function()
  local origin = require("sepal.why")._origin
  local function all(old, new, n) return vim.tbl_map(function(l) return origin(old, new, l) or 0 end, vim.fn.range(1, n)) end
  eq(all("a\nb\nc\nd\n", "b\nc\nd\n", 3), { 2, 3, 4 }) -- the first line deleted
  eq(all("a\nb\nc\nd\n", "a\nd\ne\n", 3), { 1, 4, 0 })
  eq(all("a\nb\nc\n", "x\na\nB\nB2\nc\n", 5), { 0, 1, 0, 0, 3 })
  eq(all("", "a\nb\n", 2), { 0, 0 })
end)

test("colors: sakura pinks or your theme's links, the highlights option over both; icons", function()
  local function hl(n) return vim.api.nvim_get_hl(0, { name = n }) end
  vim.o.background = "dark"
  eq(hl("SepalTitle").fg, 0xffb6c1)
  eq({ hl("SepalOk").fg, hl("SepalError").fg }, { 0x7ed491, 0xf2777a }) -- states: green and red, whatever the theme
  vim.o.background = "light"
  eq(hl("SepalTitle").fg, 0xc2185b)
  eq({ hl("SepalOk").fg, hl("SepalReady").fg }, { 0x1e8e3e, 0x1565c0 }) -- ready is blue: not landed yet
  sepal.setup({ sakura = false, highlights = { SepalDim = { fg = "#123456" } }, icons = { running = "~" } })
  eq(hl("SepalTitle").link, "Title")
  eq({ hl("SepalOk").fg, hl("SepalWarn").fg }, { 0x1e8e3e, 0xb26a00 })
  eq(hl("SepalDim").fg, 0x123456)
  eq({ sepal.icon("running", "⋯"), sepal.icon("landed", "✔") }, { "~", "✔" })
  vim.api.nvim_set_hl(0, "SepalTitle", { fg = "#abcdef" }) -- as a colorscheme would
  vim.api.nvim_exec_autocmds("ColorScheme", {})
  sepal.setup({ sakura = false }) -- a setup() after the colorscheme doesn't undo it
  vim.o.background = "light"
  eq(hl("SepalTitle").fg, 0xabcdef)
  vim.o.background = "dark"
  sepal.setup({ sakura = true, highlights = {}, icons = {} })
  eq(sepal.icon("landed", "✔"), "✔")
end)

test("c continues a task nvim quit on: what its worktree had is kept, the agent resumes its chat", function()
  clean(); reset()
  run({ "Goal: quit on" }, "<c-c><c-w>")
  local e = newest()
  -- as after a quit mid-run: interrupted, its worktree left with the agent's half-done work in it
  e.status = "interrupted"
  local wt = vim.fs.joinpath(T, "state", inbox.key(work), e.id)
  sh(("git worktree add -q --detach %q %s && printf 'half\\n' > %q/c.txt"):format(wt, e.base, wt))
  reset()
  local got = msgs(notified(function() agent.resume(e); idle() end))
  assert(acp():find("session/load", 1, true), acp())
  assert(vim.startswith(prompts(), "You were interrupted."), prompts())
  eq(e.status, "ready")
  eq(vim.tbl_contains(e.stat.list, "c.txt +1 −0"), true, vim.inspect(e.stat.list))
  eq(got[#got]:match("^● ready"), "● ready")
  eq(msgs(notified(function() agent.resume(e) end)), { "it wasn't cut short: r replies to it" })
end)

-- a task whose check sleeps: it passes only with prepare's file there, and logs the commit it ran on
local function slow_check(fixed)
  vim.env.SEPAL_EDIT = [[printf 'new\n' > c.txt]]
  sepal.config().prepare = "touch made"
  local chk = [[release="$SEPAL_T/go-${PWD##*/}"; while [ ! -f "$release" ]; do sleep 0.01; done; rm "$release"; test -f made && git rev-parse HEAD > "$SEPAL_T/head"]] .. (fixed and " && test -f fixed" or "")
  notified(function() send({ "Goal: slow check", "", "Done when: " .. chk }, "<c-c><c-w>") end)
  local e = newest()
  assert(vim.wait(5000, function() return e.status == "checking" end, 10), "never checked")
  return e
end
local function checked_again(e)
  reset()
  os.remove(T .. "/head")
  notified(function() agent.resume(e); go(e); idle() end)
  sepal.config().prepare = nil
  eq(read(T .. "/prompts"), nil, "the agent was launched again")
  eq({ e.status, vim.trim(read(T .. "/head") or "") }, { "ready", e.result })
end

test("c on a task nvim quit on while sepal checked it: the check runs again, not the agent", function()
  clean(); reset()
  local old = slow_check()
  inbox._t.reset() -- as if nvim quit now: read back what's on disk
  local e = newest()
  eq({ e.status, e.in_check }, { "interrupted", true })
  agent.stop(old); idle() -- the old run's check, gone with the quit
  checked_again(e)
end)

test("c on a task x stopped while sepal checked it: the check runs again; x in that check still stops", function()
  clean(); reset()
  local e = slow_check()
  notified(function() agent.stop(e); idle() end)
  eq({ e.status, e.in_check }, { "stopped", true })
  reset()
  sepal.config().prepare = "touch made"
  notified(function()
    agent.resume(e)
    assert(vim.wait(5000, function() return e.status == "checking" end, 10), "never checked again")
    agent.stop(e); idle()
  end)
  eq({ e.status, agent._t.jobs[e.id] }, { "stopped", nil })
  checked_again(e)
end)

test("only a cut in sepal's check counts as one: a retry's agent doesn't, a retry's check does", function()
  clean(); reset()
  local e = slow_check(true) -- fails until the retry's agent makes `fixed`
  vim.env.SEPAL_FIX, vim.env.SEPAL_HOLD = "touch fixed", "1"
  local function saved() -- what a quit now would read back
    local f = assert(io.open(vim.fs.joinpath(T, "state", inbox.key(work) .. ".json")))
    local l = vim.json.decode(f:read("a"), { luanil = { object = true } })
    f:close()
    local x = vim.iter(l):find(function(x) return x.id == e.id end)
    return { x.status, x.in_check }
  end
  eq(saved(), { "checking", true })
  go(e) -- the first check fails: no `fixed` yet
  assert(vim.wait(5000, function() return e.attempts == 1 and e.status == "running" end, 10), "never retried")
  eq(saved(), { "running", nil }) -- c relaunches its agent
  assert(vim.wait(5000, function() return e.activity ~= nil end, 5), "the retry's agent never started")
  go(e) -- it finishes; its check runs
  assert(vim.wait(5000, function() return e.status == "checking" end, 10), "the retry never checked")
  eq(saved(), { "checking", true })
  notified(function() vim.cmd("Sepal stop"); idle() end)
  sepal.config().prepare = nil
end)

test("c preserves unfinished work from a legacy storage directory", function()
  clean(); reset()
  run({ "Goal: legacy worktree" }, "<c-c><c-w>")
  local e = newest()
  e.status = "interrupted"
  local wt = vim.fs.joinpath(T, "state", (work:gsub("[^%w]", "-")), e.id)
  assert(sh(("git worktree add -q --detach %q %s && printf 'half\\n' > %q/c.txt"):format(wt, e.base, wt)).code == 0)
  reset()
  notified(function() agent.resume(e); idle() end)
  eq(e.status, "ready")
  assert(vim.tbl_contains(e.stat.list, "c.txt +1 −0"), "legacy unfinished work was lost")
  eq(vim.uv.fs_stat(wt), nil)
end)

test("c starts over a task that never got its agent going; x keeps what the agent did", function()
  clean(); reset()
  vim.env.SEPAL_FAIL = "start"
  run({ "Goal: never went" })
  local e = newest()
  eq({ e.status, e.session }, { "error", nil })
  reset()
  vim.env.SEPAL_HOLD = "1"
  notified(function()
    agent.resume(e)
    assert(vim.wait(2000, function() return e.activity ~= nil end, 20), "the agent never started")
    vim.fn.writefile({ "so far" }, vim.fs.joinpath(T, "state", inbox.key(work), e.id, "d.txt")) -- in its worktree, mid-turn
    agent.stop(e)
    idle()
  end)
  assert(not acp():find("session/load", 1, true), acp())
  assert(vim.startswith(prompts(), "Goal: never went\n"), prompts())
  assert(prompts():find("How to work on this", 1, true), prompts()) -- a new chat: the rules in full
  eq({ e.status, e.stat and e.stat.list }, { "stopped", { "d.txt +1 −0" } })
end)

test(":Sepal task g: a guide runs read-only in a throwaway worktree and answers with a guide, no check", function()
  clean(); reset()
  key("g")
  sepal.pick()
  local b = task_buf()
  eq(vim.b[b].sepal_kind, "guide")
  vim.api.nvim_buf_set_lines(b, 0, -1, false, { "add a new task kind" })
  vim.api.nvim_feedkeys(vim.keycode("<c-c><c-c>"), "tx", false)
  idle()
  local e = newest()
  eq({ e.kind, e.status, e.check }, { "guide", "answered", nil })
  local cwd = vim.trim(read(T .. "/cwd"))
  assert(cwd ~= work and vim.startswith(cwd, vim.fs.joinpath(T, "state")) and not vim.uv.fs_stat(cwd), cwd)
  assert(prompts():find("an implementation guide, not an", 1, true), prompts())
  require("sepal.agent").open(e)
  local gchat = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
  assert(gchat:find("› add a new task kind", 1, true) and not gchat:find("● Edit a.txt", 1, true) and gchat:find("Did it.", 1, true), gchat)
  sepal.close()
end)

test(":Sepal task picks the kind: b asks a btw read-only, with its model; f implements", function()
  clean(); reset()
  sepal.setup({ max_running = 1 })
  vim.env.SEPAL_HOLD = "1" -- keep both agents pending until each is released
  send({ "Goal: hogs the slot" }) -- a btw doesn't wait for it
  local hog = newest()
  local got = msgs(notified(function()
    key("b")
    sepal.pick()
    local b = task_buf()
    eq(vim.b[b].sepal_kind, "btw")
    vim.api.nvim_buf_set_lines(b, 0, -1, false, { "how does landing work?" })
    vim.api.nvim_feedkeys(vim.keycode("<c-c><c-c>"), "tx", false)
    local btw = newest()
    assert(vim.wait(5000, function() return hog.activity and btw.activity end, 5), "both agents did not start")
    go(btw)
    assert(vim.wait(5000, function() return btw.status == "answered" end, 5), "the btw did not answer")
    eq(hog.status, "running", "the btw release also released the feat")
    go(hog)
    idle()
  end))
  local e = newest()
  eq({ e.kind, e.status, e.answer, e.check }, { "btw", "answered", "Did it.\n\nAssumptions:\n- kept the old API\n- no new deps", nil })
  eq(got[1], "asking: how does landing work? · :Sepal open watches")
  require("sepal.agent").open(e)
  local bchat = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
  assert(bchat:find("› how does landing work?", 1, true) and not bchat:find("● Edit a.txt", 1, true) and bchat:find("Did it.", 1, true), bchat)
  sepal.close()
  require("sepal.chat").forget(e.id) -- after restart: its chat is its question and its answer
  require("sepal.agent").open(e)
  bchat = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
  assert(bchat:find("› how does landing work?", 1, true) and bchat:find("Did it.", 1, true), bchat)
  sepal.close()
  assert(vim.tbl_contains(got, "● how does landing work?: Did it. · <CR> in :Sepal inbox reads it"), vim.inspect(got))
  assert(acp():find("session/set_config_option sonnet", 1, true), acp())
  eq(file("a.txt"), "one\ntwo\nthree\n")
  sepal.setup({ max_running = 2 })
  assert(prompts():find("not a change", 1, true), prompts())
  require("sepal.review").show(e)
  eq({ vim.bo.filetype, vim.api.nvim_buf_get_lines(0, 0, 1, false)[1], vim.wo.wrap }, { "markdown", "Did it.", true })
  vim.cmd("tabclose")
  -- yyp + :w: the answer becomes the context of an implement draft; copying a task too opens its
  -- draft once that one is discarded
  vim.cmd("Sepal inbox")
  local ib = vim.api.nvim_get_current_buf()
  local function copy(id)
    for r = 1, vim.api.nvim_buf_line_count(ib) do
      vim.api.nvim_win_set_cursor(0, { r, 0 })
      if (inbox.current() or {}).id == id then break end
    end
    eq(inbox.current().id, id)
    vim.cmd("normal yyp")
  end
  copy(e.id)
  copy(hog.id)
  eq(msgs(notified(function() vim.cmd("write") end))[1], "2 copies: each opens its draft once the one before is sent or discarded")
  assert(vim.wait(1000, function() return task_buf() ~= nil end, 10), "no draft opened")
  local d = task_buf()
  eq(vim.b[d].sepal_kind, "implement")
  local l = vim.api.nvim_buf_get_lines(d, 0, -1, false)
  eq({ l[1], l[5], l[6], l[8], l[9], l[#l] }, { "Goal: ", "Asked:", "how does landing work?", "Answer:", "Did it.", "Files:" })
  picker_shots({ "1" })
  vim.api.nvim_feedkeys(vim.keycode("<c-c><c-a>"), "tx", false)
  local wm = vim.api.nvim_buf_get_extmarks(d, -1, 0, 0, { details = true, type = "virt_lines" })[1]
  eq(wm[4].virt_lines[1][2][1], " sonnet")
  vim.api.nvim_buf_delete(d, { force = true })
  assert(vim.wait(1000, function() return task_buf() ~= nil end, 10), "the second copy's draft never opened")
  eq(vim.api.nvim_buf_get_lines(task_buf(), 0, -1, false), { "Goal: hogs the slot" })
  vim.api.nvim_buf_delete(task_buf(), { force = true })
  clean(); reset()
  sepal.setup({ models = { implement = "opus" } })
  eq(sepal.config().models.btw, "sonnet") -- setting one keeps the other's default
  vim.env.SEPAL_EDIT = [[echo x > a.txt]]
  notified(function()
    key("f")
    sepal.pick()
    vim.api.nvim_buf_set_lines(task_buf(), 0, -1, false, { "Goal: implemented" })
    vim.api.nvim_feedkeys(vim.keycode("<c-c><c-c>"), "tx", false)
    idle()
  end)
  eq(newest().status, "landed")
  eq(acp(), "initialize\nsession/new\nsession/set_config_option opus\nsession/prompt\n")
  sepal.setup({ models = {} })
  notified(function() key("x"); sepal.pick() end) -- any other key: no draft
  eq(task_buf(), nil)
end)

test("a plan is read from the end of an orchestrate's reply: each task, its model, its text", function()
  local plan = agent.plan(table.concat({ "Let me plan.", "", "**Plan:**", "1. [opus] **Shout two**", "   Goal: upper case line two",
    "   Done when: `grep -q TWO a.txt`", "", "   Files:", "   - @a.txt", "2. [default] add b", "- [ Haiku ] docs", "   After: 1, 5", "   Constraints:",
    "   - short", "", "Assumptions:", "- none really" }, "\n"))
  eq(plan, {
    { title = "Shout two", model = "opus", task = "Goal: upper case line two\nDone when: grep -q TWO a.txt\n\nFiles:\n- @a.txt" },
    { title = "add b", task = "Goal: add b" },
    { title = "docs", model = "Haiku", task = "Goal: docs\nConstraints:\n- short", after = { 1 } },
  })
  eq(agent.plan("no plan here"), {})
  eq(agent.plan_summary(plan), "3 tasks: 1 opus, 1 default, 1 Haiku")
  local e = { check = "make test", plan = plan }
  eq(agent.subtask(e, 1), plan[1].task .. "\n\nPart of a plan, task 1 of 3 (the others run in parallel: do only this one):"
    .. "\n1. Shout two\n2. add b\n3. docs")
  eq(vim.split(agent.subtask(e, 2), "\n")[3], "Done when: make test") -- the orchestrate's check when it has none
  -- the request as the overall goal, without its Done when and Files
  e.task = "Goal: shout\nDone when: make all\nFiles:\n- @a.txt\n- @b.txt\nConstraints:\n- short"
  local s = agent.subtask(e, 3)
  assert(vim.endswith(s, "\n3. docs\n\nThe overall goal, only as context (do only your part):\nGoal: shout\nConstraints:\n- short"), s)
end)

test("the orchestrate demo's self-check passes (tests/demo.lua, when it is there)", function()
  local root = vim.opt.rtp:get()[1] -- the repo root; cwd is a temp dir by now
  local demo = vim.fs.joinpath(root, "tests/demo.lua")
  if not vim.uv.fs_stat(demo) then
    print("skip: tests/demo.lua not found")
    return
  end
  local r = vim.system({ vim.v.progpath, "--headless", "-u", demo }, { cwd = root, env = { SEPAL_DEMO_CHECK = "1" }, text = true }):wait(60000)
  assert(r.code == 0, ("demo self-check exited %d\nstdout:\n%s\nstderr:\n%s"):format(r.code, r.stdout or "", r.stderr or ""))
end)

test("s (swarm) orchestrates: the agent plans the tasks and their models; edit them in the inbox, s starts each with its model", function()
  clean(); reset()
  local cmd = sepal.config().cmd
  sepal.config().agents = { { cmd = cmd, name = "claude" }, { cmd = cmd, model = "opus", name = "lead" },
    { cmd = cmd, model = "sonnet", name = "review" }, { cmd = cmd, model = "haiku" } }
  local reply = vim.fs.joinpath(T, "plan.txt")
  put(reply, table.concat({ "Two parts.", "", "Plan:", "1. [opus] Shout two", "   Goal: upper case line two", "   Done when: `test -n ok`",
    "   Files:", "   - @a.txt", "2. [haiku] Add b", "   Goal: add b.txt", "", "Assumptions:", "- two tasks are enough" }, "\n"))
  vim.env.SEPAL_REPLY = reply
  local got = msgs(notified(function()
    key("s", "1")
    sepal.pick()
    eq(vim.b[task_buf()].sepal_kind, "orchestrate")
    vim.api.nvim_buf_set_lines(task_buf(), 0, -1, false, { "Goal: shout and add", "", "Done when: true" })
    vim.api.nvim_feedkeys(vim.keycode("<c-c><c-c>"), "tx", false)
    idle()
  end))
  local e = newest()
  eq(got, { "planning: shout and add · its tasks wait in :Sepal inbox, s starts them",
    "◇ plan ready: shout and add · 2 tasks: 1 opus, 1 haiku · s in :Sepal inbox makes the tasks, m sets a model" })
  eq({ e.kind, e.status, e.check, e.assumptions }, { "orchestrate", "planned", "true", { "two tasks are enough" } })
  eq(vim.tbl_map(function(p) return { p.title, p.model } end, e.plan), { { "Shout two", "opus" }, { "Add b", "haiku" } })
  assert(vim.trim(read(T .. "/cwd")) ~= work) -- read-only, in a throwaway worktree
  assert(prompts():find("only from these: opus, sonnet, haiku (or default", 1, true), prompts())
  eq(sepal.status(), "●1") -- waits for you, like a task ready to land
  vim.cmd("Sepal panel")
  local pl = vim.api.nvim_buf_get_lines(vim.fn.bufnr("sepal://panel"), 0, -1, false)
  assert(vim.tbl_contains(pl, "   1. [opus] Shout two") and vim.tbl_contains(pl, "   2. [haiku] Add b"), vim.inspect(pl))
  vim.cmd("Sepal panel")
  -- the inbox: the plan unfolded under it; the [model] edited in place and :w, or m
  vim.cmd("Sepal inbox")
  local b = vim.api.nvim_get_current_buf()
  local lines = vim.api.nvim_buf_get_lines(b, 0, -1, false)
  assert(lines[3]:match("^◇ shout and add%s+planned%s+now"), lines[3])
  eq(vim.list_slice(lines, 4, 5), { "    1. [opus] Shout two", "    2. [haiku] Add b" })
  eq(vim.fn.foldclosed(3), -1)
  vim.api.nvim_buf_set_lines(b, 4, 5, false, { "    2. [sonnet] Add b" })
  vim.cmd("write")
  eq(e.plan[2].model, "sonnet")
  eq(vim.api.nvim_buf_get_lines(b, 4, 5, false), { "    2. [sonnet] Add b" })
  vim.api.nvim_win_set_cursor(0, { 4, 0 })
  local shots = picker_shots({ "q" })
  vim.cmd("normal m")
  eq(#shots, 1)
  eq(shots[1].lines, { "  2  ✻ lead     opus  ●", "  3  ✻ review   sonnet", "  4  ✻ nvim     haiku", "", "  d    default", "  o    other…" })
  eq({ shots[1].title, shots[1].config.relative }, { "sepal · task 1 model", "" })
  eq(shots[1].wrap, false)
  eq(vim.tbl_contains(marked_texts(shots[1], 0, "SepalAccent"), "2"), true)
  eq(vim.tbl_contains(marked_texts(shots[1], 0, "SepalDim"), "opus"), true)
  eq(#marked_texts(shots[1], 3), 0) -- the separator has no highlights
  picker_closed(shots[1])
  eq({ vim.api.nvim_get_current_buf(), e.plan[1].model }, { b, "opus" }) -- cancelled
  picker_shots({ "d" })
  vim.cmd("normal m")
  eq(vim.api.nvim_get_current_buf(), b)
  eq(e.plan[1].model, nil)
  eq(vim.api.nvim_buf_get_lines(b, 3, 4, false), { "    1. [default] Shout two" })
  shots = picker_shots({ "q" })
  vim.cmd("normal m")
  eq(shots[1].lines[1], "  2  ✻ lead     opus")
  eq(shots[1].lines[5], "  d    default  ●")
  picker_closed(shots[1])
  -- s: one task per item, each with its model, one snapshot of your work tree for all of them
  reset()
  vim.env.SEPAL_EDIT = [[echo x > "$(basename "$PWD").txt"]]
  got = msgs(notified(function()
    vim.api.nvim_win_set_cursor(0, { 3, 0 })
    vim.cmd("normal s")
    idle()
  end))
  vim.cmd("close")
  eq(got[1], "swarm: shout and add · 2 tasks: 1 default, 1 sonnet started")
  eq({ e.status, #e.swarm }, { "swarmed", 2 })
  local l = inbox.list(work)
  eq(vim.tbl_map(function(x) return { x.title, x.status, x.check } end, vim.list_slice(l, 1, 2)),
    { { "upper case line two", "landed", "test -n ok" }, { "add b.txt", "landed", "true" } })
  eq(l[1].base0, l[2].base0) -- one snapshot (base moves on when a task lands)
  eq({ select(2, acp():gsub("session/set_config_option sonnet", "")), select(2, acp():gsub("session/set_config_option", "")) }, { 1, 1 })
  assert(prompts():find("Part of a plan, task 2 of 2", 1, true), prompts())
  eq(msgs(notified(function() agent.swarm(e) end)), { "already swarmed: its tasks are in the inbox" })
  -- v: the planner verifies its tasks, read-only, on the verify model m picked; the plan stays swarmed
  e.verify_model = "haiku"
  reset()
  got = msgs(notified(function() agent.verify(e); idle() end))
  eq({ e.status, e.verifying }, { "swarmed", nil })
  assert(got[1]:match("^✔ verified: shout and add: Did it%."), got[1])
  eq(acp(), "initialize\nsession/load\nsession/set_config_option haiku\nsession/prompt\n") -- in the planner's chat
  local pr = prompts()
  assert(pr:find("1. Shout two · landed · `test -n ok` passes", 1, true) and pr:find("   Changes: git diff " .. l[1].base0 .. " " .. l[1].result, 1, true), pr)
  -- each change is in the prompt already
  for i = 1, 2 do assert(pr:find("$ git diff " .. l[i].base0 .. " " .. l[i].result .. "\ndiff --git ", 1, true), pr) end
  assert(e.verdict:find("Did it.", 1, true), e.verdict)
  -- v on a landed task: a btw on the model picked reviews its diff in a chat of its own; it stays landed
  reset()
  local t, pick = l[1], sepal.pick_model
  sepal.pick_model = function(_, _, set) set("opus") end
  got = msgs(notified(function() agent.verify(t); idle() end))
  sepal.pick_model = pick
  local v = inbox.list(work)[1]
  eq({ t.status, t.verify_model, v.kind, v.title, v.status }, { "landed", "opus", "btw", "verify upper case line two", "answered" })
  assert(acp():find("session/set_config_option opus", 1, true), acp())
  assert(prompts():find("git diff " .. t.base0 .. " " .. t.result, 1, true), prompts())
  assert(prompts():find("$ git diff " .. t.base0 .. " " .. t.result .. "\ndiff --git ", 1, true), prompts())
  eq(msgs(notified(function() agent.verify({ id = "x", status = "failed" }) end)), { "only a swarmed plan or a ready or landed task verifies" })
  sepal.clean()
  eq(#inbox.list(work), 0) -- a swarmed orchestrate is over
  sepal.config().agents = nil
  clean()
end)

test("a 1-task swarm starts by itself: it lands like it was sent", function()
  clean(); reset()
  local cmd = sepal.config().cmd
  sepal.config().agents = { { cmd = cmd, name = "claude" }, { cmd = cmd, model = "sonnet" } }
  local reply = vim.fs.joinpath(T, "one-plan.txt")
  put(reply, "One part.\n\nPlan:\n1. [sonnet] Add b\n   Goal: add b.txt")
  local function send_one(send_key)
    reset()
    vim.env.SEPAL_REPLY = reply
    vim.env.SEPAL_EDIT = [[echo hi > b.txt]] -- the planner's is a throwaway worktree
    return msgs(notified(function()
      key("s", "1")
      sepal.pick()
      eq(vim.b[task_buf()].sepal_kind, "orchestrate")
      vim.api.nvim_buf_set_lines(task_buf(), 0, -1, false, { "Goal: add b", "", "Done when: true" })
      vim.api.nvim_feedkeys(vim.keycode(send_key), "tx", false)
      idle()
    end))
  end
  local function swarm_entry()
    for _, x in ipairs(inbox.list(work)) do if x.kind == "orchestrate" then return x end end
  end

  local got = send_one("<c-c><c-c>")
  local all = table.concat(got, "\n")
  assert(all:find("planning: add b", 1, true), all)
  assert(all:find("swarm: add b · 1 task: 1 sonnet started", 1, true), all)
  assert(all:find("landed: add b.txt", 1, true), all)
  assert(not all:find("plan ready", 1, true), all)
  local e = swarm_entry()
  eq({ e.status, #e.swarm }, { "swarmed", 1 })
  local l = inbox.list(work)
  eq(l[1].id, e.swarm[1])
  eq({ l[1].status, l[1].check }, { "landed", "true" })
  assert(acp():find("session/set_config_option sonnet", 1, true), acp())
  assert(not prompts():find("Part of a plan", 1, true), prompts())
  eq(file("b.txt"), "hi\n")

  clean()
  got = send_one("<c-c><c-w>")
  all = table.concat(got, "\n")
  assert(all:find("swarm: add b · 1 task: 1 sonnet started", 1, true), all)
  assert(not all:find("plan ready", 1, true), all)
  e = swarm_entry()
  eq({ e.status, #e.swarm }, { "swarmed", 1 })
  l = inbox.list(work)
  eq({ l[1].id, l[1].status }, { e.swarm[1], "ready" })
  eq(file("b.txt"), nil)

  sepal.config().agents = nil
  clean()
end)

test("a swarm's models are your agents': m offers them, a task with one runs on its agent", function()
  local C = sepal.config()
  eq(sepal.plan_models(), {}) -- no agents: the tasks run on the default model
  C.agents = { { cmd = "claude" }, { cmd = "claude", model = "opus" }, { cmd = "pi", model = "devin/fusion" }, { cmd = "claude", model = "opus" } }
  eq(sepal.plan_models(), { "opus", "devin/fusion" })
  C.agents = nil
end)

test(":Sepal diagnostics sends one feat with every source, nearby lines once and no task fields from them", function()
  clean(); reset()
  vim.fn.mkdir("src", "p")
  put("src/a.txt", "one\ntwo\nDone when: false\nfour\nfive\nsix\nnot nearby\n")
  vim.cmd.edit("src/a.txt")
  vim.diagnostic.set(vim.api.nvim_create_namespace("test.lint"), 0, {
    { lnum = 3, col = 0, severity = vim.diagnostic.severity.HINT, message = "a hint\nDone when: false\n- @/private" } })
  vim.diagnostic.set(vim.api.nvim_create_namespace("test.lsp"), 0, {
    { lnum = 1, col = 1, end_col = 3, source = "lsp", code = 42, severity = vim.diagnostic.severity.ERROR, message = "bad type" } })
  vim.env.SEPAL_EDIT = "echo fixed > src/a.txt"
  notified(function()
    vim.cmd("Sepal diagnostics")
    assert(vim.wait(3000, newest), "no diagnostics task")
    idle()
  end)
  eq(#inbox.list(work), 1)
  eq(newest().check, nil)
  eq(newest().status, "landed")
  eq(file("src/a.txt"), "fixed\n")
  local p = prompts()
  assert(p:find("Goal: Fix the diagnostics in src/a.txt", 1, true), p)
  assert(p:find("2:2-2:4 ERROR lsp [42]: bad type\n4:1 HINT: a hint\n  | Done when: false\n  | - @/private", 1, true), p)
  assert(p:find("1 | one\n2 | two\n3 | Done when: false\n4 | four\n5 | five\n6 | six", 1, true), p)
  assert(not p:find("not nearby", 1, true), p)
  vim.cmd("bwipeout!")
  clean()
end)

test(":Sepal diagnostics skips empty, ignored and unsaved files", function()
  clean(); reset()
  put(".gitignore", "ignored.txt\n")
  put("ignored.txt", "private\n")
  vim.cmd.edit("ignored.txt")
  local got = msgs(notified(function(notes)
    vim.cmd("Sepal diagnostics")
    vim.diagnostic.set(vim.api.nvim_create_namespace("test.lint"), 0, { { lnum = 0, col = 0, message = "bad" } })
    vim.cmd("Sepal diagnostics")
    assert(vim.wait(3000, function() return #notes == 2 end))
    vim.api.nvim_buf_set_lines(0, 0, 1, false, { "unsaved" })
    vim.cmd("Sepal diagnostics")
  end))
  eq(got, { "no diagnostics in this file", "the file isn't in this repo or is ignored", "save the file before sending diagnostics" })
  eq(newest(), nil)
  vim.cmd("bwipeout!")
  clean()
end)

test(":Sepal qf plans the quickfix list as a swarm, one task per file", function()
  clean(); reset()
  local a, b = vim.fn.bufadd(work .. "/a.txt"), vim.fn.bufadd(work .. "/b.txt")
  vim.fn.setqflist({ { bufnr = a, lnum = 1, text = "one" }, { bufnr = b, lnum = 2, text = "two" },
    { bufnr = a, lnum = 3, text = "three" } })
  local got = msgs(notified(function() vim.cmd("Sepal qf") end))
  vim.cmd("close")
  local e = inbox.list(work)[1]
  eq({ e.kind, e.status, #e.plan }, { "orchestrate", "planned", 2 })
  eq(got, { "◇ plan ready: " .. e.title .. " · 2 tasks: 2 default · s in :Sepal inbox makes the tasks, m sets a model" })
  eq(e.plan[1], { title = "fix a.txt: 2 items", task = "Goal: fix these in a.txt\n1: one\n3: three\nFiles:\n- @a.txt" })
  eq(e.plan[2].task, "Goal: fix these in b.txt\n2: two\nFiles:\n- @b.txt")
  notified(function() agent.swarm(e); idle() end)
  eq(#e.swarm, 2)
  clean()
  vim.fn.setqflist({}, "r")
  got = msgs(notified(function() vim.cmd("Sepal qf") end))
  eq(got, { "the quickfix list is empty" })
  eq(#inbox.list(work), 0)
end)

test("m on a queued task sets the model it starts on", function()
  clean(); reset()
  local slots = sepal.config().max_running
  sepal.setup({ max_running = 1 })
  vim.env.SEPAL_HOLD = "1"
  send({ "Goal: first" })
  local first = newest()
  assert(vim.wait(4000, function() return newest().activity ~= nil end, 10), "the first task never started")
  vim.env.SEPAL_HOLD = nil -- only the first one holds; it was already started
  send({ "Goal: queued" })
  vim.cmd("Sepal inbox")
  local row
  for r = 1, vim.api.nvim_buf_line_count(0) do
    vim.api.nvim_win_set_cursor(0, { r, 0 })
    if (inbox.current() or {}).title == "queued" then row = r break end
  end
  assert(row, "the queued task is not in the inbox")
  local q = inbox.current()
  picker_shots({ "1" })
  local got = msgs(notified(function() vim.cmd("normal m") end))
  assert(vim.tbl_contains(got, "queued: sonnet · it starts on it"), vim.inspect(got))
  eq(q.agent.model, "sonnet")
  vim.cmd("close")
  go(first)
  idle()
  eq(select(2, acp():gsub("session/set_config_option sonnet", "")), 1)
  sepal.setup({ max_running = slots })
end)

test("m picking an agent's model adopts that agent; another cmd drops the session", function()
  clean(); reset()
  local C = sepal.config()
  local claude, pi = "claude-agent-acp", "pi-acp"
  C.agents = { { cmd = { claude } }, { cmd = { pi }, model = "devin/fusion" } }
  local function add(id, session, a)
    local x = { id = id, root = work, title = id, task = "", status = "landed", time = os.time(), session = session, agent = a }
    inbox.add(x)
    return x
  end
  local e1 = add("adoptm", "s1", { cmd = { claude }, model = "opus" })
  local e2 = add("keepm", "s2", { cmd = { pi } })
  vim.cmd("Sepal inbox")
  local function on(id)
    for r = 1, vim.api.nvim_buf_line_count(0) do
      vim.api.nvim_win_set_cursor(0, { r, 0 })
      if (inbox.current() or {}).id == id then return true end
    end
  end
  assert(on("adoptm"), "adoptm not in the inbox")
  picker_shots({ "2" })
  vim.cmd("normal m")
  eq(e1.agent, { cmd = { pi }, model = "devin/fusion" }) -- claude -> pi: adopted whole
  eq(e1.session, nil) -- pi can't resume claude's chat
  assert(on("keepm"), "keepm not in the inbox")
  picker_shots({ "2" })
  vim.cmd("normal m")
  eq(e2.agent, { cmd = { pi }, model = "devin/fusion" })
  eq(e2.session, "s2") -- pi -> pi: the chat survives
  vim.cmd("close")
  inbox.remove(e1); inbox.remove(e2)
  C.agents = nil
end)

test("m: an agent with key = o moves other… to / and o picks that agent", function()
  clean(); reset()
  sepal.setup({ models = {}, agents = { { cmd = "claude", model = "opus", name = "lead", key = "o" } } })
  sepal.task()
  local shots = picker_shots({ "/" })
  local input = vim.ui.input
  vim.ui.input = function(_, cb) cb("haiku") end
  vim.api.nvim_feedkeys(vim.keycode("<c-c><c-a>"), "tx", false)
  vim.ui.input = input
  eq(shots[1].lines, { "  o  ✻ lead     opus  ●", "  2  ✻ sonnet", "", "  d    default", "  /    other…" })
  local m = vim.api.nvim_buf_get_extmarks(task_buf(), -1, 0, 0, { details = true, type = "virt_lines" })[1]
  eq(m[4].virt_lines[1][2][1], " haiku")
  picker_shots({ "o" })
  vim.api.nvim_feedkeys(vim.keycode("<c-c><c-a>"), "tx", false)
  m = vim.api.nvim_buf_get_extmarks(task_buf(), -1, 0, 0, { details = true, type = "virt_lines" })[1]
  eq(m[4].virt_lines[1][2][1], " opus")
  vim.api.nvim_buf_delete(task_buf(), { force = true })
  sepal.setup({ agents = false })
end)

test(":Sepal task shows who works on it: each kind's or agent's provider logo and model, then the draft's", function()
  clean(); reset()
  local function draft()
    local m = vim.api.nvim_buf_get_extmarks(task_buf(), -1, 0, 0, { details = true, type = "virt_lines" })[1]
    local l = m[4].virt_lines[1]
    vim.api.nvim_buf_delete(task_buf(), { force = true })
    return { l[1][1], l[1][2], l[2][1] }
  end
  sepal.setup({ models = { implement = "claude-opus-5-5" } })
  local shots = picker_shots({ "b" })
  sepal.pick()
  local btw = draft()
  eq(#shots, 1)
  eq(shots[1].lines, { "  f  feat   ✻ opus 5.5  one agent, no delegation",
    "  n  auto   ✻ opus 5.5  can delegate through sepal, one result",
    "  s  swarm  ◇ nvim      plans separate tasks for you to review",
    "  b  btw    ✻ sonnet    answers a question, nothing changes",
    "  g  guide  ◇ nvim      writes a step-by-step guide, you write the code" }) -- no model: the cmd's name
  eq({ shots[1].title, shots[1].config.relative }, { "sepal", "" })
  eq(shots[1].wrap, false)
  eq(vim.tbl_contains(marked_texts(shots[1], 0, "SepalAccent"), "f"), true)
  eq(vim.tbl_contains(marked_texts(shots[1], 0, "SepalClaude"), "✻"), true)
  eq(vim.tbl_contains(marked_texts(shots[1], 2, "SepalDim"), "plans separate tasks for you to review"), true)
  picker_closed(shots[1])
  sepal.setup({ agents = { { cmd = "claude", name = "claude" },
    { cmd = "pi", model = "devin/fusion", name = "fusion review" }, { cmd = "pi", model = "devin/fusion:high" },
    { cmd = "pi", model = "devin/gpt-5", key = "t" }, { cmd = "pi" },
    { cmd = "pi", model = "devin/claude-opus-5-5", name = "opus" } } })
  local columns = vim.o.columns
  vim.o.columns = 40 -- long rows are cut, never wrapped
  shots = picker_shots({ "n", "t" })
  local ok, err = pcall(sepal.pick)
  vim.o.columns = columns
  if not ok then error(err, 0) end
  local gpt = draft()
  sepal.setup({ models = {} }); sepal.config().agents = nil
  eq(#shots, 2)
  eq(shots[1].lines, { "  f  feat   one agent, no delegation",
    "  n  auto   can delegate through sepal, one result",
    "  s  swarm  plans separate tasks for you to review",
    "  b  btw    answers a question, nothing changes  ●",
    "  g  guide  writes a step-by-step guide, you write the code" }) -- b, picked above
  eq(shots[2].lines, { "  1  ✻ claude", "  2  ❖ fusion review  fusion",
    "  3  ❖ pi-acp" .. (" "):rep(9) .. "fusion high", "  t  ֎ pi-acp" .. (" "):rep(9) .. "gpt 5",
    "  5  π pi-acp", "  6  ✻ opus" .. (" "):rep(11) .. "opus 5.5" })
  eq(shots[2].title, "sepal · auto")
  eq({ shots[2].width, shots[2].height, shots[2].wrap }, { 40, 8, false })
  local function detail_col(line, detail)
    return vim.fn.strdisplaywidth(line:sub(1, assert(line:find(detail, 1, true)) - 1))
  end
  eq(detail_col(shots[2].lines[3], "fusion high"), detail_col(shots[2].lines[4], "gpt 5"))
  eq(shots[2].lines[6]:find("opus  opus", 1, true), nil) -- a custom name equal to the model isn't repeated
  eq(vim.tbl_contains(marked_texts(shots[2], 1, "SepalDim"), "fusion"), true)
  picker_closed(shots[2])
  eq({ btw, gpt }, { { "✻", "SepalClaude", " sonnet" }, { "֎", "SepalOpenai", " gpt 5" } })
end)

test(":Sepal task's kind picker says what each kind does", function()
  clean(); reset()
  sepal.setup()
  local shots = picker_shots({ "b" })
  sepal.pick()
  if task_buf() then vim.api.nvim_buf_delete(task_buf(), { force = true }) end
  eq(#shots, 1)
  local text = table.concat(shots[1].lines, "\n")
  for _, d in ipairs({ "one agent, no delegation", "can delegate through sepal, one result", "plans separate tasks for you to review",
    "answers a question, nothing changes", "writes a step-by-step guide, you write the code" }) do
    assert(text:find(d, 1, true), d)
  end
end)

test("the picker closes its split and buffer when getcharstr is interrupted", function()
  local shots = picker_shots({ function() error("interrupt", 0) end })
  eq(sepal.choose({ { key = "x", label = "thing" } }, { title = "interrupted" }), nil)
  eq(#shots, 1)
  picker_closed(shots[1])
end)

test("the picker hides floats (a dashboard's) while it waits and shows them again", function()
  local fbuf = vim.api.nvim_create_buf(false, true)
  local float = vim.api.nvim_open_win(fbuf, false, { relative = "editor", row = 0, col = 0, width = 10, height = 5 })
  local during
  local g = vim.fn.getcharstr
  vim.fn.getcharstr = function() vim.fn.getcharstr = g; during = vim.api.nvim_win_get_config(float).hide; return "x" end
  eq(sepal.choose({ { key = "x", label = "thing" } }), "x")
  eq({ during, vim.api.nvim_win_get_config(float).hide }, { true, false })
  vim.api.nvim_win_close(float, true)
  vim.api.nvim_buf_delete(fbuf, { force = true })
end)

test(":Sepal task: <CR> picks the kind and agent picked last again", function()
  clean(); reset()
  sepal.setup({ agents = { { cmd = { "claude-agent-acp" }, name = "claude" }, { cmd = { "pi-acp" }, name = "pi" } } })
  key("s", "2")
  sepal.pick()
  vim.api.nvim_feedkeys(vim.keycode("<c-c><c-k>"), "tx", false)
  key("\r", "\r")
  sepal.pick()
  local b = task_buf()
  eq({ vim.b[b].sepal_kind, vim.b[b].sepal_who[3] }, { "orchestrate", "pi" })
  vim.api.nvim_feedkeys(vim.keycode("<c-c><c-k>"), "tx", false)
  sepal.config().agents = nil
end)

-- the context bar: what the panel shows
local function panel_lines()
  return vim.api.nvim_buf_get_lines(vim.fn.bufnr("sepal://panel"), 0, -1, false)
end
local function hl_on(text) -- the highlight groups on the panel line that is text
  local b = vim.fn.bufnr("sepal://panel")
  local row
  for i, l in ipairs(panel_lines()) do if l == text then row = i - 1 end end
  assert(row, text .. " not in " .. vim.inspect(panel_lines()))
  local hls = {}
  for _, m in ipairs(vim.api.nvim_buf_get_extmarks(b, vim.api.nvim_create_namespace("sepal.panel"), { row, 0 }, { row, -1 }, { details = true })) do
    hls[#hls + 1] = m[4].hl_group
  end
  return hls
end
local function has_bar() -- a bar row of a card: cells or a "no limit"
  for _, l in ipairs(panel_lines()) do if vim.startswith(l, "   █") or vim.startswith(l, "   ░") or l:find("no limit", 1, true) then return l end end
end

test("the card's context bar is the agent's usage_update: its numbers, over the limit; the header shows it while running", function()
  clean(); reset()
  vim.cmd("Sepal panel")
  local function fed(usage, title, f)
    reset()
    vim.env.SEPAL_HOLD, vim.env.SEPAL_USAGE, vim.env.SEPAL_EDIT = "1", usage, [[echo x > a.txt]]
    notified(function()
      send({ "Goal: " .. title })
      local e = newest()
      assert(vim.wait(5000, function() return e.usage ~= nil end, 10), "no usage: " .. vim.inspect({ e.title, e.status, e.error, e.activity }))
      f(e)
      go(e)
      idle()
    end)
  end
  fed('{"used":39149,"size":1000000}', "fed", function(e)
    eq(e.usage, { used = 39149, limit = 1000000 })
    assert(vim.wait(1000, function() return has_bar() == "   ░░░░░░░░░░ 39.1k/1M · 4%" end, 10), tostring(has_bar()))
    eq(panel_lines()[3], " ░░░░░░░░░░ 4% context · fed")
  end)
  local e = newest()
  eq({ e.status, e.usage, has_bar() }, { "landed", { used = 39149, limit = 1000000 }, "   ░░░░░░░░░░ 39.1k/1M · 4%" }) -- kept after the run
  assert(not panel_lines()[3]:find("% context", 1, true), panel_lines()[3])
  fed('{"used":1100000,"size":1000000}', "over", function()
    assert(vim.wait(1000, function() return has_bar() == "   ██████████ 1.1M/1M · 110% · over the limit" end, 10), tostring(has_bar()))
    assert(vim.tbl_contains(hl_on(has_bar()), "SepalError"), vim.inspect(hl_on(has_bar())))
  end)
  fed('{"used":150000,"size":200000}', "warm", function()
    assert(vim.wait(1000, function() return has_bar() == "   ████████░░ 150k/200k · 75%" end, 10), tostring(has_bar()))
    assert(vim.tbl_contains(hl_on(has_bar()), "SepalWarn"), vim.inspect(hl_on(has_bar())))
  end)
  vim.cmd("Sepal panel")
end)

test("the card's context bar has its status's color until 70%", function()
  clean(); reset()
  vim.cmd("Sepal panel")
  local l = inbox.list(work)
  local e = { id = "h1", root = work, title = "asked", status = "answered", time = os.time(), usage = { used = 40000, limit = 200000 } }
  table.insert(l, 1, e)
  require("sepal.panel").render()
  local low = hl_on(has_bar())
  e.usage = { used = 150000, limit = 200000 }
  require("sepal.panel").render()
  local warm = hl_on(has_bar())
  table.remove(l, 1)
  vim.cmd("Sepal panel")
  eq({ low[1], warm[1] }, { "SepalReady", "SepalWarn" })
end)

test("with several running tasks the header names the fullest and says it's the fullest", function()
  clean(); reset()
  vim.cmd("Sepal panel")
  local l = inbox.list(work)
  table.insert(l, 1, { id = "h1", root = work, title = "small", status = "running", time = os.time(), usage = { used = 20000, limit = 200000 } })
  table.insert(l, 1, { id = "h2", root = work, title = "big", status = "running", time = os.time(), usage = { used = 160000, limit = 200000 } })
  require("sepal.panel").render()
  local line = panel_lines()[3]
  table.remove(l, 1); table.remove(l, 1)
  vim.cmd("Sepal panel")
  eq(line, " ████████░░ 80% · fullest of 2: big")
end)

test("the card shows a task's cost and duration, none when the agent reported no cost", function()
  clean(); reset()
  vim.cmd("Sepal panel")
  local l = inbox.list(work)
  table.insert(l, 1, { id = "c1", root = work, title = "paid", status = "ready", time = os.time(), cost = 0.4567, duration = 125 })
  table.insert(l, 1, { id = "c2", root = work, title = "free", status = "ready", time = os.time(), duration = 7 })
  require("sepal.panel").render()
  local text = table.concat(panel_lines(), "\n")
  table.remove(l, 1); table.remove(l, 1)
  vim.cmd("Sepal panel")
  assert(text:find("· $0.46 · 2m 05s", 1, true), text)
  assert(text:find("in :Sepal inbox · 7s", 1, true) and select(2, text:gsub("%$", "")) == 1, text)
end)

test(":Sepal models edits the agents: render, save, persist; an invalid line saves nothing", function()
  clean(); reset()
  local C = sepal.config()
  local aj = vim.fs.joinpath(C.worktrees, "agents.json")
  os.remove(aj)
  local cmd, pi = C.cmd, "pi-acp"
  C.agents = { { cmd = { cmd[1], "--verbose" }, model = "opus", name = "lead", key = "l", env = { X = "1" } },
    { cmd = { pi }, model = "devin/fusion", name = "fusion", key = "p", transport = "term", idle = "^%$ $" } }
  vim.cmd("Sepal models")
  local b = vim.api.nvim_get_current_buf()
  eq(vim.api.nvim_buf_get_name(b), "sepal://models")
  eq({ vim.bo[b].buftype, vim.bo[b].filetype, vim.bo[b].modified }, { "acwrite", "sepal-models", false })
  local lines = vim.api.nvim_buf_get_lines(b, 0, -1, false)
  eq(#lines, 2)
  eq(vim.split(lines[1], "%s+"), { "l", "lead", cmd[1], "-", "opus", "-" })
  eq(vim.split(lines[2], "%s+"), { "p", "fusion", pi, "devin", "fusion", "term" })
  -- the dim header above line 1 names the columns, says what each holds, and the keys
  local marks = vim.api.nvim_buf_get_extmarks(b, -1, 0, 0, { details = true })
  assert(marks[1][4].virt_lines[2][1][1]:match("^key: picks it"), vim.inspect(marks[1][4].virt_lines[2]))
  eq(marks[1][4].virt_lines[3][1][1], ":w saves  q close")
  assert(marks[1][4].virt_lines[1][1][1]:match("^key%s+name%s+cmd%s+provider%s+model%s+transport$"), vim.inspect(marks[1][4].virt_lines[1]))
  -- edit the provider on line 1, drop line 2, add one
  vim.api.nvim_buf_set_lines(b, 0, 1, false, { (lines[1]:gsub(" %-", " devin", 1)) })
  vim.api.nvim_buf_set_lines(b, 1, 2, false, {})
  vim.api.nvim_buf_set_lines(b, 1, 1, false, { "n new " .. pi .. " openai gpt-5 term" })
  local got = msgs(notified(function() vim.cmd("write") end))
  eq(got, { "agents saved: 2" })
  eq(vim.bo[b].modified, false)
  eq(C.agents, { { cmd = { cmd[1], "--verbose" }, model = "devin/opus", name = "lead", key = "l", env = { X = "1" } },
    { cmd = pi, model = "openai/gpt-5", name = "new", key = "n", transport = "term" } })
  lines = vim.api.nvim_buf_get_lines(b, 0, -1, false)
  eq(vim.split(lines[1], "%s+"), { "l", "lead", cmd[1], "devin", "opus", "-" })
  eq(vim.split(lines[2], "%s+"), { "n", "new", pi, "openai", "gpt-5", "term" })
  -- persisted: a re-setup reads agents.json over the option
  assert(read(aj), "no agents.json")
  sepal.setup({ agents = false })
  C = sepal.config() -- setup() merges into a new table
  eq(#C.agents, 2)
  eq(C.agents[2].model, "openai/gpt-5")
  -- q closes; M in the inbox opens it again, reused
  vim.api.nvim_buf_set_lines(b, 0, 1, false, { "x dirty" })
  vim.cmd("normal q")
  assert(vim.fn.bufwinid(b) == -1)
  vim.cmd("Sepal inbox")
  vim.cmd("normal M")
  eq(vim.api.nvim_get_current_buf(), b)
  eq(vim.bo[b].modified, true) -- your edits are kept, not re-rendered away
  vim.api.nvim_buf_set_lines(b, 0, 1, false, { "l lead " .. cmd[1] .. " devin opus -" })
  vim.bo[b].modified = false
  vim.cmd("close")
  -- a bad transport, too many fields, a provider without a model, no cmd: an error, nothing saved
  local before = vim.deepcopy(C.agents)
  for _, bad in ipairs({ "l lead " .. cmd[1] .. " devin opus ssh", "l lead " .. cmd[1] .. " devin opus acp x",
    "l lead " .. cmd[1] .. " devin - acp", "l lead" }) do
    vim.cmd("Sepal models")
    vim.api.nvim_buf_set_lines(b, 0, 1, false, { bad })
    got = notified(function() vim.cmd("write") end)
    eq(#got, 1)
    eq(got[1][2], vim.log.levels.ERROR)
    eq(vim.bo[b].modified, true)
    eq(C.agents, before)
    vim.api.nvim_buf_set_lines(b, 0, 1, false, { "l lead " .. cmd[1] .. " devin opus -" })
    vim.bo[b].modified = false
    vim.cmd("close")
  end
  os.remove(aj)
  C.agents = nil
  clean()
end)

test(":Sepal models keeps each unnamed agent's own fields when a line goes or its model changes", function()
  local C = sepal.config()
  local aj = vim.fs.joinpath(C.worktrees, "agents.json")
  local one = { cmd = { "one", "--a" }, model = "x", env = { K = "1" } }
  local two = { cmd = { "two", "--b" }, model = "y", env = { K = "2" } }
  local function write(...)
    C.agents = vim.deepcopy({ one, two })
    vim.cmd("Sepal models")
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { ... })
    vim.cmd("write")
    vim.cmd("close")
    return C.agents
  end
  eq(write("- - two - y -"), { two })
  eq(write("- - two - y -", "- - one - x -"), { two, one })
  eq(write("- - one - z -", "- - two - y -"), { vim.tbl_extend("force", one, { model = "z" }), two })
  eq(write("- - new - z -", "- - one - x -"), { { cmd = "new", model = "z" }, one })
  os.remove(aj)
  C.agents = nil
end)

test("setup() migrates old claude/pi agents to their ACP adapters, and leaves a transport's alone", function()
  eq(sepal._migrate({ cmd = "claude", model = "opus", args = { "--x" }, effort = "high" }), { cmd = { "claude-agent-acp" }, model = "opus", options = { effort = "high" } })
  eq(sepal._migrate({ cmd = "claude", args = { "--permission-mode", "acceptEdits", "--effort", "low" } }),
    { cmd = { "claude-agent-acp" }, mode = "acceptEdits", options = { effort = "low" } })
  eq(sepal._migrate({ cmd = "pi", effort = "high" }), { cmd = { "pi-acp" } })
  eq(sepal._migrate({ cmd = { "/usr/bin/pi", "--y" } }), { cmd = { "pi-acp" } })
  local t = { cmd = "claude", transport = "term" }
  eq(sepal._migrate(t), t)
  eq(sepal._migrate({ cmd = { "gemini", "--experimental-acp" } }), { cmd = { "gemini", "--experimental-acp" } })
  eq(sepal._migrate({ cmd = "agy", model = "helium:high" }), { cmd = { "agy", "acp" }, model = "helium:high", mode = "auto", readonly_mode = "auto" })
  eq(sepal._migrate({ cmd = { "agy", "acp" }, model = "helium:high" }), { cmd = { "agy", "acp" }, model = "helium:high", mode = "auto", readonly_mode = "auto" })
  eq(sepal._migrate({ cmd = { "agy", "acp" }, transport = "acp", model = "helium:high" }),
    { cmd = { "agy", "acp" }, transport = "acp", model = "helium:high", mode = "auto", readonly_mode = "auto" })
  eq(sepal._migrate({ cmd = { "/usr/bin/agy", "acp" }, model = "helium:high" }),
    { cmd = { "/usr/bin/agy", "acp" }, model = "helium:high", mode = "auto", readonly_mode = "auto" })
  -- saved in agents.json before read-only runs had it; one of its own is kept
  eq(sepal._migrate({ cmd = { "agy", "acp" }, mode = "auto" }), { cmd = { "agy", "acp" }, mode = "auto", readonly_mode = "auto" })
  eq(sepal._migrate({ cmd = "agy", readonly_mode = "plan" }), { cmd = { "agy", "acp" }, mode = "auto", readonly_mode = "plan" })
  local agy_t = { cmd = { "agy", "acp" }, transport = "term" }
  eq(sepal._migrate(agy_t), agy_t)
  local agy = { cmd = { "agy", "acp" }, model = "helium:high", mode = "accept-edits" }
  eq(sepal._migrate(agy), agy) -- already its adapter, its own mode kept
  local agy_s = { cmd = { "agy", "acp", "--sandbox" }, model = "helium:high", mode = "plan" }
  eq(sepal._migrate(agy_s), agy_s) -- keeps extra adapter flags
end)

test("an inbox entry saved before transports is migrated to its ACP adapter on load", function()
  local file = vim.fs.joinpath(sepal.config().worktrees, inbox.key(work) .. ".json")
  vim.fn.mkdir(sepal.config().worktrees, "p")
  local saved = read(file)
  put(file, vim.json.encode({ { id = "old1", root = work, title = "old", task = "Goal: old",
    status = "ready", time = 1, agent = { cmd = "claude", args = { "--x" } } } }))
  inbox._t.reset() -- read back as if nvim restarted
  eq(inbox.list(work)[1].agent, { cmd = { "claude-agent-acp" } })
  if saved then put(file, saved) else os.remove(file) end
  inbox._t.reset()
end)

test(":Sepal models migrates an agent's old claude/pi cmd on save", function()
  local C = sepal.config()
  local aj = vim.fs.joinpath(C.worktrees, "agents.json")
  os.remove(aj)
  C.agents = nil
  vim.cmd("Sepal models")
  local b = vim.api.nvim_get_current_buf()
  vim.api.nvim_buf_set_lines(b, 0, -1, false, { "- old claude - - -" })
  vim.cmd("write")
  eq(C.agents, { { name = "old", cmd = { "claude-agent-acp" } } })
  vim.cmd("close")
  os.remove(aj)
  C.agents = nil
end)

test("setup() ignores a broken agents.json", function()
  reset()
  local C = sepal.config()
  local aj = vim.fs.joinpath(C.worktrees, "agents.json")
  vim.fn.mkdir(C.worktrees, "p")
  put(aj, "not json")
  sepal.setup({})
  eq(sepal.config().agents, nil) -- bad JSON is ignored, the option (unset here) stays
  os.remove(aj)
end)

-- AGENTS.md's rules as checks: an agent copies the code next to it, not the prose

test("a verify's prompt leaves out a diff that is too big or isn't UTF-8", function()
  local function commit(cmd)
    sh(cmd .. " && git add -A && git -c user.name=t -c user.email=t@t commit -qm x")
    return vim.trim(sh("git rev-parse HEAD").stdout)
  end
  local a = vim.trim(sh("git rev-parse HEAD").stdout)
  local b = commit("printf 'caf\\351\\n' > latin1.txt")
  local c = commit("head -c 40000 /dev/zero | tr '\\0' x > big.txt")
  local d = commit("echo tiny > tiny.txt")
  reset()
  agent.start(("Goal: x\ngit diff %s %s\ngit diff %s %s\ngit diff %s %s"):format(a, b, b, c, c, d), work, nil, nil, "btw")
  idle()
  local pr = prompts()
  assert(pr:find("$ git diff " .. c .. " " .. d .. "\ndiff --git a/tiny.txt", 1, true) and pr:find("+tiny", 1, true), pr)
  eq(select(2, pr:gsub("%$ git diff ", "")), 1)
  sh("git reset -q --hard " .. a)
end)

test("no new blocking git or :wait() outside the baseline (use the _bg versions)", function()
  -- the baseline: calls that block on purpose. Lower it when one goes; never raise it for new code
  local BASELINE = { ["lua/sepal/git.lua"] = 7, ["lua/sepal/task.lua"] = 1, ["lua/sepal/weigh.lua"] = 2 }
  local files = vim.list_extend(vim.fn.glob(REPO .. "/lua/sepal/*.lua", false, true), vim.fn.glob(REPO .. "/plugin/*.lua", false, true))
  local got = {}
  for _, p in ipairs(files) do
    local c = 0
    for l in read(p):gmatch("[^\n]+") do
      if not l:match("^%s*%-%-") then
        c = c + select(2, l:gsub(":wait%(", "")) + select(2, l:gsub("%f[%w_][%w_]+%.run%(", ""))
      end
    end
    if c > 0 then got[p:sub(#REPO + 2)] = c end
  end
  eq(got, BASELINE, "git.run(), M.run() and :wait() block the editor: use git's _bg functions")
end)

test("every status has its panel hint, its doc entry and its README label", function()
  local panel = require("sepal.panel")
  local doc, readme = read(REPO .. "/" .. "doc/sepal.txt"), read(REPO .. "/" .. "README.md")
  local listed = doc:match("Statuses: (.-)%.\n"):gsub("%s+", " ")
  for s, st in pairs(inbox.STATUS) do
    assert(panel.HINT[s], "panel.lua HINT has no " .. s)
    assert((" " .. listed .. ","):find(" " .. s .. ",", 1, true), "doc/sepal.txt's Statuses: list lacks " .. s)
    assert(readme:find(st[2], 1, true), "README.md never says " .. st[2])
  end
  for s in pairs(panel.HINT) do assert(inbox.STATUS[s], "panel.lua HINT has an unknown status " .. s) end
  for _, c in ipairs(panel.COUNTS) do
    for s in pairs(c[2]) do assert(inbox.STATUS[s], "panel.lua COUNTS has an unknown status " .. s) end
  end
  for s in pairs(inbox.COUNTS) do assert(inbox.STATUS[s], "inbox.lua COUNTS has an unknown status " .. s) end
end)

-- transports: an ACP agent (tests/fixtures/fake_acp.lua) and a CLI in a terminal (a shell fake)
local ACP = { name = "fake", transport = "acp", cmd = FAKE }
local function start(text, kind, a)
  local e = assert(agent.start(text, work, "manual", function(why) error(why) end, kind, a or ACP))
  idle()
  return e
end

test("jsonrpc: requests, notifications, the peer's requests, stray lines and an exit mid-request", function()
  local peer = vim.fs.joinpath(T, "peer.lua")
  put(peer, [[
local function send(s) io.stdout:write(s .. "\n"); io.stdout:flush() end
local req = vim.json.decode(io.read("l"))
send("not json, a log line")
send('{"jsonrpc":"2.0","method":"note","params":{"n":1}}')
send('{"jsonrpc":"2.0","id":"r1","method":"ask","params":{}}')
local answer = io.read("l")
send(vim.json.encode({ jsonrpc = "2.0", id = req.id, result = { echo = req.params.x, answer = vim.json.decode(answer).result } }))
io.read("l") -- a second request, never answered
os.exit(3)
]])
  local got = {}
  local rpc = require("sepal.transport.jsonrpc").start({ vim.v.progpath, "--clean", "-l", peer }, T, {
    on_notify = function(m, p) got[#got + 1] = { "notify", m, p.n } end,
    on_request = function(m, _, reply) got[#got + 1] = { "request", m }; reply({ ok = true }) end,
    on_exit = function(code) got[#got + 1] = { "exit", code } end,
  })
  local first_, second
  rpc.request("hello", { x = 7 }, function(r, err) first_ = { r, err } end)
  assert(vim.wait(10000, function() return first_ ~= nil end, 10), "no answer")
  eq(first_[1], { echo = 7, answer = { ok = true } })
  rpc.request("again", {}, function(r, err) second = { r, err } end)
  assert(vim.wait(10000, function() return second ~= nil end, 10), "never failed")
  eq(second[2].message, "the agent exited")
  eq(got, { { "notify", "note", 1 }, { "request", "ask" }, { "exit", 3 } })
end)

test("jsonrpc: a line of many read chunks comes through at once, as does the one an exit cuts off", function()
  local peer = vim.fs.joinpath(T, "big.lua")
  put(peer, [[
io.stdout:write(vim.json.encode({ jsonrpc = "2.0", method = "big", params = { s = ("x"):rep(100000) } }) .. "\n")
io.stdout:write('{"jsonrpc":"2.0","method":"a"}\n{"jsonrpc":"2.0","method":"b"}\n{"jsonrpc":"2.0","method":"cut"}')
]])
  local got = {}
  assert(require("sepal.transport.jsonrpc").start({ vim.v.progpath, "--clean", "-l", peer }, T, {
    on_notify = function(m, p) got[#got + 1] = m .. (p and #p.s or "") end,
    on_request = function() end,
    on_exit = function() got[#got + 1] = "exit" end,
  }))
  -- split by a pattern, the long line held the loop for a minute
  assert(vim.wait(10000, function() return got[#got] == "exit" end, 10), "a long line blocked the loop")
  eq(got, { "big100000", "a", "b", "cut", "exit" })
end)

test("contract: plan.json and result.md are read, a bad plan says why", function()
  local wt = vim.fs.joinpath(T, "contract")
  local contract = require("sepal.contract")
  eq(contract.read_plan(wt), nil)
  vim.fn.mkdir(wt .. "/.sepal", "p")
  put(wt .. "/.sepal/plan.json", '[{"title":"one","goal":"do one","done_when":"make t","model":"opus","files":["a.txt"]},{"goal":"do two","model":"default"},'
    .. '{"goal":"do three","files":["b.txt"],"context":["b.txt:3-9 M.f, the loop",4]}]')
  eq(contract.read_plan(wt), { { title = "one", model = "opus", task = "Goal: do one\nDone when: make t\nFiles:\n- @a.txt" },
    { title = "do two", task = "Goal: do two" },
    { title = "do three", task = "Goal: do three\nFiles:\n- @b.txt\nContext (the planner read these; start here, don't search for them again):\n- b.txt:3-9 M.f, the loop" } })
  -- "shared": the names other tasks rely on, a string or a list
  put(wt .. "/.sepal/plan.json", '[{"goal":"add f","shared":["M.f(a, b) returns a string",3]},{"goal":"use f","shared":"M.f"}]')
  eq(vim.tbl_map(function(p) return p.task end, contract.read_plan(wt)), {
    "Goal: add f\nShared (other tasks rely on these: keep them exactly):\n- M.f(a, b) returns a string",
    "Goal: use f\nShared (other tasks rely on these: keep them exactly):\n- M.f" })
  put(wt .. "/.sepal/plan.json", '[{"title":"no goal"}]')
  eq({ contract.read_plan(wt) }, { nil, ".sepal/plan.json: task 1 has no goal" })
  -- a plan's models against your agents': none configured, any goes; else a case slip is theirs, the rest default
  local C, plan = require("sepal").config(), { { model = "Nope" } }
  local agents = C.agents
  C.agents = nil
  eq({ contract.known_models(plan), plan }, { {}, { { model = "Nope" } } })
  C.agents = { { cmd = "claude", model = "opus" } }
  plan = { { model = "OPUS" }, { model = "haiku" }, {} }
  eq({ contract.known_models(plan), plan }, { { "task 2's model haiku isn't one of your agents': it runs on the default" },
    { { model = "opus" }, {}, {} } })
  C.agents = agents
  put(wt .. "/.sepal/result.md", "# Done\n\n- one\n- two (a.txt:3)\n")
  eq({ contract.read_result(wt) }, { "Done", { "one", "two (a.txt:3)" }, "# Done\n\n- one\n- two (a.txt:3)" })
  -- verdict.json: the task list as text; an empty or unparseable one is nil, not an empty verdict
  eq(contract.read_verdict(wt), nil)
  put(wt .. "/.sepal/verdict.json", '{"tasks":[{"id":1,"ok":true},{"id":2,"ok":false,"ask":"redo it"}]}')
  eq({ contract.read_verdict(wt) }, { "1. ok\n2. ✘ redo it", { "2" } })
  put(wt .. "/.sepal/verdict.json", '{"tasks":[{"id":1,"ok":true},{"id":2,"ok":"false"}]}') -- only true passes
  eq({ contract.read_verdict(wt) }, { "1. ok\n2. ✘ not ok", { "2" } })
  put(wt .. "/.sepal/verdict.json", '{"tasks":[{"id":1,"ok":true}]}')
  eq({ contract.read_verdict(wt) }, { "1. ok" })
  put(wt .. "/.sepal/verdict.json", '{"tasks":[]}')
  eq(contract.read_verdict(wt), nil)
  put(wt .. "/.sepal/verdict.json", "not json")
  eq(contract.read_verdict(wt), nil)
  contract.clear(wt)
  eq(contract.read_result(wt), nil)
end)

test("ACP warm start: the agent boots while its worktree is made, and one stopped before it leaves no process", function()
  reset()
  vim.env.SEPAL_EDIT = "echo w > a.txt"
  local git = require("sepal.git")
  local add, snap, made, saved = git.add_worktree, git.snapshot, nil, false
  -- saving your work tree and making the worktree take a moment: the real ones run later
  local function slow()
    git.snapshot = function(root, refs, cb)
      vim.defer_fn(function() snap(root, refs, function(base) saved = true; cb(base) end) end, 1000)
    end
    git.add_worktree = function(root, dir, commit, cb)
      made = dir
      vim.defer_fn(function() add(root, dir, commit, cb) end, 1000)
      return { kill = function() end }
    end
  end
  slow()
  local e = assert(agent.start("Goal: warm", work, "manual", function(why) error(why) end, nil, ACP))
  assert(vim.wait(10000, function() return read(T .. "/startup") ~= nil end, 10), "the agent never started")
  eq(vim.trim(read(T .. "/startup")), work) -- spawns in your repo: its worktree isn't there yet
  eq({ saved, made, acp() }, { false, nil, "initialize\n" }) -- before your work tree is even saved
  idle()
  git.add_worktree, git.snapshot = add, snap
  eq(e.status, "ready", e.error)
  eq(acp(), "initialize\nsession/new\nsession/prompt\n") -- its session opens on the worktree, once made
  eq(vim.trim(read(T .. "/cwd")), made)
  clean()
  -- stopped while its worktree is still being made: its agent goes with it
  reset()
  slow()
  local stopped = assert(agent.start("Goal: warm stop", work, "manual", function(why) error(why) end, nil, ACP))
  assert(vim.wait(10000, function() return read(T .. "/pid") ~= nil end, 10), "the agent never started")
  local pid = tonumber(vim.trim(read(T .. "/pid")))
  local function alive() return select(2, pcall(vim.uv.kill, pid, 0)) == 0 end
  agent.stop(stopped)
  idle()
  git.add_worktree, git.snapshot = add, snap
  eq(stopped.status, "stopped")
  assert(vim.wait(5000, function() return not alive() end, 10), "its agent is still running")
  clean()
end)

test("stopping an ACP agent before its first prompt does not run the task", function()
  reset()
  vim.env.SEPAL_EDIT = "echo should-not-run > a.txt"
  local e = assert(agent.start("Goal: stop before the prompt", work, "manual", nil, nil, ACP))
  local render = inbox.render
  inbox.render = function()
    if e.session then
      inbox.render = render
      vim.schedule(function() agent.stop(e) end)
    end
    render()
  end
  idle()
  inbox.render = render
  local got = { e.status, acp(), e.stat and e.stat.files or 0 }
  reset()
  clean()
  eq(got, { "stopped", "initialize\nsession/new\n", 0 })
end)

test("an ACP agent runs a feat in its worktree: result.md over its reply, .sepal/ never lands", function()
  reset()
  vim.env.SEPAL_EDIT, vim.env.SEPAL_ACP_RESULT = "echo acp > a.txt", "1"
  vim.env.SEPAL_USAGE = '{"used":42000,"size":200000}'
  local e = start("Goal: edit through ACP")
  eq(e.status, "ready", e.error)
  eq(e.summary, "Did it, from the file.")
  eq(e.assumptions, { "kept the old API", "no new deps (a.txt:2)" })
  eq(e.session, "s1")
  eq(e.usage, { used = 42000, limit = 200000 })
  eq(e.stat.files, 1)
  eq(vim.trim(sh("git diff --name-only " .. e.base .. " " .. e.result).stdout), "a.txt")
  assert(vim.startswith(vim.trim(read(T .. "/cwd")), vim.fs.joinpath(T, "state")), read(T .. "/cwd"))
  assert(prompts():find(".sepal/result.md", 1, true), prompts())
  local log = read(T .. "/acp")
  assert(log:find("initialize\nsession/new\nsession/prompt", 1, true), log)
  assert(not log:find("set_mode", 1, true), log) -- a feat isn't read-only
  -- o: the chat sepal kept
  agent.open(e)
  local b = vim.api.nvim_get_current_buf()
  local text = table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false), "\n")
  assert(text:find("● Edit a.txt", 1, true) and text:find("no new deps", 1, true), text)
  assert(text:find("\n> Thinking it\n> over\n\nDid it.", 1, true), text) -- its thinking, quoted, then its reply
  assert(text:find("no new deps\n\nDid it, from the file.\n- kept the old API\n- no new deps (a.txt:2)", 1, true), text) -- then its result.md
  sepal.close()
  clean()
end)

test("an ACP agent's next turn loads its session when it can, else starts over with the task", function()
  reset()
  vim.env.SEPAL_EDIT, vim.env.SEPAL_ACP_RESULT = "echo one > a.txt", "1"
  local e = start("Goal: turn one")
  eq(e.status, "ready", e.error)
  os.remove(T .. "/prompts")
  agent.continue(e, "and more")
  idle()
  assert(read(T .. "/acp"):find("session/load", 1, true), read(T .. "/acp"))
  assert(not prompts():find("an old reply", 1, true) and not prompts():find("session is gone", 1, true), prompts())
  eq(e.summary, "Did it, from the file.")
  os.remove(T .. "/prompts")
  vim.env.SEPAL_ACP_NOLOAD = "1"
  agent.continue(e, "again")
  idle()
  assert(prompts():find("^Goal: turn one\n.*session is gone.*\nagain"), prompts())
  assert(prompts():find("git diff " .. (e.base0 or e.base) .. " shows it: start from that", 1, true), prompts())
  clean()
end)

test("an ACP run whose session fails to load starts a new one with the task again", function()
  reset()
  vim.env.SEPAL_EDIT = "echo one > a.txt"
  local e = start("Goal: load fallback")
  eq(e.status, "ready", e.error)
  os.remove(T .. "/prompts")
  vim.env.SEPAL_ACP_LOADFAIL = "1"
  agent.continue(e, "again")
  idle()
  assert(vim.tbl_contains({ "ready", "nochange" }, e.status), e.status .. ": " .. tostring(e.error))
  assert(prompts():find("session is gone", 1, true), prompts())
  assert(acp():find("session/load\nsession/new", 1, true), acp())
  clean()
end)

test("a fresh ACP btw gets a short symbol lookup instead of the server, otherwise the normal tools", function()
  clean(); reset()
  local context = require("sepal.context")
  eq(context.name("Who uses lib/a_file.lua?"), nil)
  eq(context.name("Where is fooBar used?"), "fooBar")
  eq(context.name("Where is mod.load_item()?\nContext: already found"), nil)
  local question = "Who calls load_item?"
  put("src.lua", "local function load_item() end\nlocal function caller() load_item() end\n")
  put("large.txt", ("filler\n"):rep(24000))
  local e = start(question, "btw")
  eq({ e.status, e.task, read(T .. "/mcp"), vim.trim(read(T .. "/startup") or "") }, { "answered", question, nil, work }, prompts()) -- warm-started while lookup ran, still no MCP
  assert(prompts():find("Context: find_symbol load_item", 1, true) and prompts():find("src.lua:2", 1, true), prompts())
  eq(prompts():find("Prefer the sepal tools", 1, true), nil)
  -- a single short multi-line definition is included alongside its uses so behavior questions need no read turn
  put("multi.lua", "local function check_tries(n)\n  if n >= 2 then return nil end\n  return n + 1\nend\nlocal x = check_tries(0)\n")
  local ctx = context.find(work, "check_tries") or ""
  assert(ctx:find("defined:\nmulti.lua:1:", 1, true) and ctx:find("if n >= 2 then return nil end", 1, true), ctx)
  -- too long only because of the docs: without them, saying so
  put("doc.md", ("check_tries is said here, on a long line of a doc\n"):rep(80))
  ctx = context.find(work, "check_tries") or ""
  eq({ ctx:find("check_tries without its uses in docs", 1, true) ~= nil, ctx:find("multi.lua:5", 1, true) ~= nil, ctx:find("doc.md", 1, true) }, { true, true, nil }, ctx)
  os.remove(work .. "/doc.md")
  -- agy keeps sepal's MCP server alongside the lookup (cheap lazy schemas; without it, follow-ups read 800-line chunks)
  reset()
  local bin = T .. "/bin"
  put(bin .. "/agy", "#!/bin/sh\nexec " .. vim.v.progpath .. " --clean -l " .. FIXTURES .. "/fake_acp.lua\n")
  vim.uv.fs_chmod(bin .. "/agy", 493)
  start(question, "btw", { cmd = { bin .. "/agy", "acp" }, transport = "acp" })
  eq({ vim.trim(read(T .. "/mcp") or ""), prompts():find("Context: find_symbol load_item", 1, true) ~= nil, prompts():find("Prefer the sepal tools", 1, true) ~= nil },
    { "sepal", true, true })
  reset()
  start(question, "btw", vim.tbl_extend("force", ACP, { env = { SEPAL_MCP_TOOLS = "search_code" } }))
  eq({ vim.trim(read(T .. "/mcp") or ""), prompts():find("Context: find_symbol", 1, true) }, { "sepal", nil })
  reset()
  put("src.lua", ("load_item() -- a long line in a long list of matches\n"):rep(80))
  start(question, "btw")
  eq({ vim.trim(read(T .. "/mcp") or ""), prompts():find("Context: find_symbol", 1, true) }, { "sepal", nil })
  reset()
  start("Who calls not_here?", "btw")
  eq(vim.trim(read(T .. "/mcp") or ""), "sepal")
  clean()
end)

test("a read-only ACP run is in a throwaway worktree: denied writes, and a rogue write doesn't touch your repo", function()
  reset()
  vim.env.SEPAL_ACP_ASK, vim.env.SEPAL_ACP_ROGUE = "b.txt", "c.txt"
  local e = start("how does a.txt load?", "btw", vim.tbl_extend("force", ACP, { readonly_mode = "plan" }))
  eq(e.status, "answered", e.error)
  eq(vim.trim(read(T .. "/outcomes")), "no")
  eq({ file("b.txt"), file("c.txt") }, { nil, nil })
  eq(vim.trim(sh("git status --porcelain").stdout), "")
  assert(e.answer:find("Did it.", 1, true), e.answer)
  assert(read(T .. "/acp"):find("session/set_mode plan", 1, true), read(T .. "/acp"))
  local cwd = vim.trim(read(T .. "/cwd"))
  assert(cwd ~= work and vim.uv.fs_stat(cwd) == nil, cwd) -- gone with its run
  clean()
end)

test("a read-only run's other asks (a shell command) follow `permissions` like a feat's", function()
  reset()
  vim.env.SEPAL_ASK = "1" -- asks "Bash: curl example.com", kind execute: allowed under "allow"…
  sepal.setup({ permissions = "allow" })
  local e = start("what does a.txt do?", "btw")
  eq({ e.status, vim.trim(read(T .. "/outcomes")) }, { "answered", "ok" })
  reset()
  os.remove(T .. "/outcomes")
  vim.env.SEPAL_ASK = "1" -- …but asked about under "worktree" (the default)
  sepal.setup({ permissions = "worktree" })
  e = assert(agent.start("what does a.txt do?", work, "manual", function(why) error(why) end, "btw", ACP))
  assert(vim.wait(10000, function() return agent.asking(e) end, 10), "it never asked")
  agent.stop(e)
  idle()
  eq(e.status, "stopped")
  clean()
end)

test("an ACP planner's plan.json makes the plan; without one its reply is the fallback", function()
  reset()
  vim.env.SEPAL_ACP_PLAN = '[{"title":"one","goal":"do one","done_when":"true","model":"opus"},{"title":"two","goal":"do two"}]'
  vim.env.SEPAL_ACP_RESULT = "1"
  local e = start("Goal: plan it", "orchestrate")
  eq(e.status, "planned", e.error)
  eq(vim.tbl_map(function(p) return { p.title, p.model } end, e.plan), { { "one", "opus" }, { "two" } })
  eq(e.assumptions, { "kept the old API", "no new deps (a.txt:2)" })
  assert(prompts():find(".sepal/plan.json", 1, true), prompts())
  assert(prompts():find("at most 3 decisions", 1, true), prompts())
  vim.env.SEPAL_ACP_PLAN = "{}"
  local bad = start("Goal: plan it badly", "orchestrate")
  eq(bad.status, "error")
  assert(bad.error:find(".sepal/plan.json isn't a list of tasks", 1, true), bad.error)
  vim.env.SEPAL_ACP_PLAN = nil -- no file: the reply's Plan: is the fallback
  put(T .. "/plan_reply", "Plan:\n1. [sonnet] three\n   Goal: do three\n2. [opus] four\n   Goal: do four\n\nAssumptions:\n- one task is enough")
  vim.env.SEPAL_REPLY = T .. "/plan_reply"
  local fb = start("Goal: plan it in prose", "orchestrate")
  eq({ fb.status, fb.plan[1].title, fb.plan[1].model }, { "planned", "three", "sonnet" })
  eq(#fb.plan, 2)
  assert(fb.answer:find("one task is enough", 1, true), fb.answer) -- <CR> reads the whole reply
  -- the panel: a plan shows its tasks, not its reply's summary; a failed plan its error and what the agent said
  vim.cmd("Sepal panel")
  require("sepal.panel").render()
  local text = table.concat(panel_lines(), "\n")
  vim.cmd("Sepal panel")
  assert(text:find("[opus] one", 1, true) and text:find("[sonnet] three", 1, true), text)
  assert(text:find("isn't a list of tasks", 1, true), text)
  local _, said = text:gsub("Did it%.", "")
  eq(said, 1, text) -- only the failed plan's card
  assert(not text:find("Plan:", 1, true), text)
  clean()
end)

test("ACP permissions: inside the worktree they're allowed, \"ask\" waits for a", function()
  reset()
  vim.env.SEPAL_ACP_ASK = "a.txt"
  local e = start("Goal: asked inside")
  eq({ e.status, vim.trim(read(T .. "/outcomes")) }, { "ready", "ok" })
  os.remove(T .. "/outcomes")
  sepal.setup({ permissions = "ask" })
  local got = notified(function()
    e = assert(agent.start("Goal: asked", work, "manual", nil, nil, ACP))
    assert(vim.wait(10000, function() return agent.asking(e) end, 10), "it never asked")
  end)
  eq(e.activity, "needs you")
  assert(msgs(got)[#msgs(got)]:find("a in :Sepal inbox answers", 1, true), vim.inspect(got))
  assert(inbox.keys(e):find("a answer", 1, true), inbox.keys(e))
  local select = vim.ui.select
  vim.ui.select = function(items, _, cb) cb(items[2]) end -- Reject
  agent.answer(e)
  vim.ui.select = select
  idle()
  sepal.setup({ permissions = "worktree" })
  eq({ e.status, vim.trim(read(T .. "/outcomes")) }, { "nochange", "no" }) -- rejected: it didn't write
  clean()
end)

test("an ACP run stopped while it asks answers the ask cancelled (ACP spec)", function()
  reset()
  vim.env.SEPAL_ACP_ASK = "a.txt"
  sepal.setup({ permissions = "ask" })
  local e = assert(agent.start("Goal: stop mid-ask", work, "manual", function(why) error(why) end, nil, ACP))
  assert(vim.wait(10000, function() return agent.asking(e) end, 10), "it never asked")
  agent.stop(e)
  idle()
  sepal.setup({ permissions = "worktree" })
  eq({ e.status, vim.trim(read(T .. "/outcomes")) }, { "stopped", "cancelled" })
  clean()
end)

test("an ACP agent's model is its model config option's: one it offers is set, another warns and runs on its own", function()
  reset()
  vim.env.SEPAL_EDIT = "echo m > a.txt"
  local e = start("Goal: on haiku", nil, vim.tbl_extend("force", ACP, { model = "haiku" }))
  eq({ e.status, e.model }, { "ready", "haiku" })
  eq(acp(), "initialize\nsession/new\nsession/set_config_option haiku\nsession/prompt\n")
  assert(not e.summary:find("banner", 1, true), e.summary) -- text before the prompt is no reply
  reset()
  vim.env.SEPAL_EDIT = "echo n > a.txt"
  local got = msgs(notified(function() e = start("Goal: on gpt", nil, vim.tbl_extend("force", ACP, { model = "gpt-9" })) end))
  eq({ e.status, e.model }, { "ready", "claude-opus-5-5[1m]" })
  eq(acp(), "initialize\nsession/new\nsession/prompt\n")
  assert(vim.tbl_contains(got, "▲ on gpt: the agent has no model gpt-9: it runs on claude-opus-5-5[1m]"), vim.inspect(got))
  reset()
  vim.env.SEPAL_EDIT = "echo f > a.txt"
  got = msgs(notified(function() e = start("Goal: on fusion", nil, vim.tbl_extend("force", ACP, { model = "fusion" })) end))
  eq({ e.status, e.model }, { "ready", "devin/fusion" }) -- the one value that is provider/fusion
  eq(acp(), "initialize\nsession/new\nsession/set_config_option devin/fusion\nsession/prompt\n")
  for _, m in ipairs(got) do assert(not m:find("no model", 1, true), m) end
  reset()
  vim.env.SEPAL_EDIT = "echo i > a.txt"
  got = msgs(notified(function() e = start("Goal: by its id", nil, vim.tbl_extend("force", ACP, { model = "claude-haiku-5-5" })) end))
  eq({ e.status, e.model }, { "ready", "Haiku 5.5" }) -- the value named so
  eq(acp(), "initialize\nsession/new\nsession/set_config_option haiku\nsession/prompt\n")
  for _, m in ipairs(got) do assert(not m:find("no model", 1, true), m) end
  clean()
end)

test("an ACP agent on its \"default\" model shows the model it names, the statusline its logo", function()
  reset()
  vim.env.SEPAL_EDIT, vim.env.SEPAL_ACP_DEFAULT = "echo m > a.txt", "1"
  local e
  local got = msgs(notified(function()
    e = start("Goal: on default", nil, vim.tbl_extend("force", ACP, { model = "claude-opus-5-5" }))
  end))
  vim.env.SEPAL_ACP_DEFAULT = nil
  eq({ e.status, e.model }, { "ready", "Opus 5.5" })
  eq(vim.tbl_filter(function(m) return m:find("no model", 1, true) end, got), {}) -- the same model: no warning
  e.status = "running"
  inbox.changed(e)
  eq(sepal.status(), "✻1") -- the statusline shows its model's logo
  clean()
end)

test("an ACP agent's mode: mode for a feat, readonly_mode for a btw; one it doesn't have warns", function()
  reset()
  local a = vim.tbl_extend("force", ACP, { mode = "acceptEdits", readonly_mode = "plan" })
  vim.env.SEPAL_EDIT = "echo m > a.txt"
  local e = start("Goal: in acceptEdits", nil, a)
  eq(e.status, "ready", e.error)
  eq(acp(), "initialize\nsession/new\nsession/set_mode acceptEdits\nsession/prompt\n")
  reset()
  start("what is a.txt?", "btw", a)
  eq(acp(), "initialize\nsession/new\nsession/set_config_option sonnet\nsession/set_mode plan\nsession/prompt\n") -- btw's model too
  reset()
  vim.env.SEPAL_EDIT = "echo n > a.txt"
  local got = msgs(notified(function() e = start("Goal: in yolo", nil, vim.tbl_extend("force", ACP, { mode = "yolo" })) end))
  eq(acp(), "initialize\nsession/new\nsession/prompt\n")
  assert(vim.tbl_contains(got, "▲ in yolo: the agent has no mode yolo: it runs in its own"), vim.inspect(got))
  clean()
end)

test("an ACP agent's options: each one it offers is set, the others warn", function()
  reset()
  vim.env.SEPAL_EDIT = "echo o > a.txt"
  local e
  local got = msgs(notified(function()
    e = start("Goal: low effort", nil, vim.tbl_extend("force", ACP, { options = { effort = "low", speed = "max" } }))
  end))
  eq(e.status, "ready", e.error)
  eq(acp(), "initialize\nsession/new\nsession/set_config_option low\nsession/prompt\n")
  assert(vim.tbl_contains(got, "▲ low effort: the agent doesn't take speed=max: it runs on its own"), vim.inspect(got))
  clean()
end)

test("an ACP agent that refuses a model or mode request keeps its own and warns", function()
  reset()
  vim.env.SEPAL_EDIT = "echo m > a.txt"
  vim.env.SEPAL_ACP_REFUSE = "session/set_config_option"
  local e
  local got = msgs(notified(function()
    e = start("Goal: refused haiku", nil, vim.tbl_extend("force", ACP, { model = "haiku" }))
    eq({ e.status, e.model }, { "ready", "claude-opus-5-5[1m]" })
    eq(acp(), "initialize\nsession/new\nsession/set_config_option haiku\nsession/prompt\n")
  end))
  assert(vim.tbl_contains(got, "▲ refused haiku: the agent has no model haiku: it runs on claude-opus-5-5[1m]"), vim.inspect(got))
  reset()
  vim.env.SEPAL_EDIT = "echo n > a.txt"
  vim.env.SEPAL_ACP_REFUSE = "session/set_mode"
  got = msgs(notified(function()
    e = start("Goal: refused mode", nil, vim.tbl_extend("force", ACP, { mode = "acceptEdits" }))
    eq({ e.status, e.model }, { "ready", "claude-opus-5-5[1m]" })
    eq(acp(), "initialize\nsession/new\nsession/set_mode acceptEdits\nsession/prompt\n")
  end))
  assert(vim.tbl_contains(got, "▲ refused mode: the agent has no mode acceptEdits: it runs in its own"), vim.inspect(got))
  clean()
end)

test("a split model + thought_level ACP agent (agy) matches aliases, :level, and availableModels ids", function()
  reset()
  vim.env.SEPAL_ACP_SPLIT = "1"
  vim.env.SEPAL_EDIT = "echo s > a.txt"
  -- helium:high already matches currentValue (gemini-helium / high): no redundant set_config_option
  local e
  local got = msgs(notified(function() e = start("Goal: current split", nil, vim.tbl_extend("force", ACP, { model = "helium:high" })) end))
  eq({ e.status, e.model }, { "ready", "gemini-helium:high" })
  eq(acp(), "initialize\nsession/new\nsession/prompt\n")
  eq(vim.tbl_filter(function(m) return m:find("no model", 1, true) end, got), {})
  -- full availableModels id switches model and thought_level
  reset()
  vim.env.SEPAL_ACP_SPLIT, vim.env.SEPAL_EDIT = "1", "echo s2 > a.txt"
  got = msgs(notified(function() e = start("Goal: hydrogen id", nil, vim.tbl_extend("force", ACP, { model = "gemini-4-hydrogen-low" })) end))
  eq({ e.status, e.model }, { "ready", "gemini-4-hydrogen:low" })
  eq(acp(), "initialize\nsession/new\nsession/set_config_option gemini-4-hydrogen\nsession/set_config_option low\nsession/prompt\n")
  eq(vim.tbl_filter(function(m) return m:find("no model", 1, true) end, got), {})
  -- explicit options.thought_level overrides :level and avoids a duplicate request
  reset()
  vim.env.SEPAL_ACP_SPLIT, vim.env.SEPAL_EDIT = "1", "echo s3 > a.txt"
  got = msgs(notified(function()
    e = start("Goal: override think", nil, vim.tbl_extend("force", ACP, { model = "hydrogen:xhigh", options = { thought_level = "low" } }))
  end))
  eq({ e.status, e.model }, { "ready", "gemini-4-hydrogen:low" })
  eq(acp(), "initialize\nsession/new\nsession/set_config_option gemini-4-hydrogen\nsession/set_config_option low\nsession/prompt\n")
  eq(vim.tbl_filter(function(m) return m:find("no model", 1, true) end, got), {})
  -- refused thought_level warns about the option, not the model
  reset()
  vim.env.SEPAL_ACP_SPLIT, vim.env.SEPAL_ACP_REFUSE_OPT, vim.env.SEPAL_EDIT = "1", "thought_level", "echo s4 > a.txt"
  got = msgs(notified(function() e = start("Goal: refused think", nil, vim.tbl_extend("force", ACP, { model = "gemini-helium-low" })) end))
  eq({ e.status, e.model }, { "ready", "gemini-helium" })
  eq(acp(), "initialize\nsession/new\nsession/set_config_option low\nsession/prompt\n")
  assert(vim.tbl_contains(got, "▲ refused think: the agent doesn't take thought_level=low: it runs on its own"), vim.inspect(got))
  eq(vim.tbl_filter(function(m) return m:find("no model", 1, true) end, got), {})
  -- mode = accept-edits skips nothing when currentModeId is default; unknown :level warns
  reset()
  vim.env.SEPAL_ACP_SPLIT, vim.env.SEPAL_ACP_REFUSE_OPT, vim.env.SEPAL_EDIT = "1", nil, "echo s5 > a.txt"
  got = msgs(notified(function()
    e = start("Goal: bad think", nil, vim.tbl_extend("force", ACP, { model = "helium:bogus", mode = "accept-edits" }))
  end))
  eq({ e.status, e.model }, { "ready", "gemini-helium" })
  eq(acp(), "initialize\nsession/new\nsession/set_mode accept-edits\nsession/prompt\n")
  assert(vim.tbl_contains(got, "▲ bad think: the agent has no model helium:bogus: it runs on gemini-helium"), vim.inspect(got))
  vim.env.SEPAL_ACP_SPLIT = nil
  clean()
end)

test("an ACP agent on another protocol version is an error that says so", function()
  reset()
  vim.env.SEPAL_ACP_VERSION = "2"
  local e = start("Goal: too new")
  eq(e.status, "error")
  assert(e.error:find("the agent speaks ACP 2, sepal 1", 1, true), e.error)
  clean()
end)

test("a term agent: its prompt pasted in (bracketed), its turn over when it's quiet at its prompt", function()
  reset()
  local fake = vim.fs.joinpath(T, "bin", "tui")
  -- a TUI reads a bracketed paste as one prompt: accumulate lines to its ESC[201~, strip the markers
  put(fake, [[#!/bin/sh
esc=$(printf '\033')
printf 'fake tui\n> '
while :; do
  acc=""
  while :; do
    IFS= read -r line || exit 0
    acc="${acc:+$acc
}$line"
    case "$line" in *"${esc}[201~"*) break ;; esac
  done
  printf '%s\n--\n' "$(printf '%s' "$acc" | sed "s/${esc}\[20[01]~//g")" >> "$SEPAL_T/prompts"
  sleep 0.3
  [ -n "$SEPAL_EDIT" ] && sh -c "$SEPAL_EDIT"
  mkdir -p .sepal && printf 'Typed it.\n- one\n' > .sepal/result.md
  printf 'working\ndone\n> '
done]])
  vim.uv.fs_chmod(fake, 493)
  vim.env.SEPAL_EDIT = "echo term > a.txt"
  local e = start("Goal: in a terminal", nil, { name = "tui", transport = "term", cmd = { fake }, idle_ms = 200 })
  eq(e.status, "ready", e.error)
  eq(e.summary, "Typed it.")
  eq(e.assumptions, { "one" })
  local p = prompts()
  assert(p:find("^Goal: in a terminal"), p)
  assert(p:find("How to work on this", 1, true), p) -- sepal's notes: the whole prompt in one paste
  eq(select(2, p:gsub("\n%-%-\n", "")), 1) -- logged once, as one turn
  clean()
end)

test("a swarm task after another starts once that one lands, from your work tree with its changes", function()
  clean(); reset()
  local wt = vim.fs.joinpath(T, "contract-after")
  vim.fn.mkdir(wt .. "/.sepal", "p")
  put(wt .. "/.sepal/plan.json", '[{"goal":"one"},{"goal":"two","after":[1,2,3,"x"]},{"goal":"three","after":[0,1,2,1.5,3,4,"x"]}]')
  eq(vim.tbl_map(function(p) return p.after or false end, require("sepal.contract").read_plan(wt)), { false, { 1 }, { 1, 2 } })
  local e = agent._entry("Goal: b then c", work, "auto", "orchestrate")
  e.status, e.check = "planned", nil
  e.plan = { { title = "add b", task = "Goal: add b" }, { title = "add c", task = "Goal: add c\nDone when: test -f b.txt", after = { 1 } } }
  vim.env.SEPAL_EDIT = [[if [ -f b.txt ]; then echo c > c.txt; else echo b > b.txt; fi]]
  local got = msgs(notified(function() agent.swarm(e); idle() end))
  eq(got[1], "swarm: b then c · 2 tasks: 2 default started, 1 after them")
  assert(vim.tbl_contains(got, "swarm: b then c · add b landed, 1 task started"), vim.inspect(got))
  eq({ file("b.txt"), file("c.txt") }, { "b\n", "c\n" })
  local b, c = inbox.find(work, e.swarm[1]), inbox.find(work, e.swarm[2])
  eq({ b.status, c.status, c.checked }, { "landed", "landed", true })
  assert(prompts():find("it starts once tasks 1 have landed", 1, true), prompts())
  clean()
end)

test("once all of a swarm's tasks land, its check runs once on them together: a failure needs you", function()
  clean(); reset()
  local e = agent._entry("Goal: two outs", work, "auto", "orchestrate")
  -- each task adds a file to out/: alone each passes, together they don't
  e.status, e.check = "planned", [[n=$(ls out | wc -l); echo "$n in out"; test $n -le 1]]
  e.plan = { { title = "one", task = "Goal: one" }, { title = "two", task = "Goal: two" } }
  vim.env.SEPAL_EDIT = [[mkdir -p out && touch "out/$(basename "$PWD")"]]
  notified(function() agent.swarm(e); idle() end)
  local a, b = inbox.find(work, e.swarm[1]), inbox.find(work, e.swarm[2])
  eq({ a.status, a.checked, b.status, b.checked }, { "landed", true, "landed", true })
  eq({ e.status, e.checked, vim.trim(e.check_out) }, { "needs", false, "2 in out" })
  assert(e.why:find("fails on all its tasks together", 1, true), e.why)
  eq(#inbox.list(work), 3) -- no agent to fix it
  eq(#vim.fn.readdir(vim.fs.joinpath(work, "out")), 2) -- nothing undone
  clean()
end)

test("with models.verify a landed swarm is verified by itself: a rejected task needs you, an ok doesn't outvote a failed check", function()
  clean(); reset()
  local C = sepal.config()
  local models = C.models
  C.models = vim.tbl_extend("force", models or {}, { verify = "haiku" })
  local e = agent._entry("Goal: two files", work, "auto", "orchestrate")
  e.status, e.check = "planned", "true"
  e.plan = { { title = "one", task = "Goal: one" }, { title = "two", task = "Goal: two" } }
  vim.env.SEPAL_EDIT = [[echo x > "$(basename "$PWD").txt"]]
  vim.env.SEPAL_ACP_VERDICT = '{"tasks":[{"id":1,"ok":true},{"id":2,"ok":false,"ask":"redo it"}]}'
  notified(function() agent.swarm(e); idle() end)
  eq({ e.status, e.checked, e.verifying, e.verdict }, { "needs", true, nil, "1. ok\n2. ✘ redo it" })
  assert(e.why:find("not ok: task 2", 1, true), e.why)
  assert(prompts():find("weakened a test or a check", 1, true), prompts())
  -- v again: now it passes both, so the swarm is over
  vim.env.SEPAL_ACP_VERDICT = '{"tasks":[{"id":1,"ok":true},{"id":2,"ok":true}]}'
  notified(function() agent.verify(e); idle() end)
  eq({ e.status, e.why }, { "swarmed", nil })
  e.checked = false
  notified(function() agent.verify(e); idle() end)
  eq(e.status, "needs")
  assert(e.why:find("fails on all its tasks together", 1, true), e.why)
  -- no check: the verify still looks
  e.check, e.checked, e.verdict = nil, nil, nil
  notified(function() agent.check_swarm(e); idle() end)
  eq({ e.status, e.verdict }, { "swarmed", "1. ok\n2. ok" })
  C.models = models
  clean()
end)

test("o shows a swarm's plan as a graph: a column per step, separable tasks side by side", function()
  clean(); reset()
  local e = agent._entry("Goal: a graph", work, "manual", "orchestrate")
  e.status, e.model = "planned", "sonnet"
  e.plan = { { title = "add b", task = "Goal: add b" }, { title = "add d", model = "opus", task = "Goal: add d" },
    { title = "add c", task = "Goal: add c from a and b", after = { 1, 2 } } }
  local tabs = #vim.api.nvim_list_tabpages()
  local b = agent.open(e) -- o: not the planner's chat
  local text = table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false), "\n")
  assert(text:find("2 separable, 1 after others", 1, true), text)
  local row = vim.iter(vim.api.nvim_buf_get_lines(b, 0, -1, false)):find(function(l) return l:find("default · planned", 1, true) and l:find("──▶", 1, true) end)
  assert(row and row:find("│ ◇ default · planned.-│ ──▶ │ ◇ default · planned"), text) -- add c beside add b, after it
  assert(text:find("✻ opus · planned", 1, true) and text:find("after 1, 2", 1, true), text)
  assert(text:find("╭─ 3 · add c", 1, true) and not text:find("Goal:", 1, true), text) -- its title on top, what it does inside
  assert(text:find("│ ✻ sonnet · planned", 1, true) and text:find("┬", 1, true), text) -- the planner's box, its model
  assert(row:find("^%s*├─▶│ ◇ default") and text:find("╰─▶│ ✻ opus · planned", 1, true), text) -- its rail into each first-column task
  -- the model and the status stand out from their box
  local hl = {}
  for _, m in ipairs(vim.api.nvim_buf_get_extmarks(b, -1, 0, -1, { details = true })) do
    local l = vim.api.nvim_buf_get_lines(b, m[2], m[2] + 1, false)[1]
    hl[l:sub(m[3] + 1, m[4].end_col)] = m[4].hl_group
  end
  eq(hl.opus, "SepalClaude"); eq(hl.sonnet, "SepalClaude"); eq(hl.planned, "SepalReady")
  -- not drawn while its tab is hidden, nor when nothing it shows changed; up to date once you're back
  local tick = vim.api.nvim_buf_get_changedtick(b)
  inbox.render()
  vim.cmd.tabnew()
  e.status = "swarmed"
  inbox.render()
  eq(vim.api.nvim_buf_get_changedtick(b), tick)
  vim.cmd.tabclose()
  assert(table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false), "\n"):find("sonnet · swarmed", 1, true), "stale graph")
  vim.cmd("normal q")
  eq(#vim.api.nvim_list_tabpages(), tabs)
  clean()
end)

test("format runs on the files a turn changed, not on those that weren't formatted before, and its work lands", function()
  clean(); reset()
  -- a "formatter": upper case. OLD.txt was formatted before the task, a.txt wasn't
  put("OLD.txt", "ONE\n")
  local head = vim.trim(sh("git rev-parse HEAD").stdout)
  sh("git add OLD.txt && git -c user.name=t -c user.email=t@t commit -qm old")
  sepal.config().format = [[f() { for x; do echo "$x" >> "$SEPAL_T/formatted"; tr a-z A-Z < "$x" > "$x.tmp" && cat "$x.tmp" > "$x"; rm "$x.tmp"; done; return 1; }; f]]
  vim.env.SEPAL_EDIT = "echo two >> OLD.txt; echo mine >> a.txt; echo new > ./-n.txt; git rm -q --cached a.txt; ln -s a.txt link"
  vim.env.SEPAL_FIX = "echo three >> OLD.txt"
  local before = file("a.txt")
  local got = msgs(notified(function() send({ "Goal: x", "Done when: grep -q THREE OLD.txt" }); idle() end))
  local e = newest()
  eq({ e.status, e.in_check, e.attempts }, { "landed", nil, 1 }, table.concat(got, "\n"))
  eq({ file("OLD.txt"), file("a.txt"), file("-n.txt") }, { "ONE\nTWO\nTHREE\n", before .. "mine\n", "NEW\n" })
  assert(not (read(T .. "/formatted") or ""):find("link", 1, true), "a symlink was formatted")
  eq(e.format_left, "format left 1 file alone: not formatted before the task") -- a.txt
  local b = agent.graph(e)
  assert(table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false), "\n"):find("format left 1 file alone", 1, true), "the graph doesn't say it")
  vim.cmd("normal q")
  inbox.open(work)
  assert(table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n"):find("format left 1 file alone", 1, true), "the inbox doesn't say it")
  local pr = prompts()
  assert(pr:find("on the files you changed when you end: don't format them yourself", 1, true) and pr:find("read one again before you edit it", 1, true), pr)
  os.remove(T .. "/formatted")
  -- no command: a warning, the task goes on
  clean(); reset()
  sepal.config().format = "no-such-formatter"
  vim.env.SEPAL_EDIT = "echo two >> OLD.txt"
  local git = require("sepal.git")
  local save, saves = git.result, 0
  git.result = function(...) saves = saves + 1; return save(...) end
  got = table.concat(msgs(notified(function() send({ "Goal: x" }); idle() end)), "\n")
  git.result = save
  eq(saves, 1, "saved again though format changed nothing")
  assert(got:find("format: `no-such-formatter` can't run", 1, true), got)
  eq({ newest().status, file("OLD.txt") }, { "landed", "ONE\ntwo\n" })
  sepal.config().format = nil
  clean()
  sh("git reset -q --hard " .. head)
end)

test(":SepalConfig suggests both, only :w opts into each repo's own formatters on their language's files; format = false: none", function()
  clean(); reset()
  local bin, path = T .. "/fmtbin", vim.env.PATH
  vim.fn.mkdir(bin, "p")
  for name, word in pairs({ stylua = "LUA", gofmt = "GO" }) do
    vim.fn.writefile({ "#!/bin/sh", 'for f; do case "$f" in -w) ;; *) echo ' .. word .. ' >> "$f" ;; esac; done' }, bin .. "/" .. name)
    vim.uv.fs_chmod(bin .. "/" .. name, 493)
  end
  vim.env.PATH = bin .. ":" .. path
  put("stylua.toml", ""); put("go.mod", "module x\n")
  vim.cmd("SepalConfig")
  eq(vim.api.nvim_buf_get_lines(0, 0, -1, false), { "Format: auto", "Done when: go test ./..." })
  eq(file("AGENTS.md"), nil)
  eq(require("sepal.formatters").list(work), {})
  eq(sepal.find_check(work), nil)
  vim.cmd("wq")
  eq(file("AGENTS.md"), "- Format files: `auto`\n- Tests: `go test ./...`\n")
  sepal.task()
  eq(vim.api.nvim_buf_get_lines(task_buf(), 2, 3, false), { "Done when: go test ./..." })
  local top = vim.inspect(vim.api.nvim_buf_get_extmarks(task_buf(), vim.api.nvim_create_namespace("sepal.keys"), 0, -1, { details = true }))
  assert(top:find("formats with stylua, gofmt", 1, true), top)
  vim.api.nvim_feedkeys(vim.keycode("<c-c><c-k>"), "tx", false)
  vim.env.SEPAL_EDIT = "echo l > x.lua; echo g > y.go; echo t > z.txt"
  notified(function() send({ "Goal: x" }); idle() end)
  eq({ newest().status, file("x.lua"), file("y.go"), file("z.txt") }, { "landed", "l\nLUA\n", "g\nGO\n", "t\n" })
  assert(prompts():find("sepal runs `stylua, gofmt` on the files you changed", 1, true), prompts())
  local list = require("sepal.formatters").list
  local function names() return require("sepal.formatters").names(list(work)) end
  put("AGENTS.md", "- Format: `make format`\n") -- for the whole repo: not that one
  eq(names(), nil)
  put("AGENTS.md", "- Format files: `mine --write`\n")
  eq(list(work), { { name = "mine --write", cmd = "mine --write" } })
  sepal.config().format = false
  eq(names(), nil)
  vim.env.PATH = path
  clean()
end)

test("a sepal tab: nvim's tabline without its X, given back once the tab is closed", function()
  local old = vim.o.tabline
  vim.o.tabline = ""
  sepal.tabnew()
  vim.api.nvim_buf_set_name(0, "sepal://1/a/100%x.lua")
  local line = vim.api.nvim_eval_statusline(sepal.tabline(), { use_tabline = true }).str
  assert(line:find("s//1/a/100%x.lua", 1, true) and not line:find("X", 1, true), line)
  assert(vim.o.tabline:find("sepal", 1, true), "nvim's tabline is still there")
  vim.cmd.tabclose()
  eq(vim.o.tabline, "")
  vim.o.tabline = "mine"
  sepal.tabnew()
  eq(vim.o.tabline, "mine", "the user's own tabline was replaced")
  vim.cmd.tabclose()
  vim.o.tabline = old
end)
test("x while it formats keeps the agent's work; c formats and checks it, no agent; O shows each stage", function()
  clean(); reset()
  local gate = T .. "/format-gate"
  os.remove(gate)
  sepal.config().format = [[f() { while [ ! -f "$SEPAL_T/format-gate" ]; do sleep 0.01; done; for x; do echo formatted >> "$x"; done; }; f]]
  vim.env.SEPAL_EDIT = "echo new > c.txt"
  notified(function() send({ "Goal: slow format", "Done when: grep -q formatted c.txt" }, "<c-c><c-w>") end)
  local e = newest()
  local b = agent.graph(e)
  local function graph() return table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false), "\n") end
  assert(vim.wait(5000, function() return e.status == "formatting" end, 10), "never formatted")
  vim.fn.win_gotoid(vim.fn.win_findbuf(b)[1]) -- the draft, closing, went back to its own tab
  local text = graph() -- redrawn by itself
  assert(text:find("├─▶ ✔ ran ", 1, true) and text:find("├─▶ ⋯ formatting", 1, true) and text:find("├─▶ ○ check ", 1, true)
    and text:find("╰─▶ ○ ready", 1, true), text)
  notified(function() agent.stop(e); idle() end)
  eq({ e.status, e.in_check, e.result ~= nil }, { "stopped", "formatting", true })
  assert(graph():find("├─▶ ◌ formatting +stopped"), graph())
  reset()
  put(gate, "")
  notified(function() agent.resume(e); idle() end)
  eq({ e.status, e.in_check, read(T .. "/prompts") }, { "ready", nil, nil })
  eq(sh("git show " .. e.result .. ":c.txt").stdout, "new\nformatted\n")
  assert(graph():find("├─▶ ✔ formatted ", 1, true) and graph():find("├─▶ ✔ checked ", 1, true) and graph():find("╰─▶ ● ready +1 file %+2 −0"), graph())
  vim.cmd("normal q")
  sepal.config().format = nil
  os.remove(gate)
  -- no format, no check: only the stages it has; a question ends answered
  e = { id = "g", root = work, title = "g", status = "answered", kind = "btw" }
  b = agent.graph(e)
  text = graph()
  assert(text:find("├─▶ ✔ ran ", 1, true) and text:find("╰─▶ ◆ answered", 1, true) and not text:find("check", 1, true), text)
  -- what the agent is running, however long, doesn't move it
  local function left() return graph():match("\n( *)╰─▶") end
  local before = left()
  e.status, e.activity = "running", ("a long command "):rep(20)
  require("sepal.swarm").redraw()
  assert(graph():find("a long command", 1, true) and graph():find("╰─▶ ○ answer ", 1, true), graph())
  eq(left(), before)
  vim.cmd("normal q")
  clean()
end)

test("tournament: only <c-c><c-n> runs a best of n, a failed check retries; the fewest changed lines win", function()
  clean(); reset()
  sepal.config().tournament = { "opus", "sonnet" }
  vim.fn.delete(T .. "/won")
  -- a failed check retries, it never starts one by itself
  vim.env.SEPAL_EDIT = [[if grep -q broken a.txt; then echo fixed > a.txt; else echo broken > a.txt; fi]]
  local got = msgs(notified(function()
    send({ "Goal: fix it", "Done when: grep -q fixed a.txt" })
    assert(vim.wait(10000, function() return newest().status == "landed" end, 10), "it never landed")
    idle()
  end))
  local all = table.concat(got, "\n")
  assert(not all:find("best of", 1, true), all)
  eq({ #inbox.list(work), newest().attempts }, { 1, 1 })
  -- <c-c><c-n>: a best of n; the winner lands like it was sent
  -- (set -C, not mkdir: uutils 0.10's, Ubuntu 26.04's, lets two at once both make it)
  clean(); reset()
  vim.env.SEPAL_EDIT = [[if (set -C; : > "$SEPAL_T/won") 2>/dev/null; then echo x > b.txt; else printf 'x\ny\n' > b.txt; fi]]
  got = run({ "Goal: add b" }, "<c-c><c-n>")
  eq(got[1], "best of 2: add b · the fewest changed lines win")
  eq(got[#got], "landed: add b · 1 file +1 −0\n· kept the old API\n· no new deps")
  eq(file("b.txt"), "x\n")
  eq({ #inbox.list(work), newest().bout }, { 1, nil })
  assert(acp():find("set_config_option opus", 1, true) and acp():find("set_config_option sonnet", 1, true), acp())
  -- weighed first: fewer changed lines with a hunk the check passes without lose
  clean(); reset()
  vim.fn.delete(T .. "/won")
  vim.env.SEPAL_EDIT = [[if (set -C; : > "$SEPAL_T/won") 2>/dev/null; then echo x > b.txt; echo junk > c.txt; else printf 'x\ny\ny\n' > b.txt; fi]]
  got = msgs(notified(function()
    send({ "Goal: add b", "Done when: grep -q x b.txt" }, "<c-c><c-n>")
    assert(vim.wait(10000, function() return newest() and newest().status == "landed" end, 10), "it never landed")
    idle()
  end))
  all = table.concat(got, "\n")
  assert(all:find("wins with +3 −0, 0 hunks the check doesn't need", 1, true), all)
  eq({ file("b.txt"), vim.uv.fs_stat(vim.fs.joinpath(work, "c.txt")) ~= nil }, { "x\ny\ny\n", false })
  sepal.config().tournament = nil
  vim.fn.delete(T .. "/won")
  clean()
end)

test("escalate: a check that still fails reruns once on the stronger model, from scratch", function()
  clean(); reset()
  sepal.config().escalate = "sonnet"
  vim.fn.delete(T .. "/n"); vim.fn.delete(T .. "/dirty")
  -- tries 1 and 2 break it, the third (escalated) fixes it and must start without their changes
  vim.env.SEPAL_EDIT = [[n=$(cat "$SEPAL_T/n" 2>/dev/null || echo 0); n=$((n+1)); echo $n > "$SEPAL_T/n"; ]]
    .. [[if [ $n -ge 3 ]; then grep -q broken a.txt && touch "$SEPAL_T/dirty"; echo fixed > a.txt; else echo broken > a.txt; fi]]
  local got = msgs(notified(function()
    send({ "Goal: fix it", "Done when: grep -q fixed a.txt" })
    assert(vim.wait(10000, function() return newest().status == "landed" end, 10), "it never landed")
    idle()
  end))
  local all = table.concat(got, "\n")
  assert(all:find("escalated to sonnet", 1, true), all)
  eq(file("a.txt"), "fixed\n")
  eq(vim.uv.fs_stat(T .. "/dirty"), nil)
  local x = newest().escalated
  eq({ x.first.attempts, x.second.attempts, x.total.attempts }, { 2, 1, 3 })
  assert(prompts():find("after another agent's try (not in your worktree)", 1, true), prompts())
  -- already on it (the fake runs claude-opus-5-5[1m], "opus" to escalate): it fails, no escalation
  clean(); reset()
  sepal.config().escalate = "opus"
  vim.env.SEPAL_EDIT = [[echo broken > a.txt]]
  all = table.concat(msgs(notified(function()
    send({ "Goal: fix it", "Done when: grep -q fixed a.txt" })
    assert(vim.wait(10000, function() return newest().status == "failed" end, 10), "it never failed")
    idle()
  end)), "\n")
  assert(not all:find("escalated", 1, true) and newest().escalated == nil, all)
  sepal.config().escalate = nil
  clean()
end)

test("README and doc/sepal.txt list every option with its default", function()
  local function opts(text, from) -- key -> default of each `  key = default,` line in the block after `from`
    local o, keys = {}, {}
    local block = text:match(vim.pesc(from) .. "\n(.-)\n%s*}%)?\n")
    for l in block:gmatch("[^\n]+") do
      local k, v = l:match("^%s+([%w_]+) = (.-),%s*%-%-")
      if not k then k, v = l:match("^%s+([%w_]+) = (.-),%s*$") end
      if k then o[k] = v; keys[#keys + 1] = k end
    end
    return o, keys
  end
  local src, order = opts(read(REPO .. "/" .. "lua/sepal/init.lua"), "local C = {")
  for _, f in ipairs({ "README.md", "doc/sepal.txt" }) do
    local o, keys = opts(read(REPO .. "/" .. f), 'require("sepal").setup({')
    eq(keys, order, f .. " lists other options than lua/sepal/init.lua")
    for k, v in pairs(src) do
      -- tables and expressions are written for the reader; literals must match
      if v:match('^[%w"%.%-]+$') then eq(o[k], v, f .. ": " .. k) end
    end
  end
end)

test("mcp outline: caps long files and maps docs without definitions", function()
  local mcp = require("sepal.transport.mcp")
  local lua = "outline250.lua"
  mcp.cwd = work
  local ls = {}
  for i = 1, 250 do ls[i] = ("local function f%d() return %d end"):format(i, i) end
  vim.fn.writefile(ls, work .. "/" .. lua)
  local out = mcp.outline(work .. "/" .. lua) -- answered by its short path
  eq(out:find(lua .. ": 250 lines\n", 1, true), 1)
  eq(out:find("\n200: local function f200() return 200 end\n", 1, true) ~= nil, true)
  eq(out:find("\n201: ", 1, true), nil)
  eq(out:find("\n… 50 more definitions: outline_file " .. lua .. ":201 for them", 1, true) ~= nil, true)
  local rest = mcp.outline(lua .. ":201")
  eq(rest:find(lua .. ": 250 lines\n201: local function f201() return 201 end\n", 1, true), 1)
  eq(rest:find("\n250: local function f250() return 250 end", 1, true) ~= nil, true)
  eq(rest:find("\n1: local function f1()", 1, true), nil)
  eq(rest:find("more definitions", 1, true), nil)
  local bytes = mcp.BYTES
  mcp.BYTES = 2 * #lua + 450
  local page = mcp.outline(lua)
  mcp.BYTES = bytes
  local nextrow = tonumber(page:match(":(%d+) for them$"))
  eq(page:find("\n" .. (nextrow - 1) .. ": local function", 1, true) ~= nil, true)
  eq(mcp.outline(lua .. ":" .. nextrow):match("\n(%d+):"), tostring(nextrow))
  local md = "outline130.md"
  local ms = { "# Title", "text", "```", "# x", "```" }
  for i = 6, 129 do ms[i] = "line " .. i end
  ms[130] = "## Later"
  vim.fn.writefile(ms, work .. "/" .. md)
  local mo = mcp.outline(md)
  eq(mo:find(md .. ": 130 lines\n1: # Title\n", 1, true), 1)
  eq(mo:find("\n130: ## Later", 1, true) ~= nil, true)
  eq(mo:find("\n4: # x", 1, true), nil)
  local txt = "outline125.txt"
  local ts = {}
  for i = 1, 125 do ts[i] = "text" end
  ts[3], ts[100] = "3. SETUP   *sepal-setup*", "*sepal-top* something"
  vim.fn.writefile(ts, work .. "/" .. txt)
  eq(mcp.outline(txt), txt .. ": 125 lines\n3: 3. SETUP   *sepal-setup*\n100: *sepal-top* something")
  for _, p in ipairs({ lua, md, txt }) do vim.fn.delete(work .. "/" .. p) end
end)

test("a feat's notes say how much to test and how long it has", function()
  local notes = require("sepal.contract").notes
  local function has(e, s) return notes(e):find(s, 1, true) ~= nil end
  eq({ has({}, "Run the tests for what you changed"), has({ check = "make" }, "Run the tests for what you changed") }, { true, false })
  eq(has({}, "minutes, then sepal stops you"), false)
  sepal.config().timeout = 30
  local ok = has({}, "You have 30 minutes")
  sepal.config().timeout = nil
  eq(ok, true)
end)

test("edits skip search tools and their prompt, read-only runs keep read tools only, unless $SEPAL_MCP_TOOLS names them", function()
  local acp, notes = require("sepal.transport.acp"), require("sepal.contract").notes
  local function told(kind, model, env, cmd)
    return notes({ kind = kind, agent = { cmd = cmd or { "claude-agent-acp" }, model = model, env = env } }):find("Prefer the sepal tools", 1, true) ~= nil
  end
  eq({ told(nil, "opus"), told("auto", "anthropic/Claude-Opus-5-6:high"), told(nil, "fable"), told("auto", "helium:low"), told(nil) },
    { false, false, false, false, false })
  eq({ told("btw", "opus"), told("guide", "sonnet"), told("orchestrate"), told(nil, "opus", { SEPAL_MCP_TOOLS = "search_code" }) },
    { true, true, true, true })
  assert(notes({ kind = "btw", agent = { cmd = { "agy", "acp" } } }):find("skip schema files", 1, true))
  eq(notes({ kind = "btw", agent = { cmd = { "claude-agent-acp" } } }):find("review_changes", 1, true), nil)
  assert(notes({ kind = nil, agent = { cmd = { "claude-agent-acp" }, env = { SEPAL_MCP_TOOLS = "review_changes" } } }):find("review_changes", 1, true))
  eq(acp.servers(work, nil, true), {})
  eq(acp.servers(work, "/s", true)[1].env[3], { name = "SEPAL_MCP_TOOLS", value = "delegate" })
  eq(acp.servers(work, nil, false, true)[1].env[2], { name = "SEPAL_MCP_READONLY", value = "1" })
  clean(); reset()
  start("Goal: anything", nil, vim.tbl_extend("force", ACP, { model = "deepseek" }))
  eq(read(T .. "/mcp"), nil)
  eq(prompts():find("Prefer the sepal tools", 1, true), nil)
  reset()
  start("Goal: anything", nil, vim.tbl_extend("force", ACP, { env = { SEPAL_MCP_TOOLS = "search_code" } }))
  eq(vim.trim(read(T .. "/mcp") or ""), "sepal")
  assert(prompts():find("Prefer the sepal tools", 1, true))
  clean(); reset()
end)

test("mcp delegate: only n auto gets the tool, not f feat, regardless of landing mode", function()
  for _, k in ipairs({ "f", "n" }) do
    clean(); reset()
    vim.env.SEPAL_ACP_DELEGATE = '{"task":"look around"}'
    key(k)
    sepal.pick()
    eq(vim.b[task_buf()].sepal_kind, k == "n" and "auto" or "implement")
    run({ "Goal: test delegation" }, k == "n" and "<c-c><c-w>" or "<c-c><c-c>")
    eq(newest().kind, k == "n" and "auto" or nil)
    eq(read(T .. "/delegated") ~= nil, k == "n", prompts())
  end
  clean(); reset()
end)

test("mcp delegate: fresh context, current files, only requested edits join the parent's check and land", function()
  for _, edit in ipairs({ false, true }) do
    clean(); reset()
    vim.env.SEPAL_ACP_DELEGATE = vim.json.encode({ task = "look at parent", edit = edit or nil })
    vim.env.SEPAL_EDIT = "if test -f parent; then cp parent child; else echo hello > parent; fi"
    vim.env.SEPAL_USAGE = '{"used":100,"cost":{"amount":0.25,"currency":"USD"}}'
    local check = edit and "grep -q hello child" or "test ! -e child"
    local e = start("Goal: private goal\nDone when: " .. check, "auto")
    local result = vim.json.decode(assert(read(T .. "/delegated"))).result
    eq(result.isError, false, vim.inspect(result))
    eq(result.content[1].text:find("Did it.", 1, true) ~= nil, true)
    eq({ e.status, e.checked, e.cost, e.stat.files, #inbox.list(work) }, { "ready", true, 0.5, edit and 2 or 1, 1 })
    eq({ file("child"), file("parent") }, {})
    local child = assert(prompts():match("\n%-%-\n(look at parent.*)"), prompts())
    eq(child:find("private goal", 1, true), nil)
    assert(child:find("No delegation", 1, true), child)
    eq(#vim.split(vim.trim(read(T .. "/cwd")), "\n"), 2)
    notified(function() agent.land(e); settled() end)
    eq({ file("parent"), file("child") }, { "hello\n", edit and "hello\n" or nil })
  end
  clean(); reset()
  vim.env.SEPAL_ACP_DELEGATE = '{"task":"no recursion"}'
  start("a question", "btw")
  eq(read(T .. "/delegated"), nil)
  clean(); reset()
end)

test("mcp swarm: three agents by difficulty, hard sees both parallel edits, one check", function()
  clean(); reset()
  local c = sepal.config()
  local agents, max = c.agents, c.max_running
  c.models.delegate = { easy = "d", medium = "s", hard = "o" }
  c.agents = {
    { cmd = FAKE, model = "haiku", key = "d", env = { SEPAL_HOLD = "1", SEPAL_EDIT = "echo easy > one.part" } },
    { cmd = FAKE, model = "sonnet", key = "s", env = { SEPAL_HOLD = "1", SEPAL_EDIT = "echo medium > two.part" } },
    { cmd = FAKE, model = "opus", key = "o", env = { SEPAL_EDIT = "cat *.part > combined" } },
  }
  c.max_running = 2
  vim.env.SEPAL_ACP_DELEGATE = vim.json.encode({ tasks = {
    { task = "one", difficulty = "easy", edit = true }, { task = "two", difficulty = "medium", edit = true },
    { task = "join", difficulty = "hard", after = { 1, 2 }, edit = true },
  } })
  local e = assert(agent.start("Goal: split it\nDone when: grep -qx easy combined && grep -qx medium combined", work, "manual", error, "auto", ACP))
  local dirs, board, after
  local parallel = vim.wait(5000, function()
    dirs = vim.split(vim.trim(read(T .. "/cwd") or ""), "\n")
    return #dirs == 3
  end, 10)
  if parallel then
    vim.cmd("Sepal panel")
    board = table.concat(panel_lines(), "\n")
    for i = 2, 3 do go({ id = vim.fs.basename(dirs[i]), title = "part" }) end
  else agent.stop(e) end
  idle()
  if parallel then
    vim.wait(5000, function() return e.subagents[1].stat and e.subagents[2].stat and e.subagents[3].stat ~= nil end, 10)
    inbox.render()
    after = table.concat(panel_lines(), "\n")
    vim.cmd("Sepal panel")
  end
  local plan = agent.plan("Plan:\n1. [easy] one\n2. [medium] two\n3. [hard] three")
  agent.known_models(plan)
  c.agents, c.max_running, c.models.delegate = agents, max, nil
  eq(parallel, true, prompts())
  eq({ plan[1].model, plan[2].model, plan[3].model }, { "haiku", "sonnet", "opus" })
  -- the panel nests the parts under the task: who works on each, and which go together or wait
  assert(board:find("├ 1 %S+ ✻ haiku%s+running\n[^\n]*│   in parallel · one\n[^\n]*├ 2 %S+ ✻ sonnet%s+running\n[^\n]*in parallel · two\n"
    .. "[^\n]*└ 3 %S+ ✻ opus%s+queued\n[^\n]*after 1, 2 · join"), board)
  assert(after:find("├ 1 %S+ ✻ haiku%s+done\n[^\n]*in parallel · one%.part %+1 −0\n[^\n]*├ 2 %S+ ✻ sonnet%s+done\n[^\n]*in parallel · two%.part %+1 −0\n"
    .. "[^\n]*└ 3 %S+ ✻ opus%s+done\n[^\n]*after 1, 2 · combined %+2 −0"), after)
  eq({ e.status, e.checked, e.stat.files, #inbox.list(work) }, { "ready", true, 3, 1 }, read(T .. "/delegated"))
  eq(select(2, acp():gsub("set_config_option haiku", "")), 1)
  eq(select(2, acp():gsub("set_config_option sonnet", "")), 1)
  eq(select(2, acp():gsub("set_config_option opus", "")), 1)
  local result = vim.json.decode(read(T .. "/delegated")).result
  eq({ result.isError, select(2, result.content[1].text:gsub("Applied changes", "")) }, { false, 3 })
  eq(file("combined"), nil)
  clean(); reset()
end)

test("mcp swarm: a part starts when what it needs ends, not when the others do; only final answers come back", function()
  clean(); reset()
  local c = sepal.config()
  local agents, max = c.agents, c.max_running
  c.max_running, c.models.delegate = 2, { easy = "d", hard = "o" }
  c.agents = { { cmd = FAKE, key = "d" }, { cmd = FAKE, key = "o", env = { SEPAL_HOLD = "1" } } }
  vim.env.SEPAL_ACP_SAY = ("narration "):rep(500)
  vim.env.SEPAL_ACP_DELEGATE = '{"tasks":[{"task":"quick"},{"task":"slow","difficulty":"hard"},{"task":"next","after":[1]}]}'
  local e = assert(agent.start("Goal: roll", work, "manual", error, "auto", vim.tbl_extend("force", ACP, { model = "opus" })))
  local rolled = vim.wait(5000, function() return prompts():find("\nnext\n", 1, true) ~= nil end, 10)
  local slow = prompts():find("\nslow\n", 1, true) ~= nil
  if rolled and slow then
    for _, dir in ipairs(vim.split(vim.trim(read(T .. "/cwd")), "\n")) do
      if dir:find("-sub-", 1, true) then io.open(T .. "/go-" .. vim.fs.basename(dir), "w"):close() end
    end
  else agent.stop(e) end
  idle()
  c.agents, c.max_running, c.models.delegate = agents, max, nil
  eq({ rolled, slow }, { true, true }, prompts())
  local r = vim.json.decode(read(T .. "/delegated")).result
  eq(r.isError, false, vim.inspect(r))
  eq(select(2, r.content[1].text:gsub("Did it%.", "")), 3)
  eq(r.content[1].text:find("narration", 1, true), nil)
  eq(select(2, acp():gsub("set_config_option opus", "")), 1) -- the parent's model isn't forced on a mapped agent
  clean(); reset()
end)

test("a swarm's task isn't told to delegate nor given the tool", function()
  local notes = require("sepal.contract").notes
  local parent = notes({ kind = "auto", agent = ACP })
  for _, rule in ipairs({ "Never launch your own subagents", "mcp__sepal__delegate", "If delegate is unavailable or fails" }) do
    assert(parent:find(rule, 1, true), parent)
  end
  for _, e in ipairs({ {}, { kind = "implement" }, { kind = "orchestrate" }, { kind = "btw" }, { kind = "guide" },
    { kind = "auto", agent = { cmd = "pi", transport = "term" } } }) do
    local prompt = notes(e)
    assert(prompt:find("Do not launch subagents", 1, true) and not prompt:find("mcp__sepal__delegate", 1, true), prompt)
  end
  clean(); reset()
  vim.env.SEPAL_ACP_DELEGATE = '{"task":"split again"}'
  local e = agent._entry("Do two things", work, "manual", "orchestrate", ACP)
  e.plan, e.status = { { title = "one", task = "Goal: one" }, { title = "two", task = "Goal: two" } }, "planned"
  agent.swarm(e)
  idle()
  eq(#e.swarm, 2)
  for _, id in ipairs(e.swarm) do eq(inbox.find(work, id).kind, nil) end
  eq(read(T .. "/delegated"), nil)
  eq(prompts():find("sepal's delegate", 1, true), nil)
  clean(); reset()
end)

test("worktrees a crash left behind for subagents go when their task is dropped or continued", function()
  local git = require("sepal.git")
  for _, how in ipairs({ "drop", "continue" }) do
    clean(); reset()
    vim.env.SEPAL_EDIT = "echo x > left"
    local e = start("Goal: crashed")
    local dir = vim.fs.joinpath(sepal.config().worktrees, inbox.key(work), e.id)
    local sub, other = dir .. "-sub-1", dir .. "0-sub-1"
    for _, d in ipairs({ sub, other }) do assert(git.run(work, { "worktree", "add", "--detach", d, e.base }).code == 0) end
    if how == "drop" then agent.drop_many({ e }) else agent.continue(e, "go on") end
    idle()
    eq({ vim.uv.fs_stat(sub), vim.uv.fs_stat(other) ~= nil }, { nil, true })
    eq(git.run(work, { "worktree", "list" }).stdout:find(sub .. " ", 1, true), nil)
    git.remove_worktree(work, other)
  end
  clean(); reset()
end)

test("mcp swarm: invalid dependencies start nothing, failures skip dependents without blocking other work", function()
  clean(); reset()
  vim.env.SEPAL_ACP_DELEGATE = '{"tasks":[{"task":"one"},{"task":"two","after":[2]}]}'
  start("Goal: invalid", "auto")
  local r = vim.json.decode(read(T .. "/delegated")).result
  eq({ r.isError, r.content[1].text, select(2, acp():gsub("session/new", "")) },
    { true, "task 2 can only follow earlier tasks", 1 })
  clean(); reset()
  local c = sepal.config()
  local agents, max = c.agents, c.max_running
  c.max_running, c.models.delegate = 1, { easy = "d", hard = "o" }
  c.agents = { { cmd = FAKE, key = "d", env = { SEPAL_FAIL = "quit" } },
    { cmd = FAKE, key = "o", env = { SEPAL_EDIT = "echo ok > other" } } }
  vim.env.SEPAL_ACP_DELEGATE = '{"tasks":[{"task":"failed"},{"task":"skipped","after":[1]},{"task":"independent","difficulty":"hard","edit":true}]}'
  local e = start("Goal: partial\nDone when: test -f other", "auto")
  c.agents, c.max_running, c.models.delegate = agents, max, nil
  r = vim.json.decode(read(T .. "/delegated")).result
  eq({ r.isError, e.checked, select(2, acp():gsub("session/new", "")) }, { true, true, 3 })
  eq(vim.tbl_map(function(s) return s.status end, e.subagents), { "error", "skipped", "done" })
  assert(r.content[1].text:find("skipped: task 1 failed", 1, true), r.content[1].text)
  clean(); reset()
end)

test("mcp delegate rejects overlapping edits without applying the rest", function()
  clean(); reset()
  vim.env.SEPAL_ACP_DELEGATE = '{"task":"edit both files","edit":true}'
  vim.env.SEPAL_EDIT = [[if test -f parent; then
    echo child > parent; echo child > extra; echo concurrent > "$(head -1 "$SEPAL_T/cwd")/parent"
  else echo base > parent; fi]]
  local e = start("Goal: concurrent edit\nDone when: grep -q concurrent parent && test ! -e extra", "auto")
  local result = vim.json.decode(assert(read(T .. "/delegated"))).result
  eq({ result.isError, result.content[1].text, e.checked }, { true, "overlap in parent: nothing applied", true })
  clean(); reset()
end)

test("a read-only ACP session gets sepal's MCP server: outline and symbols", function()
  clean(); reset()
  vim.env.SEPAL_ACP_TOOL = "sepal: outline_file" -- no paths, kind other: still allowed, a search of its worktree
  start("what is here?", "btw")
  eq(vim.trim(read(T .. "/mcp") or ""), "sepal")
  eq(vim.trim(read(T .. "/outcomes") or ""), "ok")
  clean(); reset()
  vim.env.SEPAL_ACP_TOOL = "MCP Tool outline_file" -- agy's title: no server named
  start("what is here?", "btw")
  eq(vim.trim(read(T .. "/outcomes") or ""), "ok")
  local notes = require("sepal.contract").notes
  eq(notes({ kind = "btw", agent = { cmd = { "claude-agent-acp" } } }):find("outline", 1, true) ~= nil, true)
  eq(notes({ kind = "btw", agent = { cmd = { "pi-acp" } } }):find("definition", 1, true) ~= nil, true) -- pi/pi wires it
  eq(notes({ kind = "btw", agent = { cmd = { "pi" }, transport = "term" } }):find("outline", 1, true), nil) -- a terminal: no tools
  sh("printf 'local M = {}\\nfunction M.greet(name)\\n  return name\\nend\\nlocal x = M.greet(1)\\nreturn M\\n' > g.lua && git add g.lua")
  local s = require("sepal.transport.acp").servers(work)[1]
  local msgs = {
    { jsonrpc = "2.0", id = 1, method = "initialize", params = { protocolVersion = "2025-06-18" } },
    { jsonrpc = "2.0", method = "notifications/initialized" },
    { jsonrpc = "2.0", id = 2, method = "tools/call", params = { name = "outline_file", arguments = { path = "g.lua" } } },
    { jsonrpc = "2.0", id = 3, method = "tools/call", params = { name = "find_symbol", arguments = { name = "greet" } } },
    { jsonrpc = "2.0", id = 4, method = "tools/call", params = { name = "outline_file", arguments = { path = "nope.lua" } } },
    { jsonrpc = "2.0", id = 5, method = "tools/call", params = { name = "get_definition", arguments = { name = "greet" } } },
    { jsonrpc = "2.0", id = 6, method = "tools/call", params = { name = "get_definition", arguments = { name = "greet", path = "nope.lua" } } },
    { jsonrpc = "2.0", id = 7, method = "tools/call", params = { name = "find_symbol", arguments = { name = "M.nope M" } } }, -- several at once
  }
  local out = vim.system({ s.command, unpack(s.args) }, { stdin = table.concat(vim.tbl_map(vim.json.encode, msgs), "\n") .. "\n", text = true }):wait()
  local got = {}
  for l in out.stdout:gmatch("[^\n]+") do
    local m = vim.json.decode(l)
    got[m.id] = m.result.content and m.result.content[1].text or m.result.serverInfo.name
  end
  local mcp = require("sepal.transport.mcp")
  local short, was = mcp.outline(work .. "/g.lua"), mcp.SHORT
  mcp.SHORT = 0 -- past it: the outline, of the file as it is now (its cache follows its edits)
  local long = mcp.outline(work .. "/g.lua")
  sh("printf 'local M = {}\\nlocal function hi()\\nend\\n' > g.lua")
  local edited = mcp.outline(work .. "/g.lua")
  mcp.SHORT = was
  sh("git rm -qf g.lua")
  eq({ short:match("^[^\n]*\n[^\n]*\n[^\n]*"), long, edited }, { "g.lua: 6 lines, short: all of it\n1: local M = {}\n2: function M.greet(name)",
    "g.lua: 6 lines\n2-4: function M.greet(name)", "g.lua: 3 lines\n2-3: local function hi()" })
  eq(got, { "sepal", "g.lua: 6 lines, short: all of it\n1: local M = {}\n2: function M.greet(name)\n3:   return name\n4: end\n5: local x = M.greet(1)\n6: return M",
    "defined:\ng.lua:2: function M.greet(name)\nused (1):\ng.lua:5: local x = M.greet(1)", "no such file: nope.lua",
    "g.lua:2-4\nfunction M.greet(name)\n  return name\nend", "greet: no such file: nope.lua; defined at: g.lua:2\ng.lua:2-4\nfunction M.greet(name)\n  return name\nend",
    "nope: not found in the repo\n\nM:\ndefined:\ng.lua:\n  1: local M = {}\n  2: function M.greet(name)\nused (2):\ng.lua:\n  5: local x = M.greet(1)\n  6: return M" })
end)

test("mcp definition: a node that starts on the line, misses, a call's cap", function()
  clean(); reset()
  local mcp = require("sepal.transport.mcp")
  mcp.cwd = work
  sh("printf 'local function outer()\n  local status = 1\nend\nfunction M.status()\n  return 1\nend\n' > d.lua && git add d.lua")
  sh("printf 'local M = {}\nreturn { greet = function(name)\n  return name\nend }\n' > j.lua && git add j.lua")
  eq(mcp.definition("status"), "d.lua:4-6\nfunction M.status()\n  return 1\nend\n1 assignment (path picks one):\nd.lua:2 in outer (1-3): local status = 1")
  eq(mcp.definition("status", { path = "d.lua:2-2" }), "d.lua:2-2\n  local status = 1")
  eq(mcp.definition("greet"), "j.lua:2-4\nreturn { greet = function(name)\n  return name\nend }")
  local was = mcp.TOTAL
  mcp.TOTAL = 7
  local r = mcp.handle({ id = 1, method = "tools/call", params = { name = "get_definition", arguments = { name = "status greet" } } }).result.content[1].text
  mcp.TOTAL = was
  eq(r:match("([^\n]+)$"), "… the answer is full: ask again for: greet")
  eq(r:find("function M.status()", 1, true) ~= nil, true)
  -- a small repo gets no tools, and nothing about them
  eq({ mcp.handle({ id = 2, method = "tools/list" }).result.tools, mcp.instructions() }, { {}, nil })
  local small = mcp.SMALL
  mcp.SMALL = 0
  local tools = mcp.handle({ id = 2, method = "tools/list" }).result.tools
  mcp.SMALL = small
  eq(#tools, 5)
  -- always loaded: Claude Code doesn't hide them behind a ToolSearch turn
  for _, t in ipairs(tools) do eq(t._meta["anthropic/alwaysLoad"], true) end
  sh("git rm -qf d.lua j.lua")
end)

test("mcp ambiguous symbols: functions separated from assignments and table keys", function()
  clean(); reset()
  local mcp = require("sepal.transport.mcp")
  local cwd = mcp.cwd
  mcp.cwd = work
  put("a_keys.lua", table.concat({
    "local STATUS = {",
    '  running = { "⋯", "running" },',
    '  nochange = "done",',
    "}",
    "local function counts()",
    "  return { running = 1 }",
    "end",
    "local function one()",
    "  local running = 0",
    "  if running == 1 then return running end",
    "  running:stop()",
    "end",
    "M.running = { helper = function() end }",
    "function M.other() local running = 1 end",
    "local function call(a) return a.running(1) end",
    "return { STATUS, counts, one, call }",
  }, "\n") .. "\n")
  put("z_fn.lua", "local M = {}\nfunction M.running(e)\n  return e\nend\nreturn M\n")
  put("README.md", "  running = 1\n")
  -- get_definition shows only the function in full, lists assignments compactly, drops table keys & docs,
  -- skips table-key callers (`counts`), and puts member callers (`call`) before bare local uses (`one`)
  local def = mcp.definition("running")
  eq(def, table.concat({
    "z_fn.lua:2-4",
    "function M.running(e)",
    "  return e",
    "end",
    "3 assignments (path picks one):",
    "a_keys.lua:",
    "  13: M.running = { helper = function() end }",
    "  9 in one (8-12): local running = 0",
    "  14: function M.other() local running = 1 end",
    "used in: call (a_keys.lua:15), one (a_keys.lua:10,11)",
  }, "\n"))
  -- find_symbol keeps table keys, method calls, comparisons and docs out of defined: when a real definition exists
  local sym = mcp.symbols("running")
  assert(sym:find("^defined:\na_keys.lua:", 1) and sym:find("z_fn.lua:2: function M.running%(e%)"), sym)
  assert(not sym:match("^(.-)\nused %("):find('running = { "⋯"', 1, true), sym)
  assert(not sym:match("^(.-)\nused %("):find("running:stop", 1, true), sym)
  assert(not sym:match("^(.-)\nused %("):find("README.md", 1, true), sym)
  -- narrowing to a table-key line or asking for a key-only symbol still returns it
  eq(mcp.definition("running", { path = "a_keys.lua:2-2" }), 'a_keys.lua:2-2\n  running = { "⋯", "running" },\nused in: counts (a_keys.lua:6), one (a_keys.lua:10,11), call (a_keys.lua:15)')
  eq(mcp.definition("nochange"), 'a_keys.lua:3-3\n  nochange = "done",')
  -- a function past >40 earlier assignments is still found, and a table-member function beats a local assignment
  local many = {}
  for i = 1, 45 do many[i] = "  e.ambig = " .. i end
  put("a_many.lua", "local function f(e)\n" .. table.concat(many, "\n") .. "\nend\nlocal greet = 1\n")
  put("z_many.lua", "function M.ambig()\n  return 1\nend\nreturn { greet = function(x)\n  return x\nend }\n")
  eq(mcp.definition("ambig"):match("^[^\n]+\n[^\n]+"), "z_many.lua:1-3\nfunction M.ambig()")
  eq(mcp.definition("greet"), "z_many.lua:4-6\nreturn { greet = function(x)\n  return x\nend }\n1 assignment (path picks one):\na_many.lua:48: local greet = 1")
  for _, p in ipairs({ "a_keys.lua", "z_fn.lua", "README.md", "a_many.lua", "z_many.lua" }) do os.remove(work .. "/" .. p) end
  -- in this repo, get_definition("running") returns session.lua's function alone (no inbox/panel table keys)
  mcp.cwd = REPO
  local real = mcp.definition("running")
  mcp.cwd = cwd
  assert(real:find("^lua/sepal/session.lua:%d+%-%d+\nfunction M%.running%(e%)"), real)
  eq({ real:find("lua/sepal/inbox.lua:%d+%-%d+", 1), real:find("lua/sepal/panel.lua:%d+%-%d+", 1) }, { nil, nil })
end)

test("mcp: definitions name where they're used, capped lists rank, an unchanged answer is a line once", function()
  clean(); reset()
  local mcp = require("sepal.transport.mcp")
  mcp.cwd = work
  sh("printf 'local function helper()\\n  return helper\\nend\\nlocal function user()\\n  return helper()\\nend\\nlocal y = helper\\nlocal function other()\\n  return \"helper\" -- helper\\nend\\n' > c.lua && git add c.lua")
  sh("mkdir -p doc src && echo zed > doc/z.md && echo 'zed()' > src/z.lua && git add doc src")
  -- itself (recursion), a top-level use, a string and a comment aren't callers
  eq(mcp.definition("helper"), "c.lua:1-3\nlocal function helper()\n  return helper\nend\nused in: user (c.lua:5)")
  local max = mcp.MAX
  mcp.MAX = 1
  local ranked, fits = mcp.search("zed", {}), (function() mcp.MAX = max; return mcp.symbols("zed") end)()
  eq({ ranked:match("^[^\n]*\n[^\n]*"), fits }, { "src/z.lua:1: zed()\n… more (path:<line> goes on from it): doc/z.md:1 (1)", "used (2):\ndoc/z.md:1: zed\nsrc/z.lua:1: zed()" })
  local function call() return mcp.handle({ id = 1, method = "tools/call", params = { name = "get_definition", arguments = { name = "helper" } } }).result.content[1].text end
  local same = mcp.SAME
  mcp.SAME = 0
  local answers = { call(), call(), call() }
  local function outline(p) return mcp.handle({ id = 1, method = "tools/call", params = { name = "outline_file", arguments = { path = p } } }).result.content[1].text end
  outline("c.lua src/z.lua")
  eq(outline("c.lua"), "c.lua: unchanged since your last outline_file of it, the same answer: ask again for it in full") -- asked among others: the same answer
  mcp.SAME = same
  eq(answers[2], "helper: unchanged since your last get_definition of it, the same answer: ask again for it in full")
  eq({ answers[1] == answers[3], answers[1]:find("used in", 1, true) ~= nil }, { true, true })
  sh("git rm -qrf c.lua doc src")
end)

test("mcp across languages: ranges, signatures, C by its tree, no parser by keywords and indentation, a directory's map", function()
  clean(); reset()
  local mcp = require("sepal.transport.mcp")
  mcp.cwd = work
  local short = mcp.SHORT
  mcp.SHORT = 0
  put("m.lua", table.concat({ "local M = {}", "function M.run(a,", "    b)", "  vim.schedule(function()", "    return a", "  end)",
    "  local function inner() return b end", '  vim.keymap.set("n", "q", function() end)', "  return inner", "end", "M.stop = function() end", "return M", "" }, "\n"))
  put("m.c", "struct item { struct item *next; };\nstatic int add(int a,\n               int b)\n{\n  return a + b;\n}\nint main(void) { return add(1, 2); }\n")
  put("m.zzz", "class A:\n    def m(self,\n          x):\n        return x\n\ndef f(x):\n    return x\n")
  sh("mkdir -p sub/deep && echo x > sub/deep/x.txt && echo y > sub/y.txt && git add m.lua m.c m.zzz sub")
  -- a signature over lines is one; a callback inside a function isn't listed, one a string tells apart is
  eq(mcp.outline("m.lua"), 'm.lua: 12 lines\n2-10: function M.run(a, b)\n  7: local function inner() return b end\n  8: vim.keymap.set("n", "q", function() end)\n11: M.stop = function() end')
  -- C: the function, not its declarator; a field's struct type isn't a definition
  eq(mcp.outline("m.c"), "m.c: 7 lines\n1: struct item { struct item *next; };\n2-6: static int add(int a, int b)\n7: int main(void) { return add(1, 2); }")
  eq(mcp.definition("add"), "m.c:2-6\nstatic int add(int a,\n               int b)\n{\n  return a + b;\n}\nused in: main (m.c:7)")
  -- no parser for it: keywords and indentation
  eq(mcp.outline("m.zzz"), "m.zzz: 7 lines\n1-4: class A:\n  2-4: def m(self, x):\n6-7: def f(x):")
  eq(mcp.definition("f"), "m.zzz:6-7\ndef f(x):\n    return x")
  mcp.SHORT = short
  -- a directory: its directories' file counts, its files' lines and top-level names
  eq(mcp.outline("."), "./ (file lines: top-level names)\nsub/ 2 files: deep/x.txt y.txt\na.txt 3\nm.c 7: item add main\nm.lua 12: M.run M.stop\nm.zzz 7: A f")
  eq(mcp.outline("sub/"), "sub/ (file lines: top-level names)\ndeep/ 1 file: x.txt\ny.txt 1")
  local dir = T .. "/plain"
  vim.fn.mkdir(dir .. "/d", "p")
  put(dir .. "/p.lua", "local function p() end\n")
  eq(mcp.outline(dir), dir .. "/ (file lines: top-level names)\nd/\np.lua 1: p")
  local longname = "M." .. ("x"):rep(90)
  put(dir .. "/p.lua", "function " .. longname .. "()\n  local s = 'text' .. table.concat(vim.tbl_map(function(x) return x end, xs))\nend\nfunction M.another() end\n" .. ("print(1)\n"):rep(120))
  eq(mcp.outline(dir), dir .. "/ (file lines: top-level names)\nd/\np.lua 124: " .. longname .. " …")
  eq(mcp.outline(dir .. "/p.lua"), dir .. "/p.lua: 124 lines\n1-3: function " .. longname .. "()\n4: function M.another() end\nno definition starts in the last 120 lines, to read them: outline_file " .. dir .. "/p.lua:5-")
  put(dir .. "/p.lua", "function M.outer()\n  local function inner() end\n" .. ("  print(1)\n"):rep(120) .. "end\n")
  eq(mcp.outline(dir .. "/p.lua"), dir .. "/p.lua: 123 lines\n1-123: function M.outer()\n  2: local function inner() end") -- outer's lines aren't left over
  -- a miss says what to ask next
  eq({ mcp.outline("lua/m.lua") }, { nil, "no such file: lua/m.lua; there is: m.lua" })
  put("b.bin", "a\0b")
  eq(mcp.outline("b.bin"), "b.bin: binary, 1 KB")
  os.remove(work .. "/b.bin")
  eq(mcp.symbols("inne"), "inne: not found in the repo; near it: inner")
  eq({ mcp.symbols("-") }, { nil, "a name: letters, digits, _ . : $ - (one identifier, not a pattern)" })
  eq(mcp.definition("schedule"), "schedule: no definition found, 1 lines with it: find_symbol schedule") -- a call with a callback isn't one
  -- A Go method after too many uses to parse: don't send the agent back to grep.
  put("server.go", "package server\n" .. ("// See Server.Serve\n"):rep(41) .. "func (s *Server) Serve() {}\n")
  eq(mcp.definition("Serve", { path = "server.go" }):match("^[^\n]+"), "server.go:43-43")
  os.remove(work .. "/server.go")
  -- a long definition made of definitions: their signatures; one inside one shown in full: not again; past 5: by their place
  local big = { "local function big()" }
  for _, n in ipairs({ "one", "two" }) do
    big[#big + 1] = "  local function " .. n .. "()"
    for i = 1, 33 do big[#big + 1] = "    print(" .. i .. ")" end
    big[#big + 1] = "  end"
  end
  big[#big + 1] = "end"
  put("big.lua", table.concat(big, "\n") .. "\nfunction M.same()\n  local same = 1\nend\n")
  local dup = {}
  for i = 1, 7 do dup[i] = "local function dup() return " .. i .. " end" end
  put("dup.lua", table.concat(dup, "\n") .. "\n")
  sh("git add big.lua dup.lua")
  eq(mcp.definition("big"), "big.lua:1-72: 72 lines, its definitions (get_definition one, or read its lines)\nlocal function big()\n  2-36: local function one()\n  37-71: local function two()")
  eq(mcp.definition("same"), "big.lua:73-75\nfunction M.same()\n  local same = 1\nend")
  eq(mcp.definition("dup"):match("\n(4 more.*)$"), "4 more (path picks one):\ndup.lua:\n  4: local function dup() return 4 end\n  5: local function dup() return 5 end\n"
    .. "  6: local function dup() return 6 end\n  7: local function dup() return 7 end")
  -- a file that isn't UTF-8 reads as latin1 (the answer's JSON stays valid); a long line is cut around the name, at whole characters
  put("l1.lua", "local function latin() return '\233' end\n")
  put("wide.lua", "local wide = { " .. ("é"):rep(150) .. ", needle }\n")
  sh("git add l1.lua wide.lua")
  eq(mcp.symbols("latin"), "defined:\nl1.lua:1: local function latin() return 'é' end")
  local wide = mcp.symbols("needle")
  eq({ wide:match("^used %(1%):\nwide.lua:1: …é") ~= nil, wide:match(", needle }$") ~= nil, #wide < 160, wide:gsub("…", ""):gsub("é", ""):find("[\128-\255]") }, { true, true, true, nil })
  sh("git rm -qrf m.lua m.c m.zzz sub big.lua dup.lua l1.lua wide.lua")
end)

test("mcp: new files are seen, ignored ones aren't; callers: true adds their source; a long function comes whole", function()
  local mcp = require("sepal.transport.mcp")
  local was, max = mcp.cwd, mcp.MAX
  local dir = vim.fs.joinpath(T, "mcpnew")
  vim.fn.mkdir(dir, "p")
  vim.system({ "git", "init", "-q" }, { cwd = dir }):wait()
  local function write(p, s) local f = assert(io.open(dir .. "/" .. p, "w")); f:write(s); f:close() end
  mcp.cwd = dir
  write(".gitignore", "out.lua\n")
  write("out.lua", "local function made() end\n")
  write("a.lua", "local function made()\n  return 1\nend\nlocal function uses()\n  local x = 2\n  return made() + x\nend\n")
  eq(mcp.symbols("made"), "defined:\na.lua:1: local function made()\nused (1):\na.lua:6 in uses (4-7): return made() + x")
  eq(mcp.symbols("made"):find("out.lua", 1, true), nil)
  local plain = "a.lua:1-3\nlocal function made()\n  return 1\nend\nused in: uses (a.lua:6)"
  eq(mcp.definition("made"), plain)
  local callers, all = plain .. "\na.lua:4-7\nlocal function uses()\n  local x = 2\n  return made() + x\nend", "\nThat is every line with made in the repo, docs and tests too: no search needed."
  eq(mcp.definition("made", { callers = true }), callers .. all)
  write("n.md", "call made\n")
  write("top.lua", "local y = made()\nprint('pre-made')\n") -- a doc, no function around it, a string: said too, or it searches again
  eq(mcp.definition("made", { callers = true }), callers .. "\nits other uses:\nn.md:1: call made\ntop.lua:\n  1: local y = made()\n  2: print('pre-made')" .. all)
  eq(mcp.definition("made", { callers = true, path = "a.lua" }):find("That is every", 1, true), nil)
  os.remove(dir .. "/n.md")
  os.remove(dir .. "/top.lua")
  local body = mcp.BODY
  mcp.MAX, mcp.BODY = 2, 2
  write("a.lua", "local function made()\n  return 1\n    + made()\nend\n") -- a use in what a long one's cut leaves out
  eq(mcp.definition("made", { callers = true }):match("its other uses:\n([^\n]+)"), "a.lua:3 in made (1-4): + made()")
  mcp.MAX, mcp.BODY = max, body
  write("a.lua", "local function made()\n  return 1\nend\nlocal function uses()\n  local x = 2\n  return made() + x\nend\n")
  local l = { "local function long()" }
  for i = 1, 98 do l[#l + 1] = "  made(" .. i .. ")" end
  l[#l + 1] = "end"
  write("b.lua", table.concat(l, "\n") .. "\n")
  eq(mcp.definition("long"), "b.lua:1-100\n" .. table.concat(l, "\n"))
  local caller = mcp.CALLER
  mcp.CALLER = 20
  local cut = mcp.definition("made", { callers = true })
  mcp.CALLER, mcp.cwd = caller, was
  eq(cut:find("b.lua:1-7\nlocal function long()", 1, true) ~= nil, true) -- around the use, not all 100
  mcp.cwd = dir
  write("b.lua", "x = made()\ny = made()\n" .. ("-- filler\n"):rep(11000)) -- too big to parse: where, at least
  eq(mcp.definition("made"), plain .. ", b.lua:1 and 1 more there")
  mcp.cwd = was
end)

test("mcp: search_code says where a match is, review_changes the uses an edit left, an edited answer is its diff", function()
  local mcp = require("sepal.transport.mcp")
  local was, max = mcp.cwd, mcp.MAX
  local dir = vim.fs.joinpath(T, "mcpreview")
  vim.fn.mkdir(dir .. "/.sepal", "p")
  local function write(p, s) local f = assert(io.open(dir .. "/" .. p, "w")); f:write(s); f:close() end
  local function git(...)
    local r = vim.system({ "git", "-c", "user.name=t", "-c", "user.email=t@t", ... }, { cwd = dir, text = true }):wait()
    assert(r.code == 0, r.stderr)
  end
  local function call(name, args) return mcp.handle({ id = 1, method = "tools/call", params = { name = name, arguments = args } }).result end
  local function text(name, args) return call(name, args).content[1].text end
  git("init", "-q")
  git("config", "color.ui", "always"); git("config", "grep.column", "true") -- a config of yours that changes git's output
  mcp.cwd = dir
  eq(call("review_changes").isError, true) -- no commit yet: git's error, not a crash
  local body = ("  print('a line of the body, long enough to be worth a diff')\n"):rep(6)
  write("m.lua", "local M = {}\nfunction M.run(a, b)\n" .. body .. "  return a + b\nend\nfunction M.gone()\nend\nfunction M.same()\n  return 1\nend\nlocal function mine() end\nmine()\nreturn M\n")
  write("u.lua", "local M = require('m')\nlocal function user()\n  M.gone()\n  return M.run(1, 2)\nend\nlocal run = 1\nlocal mine = 2\nreturn user\n")
  write("n.md", "# One\ntext\n## Two\nM.run here\n")
  write("old.lua", "return 1\n")
  git("add", "."); git("commit", "-qm", "x")
  eq(text("review_changes"), "no changes since HEAD") -- no arguments at all
  -- several matches in one definition name it once; a doc's section; a broken regex is text
  eq(text("search_code", { pattern = "M\\.(run|gone)\\(" }), "m.lua:\n  2: function M.run(a, b)\n  11: function M.gone()\nu.lua:\n  3 in user (2-5): M.gone()\n  4 in user: return M.run(1, 2)")
  eq(text("search_code", { pattern = "run here", path = "*.md" }), "n.md:4 in ## Two (3): M.run here")
  eq(text("search_code", { pattern = "gone(", path = "u.lua" }), "not a regex, searched as text\nu.lua:3 in user (2-5): M.gone()")
  eq({ text("search_code", { pattern = "nowhere" }), text("search_code", { pattern = "x", path = "lua/u.lua" }) }, { "no line matches", "no such file: lua/u.lua; there is: u.lua" })
  -- another dialect's escapes, a call's text: said, not a bare miss
  eq({ text("search_code", { pattern = "M%.nowhere" }), text("search_code", { pattern = "nowhere\\|never" }) },
    { "no line matches; it's a Perl regex: \\ escapes, not %", "no line matches; it's a Perl regex: | is or, \\b a word's edge (\\| \\< \\> are plain characters)" })
  eq(text("search_code", { pattern = "M.run(1, 2)" }), "no line matches the regex, searched as text\nu.lua:4 in user (2-5): return M.run(1, 2)")
  -- M.run: not every run; a name without such uses keeps them all
  eq(mcp.symbols("M.run"), "defined:\nm.lua:2: function M.run(a, b)\nused (2):\nn.md:4 in ## Two (3): M.run here\nu.lua:4 in user (2-5): return M.run(1, 2)")
  write("w.lua", "run()\n")
  eq(mcp.symbols("M.run"):match("[^\n]+$"), "not listed: 1 lines with run but no .run: find_symbol run")
  eq(mcp.symbols("M.mine"):match("used.*$"), "used (1):\nm.lua:17: mine()")
  os.remove(dir .. "/w.lua")
  mcp.MAX = 1
  eq(text("search_code", { pattern = "M\\.gone" }):match("[^\n]+$"), "… more (path:<line> goes on from it): u.lua:3 (1)")
  mcp.MAX = max
  -- a name find_symbol just listed: its lines once; not when the pattern matches more, or a file changed since
  local min = mcp.SAME
  mcp.SAME = 0
  text("find_symbol", { name = "gone" }); text("find_symbol", { name = "on" })
  eq(text("search_code", { pattern = "\\bgone\\b" }), "gone: the lines find_symbol listed, no others")
  eq(text("search_code", { pattern = "gone", path = "u.lua" }), "u.lua:3 in user (2-5): M.gone()")
  write("w.lua", "M.gone_too()\n")
  eq(text("search_code", { pattern = "gone" }):find("w.lua:1: M.gone_too()", 1, true) ~= nil, true)
  write("w.lua", "M.gone()\n")
  eq(text("search_code", { pattern = "gone" }):find("w.lua:1: M.gone()", 1, true) ~= nil, true)
  os.remove(dir .. "/w.lua")
  mcp.SAME = min
  -- a signature changed, a function gone, a body changed, a local gone (its uses: its file's), a new and a deleted file
  text("get_definition", { name = "M.run" })
  write("m.lua", "local M = {}\nfunction M.run(a)\n" .. body .. "  return a + b\nend\nfunction M.same()\n  return 2\nend\nmine()\nreturn M\n")
  write("new.lua", "function M.new() end\n")
  write(".sepal/result.md", "not a change\n")
  os.remove(dir .. "/old.lua")
  eq(text("review_changes", {}), table.concat({ "3 files changed since HEAD, +3 −6", "check these uses, their definition changed or went:",
    "M.run: m.lua:2 is function M.run(a), was function M.run(a, b)", "  n.md:4 in ## Two (3): M.run here", "  u.lua:4 in user (2-5): return M.run(1, 2)",
    "M.gone: gone from m.lua", "  u.lua:3 in user (2-5): M.gone()", "mine: gone from m.lua, defined at u.lua:7", "  m.lua:14: mine()", "touched:",
    "m.lua +2 −5", "  2-10: function M.run(a)", "  11-13: function M.same()", "old.lua deleted −1", "new.lua new, 1 lines: M.new" }, "\n"))
  -- asked again after the edit: its diff, then in full
  local diff, full = text("get_definition", { name = "M.run" }), text("get_definition", { name = "M.run" })
  eq({ diff:match("^[^\n]+"), diff:find("\n-function M.run(a, b)\n+function M.run(a)\n", 1, true) ~= nil, #diff < #full, full:match("^[^\n]+\n[^\n]+") },
    { "M.run: changed since your last get_definition of it, that answer's diff: ask again for it in full", true, true, "m.lua:2-10\nfunction M.run(a)" })
  -- one the full answer left out wasn't sent: asked again, it comes
  local total, same = mcp.TOTAL, mcp.SAME
  mcp.TOTAL, mcp.SAME = 2, 0
  local cut = text("get_definition", { name = "M.run M.same" })
  mcp.TOTAL = total
  eq({ cut:match("[^\n]+$"), text("get_definition", { name = "M.same" }) }, { "… the answer is full: ask again for: M.same", "m.lua:11-13\nfunction M.same()\n  return 2\nend" })
  -- a C signature: its own line is no use of it; a path git would quote
  write("ñ.c", "int add(int a)\n{\n  return a;\n}\nint two(void) { return add(2); }\n")
  git("add", "ñ.c"); git("commit", "-qm", "c")
  write("ñ.c", "int add(int a, int b)\n{\n  return a;\n}\nint two(void) { return add(2); }\n")
  eq(text("review_changes", { path = "ñ.c" }), "1 file changed since HEAD, +1 −1\ncheck these uses, their definition changed or went:\n"
    .. "add: ñ.c:1 is int add(int a, int b), was int add(int a)\n  ñ.c:5: int two(void) { return add(2); }\ntouched:\nñ.c +1 −1\n  1-4: int add(int a, int b)")
  -- the uses on lines the edit wrote are done
  write("ñ.c", "int add(int a, int b)\n{\n  return a;\n}\nint two(void) { return add(2, 0); }\n")
  eq(text("review_changes", { path = "ñ.c" }), "1 file changed since HEAD, +2 −2\nchanged or gone, no use left to check: add (1 on lines you changed)\n"
    .. "touched:\nñ.c +2 −2\n  1-4: int add(int a, int b)\n  5: int two(void) { return add(2, 0); }")
  mcp.SAME, mcp.cwd = same, was
end)

test("mcp: paths with spaces, batched names, qualified misses and a partial symbol search", function()
  clean(); reset()
  local mcp = require("sepal.transport.mcp")
  local was, rows = mcp.cwd, mcp.ROWS
  mcp.cwd = work
  local function text(name, args) return mcp.handle({ id = 1, method = "tools/call", params = { name = name, arguments = args } }).result.content[1].text end
  put("needle data.lua", "local function needle() end\n" .. ("otherName()\n"):rep(62))
  eq(text("outline_file", { path = "needle data.lua:2-3,5" }), "needle data.lua:2-3\notherName()\notherName()\n\nneedle data.lua:5-5\notherName()")
  eq(text("outline_file", { path = '"needle data.lua":1-1 a.txt:1-1' }):match("^.-a.txt:1%-1"), "needle data.lua:1-1\nlocal function needle() end\n\na.txt:1-1")
  eq(text("review_changes", { path = "needle data.lua" }), "1 file changed since HEAD, +63 −0\nneedle data.lua new, 63 lines: needle")
  local def = "needle data.lua:1-1\nlocal function needle() end"
  eq(text("get_definition", { name = "needle", path = "./needle data.lua" }), def)
  eq(text("get_definition", { name = "M.needle", path = "needle data.lua" }), "no M.needle. Others named needle:\n" .. def)
  local both = text("find_symbol", { name = "needle otherName" })
  eq(both:match("^(.-)\n\n"), "needle:\n" .. text("find_symbol", { name = "needle" })) -- the path isn't a use
  eq({ both:match("\n\n([^\n]+)"), both:match("[^\n]+$") }, { "otherName:", "… more (search_code path:<line>): needle data.lua:32 (32)" }) -- they share the lines
  eq(text("search_code", { pattern = "otherName" }):match("[^\n]+$"), "… more (path:<line> goes on from it): needle data.lua:62 (2)")
  eq(text("search_code", { pattern = "otherName", path = "needle data.lua:62" }), "needle data.lua:\n  62: otherName()\n  63: otherName()")
  eq(text("search_code", { pattern = "otherName", path = "needle data.lua:61-62" }), "needle data.lua:\n  61: otherName()\n  62: otherName()")
  -- a name with a qualifier and no definition; a path:line for a name
  eq(text("find_symbol", { name = "x.otherName", path = "needle data.lua:61-61" }), "used (1):\nneedle data.lua:61: otherName()")
  eq(text("find_symbol", { name = "a.txt:999999" }), "a.txt:999999: a line, not a name: outline_file path:<line> reads it")
  put("early.txt", "needle\nneedle\n")
  mcp.ROWS = 1
  eq(text("find_symbol", { name = "x.otherName", code = true }), "used (1):\nneedle data.lua:2: otherName()\n… more: 61 matches not examined; narrow with search_code")
  eq(text("find_symbol", { name = "otherName", path = '"needle data.lua":61-61' }), "used (1):\nneedle data.lua:61: otherName()")
  eq(mcp.definition("needle", { path = "needle data.lua" }), def .. "\n… more: 2 matches not examined; narrow with search_code")
  mcp.cwd, mcp.ROWS = was, rows
end)

test("mcp: ranges of lines, a cut search shows every file and goes on, near names, review_changes tells same names apart", function()
  local mcp = require("sepal.transport.mcp")
  local was, max, total = mcp.cwd, mcp.MAX, mcp.TOTAL
  local dir = vim.fs.joinpath(T, "mcpranges")
  vim.fn.mkdir(dir, "p")
  local function write(p, ...) local f = assert(io.open(dir .. "/" .. p, "w")); f:write(table.concat({ ... }, "\n"), "\n"); f:close() end
  local function git(...) assert(vim.system({ "git", "-c", "user.name=t", "-c", "user.email=t@t", ... }, { cwd = dir }):wait().code == 0) end
  local function text(name, args) return mcp.handle({ id = 1, method = "tools/call", params = { name = name, arguments = args } }).result.content[1].text end
  git("init", "-q")
  mcp.cwd = dir
  write("a.lua", "hit 1", "hit 2", "hit 3", "hit 4", "hit 5")
  write("b.lua", "x", "hit b")
  -- several ranges of several files; one past the end, one too long
  eq(text("outline_file", { path = "a.lua:1-2,4 b.lua:2-9" }), "a.lua:1-2\nhit 1\nhit 2\n\na.lua:4-4\nhit 4\n\nb.lua:2-2\nhit b")
  eq({ mcp.outline("a.lua:9-12") }, { nil, "a.lua: no such lines, it has 5" })
  mcp.TOTAL = 4
  eq(mcp.outline("a.lua:2-"), "a.lua:2-3\nhit 2\nhit 3\n… 2 more lines: outline_file a.lua:4-5")
  mcp.TOTAL, mcp.MAX = total, 3
  eq(mcp.search("hit", {}), "a.lua (2 of 5):\n  1: hit 1\n  2: hit 2\nb.lua:2: hit b\n… more (path:<line> goes on from it): a.lua:3 (3)")
  eq(mcp.search("hit", { path = "a.lua:3" }), "a.lua:\n  3: hit 3\n  4: hit 4\n  5: hit 5")
  mcp.MAX = max
  write("git.lua", "function M.stat_bg()", "end")
  write("t.lua", "local function stat()", "end")
  write("caller.lua", "local function caller()", "  git.stat_bg()", "end")
  write("note.md", "git.stat_bg()")
  eq(text("get_definition", { name = "git.stat_bg", callers = true }), "git.lua:1-2\nfunction M.stat_bg()\nend\nused in: caller (caller.lua:2)\ncaller.lua:1-3\nlocal function caller()\n  git.stat_bg()\nend\nits other uses:\nnote.md:1: git.stat_bg()")
  local hits = "defined:\ngit.lua:1: function M.stat_bg()\nused (1):\ncaller.lua:2 in caller (1-3): git.stat_bg()"
  eq(text("find_symbol", { name = "M.stat_bg git.stat_bg M.stat_bg", path = "*.lua" }), "M.stat_bg:\n" .. hits .. "\n\ngit.stat_bg: same as M.stat_bg")
  write("other.lua", "function M.stat_bg() end")
  eq(text("find_symbol", { name = "git.stat_bg", path = "*.lua" }), hits)
  eq(mcp.definition("git.stat_bg"), "git.lua:1-2\nfunction M.stat_bg()\nend\nused in: caller (caller.lua:2)")
  eq(mcp.definition("M.stat", { path = "git.lua" }), "stat: no definition in git.lua, near it there: M.stat_bg (1); defined at: t.lua:1")
  eq(mcp.definition("M.stat"), "no M.stat; near it: M.stat_bg. Others named stat:\nt.lua:1-2\nlocal function stat()\nend")
  -- one's local gone, another's of the name; two functions of a name, the second changed; a comment, a field
  local function code(event, subs, use)
    write("r.lua", "function M.one()", "  local function event(a) return a end", "  return event(1)", "end", "function M.two()",
      "  local function event(" .. event .. ") return b end", "  -- the event", "  x.event()", "  return event(2)", "end",
      "function M.three()", subs, "  return " .. use, "end", "function M.four()", "  local function subs() end", "  return subs()", "end")
  end
  code("b", "  local function subs() end", "subs()")
  git("add", "."); git("commit", "-qm", "x")
  code("b, c", "  print()", "1")
  eq(mcp.changes(""):match("\n(check.-)\ntouched"), "check these uses, their definition changed or went:\nevent: r.lua:6 is local function event(b, c) return b end, was local function event(b) return b end\n"
    .. "  r.lua:9 in M.two (5-10): return event(2)\nchanged or gone, no use left to check: subs")
  code("b", "  print()", "subs()") -- its use left behind
  eq(mcp.changes(""):match("\n(check.-)\ntouched"), "check these uses, their definition changed or went:\nsubs: gone from r.lua, defined at r.lua:16\n  r.lua:13 in M.three (11-14): return subs()")
  local rows = mcp.ROWS
  mcp.ROWS = 1
  write("early.txt", "subs")
  local partial = mcp.changes("r.lua")
  eq({ partial:find("subs: incomplete", 1, true) ~= nil, partial:find("no use left", 1, true) ~= nil }, { true, false })
  mcp.ROWS, mcp.cwd = rows, was
end)

test("mcp: source lines an answer showed come back as a line from any tool, in full when asked again or edited", function()
  local mcp = require("sepal.transport.mcp")
  local was, dir = mcp.cwd, vim.fs.joinpath(T, "mcpfold")
  vim.fn.mkdir(dir, "p")
  vim.system({ "git", "init", "-q" }, { cwd = dir }):wait()
  mcp.cwd = dir
  local l = { "local function long()" }
  for i = 2, 29 do l[i] = "  print('line " .. i .. "')" end
  l[30] = "end"
  local function write() vim.fn.writefile(l, dir .. "/f.lua") end
  local function text(name, args) return mcp.handle({ id = 1, method = "tools/call", params = { name = name, arguments = args } }).result.content[1].text end
  local function lines(from, to) return table.concat(vim.list_slice(l, from, to), "\n") end
  local note = ": unchanged since an earlier answer showed you them: ask again for them in full"
  write()
  eq(text("outline_file", { path = "f.lua:1-20" }), "f.lua:1-20\n" .. lines(1, 20))
  eq(text("get_definition", { name = "long" }), "f.lua:1-30\n… 1-20" .. note .. "\n" .. lines(21, 30))
  eq(text("get_definition", { name = "long" }), "f.lua:1-30\n" .. lines(1, 30)) -- its chat was compacted: all of it
  l[10] = "  print('edited')" -- the runs around it are too short to fold, or not
  write()
  eq(text("outline_file", { path = "f.lua:2-30" }), "f.lua:2-30\n" .. lines(2, 10) .. "\n… 11-30" .. note)
  table.insert(l, 2, "  print('moved')") -- other numbers: all of it
  write()
  eq(text("outline_file", { path = "f.lua:3-31" }), "f.lua:3-31\n" .. lines(3, 31))
  -- left out of a full answer: not shown, so not folded later
  l[1] = "local function other()"
  vim.fn.writefile(vim.list_extend({ "local function tiny() end" }, l), dir .. "/g.lua")
  local total = mcp.TOTAL
  mcp.TOTAL = 5
  eq(text("get_definition", { name = "tiny other" }):match("[^\n]+$"), "… the answer is full: ask again for: other")
  mcp.TOTAL = total
  eq(text("outline_file", { path = "g.lua:2-32" }), "g.lua:2-32\n" .. lines(1, 31))
  -- short-file outline records its lines too, so a follow-up get_definition folds them; a truncated call keeps earlier memory
  l[1] = "local function shortfn()"
  vim.fn.writefile(l, dir .. "/short.lua")
  assert(text("outline_file", { path = "short.lua" }):find("short: all of it", 1, true))
  l[1] = "local function bigfn()"
  vim.fn.writefile(l, dir .. "/big.lua")
  local bytes = mcp.BYTES
  mcp.BYTES = 100
  local cut_res = text("get_definition", { name = "bigfn" })
  mcp.BYTES = bytes
  assert(cut_res:find("cut at 100 bytes", 1, true), cut_res)
  eq(text("get_definition", { name = "shortfn" }), "short.lua:1-31\n… 1-31" .. note)
  mcp.cwd = was
end)

test("mcp: a file's definition gets its own callers, an alias or a test's stub is a use", function()
  local mcp = require("sepal.transport.mcp")
  local was = mcp.cwd
  local dir = vim.fs.joinpath(T, "mcpowners")
  vim.fn.mkdir(dir .. "/tests", "p")
  local function write(p, s) local f = assert(io.open(dir .. "/" .. p, "w")); f:write(s); f:close() end
  vim.system({ "git", "init", "-q" }, { cwd = dir }):wait()
  mcp.cwd = dir
  write("chat.lua", "function M.put(id) end\n")
  write("box.lua", "function M.put(e) end\n")
  write("git.lua", "local function stat()\n  local put = 0\n  return put\nend\n")
  write("use.lua", "local function a()\n  chat.put(1)\nend\nlocal function b()\n  box.put(2)\nend\nlocal function c()\n  require('x.chat').put(3)\nend\n")
  eq(mcp.definition("put", { path = "chat.lua" }), "chat.lua:1-1\nfunction M.put(id) end\nused in: a (use.lua:2), c (use.lua:8)")
  -- no module to go by: the files that don't define it
  write("p.py", "def pack(x):\n    return x\n")
  write("q.py", "def pack(y):\n    return y\npack(1)\n")
  write("r.py", "pack(2)\n")
  eq(mcp.definition("pack", { path = "p.py", callers = true }):match("its other uses.*"), "its other uses:\nr.py:1: pack(2)\nnot listed: 1 lines with pack, other files define it too: find_symbol pack")
  write("n.lua", "function M.tell(m) end\nlocal tell = require('n').tell\n")
  write("tests/t.lua", "vim.tell = function() end\nvim.tell = tell\n")
  eq(mcp.symbols("tell"), "defined:\nn.lua:1: function M.tell(m) end\nused (3):\nn.lua:2: local tell = require('n').tell\ntests/t.lua:\n  1: vim.tell = function() end\n  2: vim.tell = tell")
  eq(mcp.symbols("vim.tell"):match("^defined:\ntests/t.lua:\n  1: ") ~= nil, true) -- asked for: all there is of it
  mcp.cwd = was
end)

test("mcp: a Vue file's script, whose a nested use is, a C definition, data files last, an odd encoding", function()
  local mcp = require("sepal.transport.mcp")
  local was, short = mcp.cwd, mcp.SHORT
  local dir = vim.fs.joinpath(T, "mcpvue")
  vim.fn.mkdir(dir, "p")
  local function write(p, s) local f = assert(io.open(dir .. "/" .. p, "w")); f:write(s); f:close() end
  vim.system({ "git", "init", "-q" }, { cwd = dir }):wait()
  mcp.cwd, mcp.SHORT = dir, 0
  write("a.lua", "function M.acquire(cb)\n  local function done()\n    save()\n    cb()\n  end\n  done()\nend\nfunction save()\nend\n")
  eq(mcp.symbols("save"), "defined:\na.lua:8: function save()\nused (1):\na.lua:3 in M.acquire > done (2-5): save()")
  eq(mcp.definition("save"), "a.lua:8-9\nfunction save()\nend\nused in: M.acquire > done (a.lua:3)")
  write("m.c", "void u_free(int *b)\n{\n}\nvoid all(int *b)\n{\n  u_free(b);\n}\n")
  eq(mcp.symbols("u_free"), "defined:\nm.c:1: void u_free(int *b)\nused (1):\nm.c:6 in all (4-7): u_free(b);")
  local po = { "# a comment, no section" }
  for i = 1, 8 do po[i + 1] = 'msgid "E242: x' .. i .. '"' end
  write("a.po", table.concat(po, "\n") .. "\n")
  write("z.lua", "error('E242: x \\233\233')\nerror('E242: é')\n") -- its first line isn't UTF-8: only that one is converted
  eq(mcp.search("E242", {}), "z.lua:\n  1: error('E242: x \\233é')\n  2: error('E242: é')\na.po (5 of 8):\n"
    .. '  2: msgid "E242: x1"\n  3: msgid "E242: x2"\n  4: msgid "E242: x3"\n  5: msgid "E242: x4"\n  6: msgid "E242: x5"\n… more (path:<line> goes on from it): a.po:7 (3)')
  -- its script's definitions at their lines in the file; a template's use is one too. CI has no TypeScript parser: keywords then
  write("v.vue", '<template>\n  <b @click="pay(1)" />\n</template>\n<script>\nexport default {\n  methods: {\n    pay(n) {\n      return n\n    },\n  },\n}\n</script>\n')
  if pcall(vim.treesitter.language.add, "javascript") and vim.treesitter.language.add("javascript") then
    eq(mcp.outline("v.vue"), "v.vue: 12 lines\n7-9: pay(n) {")
    eq(mcp.definition("pay"), "v.vue:7-9\n    pay(n) {\n      return n\n    },\nused in: v.vue:2")
  end
  mcp.cwd, mcp.SHORT = was, short
end)

test("mcp: paths and ranges in every tool, all callers, whole signatures, constants, strings, typos, a base", function()
  local mcp = require("sepal.transport.mcp")
  local was, short = mcp.cwd, mcp.SHORT
  local dir = vim.fs.joinpath(T, "mcpjourney")
  vim.fn.mkdir(dir .. "/lib", "p")
  local function write(p, s) local f = assert(io.open(dir .. "/" .. p, "w")); f:write(s); f:close() end
  local function git(...)
    local r = vim.system({ "git", "-c", "user.name=t", "-c", "user.email=t@t", ... }, { cwd = dir, text = true }):wait()
    assert(r.code == 0, r.stderr)
  end
  local function call(name, args) return mcp.handle({ id = 1, method = "tools/call", params = { name = name, arguments = args } }).result end
  local function text(name, args) return call(name, args).content[1].text end
  git("init", "-q")
  mcp.cwd = dir
  write("a.lua", "hit 1\nhit 2\nhit 3\nhit 4\nhit 5\nhit 6\n")
  write("lib/b.lua", "hit b\nno\n")
  -- a function read whole comes with who uses it, a part of one or many don't
  write("f.lua", "local function one()\n  return 1\nend\nlocal function two()\n  return one()\nend\nlocal function three()\n  return two()\nend\n")
  eq({ text("outline_file", { path = "f.lua:1-3" }):match("end\n(.*)$"), text("outline_file", { path = "f.lua:1-2" }):find("used in", 1, true), text("outline_file", { path = "f.lua:1-9" }):find("used in", 1, true) },
    { "one used in: two (f.lua:5)", nil, nil })
  os.remove(dir .. "/f.lua")
  -- several ranges of a file, in both forms; a whole file or directory beside its range
  local some = "a.lua:\n  1: hit 1\n  4: hit 4\n  5: hit 5"
  eq({ text("search_code", { pattern = "hit", path = "a.lua:1-1 a.lua:4-5" }), text("search_code", { pattern = "hit", path = "a.lua:1-1,4-5" }) }, { some, some })
  eq(text("find_symbol", { name = "hit", path = "a.lua:1-1,4-5" }), "used (3):\n" .. some)
  for _, p in ipairs({ "a.lua a.lua:4-5", ". a.lua:4-5", "*.lua a.lua:4-5" }) do
    eq(select(2, text("search_code", { pattern = "hit \\d", path = p }):gsub("hit", "")), 6, p)
  end
  -- what isn't there is said, beside an answer too; so is a backwards range
  eq(text("search_code", { pattern = "hit", path = "lib/b.lua nope.lua" }), "lib/b.lua:1: hit b\nno such file: nope.lua")
  eq(text("find_symbol", { name = "hit", path = "lib nope.lua" }), "used (1):\nlib/b.lua:1: hit b\nno such file: nope.lua")
  for _, c in ipairs({ call("search_code", { pattern = "hit", path = "nope.lua" }), call("find_symbol", { name = "hit", path = "nope.lua" }) }) do
    eq({ c.isError, c.content[1].text }, { true, "no such file: nope.lua" })
  end
  local back = "a.lua:5-1: a range goes from its first line to its last"
  eq({ text("search_code", { pattern = "hit", path = "a.lua:5-1" }), text("outline_file", { path = "a.lua:5-1" }), text("get_definition", { name = "hit", path = "a.lua:5-1" }) }, { back, back, back })
  eq(text("outline_file", { path = "a.lua:99" }), "a.lua: no such lines, it has 6")
  eq({ text("outline_file", { path = "lib/*.lua" }), text("outline_file", { path = "*.zig" }) }, { "lib/*.lua (file lines: top-level names)\nlib/b.lua 2", "no such file: *.zig" })
  -- lines around, once each
  eq(text("search_code", { pattern = "hit [24]", path = "a.lua", context = 1 }), "a.lua:\n  1- hit 1\n  2: hit 2\n  3- hit 3\n  4: hit 4\n  5- hit 5")
  eq(text("search_code", { pattern = "x", context = 1.5 }), "context: a whole number")
  -- too many matches with context: the first have it, the rest are only their line; long lines come whole while there's room, then cut
  write("far.txt", ("spot\n" .. ("-\n"):rep(9)):rep(40))
  local spots = text("search_code", { pattern = "spot", context = 3 })
  eq({ select(2, spots:gsub(": spot", "")), spots:find("\n  64- -\n", 1, true) ~= nil, spots:match("\n  71: spot\n(.*)"):find("%d%- ") }, { 40, true, nil })
  local long = "wide = " .. ("x"):rep(1500)
  write("far.txt", (long .. "\n"):rep(3))
  local wide = vim.split(text("search_code", { pattern = "wide" }), "\n")
  eq({ wide[2], wide[3], #wide[4] < 140 }, { "  1: " .. long, "  2: " .. long, true })
  os.remove(dir .. "/far.txt")

  -- callers after a page of docs; a definition's path: a directory, several files, a line
  write("AAA.md", ("the target here, l.target()\n"):rep(25))
  write("lib/t.lua", "local M = {}\nfunction M.target() end\nreturn M\n")
  write("u.lua", "local l = require('lib.t')\nlocal function caller()\n  l.target()\nend\n")
  local def = "lib/t.lua:2-2\nfunction M.target() end\nused in: caller (u.lua:3)"
  eq(text("get_definition", { name = "M.target" }), def)
  for _, p in ipairs({ "lib", "u.lua lib/t.lua", "lib/t.lua:2", "lib/*.lua" }) do eq(mcp.definition("target", { path = p }), def, p) end
  eq(mcp.definition("target", { path = "lib/t.lua:3" }), "target: no definition in lib/t.lua:3; defined at: lib/t.lua:2\n" .. def)
  eq(text("find_symbol", { name = "target", code = true }), "defined:\nlib/t.lua:2: function M.target() end\nused (1):\nu.lua:3 in caller (2-4): l.target()")
  eq({ text("search_code", { pattern = "the target", code = true }), text("find_symbol", { name = "here", code = true }) }, { "no line matches, 25 in docs", "here: only in docs, 25 lines" })
  eq(text("search_code", { pattern = "the target", code = true, path = "AAA.md:25" }), "AAA.md:25: the target here, l.target()") -- docs by path: asked for
  eq(mcp.definition("target", { path = "u.lua" }), "target: no definition in u.lua; defined at: lib/t.lua:2\nused (1):\nu.lua:3 in caller (2-4): l.target()")
  write("v.lua", "l.target()\n") -- its other uses: code before docs
  eq(mcp.definition("target", { callers = true }):match("its other uses:\n([^\n]+)"), "v.lua:1: l.target()")
  -- a caller inside another: its source once; C's ->
  write("n.lua", "local function save() end\nlocal function outer()\n  local function inner()\n    save()\n  end\n  save()\nend\n")
  eq(select(2, mcp.definition("save", { callers = true }):gsub("local function inner", "")), 1)
  write("a.c", "int land(int a)\n{\n  return a;\n}\nint fly(struct ops *o)\n{\n  return o->land(3);\n}\n")
  eq(mcp.definition("ops.land"):match("[^\n]+$"), "used in: fly (a.c:7)")
  -- in a string, or declared ahead: uses
  write("s.lua", "local go, stop -- below\nlocal text = 'function go() end'\nfunction go() end\nlocal solo\n")
  eq(mcp.symbols("go"), "defined:\ns.lua:3: function go() end\nused (2):\ns.lua:\n  1: local go, stop -- below\n  2: local text = 'function go() end'")
  write("q.lua", "local text = [[\nlocal function go() end\n]]\n")
  eq(mcp.definition("go", { path = "q.lua" }):match("^[^\n]+"), "q.lua:2-3") -- all there is of it in that file
  eq(mcp.definition("go"), "s.lua:3-3\nfunction go() end")
  eq(mcp.symbols("solo"), "defined:\ns.lua:4: local solo") -- all there is of it
  -- a typo; a Ruby name
  write("r.rb", "def vacant?(a)\n  a\nend\nvacant?(1)\n")
  eq({ mcp.symbols("callerr"), mcp.symbols("tagret") }, { "callerr: not found in the repo; near it: caller", "tagret: not found in the repo; near it: target" })
  eq({ mcp.symbols("vacant?"), text("find_symbol", { name = "vacant? go" }):match("^vacant%?:\ndefined:\nr.rb:1") }, { "defined:\nr.rb:1: def vacant?(a)\nused (1):\nr.rb:4: vacant?(1)", "vacant?:\ndefined:\nr.rb:1" })

  -- a parameter past the cut, one of many lines; laid out another way, a comment: the same; a constant gone
  local long = ("a"):rep(60) .. ", " .. ("b"):rep(60)
  local function sig(last, many, same) return "local M = {}\nfunction M.long(" .. long .. last .. ")\n  return 1\nend\nfunction M.multi(\n  a, -- one\n  b,\n  c,\n  d,\n  e,\n  f,\n  g,\n  h"
    .. many .. "\n)\n  return 1\nend\n" .. same .. "\n  return 1\nend\n" end
  write("sig.lua", sig("", "", "function M.same(a, b)") .. "M.LIMIT = 5\nM.KEPT = 1\nM.MADE = 1\nreturn M\n")
  write("w.lua", "s.long(1, 2)\ns.multi(1)\ns.same(1, 2)\nprint(s.LIMIT, s.KEPT, s.MADE)\n")
  git("add", "."); git("commit", "-qm", "x")
  eq(text("review_changes", { path = "nope.lua" }), "no such file: nope.lua")
  write("sig.lua", sig(", more", ",\n  i", "function M.same(\n  a,\n  b\n) -- as it was") .. "M.KEPT = 2\nfunction M.MADE() end\nreturn M\n")
  local review = text("review_changes", {})
  eq({ review:find("w.lua:1: s.long(1, 2)", 1, true) ~= nil, review:find(", more), was …", 1, true) ~= nil, review:find("w.lua:2: s.multi(1)", 1, true) ~= nil,
    review:find("M.LIMIT: gone from sig.lua\n  w.lua:4: print(", 1, true) ~= nil, review:find("M.same: ", 1, true), review:find("M.KEPT", 1, true), review:find("M.MADE:", 1, true) },
    { true, true, true, true, nil, nil, nil }, review)
  -- since another commit: what's committed too
  git("commit", "-qam", "y")
  eq({ text("review_changes", {}), text("review_changes", { base = "HEAD~1" }), text("review_changes", { base = "nope" }), call("review_changes", { base = "--output=x" }).isError },
    { "no changes since HEAD", (review:gsub("since HEAD", "since HEAD~1")), "no such commit: nope", true })
  mcp.cwd, mcp.SHORT = was, short
end)

test("mcp tools/list: every listed tool called, its filters, strict arguments, capped answers", function()
  clean(); reset()
  sh("printf 'local M = {}\\nfunction M.greet(name)\\n  return name\\nend\\nreturn M\\n' > g.lua && git add g.lua")
  put("big.txt", ("filler\n"):rep(30000)) -- a small repo lists no tools
  local s = require("sepal.transport.acp").servers(work)[1]
  -- the server as an agent runs it, in cwd with env: its answers by id
  local function serve(cwd, env, msgs)
    table.insert(msgs, 1, { jsonrpc = "2.0", id = 0, method = "initialize", params = { protocolVersion = "2025-06-18" } })
    table.insert(msgs, 2, { jsonrpc = "2.0", id = 1, method = "tools/list" })
    local args = vim.list_slice(s.args, 1, #s.args - 1)
    args[#args + 1] = cwd
    local out = vim.system({ s.command, unpack(args) }, { env = env, text = true,
      stdin = table.concat(vim.tbl_map(vim.json.encode, msgs), "\n") .. "\n" }):wait()
    local got = {}
    for l in out.stdout:gmatch("[^\n]+") do local m = vim.json.decode(l); got[m.id] = m end
    return got, vim.tbl_map(function(t) return t.name end, got[1].result.tools)
  end
  local CASES = { -- a call per tool, and what its answer starts with
    outline_file = { { path = "g.lua" }, "g.lua: 5 lines, short: all of it" },
    find_symbol = { { name = "greet", path = "g.lua:2-4" }, "defined:\ng.lua:2: function M.greet(name)" },
    get_definition = { { name = "greet", path = "g.lua" }, "g.lua:2-4\nfunction M.greet(name)" },
    search_code = { { pattern = "return \\w+", path = "g.lua" }, "g.lua:\n  3 in M.greet (2-4): return name\n  5: return M" },
    review_changes = { { path = "g.lua" }, "1 file changed since HEAD, +5 −0\ng.lua new, 5 lines: M.greet" },
  }
  local function calls(names, extra)
    local msgs = {}
    for i, n in ipairs(names) do
      msgs[#msgs + 1] = { jsonrpc = "2.0", id = 10 + i, method = "tools/call", params = { name = n, arguments = CASES[n] and CASES[n][1] } }
      msgs[#msgs + 1] = { jsonrpc = "2.0", id = 20 + i, method = "tools/call",
        params = { name = n, arguments = vim.tbl_extend("force", CASES[n] and CASES[n][1] or {}, extra) } }
    end
    return msgs
  end
  local _, listed = serve(work, nil, {})
  local got
  got, listed = serve(work, nil, calls(listed, { force = true }))
  eq(#vim.json.encode(got[1].result) / 4 < 6000, true)
  local described = {}
  for _, t in ipairs(got[1].result.tools) do
    eq({ t.inputSchema.type, t.inputSchema.additionalProperties, t.inputSchema.anyOf, t.inputSchema.oneOf, #t.description < 250 },
      { "object", false, nil, nil, true }, t.name)
    eq(t.annotations, { readOnlyHint = true, destructiveHint = false, idempotentHint = true, openWorldHint = false }, t.name)
    described[t.name] = true
  end
  eq(vim.fn.sort(vim.tbl_keys(CASES)), vim.fn.sort(vim.tbl_keys(described)), "a tool listed without a case here, or a case for none")
  for i, n in ipairs(listed) do
    local r = got[10 + i].result
    eq({ r.isError, r.content[1].text:sub(1, #CASES[n][2]) }, { false, CASES[n][2] }, n)
    eq({ got[20 + i].result.isError, got[20 + i].result.content[1].text:match("^unknown argument force") ~= nil }, { true, true }, n)
    eq(got[0].result.instructions:find(n, 1, true) ~= nil, true, n)
  end
  -- A task's private socket enables delegate. Neither a search nor idempotent, even in a small repo.
  local delegating = serve(work, { SEPAL_DELEGATE = T .. "/missing" }, {
    { id = 2, method = "tools/call", params = { name = "delegate", arguments = { task = "read a.txt", edit = true } } },
    { id = 3, method = "tools/call", params = { name = "delegate", arguments = { task = "x", cmd = "sh" } } },
  })
  local tool = delegating[1].result.tools[1]
  eq({ tool.name, tool.annotations.readOnlyHint, tool.annotations.idempotentHint, tool.inputSchema.additionalProperties },
    { "delegate", false, false, false })
  eq(delegating[2].result.isError, true)
  eq(delegating[3].result.content[1].text:match("^unknown argument cmd"), "unknown argument cmd")
  -- narrowed: only the tools named, the instructions naming only them, the others unknown
  local narrowed, only = serve(work, { SEPAL_MCP_TOOLS = "find_symbol" }, calls({ "find_symbol", "outline_file" }, {}))
  eq({ only, narrowed[0].result.instructions:find("outline", 1, true), narrowed[12].error.message }, { { "find_symbol" }, nil, "no such tool: outline_file" })
  eq(narrowed[11].result.content[1].text:sub(1, #CASES.find_symbol[2]), CASES.find_symbol[2])
  -- read-only: drops edit-only review_changes while keeping all four read tools
  local ro_got, ro_list = serve(work, { SEPAL_MCP_READONLY = "1" }, calls({ "review_changes" }, {}))
  eq({ ro_list, ro_got[0].result.instructions:find("review_changes", 1, true), ro_got[11].error.message },
    { { "outline_file", "find_symbol", "get_definition", "search_code" }, nil, "no such tool: review_changes" })
  -- table-member function gets its field name, not the enclosing table's
  sh("printf 'M._t = { a = 1, reset = function()\\n  x = x + 1\\nend }\\n' > tbl.lua && git add tbl.lua")
  local tbl_res = serve(work, { SEPAL_MCP_READONLY = "1" }, {
    { jsonrpc = "2.0", id = 6, method = "tools/call", params = { name = "search_code", arguments = { pattern = "x \\+ 1", path = "tbl.lua" } } },
  })
  eq(tbl_res[6].result.content[1].text, "tbl.lua:2 in reset (1-3): x = x + 1")
  sh("git rm -qf tbl.lua")
  -- $SEPAL_MCP_PROFILE: a line per call there; names past 8 a call are named, not dropped
  local nine = serve(work, { SEPAL_MCP_PROFILE = T .. "/profile" }, { { jsonrpc = "2.0", id = 5, method = "tools/call",
    params = { name = "find_symbol", arguments = { name = "a b c d e f g h greet" } } } })
  eq(nine[5].result.content[1].text:match("[^\n]+$"), "… the answer is full: ask again for: greet")
  eq((read(T .. "/profile") or ""):match('^%s*[%d.]+ ms%s+%d+ bytes  find_symbol {"name":"a b c d e f g h greet"}\n$') ~= nil, true)
  -- outside a git repo: no git tools
  local dir = T .. "/nogit"
  vim.fn.mkdir(dir, "p")
  put(dir .. "/g.lua", "return 1\n")
  local nogit, there = serve(dir, nil, calls({ "outline_file", "get_definition" }, {}))
  eq({ there, nogit[0].result.instructions:find("definition", 1, true), nogit[12].error.message }, { { "outline_file" }, nil, "no such tool: get_definition" })
  eq(nogit[11].result.content[1].text, "g.lua: 1 lines, short: all of it\n1: return 1")
  -- bad arguments fail before any work: the tool's function never runs
  local mcp = require("sepal.transport.mcp")
  mcp.cwd = work
  local ran, was = 0, mcp.definition
  mcp.definition = function() ran = ran + 1; return "" end
  local function call(a) return mcp.handle({ id = 1, method = "tools/call", params = { name = "get_definition", arguments = a } }).result end
  local bad = { call({ name = "greet", force = true }), call({ path = "g.lua" }), call({ name = 3 }), call("greet") }
  mcp.definition = was
  eq({ ran, vim.tbl_map(function(r) return { r.isError, r.content[1].text } end, bad) }, { 0, {
    { true, "unknown argument force: get_definition takes callers, name, path" }, { true, "missing argument name" },
    { true, "name: a string" }, { true, "arguments: an object" } } })
  -- an answer of long lines: cut at whole characters, saying so
  sh("printf 'é%.0s' $(seq 300) > long.txt && git add long.txt")
  local bytes = mcp.BYTES
  mcp.BYTES = 100
  local text = mcp.handle({ id = 1, method = "tools/call", params = { name = "outline_file", arguments = { path = "long.txt" } } }).result.content[1].text
  mcp.BYTES = bytes
  eq({ text:find("é\n…", 1, true) ~= nil, text:match("[^\n]+$") }, -- 100 would split an é
    { true, "… cut at 99 bytes: ask for fewer names or paths, or read the lines" })
  sh("git rm -qf g.lua long.txt && rm big.txt")
end)

test("a pi-acp run spawns pi through sepal's wrapper with the MCP's config in its environment", function()
  clean(); reset()
  local bin = T .. "/bin"
  vim.fn.mkdir(bin, "p")
  put(bin .. "/pi-acp", "#!/bin/sh\nexec " .. vim.v.progpath .. " --clean -l " .. FIXTURES .. "/fake_acp.lua\n")
  vim.uv.fs_chmod(bin .. "/pi-acp", 493) -- rwxr-xr-x
  local pi_cmd = vim.env.PI_ACP_PI_COMMAND
  vim.env.PI_ACP_PI_COMMAND = nil
  start("what is here?", "btw", { cmd = { bin .. "/pi-acp" }, transport = "acp" })
  vim.env.PI_ACP_PI_COMMAND = pi_cmd
  local pi = vim.trim(read(T .. "/pi") or "")
  local wrapper, sepia, mcp = pi:match("^(.-)%|(.-)%|(.*)$")
  local json = vim.json.decode(mcp or "")
  eq({ wrapper:match("pi/pi$") ~= nil, sepia, type(json) == "table" and json.args[3]:match("mcp%.lua$") ~= nil and json.env.SEPAL_RTP ~= nil or false },
    { true, "pi", true })
  eq(vim.trim(read(T .. "/mcp") or ""), "sepal") -- the session/new offer is unchanged
  reset()
  put("sample.lua", "local function load_item() end\n")
  put("large.txt", ("filler\n"):rep(24000))
  start("Where is load_item defined?", "btw", { cmd = { bin .. "/pi-acp" }, transport = "acp" })
  eq({ vim.trim(read(T .. "/pi") or ""):sub(-1), read(T .. "/mcp") }, { "|", nil })
  clean()
end)

test("a claude-agent-acp run is told its context and quota left by a hook, unless the user set Claude Code's counter; other agents aren't", function()
  clean()
  local bin = T .. "/bin"
  vim.fn.mkdir(bin, "p")
  put(bin .. "/claude-agent-acp", "#!/bin/sh\nexec " .. vim.v.progpath .. " --clean -l " .. FIXTURES .. "/fake_acp.lua\n")
  vim.uv.fs_chmod(bin .. "/claude-agent-acp", 493) -- rwxr-xr-x
  local OWN = "CLAUDE_CODE_TOTAL_TOKENS_REMINDER"
  local own = vim.env[OWN]
  vim.env[OWN] = nil
  local C = sepal.config()
  local agents = C.agents
  local function use(cmd, env) reset(); C.agents = { { name = "fake", transport = "acp", cmd = cmd, env = env } } end
  local function told(cmd, env)
    use(cmd, env)
    run({ "Goal: anything" })
    local meta = read(T .. "/meta")
    local opts = meta and vim.json.decode(meta).claudeCode.options
    if cmd == FAKE then eq(opts, nil) else eq(opts.disallowedTools, { "Agent", "Task", "ScheduleWakeup", "ReportFindings", "ListAgents", "SendMessage" }) end
    return { vim.trim(read(T .. "/countdown") or ""), opts ~= nil and opts.settings ~= nil }
  end
  local claude = { bin .. "/claude-agent-acp" }
  local got = { told(claude), told({ "env", bin .. "/claude-agent-acp" }), told(claude, { [OWN] = "padded-countdown" }), told(FAKE) }
  vim.env[OWN] = "off"
  got[5] = told(claude)
  vim.env[OWN] = nil
  eq(got, { { "off", true }, { "off", true }, { "padded-countdown", false }, { "-", false }, { "off", false } })

  -- what the hook prints while it runs: the last usage (a compaction's is lower again) and the quota
  use(claude)
  vim.env.SEPAL_HOLD, vim.env.SEPAL_USAGE = "1", '{"used":51000,"size":1000000}'
  vim.env.SEPAL_QUOTA = '{"pools":[{"poolId":"plan","label":"Plan usage","meters":[{"label":"5-hour limit","usedPercent":62.3},{"label":"Weekly limit"}]},'
    .. '{"poolId":"seven_day_opus","label":"Opus weekly","meters":[{"label":"Weekly limit","usedPercent":10}]},{"poolId":"extra_usage","label":"Extra usage","meters":[{"label":"Monthly","usedPercent":5}]}]}'
  notified(function()
    send({ "Goal: hooked" })
    local cmd
    local function hook(input)
      if not cmd and read(T .. "/meta") then
        cmd = vim.json.decode(read(T .. "/meta")).claudeCode.options.settings.hooks.PostToolBatch[1].hooks[1].command
      end
      local r = cmd and vim.system({ "sh", "-c", cmd }, { stdin = input, text = true }):wait()
      return r and r.code == 0 and r.stdout ~= "" and vim.json.decode(r.stdout).hookSpecificOutput.additionalContext or nil
    end
    local want = "context: 949000 of 1000000 tokens left · 5-hour limit: 37% left · Opus weekly: 90% left"
    vim.wait(5000, function() return hook("{}") == want end, 20)
    eq({ hook("{}"), hook('{"agent_id":"a1"}'), hook('{"tool_response":"\\"agent_id\\":"}') }, { want, nil, want })
    go(newest())
    idle()
    vim.wait(5000, function() return hook("{}") == nil end, 20)
    eq(hook("{}"), nil) -- its file went with the agent
  end)

  -- the panel's header shows the plan's session and week, also with the hook off, until they reset
  local panel = require("sepal.panel")
  local function limits(resets)
    use(claude)
    vim.env[OWN] = "off"
    vim.env.SEPAL_QUOTA = ('{"pools":[{"poolId":"plan","meters":[{"meterId":"five_hour","usedPercent":62.3,"resetsAt":"%s"},'
      .. '{"meterId":"seven_day","usedPercent":91}]},{"poolId":"seven_day_opus","meters":[{"meterId":"seven_day","usedPercent":10}]}]}'):format(resets)
    run({ "Goal: limits" })
    panel.render()
    return panel_lines()[3]
  end
  vim.cmd("Sepal panel")
  eq(limits("2999-01-01T00:00:00.000Z"), " claude session 37% left · week 9% left")
  assert(vim.tbl_contains(hl_on(panel_lines()[3]), "SepalError"), "a nearly used up week is red")
  eq(limits("2020-01-01T00:00:00.000Z"), " claude week 9% left")
  vim.cmd("Sepal panel")
  panel.quota = {}
  C.agents, vim.env[OWN] = agents, own
  reset(); clean()
end)

print(("%d/%d passed"):format(n - fails, n))
if vim.env.SEPAL_PROFILE then require("jit.p").stop() end
vim.fn.delete(T, "rf")
os.exit(fails == 0 and 0 or 1)
