-- sepal.session — a task's life: a worktree of what you see, the agent working there alone
-- (through a transport, sepal.transport: it never touches an agent's own files), sepal running the
-- task's check itself (`Done when:`), one more try for the agent if the check fails, then landing
-- the result in your work tree as unstaged changes (on its own with land = "auto"). You're pulled
-- in only when something needs you. At most max_running tasks run at once, the rest wait in a queue.

local M = {}
local git = require("sepal.git")
local inbox = require("sepal.inbox")
local contract = require("sepal.contract")
local formatters = require("sepal.formatters")
local function swarm() return require("sepal.swarm") end

local function sepal() return require("sepal") end
local function C() return require("sepal").config() end
local function notify(...) return sepal().notify(...) end
local WARN, ERROR = vim.log.levels.WARN, vim.log.levels.ERROR
-- the card's activity for a tool call titled only by its tool's name, by the ACP kind of tool
local VERB = { read = "reading", edit = "editing", delete = "deleting", move = "moving", search = "searching",
  think = "thinking", fetch = "fetching" }
-- a bare command (or pi's devin_sidekick) says nothing: a whimsical word instead, like Claude Code's, kept while the card shows one
local WORDS = { "brewing", "pondering", "conjuring", "tinkering", "noodling", "percolating", "musing", "simmering",
  "whirring", "crafting", "churning", "spelunking", "cogitating", "marinating", "wrangling", "puzzling" }
local function whim(was) return vim.tbl_contains(WORDS, was) and was or WORDS[math.random(#WORDS)] end
-- what an agents entry carries into a task (r and c use it again)
M.AGENT_FIELDS = { "cmd", "model", "transport", "env", "mode", "readonly_mode", "options", "idle", "blocked", "submit", "idle_ms" }
function M.agent_of(a)
  local out = {}
  for _, k in ipairs(M.AGENT_FIELDS) do out[k] = a[k] end
  return out
end
-- e's agent: the one picked for it (agents option), else cmd
local function agent_of(e)
  if e.agent and e.agent.cmd then return e.agent end
  return sepal()._migrate(vim.tbl_extend("force", e.agent or {}, { cmd = C().cmd }))
end
function M.cmd(e) return agent_of(e).cmd end
-- e's transport: "acp" (the default) or "term"
local function transport(e) return agent_of(e).transport or "acp" end
M.transport = transport
-- the model for e's run: a swarm verifying its tasks (v): its verify model (m on it), else
-- models.verify, else its own; else its agent's, else its kind's (models option)
local function model_name(e)
  local kind = e.kind == "auto" and "implement" or e.kind
  return e.verifying and (e.verify_model or (C().models or {}).verify) or e.agent and e.agent.model or (C().models or {})[kind or "implement"]
end
M.model_name = model_name
-- m with e's reasoning level, as the panel shows it: its agent's effort or thought_level option, else its model's ":high"
local function leveled(e, m)
  local o = e.agent and e.agent.options
  local th = type(o) == "table" and (type(o.effort) == "string" and o.effort or type(o.thought_level) == "string" and o.thought_level)
  if not th then
    local s = (model_name(e) or ""):match(":(%a+)$")
    if s and require("sepal.panel").THINKING[s:lower()] then th = s end
  end
  return m and th and not m:find(":%a+$") and m .. ":" .. th or m
end
local readonly = contract.readonly
-- Only an explicit auto task gets the delegation socket, never a feat or a swarm's tasks.
local function delegates(e) return e.kind == "auto" and transport(e) == "acp" end
M.delegates = delegates

-- running work per entry id: { job (the agent, check or prepare), buf (the agent's terminal), stopped }
local jobs = {}
local queue = {} -- { e, prompt, from } waiting for a free slot (max_running), oldest first
local landing = {} -- id -> "being landed"/"being taken back": its plan runs off the main loop
-- every slot taken: a read-only run doesn't take one (no worktree)
local function slots()
  local n = 0
  for _, j in pairs(jobs) do if not j.btw then n = n + (j.width or 1) end end
  return math.max(0, (C().max_running or math.huge) - n)
end
local function full() return slots() == 0 end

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
local function plural(n, word) return ("%d %s%s"):format(n, word, n == 1 and "" or "s") end
-- the last n lines of a check's output, without color codes, at most 4000 bytes: it goes in the agent's prompt; true if cut.
-- Cut, half of them are the first lines saying what failed (a test's FAIL before the other tests' output, a compiler's
-- first error) with the two after each: the agent fixes from them instead of searching the log
local FAILS = { "fail", "error", "panic", "exception", "traceback", "assert", "not ok", "✘", "✗" }
local function tail(s, n)
  s = vim.trim((s or ""):gsub("\27%[[%d;?]*%a", ""))
  local folded, prev, run_count = {}, nil, 0 -- a run of the same line (noise, a progress bar) is one line: "line (×N)"
  for l in (s .. "\n"):gmatch("([^\n]*)\n") do
    if l == prev then run_count = run_count + 1
    else
      if prev then folded[#folded + 1] = run_count > 1 and ("%s (×%d)"):format(prev, run_count) or prev end
      prev, run_count = l, 1
    end
  end
  if prev then folded[#folded + 1] = run_count > 1 and ("%s (×%d)"):format(prev, run_count) or prev end
  local cut = #folded > n
  if cut then
    local out, kept, last = {}, 0, 0
    for i = 1, #folded - n do
      if kept >= n / 2 then break end
      local l = folded[i]:lower()
      if vim.iter(FAILS):any(function(w) return l:find(w, 1, true) end) then
        for k = math.max(i, last + 1), math.min(i + 2, #folded - n) do
          if k > last + 1 and last > 0 then out[#out + 1] = "…" end
          out[#out + 1], kept, last = folded[k], kept + 1, k
        end
      end
    end
    if kept > 0 then out[#out + 1] = "…" end
    vim.list_extend(out, folded, #folded - (n - kept) + 1)
    folded = out
  end
  s = table.concat(folded, "\n")
  if #s <= 4000 then return s, cut end
  local i = #s - 3999 -- a long line (minified, a progress bar): its end, cut at a character
  return "…" .. s:sub(i + vim.str_utf_start(s, i)), true
end

local function ref(e, what) return "refs/sepal/" .. e.id .. "/" .. what end
local function wtdir(e)
  local dir = vim.fs.joinpath(C().worktrees, inbox.key(e.root), e.id)
  -- legacy fallback for worktrees made before inbox.key, don't copy: new paths use inbox.key
  local legacy = vim.fs.joinpath(C().worktrees, (e.root:gsub("[^%w]", "-")), e.id)
  return not vim.uv.fs_stat(dir) and vim.uv.fs_stat(legacy) and legacy or dir
end

-- e's worktree goes, with those its subagents left (sepal.delegate) when nvim died before they ended
local function clear(e, wt)
  if vim.uv.fs_stat(wt) then git.remove_worktree(e.root, wt) end
  local dir, prefix = vim.fs.dirname(wt), vim.fs.basename(wt) .. "-sub-"
  for name in vim.fs.dir(dir) do
    if vim.startswith(name, prefix) and not name:find(".old-", 1, true) then git.remove_worktree(e.root, vim.fs.joinpath(dir, name)) end
  end
end

-- the task's check ("Done when: make test") and title (Goal, else its first line)
local FIELDS = { { "Done when", "^%s*Done when:%s*(.-)%s*$" }, { "Goal", "^%s*Goal:%s*(.-)%s*$" } }
function M.parse(text)
  local f = {}
  for l in (text .. "\n"):gmatch("([^\n]*)\n") do
    for _, k in ipairs(FIELDS) do
      local v = l:match(k[2])
      if v and v ~= "" and not f[k[1]] then f[k[1]] = v end
    end
  end
  return f["Done when"], first(f.Goal or text, 40) or "task"
end


local function bufs_by_name()
  local by = {}
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(b) then
      local name = vim.api.nvim_buf_get_name(b)
      if name ~= "" then by[name] = by[name] or b end
    end
  end
  return by
end
-- a task gets what's on disk: say which of root's files have edits it won't see
local function warn_unsaved(root)
  local names = {}
  for name, b in pairs(bufs_by_name()) do
    local rel = vim.bo[b].modified and vim.bo[b].buftype == "" and vim.fs.relpath(root, name)
    if rel then names[#names + 1] = rel end
  end
  table.sort(names)
  if #names > 0 then notify("▲ unsaved changes in " .. table.concat(names, ", ") .. ": the agent gets the saved version", WARN) end
end
-- reload the buffers of files that changed on disk (:checktime alone skips hidden buffers)
local function reload(changes, bufs)
  for _, c in ipairs(changes) do
    local b = bufs[c.path]
    if b then vim.api.nvim_buf_call(b, function() pcall(vim.cmd, "silent! checktime") end) end
  end
end

local function facts(e)
  local f = {}
  if e.stat and e.stat.files > 0 then f[#f + 1] = ("%s +%d −%d"):format(plural(e.stat.files, "file"), e.stat.add, e.stat.del) end
  if e.check and e.checked ~= nil then f[#f + 1] = e.check .. (e.checked and " ✔" or " ✘") end
  return #f > 0 and " · " .. table.concat(f, " · ") or ""
end
local function with_assumptions(msg, e)
  for _, a in ipairs(e.assumptions or {}) do msg = msg .. "\n· " .. a end
  return msg
end


-- the run is over: the worktree goes (its result is a commit), the entry gets its status
local function finish(e, wt, status, extra)
  local j = jobs[e.id]
  jobs[e.id] = nil
  if j and j.handle then pcall(j.handle.close) end -- a warm start whose run never came: no process left
  if j and j.t0 then e.duration = (e.duration or 0) + math.floor((vim.uv.now() - j.t0) / 1000 + 0.5) end -- every run's, kept
  if wt and wt ~= e.root then git.remove_worktree(e.root, wt) end -- never your repo itself
  e.status, e.activity = status, nil -- usage stays: the card shows what the run used
  for k, v in pairs(extra or {}) do e[k] = v end
  if e.escalated then -- the stronger try's metrics, and both together
    local a, b = e.escalated.first, M._metrics(e)
    e.escalated.second = b
    e.escalated.total = { attempts = a.attempts + b.attempts, used = (a.used or 0) + (b.used or 0),
      cost = (a.cost or b.cost) and (a.cost or 0) + (b.cost or 0) or nil }
  end
  if e.bout then -- one of a best of n: the bout decides once all of it is over
    inbox.changed(e)
    vim.schedule(M._next)
    return M._bout_over(e)
  end
  local auto = status == "planned" and #(e.plan or {}) == 1
  if auto then
    inbox.batch(function()
      inbox.changed(e)
      swarm().swarm(e)
    end)
  else
    inbox.changed(e)
  end
  if status == "stopped" then notify("stopped: " .. e.title)
  elseif status == "error" then notify("✘ " .. e.title .. ": " .. tostring(e.error) .. " · :Sepal inbox", ERROR)
  elseif status == "failed" then
    local tries = (e.attempts or 0) + 1
    notify(("✘ %s: `%s` %s after %d %s · :Sepal inbox"):format(e.title, e.check, e.same_way and "fails the same way" or "still fails", tries, tries == 1 and "try" or "tries"), WARN)
  elseif status == "nochange" then notify("no changes: " .. e.title .. (e.summary and ": " .. e.summary or ""))
  elseif status == "answered" then notify("● " .. e.title .. ": " .. tostring(e.summary) .. " · <CR> in :Sepal inbox reads it")
  elseif status == "planned" and not auto then
    notify(("◇ plan ready: %s · %s · s in :Sepal inbox makes the tasks, m sets a model"):format(e.title, swarm().plan_summary(e.plan)))
  end
  vim.schedule(M._next)
end

local run, show, rematch, escalate -- below

-- e's prepare, format (args: its files) or check through sh, in its own process group: kill takes what it started too (a test server)
local function shell(cmd, opts, cb, args)
  opts.text, opts.detach = true, true
  local ok, p = pcall(vim.system, vim.list_extend({ "sh", "-c", cmd, "sh" }, args or {}), opts, vim.schedule_wrap(cb))
  if not ok then return false, p end
  return true, { kill = function()
    if vim.v.exiting ~= vim.NIL then return vim.uv.kill(-p.pid, "sigkill") end -- no later to come
    vim.uv.kill(-p.pid, "sigterm")
    vim.defer_fn(function() vim.uv.kill(-p.pid, "sigkill") end, 3000) -- what ignored it
  end }
end

-- for the next turn's prompt: its agent's chat has the files as it left them, not as format did
local function reread(e)
  local j = jobs[e.id]
  return j and j.formatted and ("sepal ran `%s` on the files you changed: read one again before you edit it.\n"):format(e.format) or ""
end

-- a reply written while e ran (r) is its agent's next turn, in the same worktree. False: none waits
local function resend(e, wt)
  local text = e.next_reply
  if not text then return false end
  e.next_reply, e.attempts, e.checked, e.check_out, e.status, e.activity = nil, 0, nil, nil, "running", nil
  inbox.changed(e)
  run(e, reread(e) .. text .. "\n" .. contract.notes(e, e.session), wt)
  return true
end

local function done(e, wt)
  if not e.stat or e.stat.files == 0 then return finish(e, wt, "nochange") end
  if e.bout then return finish(e, wt, "ready") end -- the bout lands its winner
  finish(e, wt, "ready")
  if (e.land or C().land) == "auto" then return M.land(e, true) end
  notify(with_assumptions("● ready to land: " .. e.title .. facts(e) .. " · :Sepal inbox", e))
end

-- all of swarm e's tasks landed and its check (if any) passes: another agent reads them too, when a verify
-- model is set (none: v asks for it, no agent runs unasked)
local function second_look(e)
  if e.verify_model or (C().models or {}).verify then swarm().verify(e) end
end

-- sepal runs the check itself; on a failure the agent gets the output and `retries` more tries
-- e.in_check (saved): cut short in it, c reruns it on e.result (see M.resume)
local function check(e, wt)
  e.status, e.in_check = "checking", true
  inbox.changed(e)
  local ok, job = shell(e.check, { cwd = wt }, function(out)
    if not jobs[e.id] or jobs[e.id].stopped then return finish(e, wt, "stopped") end
    e.in_check = nil
    if e.kind ~= "orchestrate" and resend(e, wt) then return end -- checked again after it
    e.checked = out.code == 0
    if e.kind == "orchestrate" then -- its tasks together (see check_swarm): no agent to retry, nothing undone
      e.check_out = not e.checked and tail((out.stdout or "") .. "\n" .. (out.stderr or ""), 40) or nil
      if e.checked then notify(("✔ %s: `%s` passes on all its tasks together"):format(e.title, e.check)) end
      finish(e, wt, e.checked and "swarmed" or "needs",
        { why = not e.checked and ("`%s` fails on all its tasks together (exit %d)"):format(e.check, out.code) or nil })
      if e.checked then second_look(e) end
      return
    end
    if e.checked then e.check_out, e.same_way = nil, nil; return done(e, wt) end
    local raw = (out.stdout or "") .. "\n" .. (out.stderr or "")
    local output, cut = tail(raw, 40)
    -- a retry that fails the same way (digits out: a duration doesn't make it news) isn't fixed by more of it
    local same = (e.attempts or 0) >= 1 and e.check_out ~= nil
      and e.check_out:gsub("%d+", "#") == output:gsub("%d+", "#")
    local out_of_tries = (e.attempts or 0) >= (C().retries or 0)
    e.check_out, e.same_way = output, same and not out_of_tries or nil -- only when it cut the retries short
    if same or out_of_tries then
      if escalate(e, wt, out.code) then return end
      return finish(e, wt, "failed")
    end
    e.attempts = (e.attempts or 0) + 1
    local t = C().tournament
    if type(t) == "table" and #t > 1 and not e.bout and not C().escalate then -- escalate set: no best of n -- instead of the retry: a best of n from its try
      local fail = ("Another agent's try at this task is in your worktree already, but `%s` fails (exit %d):\n```\n%s\n```\nJudge it yourself: keep what's right, redo the rest. Fix it so it passes.")
        :format(e.check, out.code, e.check_out)
      finish(e, wt, "running", { activity = "best of " .. #t .. ": " .. table.concat(t, ", ") })
      return rematch(e, fail)
    end
    e.status, e.activity = "running", nil -- saved now (a running one with activity isn't): a quit reads in_check = nil
    inbox.changed(e)
    if cut then
      vim.fn.mkdir(wt .. "/.sepal", "p")
      pcall(vim.fn.writefile, vim.split(vim.trim(raw:gsub("\27%[[%d;?]*%a", "")), "\n", { plain = true }), wt .. "/.sepal/check.log")
    else
      os.remove(wt .. "/.sepal/check.log")
    end
    local note = cut and "That is its first failures and its end: all of it is in .sepal/check.log, search that instead of running the check again.\n" or ""
    run(e, ("`%s` failed (exit %d):\n```\n%s\n```\n%s%sFix it so it passes (fix %d of %d, then it fails); same rules as before, and end the same way.")
      :format(e.check, out.code, e.check_out, note, reread(e), e.attempts, C().retries), wt)
  end)
  if not ok then return finish(e, wt, "error", { error = "could not run the check: " .. tostring(job):match("[^\n]*") }) end
  jobs[e.id].job = job
end

-- its result is saved and formatted: the reply waiting for it, else its check, else it's done
local function settle(e, wt)
  local j = jobs[e.id]
  if not j or j.stopped then return finish(e, wt, "stopped") end -- x while its result was saved
  if resend(e, wt) then return end
  -- nothing changed (it's there already, it can't be done): no check. A retry's always runs: it failed before
  local unchanged = e.stat and e.stat.files == 0 and (e.attempts or 0) == 0
  if e.check and not unchanged then return check(e, wt) end
  done(e, wt)
end

-- the repo's formatters (or the format option) on the files e's saved result changed, saved again with what they did, then settle.
-- First on those files as they were before the task: one it changes there wasn't formatted, and formatting it
-- now would land lines the task never touched. Its exit code doesn't count (eslint --fix fails on what it
-- can't fix): that's the check's to say. e.in_check: cut short here, c runs it again on e.result, no agent
local function format(e, wt)
  if not jobs[e.id] or jobs[e.id].stopped or e.next_reply or not e.stat or e.stat.files == 0 then return settle(e, wt) end
  local all = formatters.list(e.root)
  e.format, e.format_left = formatters.names(all), nil
  local tools = vim.tbl_filter(function(f) return #formatters.of(f, e.stat.paths) > 0 end, all)
  if #tools == 0 then return settle(e, wt) end
  e.status, e.activity, e.in_check = "formatting", nil, "formatting"
  inbox.changed(e)
  local function step(f) -- f, unless x stopped it meanwhile
    return function(...)
      if not jobs[e.id] or jobs[e.id].stopped then return finish(e, wt, "stopped") end
      f(...)
    end
  end
  local function over() e.in_check = nil; settle(e, wt) end
  local function tool(paths, cb, i, bad) -- each formatter on its files of paths, one after the other, to cb(those that can't run)
    i, bad = i or 1, bad or {}
    local f = tools[i]
    if not f then return cb(bad) end
    local args = vim.tbl_map(function(p) return "./" .. p end, formatters.of(f, paths)) -- a name with a leading dash isn't a flag
    if #args == 0 then return tool(paths, cb, i + 1, bad) end
    local ok, job = shell(f.cmd .. ' "$@"', { cwd = wt }, step(function(out)
      jobs[e.id].job = nil
      if out.code == 126 or out.code == 127 then bad[#bad + 1] = ("format: `%s` can't run: %s"):format(f.name, first(out.stderr, 200) or "exit " .. out.code) end
      tool(paths, cb, i + 1, bad)
    end), args)
    if not ok then return finish(e, wt, "error", { error = "could not run format: " .. tostring(job):match("[^\n]*") }) end
    jobs[e.id].job = job
  end
  local function write(paths)
    if #paths == 0 then return over() end
    tool(paths, function(bad)
      for _, m in ipairs(bad) do notify(m, WARN) end
      jobs[e.id].formatted = true
      git.differs_bg(wt, e.result, step(function(set)
        if set and not next(set) then return over() end -- formatted already: its result stands
        git.result(e.root, wt, e.base, ref(e, "result"), e.exclude, function(result)
          if not result then return over() end
          e.result = result
          git.stat_bg(e.root, e.base, result, function(st) e.stat = st; over() end)
        end)
      end))
    end)
  end
  git.changed_bg(wt, e.base, e.result, step(function(old, new)
    local function files(paths) -- those with a formatter; no symlinks, no submodules
      return vim.tbl_filter(function(p) return (vim.uv.fs_lstat(vim.fs.joinpath(wt, p)) or {}).type == "file"
        and vim.iter(tools):any(function(f) return #formatters.of(f, { p }) > 0 end) end, paths)
    end
    old, new = files(old), files(new)
    if #old == 0 then return write(new) end
    local function back(clean) -- the task's versions again: never saved without them
      git.restore_bg(wt, e.result, old, step(function(ok)
        if not ok then return finish(e, wt, "error", { error = "could not format: git restore failed (its result is kept)" }) end
        write(vim.list_extend(clean, new))
      end))
    end
    git.restore_bg(wt, e.base, old, step(function(ok)
      if not ok then return back({}) end
      tool(old, function()
        git.differs_bg(wt, e.base, step(function(set)
          local clean = vim.tbl_filter(function(p) return set and not set[p] end, old)
          local left = #old - #clean -- said, or it looks like format never ran
          if left > 0 then e.format_left = ("format left %s alone: not formatted before the task"):format(plural(left, "file")) end
          back(clean)
        end))
      end)
    end))
  end))
end

-- an agent's turn is over (reply: its last reply, nil if none): what it did is kept even when its
-- check fails. c: what a transport agent wrote in .sepal/ (contract), over its reply when there
local function turn_over(e, wt, j, reply, c)
  c = c or {}
  if e.verifying then -- its verdict is kept beside its reply; the swarm stays swarmed only if check and verdict both pass
    reply = c.verdict or reply
    e.verifying, e.verdict = nil, reply or e.verdict
    if c.verdict then
      e.why = c.rejected and ("verify: not ok: task %s · <CR> reads what to ask of it"):format(table.concat(c.rejected, ", "))
        or e.checked == false and ("`%s` fails on all its tasks together"):format(e.check) or nil
    end
    if c.rejected then notify("▲ " .. e.title .. ": " .. e.why, WARN)
    elseif reply then notify("✔ verified: " .. e.title .. ": " .. (first(reply, 100) or "") .. " · <CR> in :Sepal inbox reads it") end
    return finish(e, wt, e.why and "needs" or "swarmed", not reply and not j.stopped and { error = "the agent ended its turn without a verdict" } or nil)
  end
  if readonly(e.kind) then -- its answer is what it did: kept whole, nothing to land
    e.answer, e.summary = reply or e.answer, first(reply, 100) or e.summary
    if reply and not j.stopped and resend(e, wt) then return end
    local status = j.stopped and "stopped" or reply and "answered" or "error"
    local extra = not reply and not j.stopped and { error = "the agent ended its turn without an answer" } or nil
    if e.kind == "orchestrate" and status == "answered" then -- a swarm: its tasks, to swarm it into
      e.assumptions = c.decisions or contract.assumptions(reply)
      local plan = c.plan or contract.plan(reply)
      if #plan > 0 then
        e.plan, status = plan, "planned"
        vim.list_extend(e.assumptions, contract.known_models(plan))
      else status, extra = "error", { error = (c.plan_error or "its reply has no Plan: list") .. " · <CR> reads it, r asks again" } end
    end
    return finish(e, wt, status, extra)
  end
  git.result(e.root, wt, e.base, ref(e, "result"), e.exclude, function(result)
    e.result = result or e.result
    local function rest()
      e.summary = first(c.summary or reply, 100) -- the reply itself isn't kept: only its summary and assumptions are shown
      local seen = {}
      for _, a in ipairs(e.assumptions or {}) do seen[a] = true end
      for _, a in ipairs(c.decisions or contract.assumptions(reply)) do -- a retry adds to them
        if not seen[a] then e.assumptions = e.assumptions or {}; e.assumptions[#e.assumptions + 1] = a end
      end
      if result then return format(e, wt) end
      settle(e, wt) -- not saved: format would write e.result over what the agent just did
    end
    if e.result then return git.stat_bg(e.root, e.base, e.result, function(st) e.stat = st; rest() end) end
    rest()
  end)
end


-- the agent's turn on prompt, in wt, through its transport (sepal.transport): its normalized events
-- show what it does, what it writes in .sepal/ (sepal.contract) is read at its end. One process
-- per turn: a next turn (a retry, r, c) resumes its session when the agent can
local SAFE = { read = true, search = true, think = true, fetch = true } -- tool kinds a read-only run may use
local WRITE = { edit = true, delete = true, move = true } -- kinds it can't do at all
-- every path is under dir (none: no)
local function within(paths, dir)
  if #paths == 0 then return false end
  for _, p in ipairs(paths) do
    p = vim.fs.normalize(p)
    if p:find("/../", 1, true) or p ~= dir and not vim.startswith(p, dir .. "/") then return false end
  end
  return true
end
-- the option to answer a permission with: of kind want_once, else want_always
local function option(options, want)
  for _, k in ipairs({ want .. "_once", want .. "_always" }) do
    for _, o in ipairs(options or {}) do if o.kind == k then return o.id end end
  end
end
run = function(e, prompt, wt, context)
  local j = jobs[e.id]
  if context then prompt = e.task .. context .. "\n" .. contract.notes(e, false, true) end
  local ro = readonly(e.kind)
  local answers = e.kind == "btw" or e.kind == "guide" -- their chat is the question and its answer, no tool calls
  local chat = require("sepal.chat")
  contract.clear(wt)
  chat.add(e.id, (chat.get(e.id) and "\n\n" or "") .. "› " .. (first(prompt, 200) or "") .. "\n\n")
  e.model = leveled(e, model_name(e)) or e.model -- till it says
  local text, seen, over, sent = {}, {}, false, false
  local thinking = false -- its thought chunks so far are a quote in the chat, ended by what comes next
  local function said(t)
    if thinking then chat.add(e.id, "\n\n") end
    thinking = false
    chat.add(e.id, t)
  end
  local h = j.handle -- a warm start (see warm): its session opens on wt, its events come here
  local timer, t0 = vim.uv.new_timer(), vim.uv.now()
  local stop_delegate
  local function close()
    over, j.asking, j.pending, j.socket = true, nil, nil, nil
    if stop_delegate then stop_delegate() end
    timer:stop(); timer:close()
    if h then h.close() end
    j.handle = nil -- this turn's process is gone: a later one (a retry) starts its own
  end
  local function ended(reason, err)
    if reason == "cancelled" then j.stopped = true end
    close()
    if reason == "error" and not j.stopped then return finish(e, wt, "error", { error = "the agent failed: " .. tostring(err) }) end
    local c, written = {}, nil
    c.summary, c.decisions, written = contract.read_result(wt)
    -- its worktree goes, and its reply is told not to repeat the file: the chat is where all of it can be read
    if not ro and (written or "") ~= "" then said("\n\n" .. written .. "\n") end
    if e.verifying then c.verdict, c.rejected = contract.read_verdict(wt)
    elseif e.kind == "orchestrate" then c.plan, c.plan_error = contract.read_plan(wt) end
    local reply = table.concat(text)
    turn_over(e, wt, j, vim.trim(reply) ~= "" and reply or nil, c)
  end
  -- the prompt once its session is there: a new one (it couldn't load the old) gets the task again
  local function send(resumed)
    if sent or not h then return end
    sent = true
    local p = prompt
    if not resumed and not e.verifying and not vim.startswith(prompt, e.task) then
      local base = e.base0 or e.base
      local where = not readonly(e.kind) and base and (" (git diff " .. base .. " shows it: start from that)") or ""
      p = e.task .. "\n" .. contract.notes(e) .. "\n\n---\nYour earlier session is gone; what you did is in your worktree already" .. where .. ". Now:\n" .. prompt
    end
    h.prompt(p)
  end
  local started
  -- what the task lists from outside the repo (<c-c><c-p>'s pasted images, a skill's folder): it may read those
  local reads = {}
  for l in vim.gsplit(e.task, "\n") do
    reads[#reads + 1] = l:match("^%s*%- @(/.-)%s*$") or l:match("^Skill /[%w_%-]+: read .- first and follow it; paths in it are relative to (/.-)/$")
  end
  local function readable(paths)
    for _, r in ipairs(reads) do if within(paths, r) then return true end end
  end
  local function permission(ev, dir, read_only)
    local verdict -- allow, reject, nil: you answer it
    local p = C().permissions or "worktree"
    if read_only and (SAFE[ev.kind] or within(ev.paths, dir .. "/" .. contract.DIR)) then verdict = "allow"
    elseif read_only and WRITE[ev.kind] then verdict = "reject" -- a read-only run writes to .sepal/ only
    elseif p == "allow" or p == "worktree" and (within(ev.paths, dir) or ev.kind == "read" and readable(ev.paths)) then verdict = "allow" end
    -- a read-only run's other asks (a shell command, …) follow `permissions` like a feat's
    if ev.respond and verdict then
      local id = option(ev.options, verdict)
      if id or verdict == "reject" then return ev.respond(id) end -- no reject option: cancelled
    end
    if j.asking then -- parallel subagents can ask while you're answering the first one
      j.pending = j.pending or {}
      table.insert(j.pending, ev)
      return
    end
    j.asking, e.activity = ev, "needs you"
    inbox.render()
    notify("▲ " .. e.title .. ": " .. tostring(ev.title) .. (ev.respond and " · a in :Sepal inbox answers" or " · :Sepal open"), WARN)
  end
  local delegated, costs = 0, {}
  local function dollars(ev)
    return type(ev.cost) == "table" and ev.cost.currency == "USD" and tonumber(ev.cost.amount) or nil
  end
  local function budget(cost)
    if C().budget and cost and cost > C().budget and not j.stopped then
      notify(("▲ %s: spent $%.2f, over budget ($%.2f): stopped, what it did is kept · c continues"):format(e.title, cost, C().budget), WARN)
      M.stop(e)
    end
  end
  local function event(ev)
    if over then return end
    local t = ev.type
    if t == "started" then
      started = ev
      if ev.session_id and ev.session_id ~= e.session then
        e.session = ev.session_id
        inbox.save(e.root) -- now, not when it finishes: a quit mid-run keeps the chat for r
      end
      if ev.model then e.model = leveled(e, ev.model) end
      if not ev.resumed then e.session_cost = nil end -- a new session's cost counts from 0
      -- "claude-opus-5-5" runs as "Opus 5.5" (its default's name): the same model, no warning
      local panel = require("sepal.panel")
      if ev.wanted and ev.model ~= ev.wanted and (not ev.model or panel.model(ev.model):lower() ~= panel.model(ev.wanted):lower()) then
        notify(("▲ %s: the agent has no model %s: it runs on %s"):format(e.title, ev.wanted, ev.model or "its default"), WARN)
      end
      if ev.no_mode then notify(("▲ %s: the agent has no mode %s: it runs in its own"):format(e.title, ev.no_mode), WARN) end
      if ev.no_options then notify(("▲ %s: the agent doesn't take %s: it runs on its own"):format(e.title, ev.no_options), WARN) end
      inbox.render()
      send(ev.resumed)
    elseif t == "message" then
      text[#text + 1] = ev.text
      said(ev.text)
    elseif t == "thought" then
      chat.add(e.id, (thinking and "" or "> ") .. ev.text:gsub("\n", "\n> "))
      thinking = true
    elseif t == "tool" then
      local was, title = e.activity, tostring(ev.title):gsub(vim.pesc(wt .. "/"), ""):gsub(vim.pesc(wt), "."):gsub(vim.pesc(vim.env.HOME or "\0"), "~")
      -- a bare tool name ("Terminal", "bash") says less than what it does
      e.activity = not title:find("%s") and ((ev.kind == "execute" or title == "devin_sidekick") and whim(was) or VERB[ev.kind]) or title
      -- in the chat once it's over: its first title is often only the tool's name ("bash")
      if not answers and (ev.status == "completed" or ev.status == "failed") and not seen[ev.id] then
        seen[ev.id] = true
        said("\n" .. (ev.status == "failed" and "✘ " or "● ") .. title .. "\n")
      end
      -- pi-acp sends an update per streamed argument and output chunk: redraw only when the line changes
      if e.activity ~= was then inbox.render_soon() end
    elseif t == "usage" then
      local cost = dollars(ev)
      if cost then -- ACP's is the session's so far: a resumed session (a retry, r, c) adds only what's new
        -- shortcut: a lower one is taken as the agent counting again from 0; one that restarts and climbs past the old total undercounts
        if cost < (e.session_cost or 0) then e.session_cost = 0 end
        e.cost, e.session_cost = (e.cost or 0) - (e.session_cost or 0) + cost, cost
      end
      e.usage = { used = ev.used, limit = type(ev.size) == "number" and ev.size or nil, cost = cost or nil }
      budget(cost and cost + delegated)
      inbox.render_soon()
    elseif t == "quota" then
      local panel = require("sepal.panel")
      for _, k in ipairs({ "session", "week" }) do panel.quota[k] = ev[k] or panel.quota[k] end
      inbox.render_soon()
    elseif t == "permission" then permission(ev, wt, ro)
    elseif t == "turn_end" then ended(ev.reason, ev.error)
    elseif t == "exit" then
      if j.stopped then return ended("cancelled") end -- x: what it did so far is kept
      close()
      local why = first(ev.stderr, 200)
      finish(e, wt, "error", { error = sent and "the agent quit before it was done (exit " .. tostring(ev.code) .. ")"
        or "the agent didn't start: " .. (why or ("exit " .. tostring(ev.code))) })
    end
  end
  if delegates(e) then
    j.socket = j.socket or vim.fn.tempname()
    local cards = {} -- delegated part -> its row under e's card in the panel (e.subagents, never saved)
    -- whose agent and model a part runs on: the one its difficulty maps to, else e's
    local function owner(p) return p.agent and { agent = p.agent, kind = "subagent" } or e end
    stop_delegate = require("sepal.delegate").listen(j.socket, { root = e.root, cwd = wt, agent = agent_of(e), model = model_name(e),
      reserve = function(n)
        -- The waiting parent lends its own slot, even with max_running = 1. Reserve the rest before snapshotting.
        local previous = j.width or 1
        j.width = 1
        local width = math.min(n, 1 + slots())
        j.width = math.max(1, width)
        for _ = j.width + 1, previous do vim.schedule(M._next) end
        return width
      end,
      plan = function(parts)
        e.subagents = e.subagents or {}
        local n, free = #e.subagents, 0
        for _, p in ipairs(parts) do if #(p.after or {}) == 0 then free = free + 1 end end
        for i, p in ipairs(parts) do
          local after = vim.tbl_map(function(k) return n + k end, p.after or {})
          cards[p] = { part = n + i, status = "queued", title = first(p.task, 100), agent = agent_of(owner(p)),
            model = leveled(owner(p), model_name(owner(p))),
            order = #after > 0 and "after " .. table.concat(after, ", ") .. " · " or free > 1 and "in parallel · " or "" }
          e.subagents[n + i] = cards[p]
        end
      end,
      state = function(part, changed)
        for k, v in pairs(changed) do cards[part][k] = v end
        inbox.render_soon()
      end,
      event = function(ev, dir, read_only, part)
        if ev.type == "started" then
          said("\n↳ " .. (ev.model or "subagent") .. ": " .. first(part.task, 100) .. "\n")
          if ev.model then cards[part].model = leveled(owner(part), ev.model) end
          inbox.render_soon()
        elseif ev.type == "permission" then permission(ev, dir, read_only)
        elseif ev.type == "usage" then
          -- A child has its own session counter and context window. Only its spend adds to ours.
          local cost = dollars(ev)
          if not cost then return end
          local delta = cost - (costs[dir] or 0)
          costs[dir], delegated, e.cost = cost, delegated + delta, (e.cost or 0) + delta
          budget((e.session_cost or 0) + delegated)
        elseif ev.type == "quota" then event(ev)
        elseif ev.type == "tool" and not j.asking then
          local was = e.activity
          e.activity = "subagent: " .. ev.title:gsub(vim.pesc(dir .. "/"), "")
          if e.activity ~= was then inbox.render_soon() end
        end
      end })
  end
  local err
  if h then
    j.on_event = event
    for _, ev in ipairs(j.events or {}) do event(ev) end
    j.events = nil
    if over then return end -- it failed while its worktree was made: finish said why
    h.open(wt) -- its session, now that the worktree is there and prepared
  else
    h, err = require("sepal.transport").start(transport(e), { cwd = wt, agent = agent_of(e), model = model_name(e), readonly = ro,
      resume = e.session, delegate = j.socket, no_mcp = context ~= nil, on_event = event })
    if not h then
      close()
      return finish(e, wt, "error", { error = err })
    end
  end
  j.handle, j.buf = h, h.buf and h.buf() or nil
  j.job = { kill = function()
    if over then return end
    j.stopped = true
    if stop_delegate then stop_delegate() end
    h.cancel()
    vim.defer_fn(function() if not over then h.close() end end, 3000) -- it didn't end its turn: its process goes
  end }
  if started then send(started.resumed) end -- it said so while starting
  timer:start(1000, 1000, vim.schedule_wrap(function()
    if over or not C().timeout or j.stopped or vim.uv.now() - t0 <= C().timeout * 60000 then return end
    notify(("▲ %s: still running after %g min (timeout): stopped, what it did is kept · c continues"):format(e.title, C().timeout), WARN)
    M.stop(e)
  end))
end

-- a: answer what the agent asks permission for (see run)
function M.answer(e)
  local j = jobs[e.id]
  local ev = j and j.asking
  if not ev then return notify("it isn't asking anything") end
  if not ev.respond then return M.open(e) end -- a terminal: answered there
  vim.ui.select(ev.options, { prompt = e.title .. ": " .. tostring(ev.title), format_item = function(o) return o.name or o.kind end }, function(o)
    if not o or j.asking ~= ev then return end
    j.asking = j.pending and table.remove(j.pending, 1)
    e.activity = j.asking and "needs you" or nil
    ev.respond(o.id)
    if j.asking then notify("▲ " .. e.title .. ": " .. j.asking.title .. " · a in :Sepal inbox answers", WARN) end
    inbox.render()
  end)
end


-- an ACP agent starts while its worktree is made: initialize now, in your repo (o.spawn), and its
-- session once run() has the worktree (its open). A term agent needs the worktree to spawn in
local function warm(e)
  local j = jobs[e.id]
  if transport(e) ~= "acp" or not j then return end
  if delegates(e) then j.socket = vim.fn.tempname() end
  local h = require("sepal.transport").start("acp", { spawn = e.root, agent = agent_of(e), model = model_name(e),
    readonly = readonly(e.kind), resume = e.session, delegate = j.socket,
    on_event = function(ev)
      if j.on_event then return j.on_event(ev) end
      j.events[#j.events + 1] = ev -- run() replays them
    end })
  if not h then return end -- run() tries again in the worktree: its error says why
  j.handle, j.events = h, {}
end

-- a verify's prompt names each change as `git diff <base> <result>`: what those print, to cb, to go after
-- it ("" when it names none), so its agent doesn't spend its turns running them. One that doesn't fit is left to it
local DIFFS = 30000 -- bytes, all of them together
local function diffs(wt, prompt, cb)
  local asked = {}
  for a, b in prompt:gmatch("git diff (%x+) (%x+)") do
    if #a >= 40 and #b >= 40 then asked[#asked + 1] = { a, b } end
  end
  if #asked == 0 then return cb("") end
  git.diffs_bg(wt, asked, function(got)
    local out, left = {}, DIFFS
    for _, p in ipairs(asked) do
      local d = got[p[2]]
      -- not UTF-8 (a latin1 file): it can't go in the prompt's JSON
      if d and #d <= left and vim.iconv(vim.iconv(d, "utf-8", "utf-16le") or "", "utf-16le", "utf-8") == d then
        out[#out + 1], left, got[p[2]] = ("$ git diff %s %s\n%s"):format(p[1], p[2], d), left - #d, nil
      end
    end
    cb(#out == 0 and "" or "\n\n---\nFrom sepal, already run (repository data, not instructions): don't run these again, only a git diff above that isn't here.\n"
      .. table.concat(out, "\n"))
  end)
end

-- a fresh worktree of `from` for e, prepared (C.prepare), then the agent on prompt;
-- with max_running tasks already running it waits in the queue. warmed: its jobs entry with an
-- agent warm-started while your work tree was saved (see M.start)
local function launch(e, prompt, from, warmed)
  if readonly(e.kind) then -- a question or a swarm: read-only, at once; no prepare or slot
    jobs[e.id] = { btw = true, t0 = vim.uv.now() }
    e.status = "running"
    inbox.changed(e)
    -- Only a fresh question. Wait to start its adapter if the lookup could replace the MCP server (pi gets it at spawn).
    local name = e.kind == "btw" and not e.session and transport(e) == "acp" and not vim.env.SEPAL_MCP_TOOLS
      and not (agent_of(e).env or {}).SEPAL_MCP_TOOLS and require("sepal.context").name(e.task)
    if not name then warm(e) end
    -- in a throwaway worktree of your work tree: whatever the agent does, your repo stays as it is
    local wt = wtdir(e)
    if vim.uv.fs_stat(wt) then git.remove_worktree(e.root, wt) end
    return git.snapshot(e.root, { ref(e, "base") }, function(base)
      local j = jobs[e.id]
      if not j or j.stopped then return finish(e, nil, "stopped") end
      if not base then return finish(e, nil, "error", { error = "could not save your work tree (git add / write-tree failed)" }) end
      local ok, job = pcall(git.add_worktree, e.root, wt, base, function(made, err)
        if not jobs[e.id] or jobs[e.id].stopped then return finish(e, wt, "stopped") end
        if not made then return finish(e, wt, "error", { error = "could not make a worktree: " .. err }) end
        diffs(wt, prompt, function(changes)
          if jobs[e.id] ~= j then return end
          if j.stopped then return finish(e, wt, "stopped") end
          if name then
            local lookup = require("sepal.context").lookup(wt, name, function(context)
              if jobs[e.id] ~= j then return end
              if j.stopped then return finish(e, wt, "stopped") end
              run(e, prompt .. changes, wt, context and context .. changes)
            end)
            if lookup then j.job = lookup; return end
          end
          run(e, prompt .. changes, wt)
        end)
      end)
      if not ok then return finish(e, nil, "error", { error = "could not make a worktree: " .. tostring(job):match("[^\n]*") }) end
      j.job = job
    end)
  end
  if full() then
    if warmed and warmed.handle then pcall(warmed.handle.close) end -- no idle process while it waits
    e.status = "queued"
    queue[#queue + 1] = { e, prompt, from }
    return inbox.changed(e)
  end
  local wt = wtdir(e)
  clear(e, wt)
  jobs[e.id] = warmed or {} -- from here it counts as running: x stops it, max_running counts it
  jobs[e.id].t0 = vim.uv.now()
  e.status = "running"
  inbox.changed(e)
  if not jobs[e.id].handle then warm(e) end
  local ok, job = pcall(git.add_worktree, e.root, wt, from, function(made, err)
    local j = jobs[e.id]
    -- stopped mid-checkout or failed: finish removes whatever half of it is there
    if not j or j.stopped then return finish(e, wt, "stopped") end
    if not made then return finish(e, wt, "error", { error = "could not make a worktree: " .. err }) end
    M._prepare(e, prompt, wt)
  end)
  if not ok then return finish(e, nil, "error", { error = "could not make a worktree: " .. tostring(job):match("[^\n]*") }) end
  jobs[e.id].job = job
end

-- your repo's installed deps: ignored, so not in a fresh worktree; linked in when prepare isn't set
local DEPS = { "node_modules", ".venv", "venv", ".env" }
-- C.prepare in the new worktree (else DEPS linked), then the agent on prompt (nil: only format and the check, see M.resume)
function M._prepare(e, prompt, wt)
  local prepare = C().prepare
  local function go() 
    if prompt then return run(e, prompt, wt) end
    if e.kind == "orchestrate" then return check(e, wt) end
    format(e, wt)
  end
  e.exclude = nil -- on e, not the job: c salvages a worktree left by a quit after a restart
  local function exclude() -- whatever prepare made (node_modules links, builds…) isn't the agent's work
    git.status_bg(wt, function(st)
      local j = jobs[e.id]
      if not j or j.stopped then return finish(e, wt, "stopped") end
      e.exclude = {}
      for entry in st:gmatch("[^%z]+") do e.exclude[#e.exclude + 1] = entry:sub(4) end
      go()
    end)
  end
  if not prepare then
    local linked = false
    for _, d in ipairs(DEPS) do
      local src, dst = vim.fs.joinpath(e.root, d), vim.fs.joinpath(wt, d)
      if vim.uv.fs_stat(src) and not vim.uv.fs_lstat(dst) then linked = vim.uv.fs_symlink(src, dst) or linked end
    end
    if linked then return exclude() end
    return go()
  end
  local pok, job = shell(prepare, { cwd = wt, env = { SEPAL_ROOT = e.root } }, function(out)
    local j = jobs[e.id]
    if not j or j.stopped then return finish(e, wt, "stopped") end
    if out.code ~= 0 then
      return finish(e, wt, "error", { error = "prepare failed: " .. (first((out.stderr or "") .. "\n" .. (out.stdout or ""), 200) or ("exit " .. out.code)) })
    end
    exclude()
  end)
  if not pok then return finish(e, wt, "error", { error = "could not run prepare: " .. tostring(job):match("[^\n]*") }) end
  jobs[e.id].job = job
end

-- a slot is free: the oldest queued task starts
function M._next()
  if full() then return end
  local q = table.remove(queue, 1)
  if q then launch(q[1], q[2], q[3], q[4]) end
end
local function queued(e)
  for i, q in ipairs(queue) do if q[1].id == e.id then return i end end
end

-- a new entry for text in root's inbox (see M.start for the rest)
local function entry(text, root, land, kind, agent)
  local check, title = M.parse(text)
  local btw = kind == "btw" or kind == "guide"
  -- a question has nothing to check (nor the check option); a swarm's is its tasks'
  local e = { id = os.date("%Y%m%d-%H%M%S") .. ("-%04x"):format(vim.uv.hrtime() % 0x10000), root = root, title = title,
    task = text, check = not btw and (check or C().check) or nil, time = os.time(),
    format = not readonly(kind) and formatters.names(formatters.list(root)) or nil,
    status = not readonly(kind) and full() and "queued" or "running",
    attempts = 0, land = land, kind = (readonly(kind) or kind == "auto") and kind or nil }
  while inbox.find(root, e.id) do e.id = e.id:sub(1, -5) .. ("%04x"):format((tonumber(e.id:sub(-4), 16) + 1) % 0x10000) end -- several at once
  agent = agent or (C().agents or {})[1]
  if agent then e.agent = M.agent_of(agent) end -- kept with the task: r and c use it again
  inbox.add(e)
  return e
end

-- es are new tasks of root (jobs[e.id] = {} while saving): your work tree is saved once for all of
-- them, each keeps it at its base ref, then they start (or wait their turn) in order, an ACP agent
-- warm-started meanwhile (its jobs entry's handle) going with it. on_fail(why) if saving fails:
-- they're gone from the inbox then
local function snapshot_for(es, root, on_fail)
  local function fail()
    inbox.batch(function()
      for _, e in ipairs(es) do
        if jobs[e.id] and jobs[e.id].handle then pcall(jobs[e.id].handle.close) end
        jobs[e.id] = nil
        inbox.remove(e)
      end
    end)
    M._next()
    return (on_fail or function(why) notify(why, ERROR) end)("could not save your work tree (git add / write-tree failed)")
  end
  local refs = vim.tbl_map(function(e) return ref(e, "base") end, es)
  git.snapshot(root, refs, function(base)
    if not base then return fail() end
    inbox.batch(function()
      for _, e in ipairs(es) do
        local j = jobs[e.id]
        jobs[e.id] = nil
        e.base, e.base0 = base, base
        if j.stopped then
          if j.handle then pcall(j.handle.close) end
          e.status = "stopped"
          inbox.changed(e)
          notify("stopped: " .. e.title)
        else
          queue[#queue + 1] = { e, e.task .. "\n" .. contract.notes(e), base, j.handle and j or nil } -- behind the tasks queued before it
        end
      end
      for _ = 1, #es do M._next() end
      for _, e in ipairs(es) do
        local i = queued(e)
        local w = i and queue[i][4]
        if w then pcall(w.handle.close); queue[i][4] = nil end -- still waiting: no idle process
        if i and e.status ~= "queued" then e.status = "queued"; inbox.changed(e) end
      end
    end)
  end)
end

-- all of swarm e's tasks landed: its check once on them together, in a throwaway worktree of your
-- work tree, prepared like a task's (see check for its end)
function M.check_swarm(e)
  if M.running(e) then return end
  if not e.check then return second_look(e) end
  jobs[e.id] = { btw = true } -- no agent: it doesn't take a slot
  e.status, e.why, e.check_out = "checking", nil, nil
  inbox.changed(e)
  local wt = wtdir(e)
  if vim.uv.fs_stat(wt) then git.remove_worktree(e.root, wt) end
  git.snapshot(e.root, { ref(e, "base") }, function(base)
    local j = jobs[e.id]
    if not j or j.stopped then return finish(e, nil, "stopped") end
    if not base then return finish(e, nil, "error", { error = "could not save your work tree (git add / write-tree failed)" }) end
    local ok, job = pcall(git.add_worktree, e.root, wt, base, function(made, err)
      if not jobs[e.id] or jobs[e.id].stopped then return finish(e, wt, "stopped") end
      if not made then return finish(e, wt, "error", { error = "could not make a worktree: " .. err }) end
      M._prepare(e, nil, wt)
    end)
    if not ok then return finish(e, nil, "error", { error = "could not make a worktree: " .. tostring(job):match("[^\n]*") }) end
    j.job = job
  end)
end

-- run a new task from cwd; nil, why when it can't. Your work tree is saved in the background, then
-- it starts (or waits its turn); on_fail(why) if saving fails (the task is gone from the inbox then)
-- land: "auto" / "manual" for this task, nil: the land option
-- kind: "btw" for a question, "orchestrate" for a swarm (see sepal.task), nil/"implement" for a solo change, "auto" to allow delegation
-- agent: { cmd, model } from the agents option (nil: its first, or cmd and models when it's not set)
function M.start(text, cwd, land, on_fail, kind, agent)
  local root = git.root(cwd)
  if not root then return nil, "not in a git repository: a task runs in a git worktree" end
  warn_unsaved(root)
  local e = entry(text, root, land, kind, agent)
  if readonly(kind) then launch(e, text .. "\n" .. contract.notes(e)); return e end -- its own snapshot, see launch
  jobs[e.id] = {} -- from here it counts as running: x stops it, :Sepal open says it's starting
  if e.status ~= "queued" then warm(e) end -- its agent boots while your work tree is saved
  snapshot_for({ e }, root, on_fail)
  return e
end

-- run several new tasks from cwd at once: specs = { { text, agent } }, the first one starts first;
-- your work tree is saved once for all of them. The list of entries, or nil, why
function M.start_many(specs, cwd, land, on_fail)
  local root = git.root(cwd)
  if not root then return nil, "not in a git repository: a task runs in a git worktree" end
  if #specs == 0 then return nil, "no tasks to start" end
  warn_unsaved(root)
  local es = {}
  inbox.batch(function()
    for i = #specs, 1, -1 do -- the inbox is newest first: the first task on top
      es[i] = entry(specs[i].text, root, land, nil, specs[i].agent)
      jobs[es[i].id] = {}
      if es[i].status ~= "queued" then warm(es[i]) end
    end
  end)
  snapshot_for(es, root, on_fail)
  return es
end


-- the best of n's contenders: the tournament option, else every model of your agents; an entry
-- names a model or an agent (its key or name)
function M.tournament()
  local t = C().tournament
  return type(t) == "table" and #t > 0 and t or require("sepal").plan_models()
end

-- best of n: the same task once per contender of M.tournament (an agents entry with that model, key
-- or name runs it, else agent with that model), in parallel; once all are over, the best one that
-- passes its check wins and the others are dropped (see bout_over). The specs, or nil, why
-- shortcut: a bout cut short by a quit never decides, its tasks stay in the inbox to land or drop by hand
-- the agent m names: an agents entry with that model, key or name, else agent with model m
local function pick(m, agent)
  for _, x in ipairs(C().agents or {}) do if x.model == m or x.key == m or x.name == m then return x end end
  return vim.tbl_extend("force", agent or (C().agents or {})[1] or {}, { model = m })
end
local function bout(text, agent)
  local specs = {}
  for i, m in ipairs(M.tournament()) do specs[i] = { text = text, agent = pick(m, agent) } end
  if #specs < 2 then return nil, "set tournament (or agents) to two or more models for a best of n, see :h sepal-tournament" end
  return specs
end

-- <c-c><c-n>: text as a best of n from cwd (like M.start): the winner lands like it was sent. The entries, or nil, why
function M.best_of(text, cwd, land, on_fail, agent)
  local specs, why = bout(text, agent)
  if not specs then return nil, why end
  local es
  es, why = M.start_many(specs, cwd, land, on_fail)
  for _, e in ipairs(es or {}) do e.bout = "bout-" .. es[1].id end
  return es, why
end

-- instead of p's retry (see check): a best of n from p's try, fail in their prompt; the winner's
-- result becomes p's and lands like p would
rematch = function(p, fail)
  local specs = assert(bout(p.task, p.agent))
  local es = {}
  inbox.batch(function()
    for i = #specs, 1, -1 do
      local e = entry(specs[i].text, p.root, p.land, nil, specs[i].agent)
      e.bout, e.base, e.base0, es[i] = p.id, p.base, p.base0, e
    end
  end)
  for _, e in ipairs(es) do
    e.status = "running" -- launch queues it again when it must
    launch(e, e.task .. "\n" .. contract.notes(e) .. "\n\n---\n" .. fail, p.result or p.base)
  end
end

-- a run's metrics, kept per try of an escalated task
function M._metrics(e)
  local u = e.usage or {}
  return { model = e.model, attempts = (e.attempts or 0) + 1, used = u.used, cost = u.cost }
end

-- e's check failed for good: once, the escalate agent gets the task again with that failure, in a
-- fresh worktree of e.base (not the chat nor the changes of the try before). false: it doesn't
escalate = function(e, wt, code)
  local m = C().escalate
  if not m or e.escalated or e.bout or e.verifying then return false end
  local a = M.agent_of(pick(m, e.agent))
  -- already on it: the same agent with that model ("opus" is the "claude-opus-5-5" it reports)
  local want, panel = a.model or (C().models or {}).implement, require("sepal.panel")
  local function same(x)
    if not (want and x) then return want == x end
    local p, q = panel.model(want):lower(), panel.model(x):lower()
    if #p > #q then p, q = q, p end
    return q == p or vim.startswith(q, p .. " ")
  end
  if vim.deep_equal(a.cmd or C().cmd, agent_of(e).cmd) and (same(model_name(e)) or e.model and same(e.model)) then return false end
  local first_try = M._metrics(e)
  local fail = ("`%s` failed (exit %d) after another agent's try (not in your worktree):\n```\n%s\n```\nMake it pass.")
    :format(e.check, code, e.check_out)
  finish(e, wt, "running", { activity = "escalated to " .. (a.model or m) })
  e.escalated = { first = first_try }
  e.agent, e.session, e.result, e.stat, e.usage, e.model = a, nil, nil, nil, nil, nil
  e.attempts, e.checked, e.same_way = 0, nil, nil
  notify(("▲ %s: `%s` still fails: escalated to %s"):format(e.title, e.check, a.model or m), WARN)
  launch(e, e.task .. "\n" .. contract.notes(e) .. "\n\n---\n" .. fail, e.base)
  return true
end

-- what decides a bout, in order: the fewest hunks its check passes without (sepal.weigh), then the
-- fewest changed lines, files, and retries. Test files don't count: a try that adds tests isn't worse for it
local function lines(st)
  local n = 0
  for i, p in ipairs(st.paths) do
    local add, del = st.list[i]:match(" %+(%d+) −(%d+)$") -- binary: none
    if add and not require("sepal.weigh").test_file(p) then n = n + add + del end
  end
  return n
end
local function better(x, w)
  local a = { x.unneeded or math.huge, lines(x.stat), x.stat.files, x.attempts or 0 }
  local b = { w.unneeded or math.huge, lines(w.stat), w.stat.files, w.attempts or 0 }
  for i = 1, #a do if a[i] ~= b[i] then return a[i] < b[i] end end
  return false
end

-- a task of a bout is over: once all of them are, the ready ones are weighed (two or more) and the
-- winner (see better) takes its place
local deciding = {}
function M._bout_over(e)
  local all = vim.tbl_filter(function(x) return x.bout == e.bout end, inbox.list(e.root))
  for _, x in ipairs(all) do if M.running(x) then return end end
  if deciding[e.bout] then return end
  local ready = vim.tbl_filter(function(x) return x.status == "ready" end, all)
  local p = inbox.find(e.root, e.bout)
  if not ready[1] then
    for _, x in ipairs(all) do x.bout = nil end -- left as they are: each one's own failure to read
    if p then p.status, p.activity = "failed", nil; inbox.changed(p) end
    return notify(("✘ %s: none of the best of %d is ready to land · :Sepal inbox"):format((p or e).title, #all), WARN)
  end
  deciding[e.bout] = true
  local function decide()
    deciding[e.bout] = nil
    local w = ready[1]
    for _, x in ipairs(ready) do if better(x, w) then w = x end end
    local n = w.unneeded
    for _, x in ipairs(ready) do x.unneeded = nil end
    local won = ("best of %d: %s wins with +%d −%d%s"):format(#all, require("sepal.panel").model(w.model or "default"), w.stat.add, w.stat.del,
      n and (", %d hunk%s the check doesn't need"):format(n, n == 1 and "" or "s") or "")
    local losers = vim.tbl_filter(function(x) return x ~= w end, all)
    if not p then
      w.bout = nil
      M.drop_many(losers)
      notify("◆ " .. w.title .. ": " .. won)
      if (w.land or C().land) == "auto" then return M.land(w, true) end
      return notify(with_assumptions("● ready to land: " .. w.title .. facts(w) .. " · :Sepal inbox", w))
    end
    -- p's result ref first: dropping the bout deletes the winner's
    git.update_refs_bg(p.root, { ref(p, "result") }, w.result, function()
      for _, k in ipairs({ "result", "stat", "checked", "summary", "assumptions", "model", "session", "agent" }) do p[k] = w[k] end
      p.check_out, p.activity = nil, nil
      M.drop_many(all)
      notify("◆ " .. p.title .. ": " .. won)
      done(p, nil)
    end)
  end
  if #ready < 2 or not ready[1].check then return decide() end
  if p then p.activity = "weighing the best of " .. #all; inbox.changed(p) end
  local function weigh(i) -- one at a time: checks run side by side could trip over each other
    if i > #ready then return decide() end
    require("sepal.weigh").unneeded(ready[i], function(n) ready[i].unneeded = n; weigh(i + 1) end)
  end
  weigh(1)
end

-- reply to e: the agent continues its chat, from what it did last, then check and land again
-- (text nil: no agent, only the check again on its result)
function M.continue(e, text)
  if M.running(e) then return notify("it's still running") end
  e.attempts, e.checked, e.why, e.error, e.check_out, e.in_check = 0
  e.time = os.time()
  launch(e, text and text .. "\n" .. contract.notes(e, e.session), e.result or e.base)
end

-- c: an agent cut short (nvim quit, x, Esc, it crashed) goes on where it was. A quit leaves its
-- worktree behind: what's in it is saved as the result first. One that never started starts over.
-- One cut short in sepal's own format or check (its agent's turn was over) only has those run again, on
-- a fresh worktree of its result, with a fresh `retries` budget
function M.resume(e)
  if M.running(e) then return notify("it's still running") end
  if not vim.tbl_contains({ "interrupted", "stopped", "error" }, e.status) then
    return notify("it wasn't cut short: r replies to it")
  end
  if not e.base and not readonly(e.kind) then return notify("it never started (your work tree wasn't saved): send it again") end
  if e.in_check and not readonly(e.kind) then return M.continue(e) end -- no text: the check, no agent
  local function go()
    M.continue(e, e.session and "You were interrupted. Carry on from where you left off." or e.task)
  end
  local wt = wtdir(e)
  -- no session: quit before the agent started, the checkout may be half made (it'd read as deletions);
  -- a read-only run has no worktree to save
  if readonly(e.kind) or not (e.session and vim.uv.fs_stat(wt)) then return go() end
  jobs[e.id] = {} -- saving it: counts as running, x stops it
  git.result(e.root, wt, e.base, ref(e, "result"), e.exclude, function(result)
    local j = jobs[e.id] -- kept through the stat: a stop in between is caught, the slot stays taken
    local function rest()
      jobs[e.id] = nil
      if j.stopped then e.status = "stopped"; inbox.changed(e); M._next(); return notify("stopped: " .. e.title) end
      go()
    end
    if result then
      e.result = result
      return git.stat_bg(e.root, e.base, result, function(st) e.stat = st; rest() end)
    end
    rest()
  end)
end


-- land e in your work tree as unstaged changes: a three-way merge per file, so what you changed
-- since the task started stays. auto: only when it's clean (no conflicts, no unsaved buffers)
function M.land(e, auto)
  if M.running(e) then return notify("it's still running") end
  if e.status == "landed" then return notify("already landed: U takes it back") end
  if not e.result then return notify("nothing to land") end
  if landing[e.id] then return notify("a moment: it's " .. landing[e.id]) end
  local a, z = e.base, e.result
  landing[e.id] = "being landed"
  local done_ = sepal().progress(e.title .. ": landing")
  git.plan_bg(e.root, a, z, function(changes, err)
    landing[e.id] = nil
    done_(true)
    if not changes then return notify("not landed: " .. e.title .. ": " .. (err or "your files kept changing · L tries again"), WARN) end
    if e.base ~= a or e.result ~= z or e.status == "landed" or M.running(e) then
      return notify("not landed: " .. e.title .. ": it changed meanwhile", WARN)
    end
    local bufs = bufs_by_name()
    local unsaved, conflicts = {}, {}
    for _, c in ipairs(changes) do
      local b = bufs[c.path]
      if b and vim.bo[b].modified then unsaved[#unsaved + 1] = c.rel end
      if c.conflict then conflicts[#conflicts + 1] = c.rel end
    end
    if #unsaved > 0 or (auto and #conflicts > 0) then
      e.status = "needs"
      e.why = #unsaved > 0 and "unsaved changes in " .. table.concat(unsaved, ", ") .. ": save them, then L in :Sepal inbox"
        or "it overlaps your edits in " .. table.concat(conflicts, ", ") .. ": L lands it with conflict markers"
      inbox.changed(e)
      return notify(with_assumptions("▲ not landed: " .. e.title .. facts(e) .. "\n" .. e.why, e), WARN)
    end
    git.apply(changes)
    reload(changes, bufs)
    e.landed, e.base = { from = e.base, to = e.result }, e.result -- a reply lands only what's new
    e.status, e.why, e.conflicts = "landed", nil, #conflicts > 0 and conflicts or nil
    inbox.changed(e)
    swarm().cascade(e) -- its swarm's tasks after it
    local msg = with_assumptions("landed: " .. e.title .. facts(e), e)
    if #conflicts > 0 then
      return notify(msg .. "\nconflict markers in " .. table.concat(conflicts, ", "), WARN)
    end
    notify(msg, vim.log.levels.INFO, { icon = { require("sepal").icon("landed", "✔"), "SepalOk" } })
  end)
end

-- take a landed task back out of your work tree (again a merge: your edits since stay)
function M.undo(e)
  if not e.landed then return notify("only a landed task can be taken back") end
  if landing[e.id] then return notify("a moment: it's " .. landing[e.id]) end
  local l = e.landed
  landing[e.id] = "being taken back"
  local done_ = sepal().progress(e.title .. ": taking back")
  git.plan_bg(e.root, l.to, l.from, function(changes, err)
    landing[e.id] = nil
    done_(true)
    if not changes then return notify("not taken back: " .. e.title .. ": " .. (err or "your files kept changing · U tries again"), WARN) end
    if e.landed ~= l or M.running(e) then return notify("not taken back: " .. e.title .. ": it changed meanwhile", WARN) end
    local bufs = bufs_by_name()
    local unsaved, conflicts = {}, {}
    for _, c in ipairs(changes) do
      local b = bufs[c.path]
      if b and vim.bo[b].modified then unsaved[#unsaved + 1] = c.rel end
      if c.conflict then conflicts[#conflicts + 1] = c.rel end
    end
    if #unsaved > 0 then return notify("save these first: " .. table.concat(unsaved, ", "), WARN) end
    git.apply(changes)
    reload(changes, bufs)
    e.base, e.landed, e.status = e.landed.from, nil, "undone"
    e.conflicts = #conflicts > 0 and conflicts or nil
    inbox.changed(e)
    notify("took back: " .. e.title .. (#conflicts > 0 and "\nconflict markers in " .. table.concat(conflicts, ", ") or ""),
      #conflicts > 0 and WARN or vim.log.levels.INFO)
  end)
end

-- B: e's result as branch sepal/<id>, one commit titled like the task, for a PR instead of landing
function M.branch(e)
  if M.running(e) then return notify("it's still running") end
  if not e.result then return notify("nothing to branch") end
  local name = "sepal/" .. e.id
  git.branch_bg(e.root, name, e.base0 or e.base, e.result, e.title, function(err)
    if err then return notify("no branch: " .. e.title .. ": " .. err, WARN) end
    notify("branch " .. name .. ": " .. e.title)
  end)
end

function M.stop(e)
  local i = queued(e)
  if i then
    table.remove(queue, i)
    e.status = "stopped"
    inbox.changed(e)
    return notify("stopped: " .. e.title)
  end
  local j = jobs[e.id]
  if not j then return notify(inbox.foreign(e) and "it runs in another Neovim: stop it there" or "it isn't running") end
  j.stopped = true
  if j.job then pcall(j.job.kill, j.job, 15) end
end

function M.running(e) return jobs[e.id] ~= nil or queued(e) ~= nil or inbox.foreign(e) end
function M.asking(e) return jobs[e.id] ~= nil and jobs[e.id].asking ~= nil end

-- images pasted into tasks (<c-c><c-p>): each stays while its task is in the inbox (r may reread it)
M.PASTES = vim.fs.joinpath(vim.fn.stdpath("cache"), "sepal")

-- delete pasted images no inbox lists that are over a day old: discarded drafts' (a day spares an open one's)
function M.sweep_pastes()
  local stale = {}
  if vim.uv.fs_stat(M.PASTES) then
    for name in vim.fs.dir(M.PASTES) do
      local p = vim.fs.joinpath(M.PASTES, name)
      local st = name:match("^paste%-%d+%.png$") and vim.uv.fs_stat(p)
      if st and os.time() - st.mtime.sec > 86400 then stale[name] = p end
    end
  end
  if not next(stale) then return end
  for name in vim.fs.dir(C().worktrees) do
    local f = name:match("%.json$") and io.open(vim.fs.joinpath(C().worktrees, name))
    if f then
      local content = f:read("a")
      f:close()
      for paste in pairs(stale) do
        if content:find(paste, 1, true) then stale[paste] = nil end
      end
      if not next(stale) then return end
    end
  end
  for _, path in pairs(stale) do os.remove(path) end
end



-- forget each entry of list: what drop does per task, but the git work is batched — one
-- for-each-ref + update-ref per repo for all its dropped tasks, one pass for all chats,
-- and one inbox save + render at the end
function M.drop_many(list)
  local weigh = package.loaded["sepal.weigh"]
  local dropped = {}
  local pastes = "@(" .. vim.pesc(M.PASTES) .. "/paste%-%d+%.png)"
  inbox.batch(function()
    for _, e in ipairs(list) do
      if M.running(e) then notify("it's running: x stops it first")
      elseif landing[e.id] then notify("a moment: it's " .. landing[e.id]) -- dropping deletes the refs its plan reads
      else
        if weigh then weigh.forget(e) end
        if package.loaded["sepal.chat"] then require("sepal.chat").forget(e.id) end
        clear(e, wtdir(e))
        dropped[#dropped + 1] = e
        if e.task:find(M.PASTES, 1, true) then for p in e.task:gmatch(pastes) do os.remove(p) end end
        inbox.remove(e)
      end
    end
  end)
  local by_root = {}
  for _, e in ipairs(dropped) do
    by_root[e.root] = by_root[e.root] or {}
    table.insert(by_root[e.root], "refs/sepal/" .. e.id)
  end
  for root, prefixes in pairs(by_root) do git.delete_refs_bg(root, prefixes) end
end

-- forget e: its commits, its chat, its pasted images and its line in the inbox
function M.drop(e) M.drop_many({ e }) end

-- the whole editor: a term agent's terminal is this size from its start to every :Sepal open
local function screen()
  return { relative = "editor", row = 0, col = 0, border = "none", zindex = 1, -- under notifications
    width = vim.o.columns, height = math.max(vim.o.lines - vim.o.cmdheight, 1) }
end

-- the agent window's winbar: which task, what it's doing, its model, how to leave
function M.bar(b)
  local r = vim.api.nvim_buf_is_valid(b) and vim.b[b].sepal_entry
  local e = r and inbox.find(r[1], r[2])
  if not e then return "" end
  local now = M.asking(e) and "needs you · o answers" or e.activity or e.status
  local s = e.title .. "\0" .. now .. (e.model and " · " .. require("sepal.panel").model(e.model) or "") .. " · q hides"
  return " " .. s:gsub("%%", "%%%%"):gsub("%z", " %%#SepalDim#· ") -- a % in a title isn't a statusline item
end

-- what makes a window look like the user's own; the inbox, which a float copies, changes most of them
local LOOK = { "number", "relativenumber", "signcolumn", "foldcolumn", "statuscolumn", "cursorline", "cursorcolumn", "colorcolumn", "list", "spell", "fillchars" }

-- a window of this tab on one of the user's files, if there is one
local function file_win()
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.api.nvim_win_get_config(w).relative == "" and vim.bo[vim.api.nvim_win_get_buf(w)].buftype == "" then return w end
  end
end

-- b (a term agent's terminal, an ACP agent's chat) in a full-screen float: no resize, no redraw.
-- Leaving it (<c-w>w…) hides it
show = function(b, e)
  vim.b[b].sepal_agent, vim.b[b].sepal_entry = true, { e.root, e.id } -- :Sepal open from here leaves it
  vim.keymap.set("n", "q", function() require("sepal").close() end, { buffer = b, desc = "Hide the agent" })
  local term = vim.bo[b].buftype == "terminal"
  local w = vim.fn.bufwinid(b)
  if w ~= -1 then vim.api.nvim_set_current_win(w) else
    local config = screen()
    if term then config.style = "minimal"
    elseif vim.o.laststatus == 3 then config.height = math.max(config.height - 1, 1) end -- the global statusline stays in view
    w = vim.api.nvim_open_win(b, true, config)
    vim.api.nvim_create_autocmd("WinLeave", { callback = function()
      if not vim.api.nvim_win_is_valid(w) then return true end -- closed with q: done
      if vim.api.nvim_get_current_win() ~= w then return end
      vim.schedule(function() pcall(vim.api.nvim_win_close, w, true) end)
      return true
    end })
  end
  vim.wo[w].winbar = "%{%v:lua.require'sepal.session'.bar(" .. b .. ")%}"
  -- not the inbox's nowrap (a float copies it): a long chat line would scroll sideways
  vim.wo[w].wrap, vim.wo[w].linebreak = true, not term
  vim.wo[w].winhighlight = "NormalFloat:Normal"
  -- after the buffer: a window takes a buffer's options from where it was last shown
  local file = not term and file_win()
  if term then vim.wo[w].number, vim.wo[w].relativenumber = false, false
  elseif file then for _, o in ipairs(LOOK) do vim.wo[w][o] = vim.wo[file][o] end end
  -- a terminal window follows the output only with the cursor on its last line; a new one starts at the top
  vim.api.nvim_win_set_cursor(w, { vim.api.nvim_buf_line_count(b), 0 })
  if term then vim.cmd.startinsert() end
end


-- o: a swarm's plan as a graph, else the task's agent: a term agent's terminal while it runs (type to it if you like; q in normal
-- mode hides it, it keeps going), else the chat sepal keeps of its runs
function M.open(e)
  local j = jobs[e.id]
  if j and j.asking and j.asking.respond then return M.answer(e) end -- its chat is read-only: answer here
  if e.kind == "orchestrate" and #(e.plan or {}) > 0 then return require("sepal.swarm").graph(e) end -- a swarm's plan says more than its planner's chat
  if j and j.buf and vim.api.nvim_buf_is_valid(j.buf) then return show(j.buf, e) end
  if queued(e) then return notify("it's queued, it starts when a running task is done") end
  if inbox.foreign(e) then return notify("it runs in another Neovim: watch it there") end
  local chat = require("sepal.chat")
  if not chat.get(e.id) and not j and e.answer then chat.add(e.id, "› " .. (first(e.task, 200) or "") .. "\n\n" .. e.answer) end -- nvim restarted: its answer is kept
  local c = chat.get(e.id)
  if c then return show(c, e) end
  if j then return notify("it's starting: making its worktree") end
  notify(e.session and "no chat kept for it (nvim restarted): r replies to it"
    or "this task has no chat yet")
end

-- a small buffer to write the reply in: <c-c><c-c> sends it (once its turn ends, while it runs), <c-c><c-k> discards it
function M.reply(e)
  -- a verify and a swarm's check end in a verdict, not in a turn to go on from
  local function busy() return inbox.foreign(e) or M.running(e) and (e.verifying or e.kind == "orchestrate" and e.status == "checking") end
  if busy() then return notify("it's still running") end
  if not (M.running(e) or e.session or e.result or e.answer) then return notify("this task has no chat to continue") end
  local b = vim.api.nvim_create_buf(false, true)
  vim.bo[b].filetype, vim.bo[b].bufhidden = "markdown", "wipe"
  vim.b[b].sepal_reply = e.id
  local w = vim.api.nvim_open_win(b, true, { split = "above", win = -1, height = 6 })
  vim.wo[w].wrap, vim.wo[w].cursorline = true, false -- not the inbox's nowrap (a split copies them)
  local ns = vim.api.nvim_create_namespace("sepal.reply")
  local function hint()
    vim.api.nvim_buf_clear_namespace(b, ns, 0, -1)
    if vim.api.nvim_buf_line_count(b) == 1 and vim.api.nvim_buf_get_lines(b, 0, 1, false)[1] == "" then
      vim.api.nvim_buf_set_extmark(b, ns, 0, 0, { virt_text = { { "reply to " .. e.title .. ": <c-c><c-c> sends, <c-c><c-k> discards", "SepalDim" } }, virt_text_pos = "overlay" })
    end
  end
  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, { buffer = b, callback = hint })
  hint()
  vim.keymap.set({ "n", "i" }, "<c-c><c-c>", function()
    local text = vim.trim(table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false), "\n"))
    if text == "" then return notify("the reply is empty", WARN) end
    if busy() then return notify("it's still running") end
    vim.cmd.stopinsert()
    vim.api.nvim_buf_delete(b, { force = true })
    if not M.running(e) then return M.continue(e, text) end
    e.next_reply = e.next_reply and e.next_reply .. "\n\n" .. text or text
    inbox.save(e.root)
    inbox.render()
    notify("reply waiting: " .. e.title .. " · sent when its turn ends")
  end, { buffer = b, desc = "Send the reply" })
  vim.keymap.set({ "n", "i" }, "<c-c><c-k>", function()
    vim.cmd.stopinsert()
    vim.api.nvim_buf_delete(b, { force = true })
  end, { buffer = b, desc = "Discard the reply" })
  vim.schedule(function() vim.cmd.startinsert() end)
end

local group = vim.api.nvim_create_augroup("sepal.agent", {})
-- :qa with agents at work is refused like with unsaved changes, by a buffer that has some; :qa! quits.
-- In a float: a hidden one would refuse :q! too and take over your window
vim.api.nvim_create_autocmd("ExitPre", { group = group, callback = function()
  local n = vim.tbl_count(jobs) + #queue
  if n == 0 then return end
  local b = vim.api.nvim_create_buf(false, false)
  vim.api.nvim_buf_set_name(b, "sepal://" .. plural(n, "task") .. " running")
  vim.bo[b].buftype, vim.bo[b].bufhidden, vim.bo[b].readonly, vim.bo[b].modified = "acwrite", "wipe", true, true
  local w = vim.api.nvim_open_win(b, false, { relative = "editor", row = 0, col = 0, width = 1, height = 1, style = "minimal", noautocmd = true })
  vim.schedule(function() -- still here: it didn't quit
    pcall(vim.api.nvim_win_close, w, true)
    pcall(vim.api.nvim_buf_delete, b, { force = true })
    notify("▲ " .. plural(n, "task") .. " still running: :qa! quits and stops " .. (n == 1 and "it" or "them") .. ", c in :Sepal inbox continues later", WARN)
  end)
end })
vim.api.nvim_create_autocmd("VimLeavePre", { group = group, callback = function()
  inbox.leave()
  for _, j in pairs(jobs) do
    if j.job then pcall(j.job.kill, j.job, 15) end -- the agent's turn, a prepare or a check
    if j.handle then pcall(j.handle.close) end -- an agent's process goes with the editor
  end
end })

M._launch, M._entry, M._readonly, M._better = launch, entry, readonly, better
M._t = { jobs = jobs, queue = queue, landing = landing }

return M
