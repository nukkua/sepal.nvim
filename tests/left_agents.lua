-- nvim -l tests/left_agents.lua [model] [runs] [tasks]  (from the repo root; it spends real tokens or your plan's
-- quota: about $0.2 a run with opus). tasks is comma-separated: "rename,signature"
-- What telling Claude its context and quota left (sepal.transport.acp) is worth: claude-agent-acp gets tasks with a check
-- on a fixed commit of this repo, through sepal's own transport, with the line ("on") and without it ("off"), in turns.
-- Prints what each arm gets right, its cost, its context at the end and its time. Short tasks only show what the line costs:
-- to see a gain, give it ones that fill the window. $SEPAL_AGENTS_TASKS: a Lua file returning { repo = path,
-- commit = ref (nil: HEAD), tasks = { { name, edit = task, check = shell command }, … } }, as in tests/mcp_agents.lua.
local model, runs, only = arg[1] or "opus", tonumber(arg[2]) or 3, arg[3] and vim.split(arg[3], ",")
vim.opt.rtp:prepend(vim.uv.cwd())
local set = vim.env.SEPAL_AGENTS_TASKS and dofile(vim.env.SEPAL_AGENTS_TASKS) or { repo = vim.uv.cwd(), commit = "28a8eac", tasks = {
  { name = "rename", edit = "Goal: rename the function stat_bg of lua/sepal/git.lua to stats_bg, everywhere it is used, tests included.",
    check = "! git grep -qw stat_bg && test $(git grep -ow stats_bg -- lua tests | wc -l) -eq 4" },
  { name = "signature", edit = "Goal: swap the first two parameters of delete_refs_bg in lua/sepal/git.lua (prefixes first, then root) and update every caller.",
    check = "git grep -q 'function M.delete_refs_bg(prefixes, root, cb)' && git grep -q 'git.delete_refs_bg(prefixes, root)' && ! git grep -q 'delete_refs_bg(root'" },
} }
local T = vim.fn.tempname()
vim.fn.mkdir(T, "p")
local function sh(...)
  local r = vim.system({ ... }, { text = true }):wait()
  assert(r.code == 0, r.stderr)
end

-- reads, edits and searches only: no command that could reach out of the clone
local SAFE = { "git grep", "git diff", "git status", "grep", "rg", "ls", "cat", "head", "tail", "wc" }
local function allowed(ev)
  if ev.kind ~= "execute" then return ev.kind ~= "fetch" and ev.kind ~= "other" end
  local cmd = ev.title:gsub("^`(.*)`$", "%1")
  return not cmd:find("[;&|$`<>\n]") and vim.iter(SAFE):any(function(c) return vim.startswith(cmd, c .. " ") end)
end

local function one(task, arm, i)
  local wt = ("%s/%s-%s-%d"):format(T, task.name, arm, i)
  sh("git", "clone", "-q", set.repo, wt)
  sh("git", "-C", wt, "checkout", "-q", "--detach", set.commit or "HEAD")
  local r, t0 = { task = task.name, arm = arm, cost = 0, used = 0, calls = 0 }, vim.uv.now()
  local seen, over = {}, false
  local acp = require("sepal.transport.acp")
  local h = assert(acp.start({ cwd = wt, model = model,
    agent = { cmd = { "claude-agent-acp" }, mode = "acceptEdits", env = arm == "off" and { SEPAL_TOKENS_LEFT = "off" } or nil },
    on_event = function(ev)
      if ev.type == "usage" then r.used, r.cost = ev.used, ev.cost and ev.cost.amount or r.cost
      elseif ev.type == "tool" and not seen[ev.id] then seen[ev.id] = true; r.calls = r.calls + 1
      elseif ev.type == "permission" then
        local want = allowed(ev) and "allow_once" or "reject_once"
        for _, o in ipairs(ev.options) do if o.kind == want then return ev.respond(o.id) end end
        ev.respond()
      elseif ev.type == "started" then r.model = ev.model
      elseif ev.type == "turn_end" then r.error, over = ev.error, true
      elseif ev.type == "exit" then r.error, over = not over and (ev.stderr or "exit") or r.error, true end
    end }))
  h.prompt(task.edit .. " Don't run the tests." .. (arm == "on" and "\n" .. acp.LEFT_NOTE or ""))
  if not vim.wait(900000, function() return over end, 50) then r.error = "15 minutes" end
  h.close()
  r.secs = (vim.uv.now() - t0) / 1000
  r.right = not r.error and vim.system({ "sh", "-c", task.check }, { cwd = wt }):wait().code == 0
  print(("%s %-10s %-3s $%.3f %7d context %3d calls %4ds %s %s"):format(r.right and "ok  " or "MISS", r.task, arm, r.cost, r.used, r.calls, r.secs, r.model or "", r.error or ""))
  return r
end

local sum = {}
for i = 1, runs do
  for _, t in ipairs(set.tasks) do
    -- the first of a pair pays for the prompt cache: each arm goes first in turn
    for _, arm in ipairs(only and not vim.tbl_contains(only, t.name) and {} or i % 2 == 1 and { "off", "on" } or { "on", "off" }) do
      local r, s = one(t, arm, i), sum[arm] or { n = 0, right = 0, cost = 0, used = 0, calls = 0, secs = 0 }
      sum[arm], s.n, s.right = s, s.n + 1, s.right + (r.right and 1 or 0)
      for _, k in ipairs({ "cost", "used", "calls", "secs" }) do s[k] = s[k] + r[k] end
    end
  end
end
print(("\n%-4s %7s %8s %9s %6s %6s"):format("arm", "right", "cost", "context", "calls", "secs"))
for _, arm in ipairs({ "off", "on" }) do
  local s = sum[arm]
  if s then print(("%-4s %3d/%-3d  $%.3f %9.0f %6.1f %6.0f"):format(arm, s.right, s.n, s.cost / s.n, s.used / s.n, s.calls / s.n, s.secs / s.n)) end
end
vim.fn.delete(T, "rf")
