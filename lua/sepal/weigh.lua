-- sepal.weigh — runs a task's check against each hunk for review's gW, cached per task revision.
local M = {}
local uv = vim.uv
local jobs, results = {}, {}
local WARN = vim.log.levels.WARN

local function task(view)
  return view.root .. "\0" .. view.id
end

local function revision(view, diffopt)
  return table.concat({ view.base, view.result, view.check or "", diffopt }, "\0")
end

local function hunk_key(h)
  return table.concat({ h.before.start, h.before.count, h.after.start, h.after.count }, ":")
end

local function cancel(job)
  if job.cancelled or job.cleaning then return end
  job.cancelled = true
  if job.check then pcall(uv.kill, -job.check.pid, "sigkill") end
end

function M.decorate(view, path, h)
  local saved = results[task(view)]
  local result = saved and saved[revision(view, vim.o.diffopt)]
  if result and result.faded[path] and result.faded[path][hunk_key(h)] then return { faded = true } end
end

function M.forget(e)
  local key = task(e)
  if jobs[key] then
    jobs[key].discard = true
    cancel(jobs[key])
  end
  results[key] = nil
end

vim.api.nvim_create_autocmd("VimLeavePre", {
  callback = function()
    for _, job in pairs(jobs) do
      cancel(job)
      local process = job.check or job.git
      if process then process:wait(1000) end
      pcall(function()
        vim.system({ "git", "-C", job.root, "worktree", "remove", "--force", job.dir }):wait(3000)
      end)
    end
  end,
})

local function split(raw)
  if not raw or raw == "" then return {}, "\n", false end
  local crlf = raw:find("\r\n", 1, true) ~= nil
  local text = crlf and raw:gsub("\r\n", "\n") or raw
  if crlf and (raw:sub(1, 1) == "\n" or raw:find("[^\r]\n")) then return end
  local eol = text:sub(-1) == "\n"
  return vim.split(eol and text:sub(1, -2) or text, "\n", { plain = true }), crlf and "\r\n" or "\n", eol
end

local function regular(mode)
  return mode == "100644" or mode == "100755"
end

local function candidates(view, raw, diffopt)
  local modes = {}
  for a, z, path in raw:gmatch(":(%d+) (%d+) [^%z]+%z([^%z]+)%z") do modes[path] = { a, z } end
  local trials, skipped = {}, 0
  for _, path in ipairs(view.paths) do
    local mode = modes[path]
    local a, z = view.blobs(path)
    if mode and (regular(mode[1]) or mode[1] == "000000") and (regular(mode[2]) or mode[2] == "000000")
      and (a ~= nil) == regular(mode[1]) and (z ~= nil) == regular(mode[2])
      and #(a or "") <= 2 * 1024 * 1024 and #(z or "") <= 2 * 1024 * 1024
      and not (a or ""):find("\0", 1, true) and not (z or ""):find("\0", 1, true) then
      local before, a_sep, a_eol = split(a)
      local after, z_sep, z_eol = split(z)
      if before and after and #before <= 25000 and #after <= 25000
        and (not a or not z or ((a == "" or z == "" or a_sep == z_sep) and a_eol == z_eol)) then
        local hunks = view.ribbons.get_hunks(before, after, diffopt)
        if a and z or #hunks == 1 then
          for _, h in ipairs(hunks) do
            trials[#trials + 1] = { path = path, a = a, z = z, mode = mode[1], h = h,
              before = before, after = after, sep = z_sep, eol = z_eol }
          end
        elseif #hunks > 1 then
          skipped = skipped + 1
        end
      else
        skipped = skipped + 1
      end
    else
      skipped = skipped + 1
    end
  end
  return trials, skipped
end

local function replacement(trial)
  local h = trial.h
  local out = {}
  for i = 1, h.after.start do out[#out + 1] = trial.after[i] end
  for i = h.before.start + 1, h.before.start + h.before.count do out[#out + 1] = trial.before[i] end
  for i = h.after.start + h.after.count + 1, #trial.after do out[#out + 1] = trial.after[i] end
  return table.concat(out, trial.sep) .. (#out > 0 and trial.eol and trial.sep or "")
end

local function isolate(dir, trial)
  local path = vim.fs.joinpath(dir, trial.path)
  local parent = vim.fs.dirname(path)
  local ancestor = parent
  while not uv.fs_lstat(ancestor) do ancestor = vim.fs.dirname(ancestor) end
  if uv.fs_realpath(ancestor) ~= ancestor then return false end
  local st = uv.fs_lstat(path)
  if trial.z then
    if not st or st.type ~= "file" or st.size ~= #trial.z then return false end
    local file = io.open(path, "rb")
    if not file then return false end
    local actual = file:read("a")
    file:close()
    if actual ~= trial.z then return false end
    if not trial.a then return uv.fs_unlink(path) ~= nil end
  elseif st then
    return false
  end
  if not trial.z then vim.fn.mkdir(parent, "p") end
  local contents = trial.z and replacement(trial) or trial.a
  local fd = uv.fs_open(path, "w", trial.mode == "100755" and 493 or 420)
  if not fd then return false end
  local written = uv.fs_write(fd, contents, 0)
  uv.fs_close(fd)
  return written == #contents
end

local function finish_message(result)
  local skipped = result.skipped > 0 and (" · %d unsupported file(s) or trial(s) skipped"):format(result.skipped) or ""
  return ("%d of %d hunks not needed by the check%s"):format(result.count, result.tested, skipped)
end

-- the weighing: view's check on its full result, then with each hunk taken back alone, in a worktree
-- of its own; cb(result) or cb(nil, why) on the main loop (why nil: cancelled). update: progress
local function weigh(view, opt, update, cb)
  local key = task(view)
  local cache_key = revision(view, opt)
  local dir = vim.fn.tempname()
  dir = vim.fs.joinpath(uv.fs_realpath(vim.fs.dirname(dir)), vim.fs.basename(dir))
  local job = { root = view.root, dir = dir }
  jobs[key] = job
  local result = { faded = {}, count = 0, tested = 0, skipped = 0 }
  local function run(argv, opts, cb_)
    local ok, process = pcall(vim.system, argv, opts, vim.schedule_wrap(cb_))
    if not ok then vim.schedule(function() cb_({ code = -1, stderr = tostring(process) }) end) end
    return ok and process or nil
  end
  local function git(dir_, args, cb_)
    job.git = run(vim.list_extend({ "git", "-C", dir_ }, args), {}, function(r)
      job.git = nil
      cb_(r)
    end)
  end
  local function finish(err)
    job.cleaning = true
    git(view.root, { "worktree", "remove", "--force", dir }, function(r)
      jobs[key] = nil
      if r.code ~= 0 and uv.fs_lstat(dir) then
        return cb(nil, "Could not remove weighing worktree: " .. dir .. "\n" .. vim.trim(r.stderr or ""))
      end
      if job.cancelled or job.discard then return cb(nil) end
      if err then return cb(nil, err) end
      results[key] = results[key] or {}
      results[key][cache_key] = result
      cb(result)
    end)
  end
  local function shell(what, cmd, env, cb_)
    local opts = { cwd = dir, env = env, detach = true, stdout = false, stderr = false }
    local limit, timer, late = require("sepal").config().timeout, nil, false
    local process = run({ "sh", "-c", cmd }, opts, function(r)
      job.check = nil
      if timer and not timer:is_closing() then timer:stop(); timer:close() end
      if job.cancelled then return finish() end
      if late then return cb_(false) end
      if r.code < 0 or (r.signal or 0) ~= 0 then return finish(what .. " could not finish while weighing hunks") end
      cb_(r.code == 0)
    end)
    job.check = process
    if process and limit then
      timer = vim.defer_fn(function() -- past it, it failed: a hunk whose loss hangs the check is needed
        if job.check == process then late = true; pcall(uv.kill, -process.pid, "sigkill") end
      end, limit * 60000)
    end
  end
  -- the worktree prepared like a task's, then the check: cb_(passed, whether it was prepare that failed).
  -- Each time, after the hunk is taken back: git clean took what the last one made, and the hunk may be a dependency
  local function check(cb_)
    local prepare = require("sepal").config().prepare
    if not prepare then
      require("sepal.git").link_deps(view.root, dir)
      return shell("The check", view.check, nil, cb_)
    end
    shell("prepare", prepare, { SEPAL_ROOT = view.root }, function(ok)
      if not ok then return cb_(false, true) end
      shell("The check", view.check, nil, cb_)
    end)
  end
  local function try(trials, i)
    if job.cancelled or i > #trials then return finish() end
    local trial = trials[i]
    update(("Weighing hunk %d/%d · %s"):format(i, #trials, trial.path))
    git(dir, { "reset", "--hard", view.result }, function(reset)
      if job.cancelled then return finish() end
      if reset.code ~= 0 then return finish("Could not reset the weighing worktree: " .. vim.trim(reset.stderr or "")) end
      git(dir, { "clean", "-ffdx" }, function(clean)
        if job.cancelled then return finish() end
        if clean.code ~= 0 then return finish("Could not clean the weighing worktree: " .. vim.trim(clean.stderr or "")) end
        local ok, applied = pcall(isolate, dir, trial)
        if not ok or not applied then
          result.skipped = result.skipped + 1
          return try(trials, i + 1)
        end
        check(function(passed)
          result.tested = result.tested + 1
          if passed then
            local faded = result.faded[trial.path] or {}
            faded[hunk_key(trial.h)] = true
            result.faded[trial.path] = faded
            result.count = result.count + 1
          end
          try(trials, i + 1)
        end)
      end)
    end)
  end
  git(view.root, { "worktree", "add", "--detach", dir, view.result }, function(add)
    if job.cancelled then return finish() end
    if add.code ~= 0 then return finish("Could not create the weighing worktree: " .. vim.trim(add.stderr or "")) end
    check(function(passed, unprepared)
      if unprepared then return finish("prepare failed on the full result; no ribbons were faded") end
      if not passed then return finish("The check failed on the full result; no ribbons were faded") end
      git(view.root, { "diff", "--raw", "--no-renames", "-z", view.base, view.result, "--" }, function(diff)
        if job.cancelled then return finish() end
        if diff.code ~= 0 then return finish("Could not read changes for weighing: " .. vim.trim(diff.stderr or "")) end
        local ok, trials, skipped = pcall(candidates, view, diff.stdout, opt)
        if not ok then return finish("Could not collect hunks for weighing: " .. tostring(trials)) end
        result.skipped = skipped
        try(trials, 1)
      end)
    end)
  end)
end

function M.toggle(view)
  local sepal = require("sepal")
  local notify = sepal.notify
  local job = jobs[task(view)]
  if job then return cancel(job) end
  if not view.check then return notify("This task has no check to weigh its hunks", WARN) end
  if not view.ribbons or not view.ribbons.get_hunks or not view.ribbons.refresh then
    return notify("Weighing needs an up-to-date diff-ribbons.nvim in the review", WARN)
  end
  if vim.o.diffexpr ~= "" then return notify("Weighing requires Neovim's internal diff", WARN) end
  local opt = vim.o.diffopt
  local cached = results[task(view)] and results[task(view)][revision(view, opt)]
  if cached then return notify(finish_message(cached)) end
  local done, update = sepal.progress("Weighing hunks: checking the full result")
  notify("Weighing hunks: checking the full result · gW cancels")
  weigh(view, opt, update, function(result, err)
    if result then view.ribbons.refresh(); return done(finish_message(result)) end
    if not err then return done("Hunk weighing cancelled") end
    done()
    notify(err, WARN)
  end)
end

-- nvim's own diff of two line lists as ribbons' hunks: start is the number of lines before the hunk
local function hunks(before, after)
  local function text(l) return #l > 0 and table.concat(l, "\n") .. "\n" or "" end
  return vim.tbl_map(function(h)
    return { before = { start = h[2] > 0 and h[1] - 1 or h[1], count = h[2] },
      after = { start = h[4] > 0 and h[3] - 1 or h[3], count = h[4] } }
  end, (vim.text and vim.text.diff or vim.diff)(text(before), text(after), { result_type = "indices" }))
end

-- a test file (tests/, spec/, foo_test.go, foo.spec.ts, test_foo.py, FooTest.java…): a best of n doesn't count it against a try
local SPEC_DOC = { md = true, txt = true, rst = true, adoc = true, yaml = true, yml = true, json = true, toml = true }
function M.test_file(path)
  local p, raw = "/" .. path:lower(), vim.fs.basename(path)
  local name = raw:lower()
  for _, dir in ipairs({ "test", "tests", "__tests__" }) do
    if p:find("/" .. dir .. "/", 1, true) then return true end
  end
  local ext = name:match("%.([^.]+)$")
  if not SPEC_DOC[ext] then
    for _, dir in ipairs({ "spec", "specs" }) do
      if p:find("/" .. dir .. "/", 1, true) then return true end
    end
  end
  return name:find("^test_") ~= nil or name:find("^tests?%.") ~= nil or name:find("^specs?%.") ~= nil
    or name:find("[_.%-]tests?%.") ~= nil or name:find("[_.%-]specs?%.") ~= nil
    or raw:find("%lTests?%.") ~= nil or raw:find("%lSpecs?%.") ~= nil
end

-- a best of n's tie-break (sepal.session): how many of e's hunks its check passes without, no review
-- needed; cb(count), or cb(nil) when it can't tell (no check, the check fails, it's being weighed)
function M.unneeded(e, cb)
  local view = { root = e.root, id = e.id, base = e.base, result = e.result, check = e.check,
    paths = vim.tbl_filter(function(p) return not M.test_file(p) end, e.stat and e.stat.paths or {}), ribbons = { get_hunks = hunks } }
  if not (e.check and e.result) or jobs[task(view)] then return vim.schedule(function() cb(nil) end) end
  local specs = {}
  for _, p in ipairs(view.paths) do vim.list_extend(specs, { e.base .. ":" .. p, e.result .. ":" .. p }) end
  require("sepal.git").files_bg(e.root, specs, function(all)
    local at = {}
    for i, p in ipairs(view.paths) do at[p] = i end
    view.blobs = function(path) return all[2 * at[path] - 1], all[2 * at[path]] end
    weigh(view, "", function() end, function(result) cb(result and result.count) end)
  end)
end

return M
