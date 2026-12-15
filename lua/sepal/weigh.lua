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

local function covers_file(range, lines)
  return range.start == 0 and (range.count == #lines or (range.count == 0 and #lines == 1 and lines[1] == ""))
end

local function replacement(trial)
  local h = trial.h
  if covers_file(h.before, trial.before) and covers_file(h.after, trial.after) then return trial.a end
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

function M.toggle(view)
  local sepal = require("sepal")
  local notify = sepal.notify
  local key = task(view)
  local job = jobs[key]
  if job then return cancel(job) end
  if not view.check then return notify("This task has no check to weigh its hunks", WARN) end
  if not view.ribbons or not view.ribbons.get_hunks or not view.ribbons.refresh then
    return notify("Weighing needs an up-to-date diff-ribbons.nvim in the review", WARN)
  end
  if vim.o.diffexpr ~= "" then return notify("Weighing requires Neovim's internal diff", WARN) end
  local opt = vim.o.diffopt
  local cache_key = revision(view, opt)
  local cached = results[key] and results[key][cache_key]
  if cached then return notify(finish_message(cached)) end
  local dir = vim.fn.tempname()
  dir = vim.fs.joinpath(uv.fs_realpath(vim.fs.dirname(dir)), vim.fs.basename(dir))
  job = { root = view.root, dir = dir }
  jobs[key] = job
  local done, update = sepal.progress("Weighing hunks: checking the full result")
  notify("Weighing hunks: checking the full result · gW cancels")
  local result = { faded = {}, count = 0, tested = 0, skipped = 0 }
  local function run(argv, opts, cb)
    local ok, process = pcall(vim.system, argv, opts, vim.schedule_wrap(cb))
    if not ok then vim.schedule(function() cb({ code = -1, stderr = tostring(process) }) end) end
    return ok and process or nil
  end
  local function git(dir_, args, cb)
    job.git = run(vim.list_extend({ "git", "-C", dir_ }, args), {}, function(r)
      job.git = nil
      cb(r)
    end)
  end
  local function finish(err)
    job.cleaning = true
    git(view.root, { "worktree", "remove", "--force", dir }, function(r)
      jobs[key] = nil
      if r.code ~= 0 and uv.fs_lstat(dir) then
        done()
        return notify("Could not remove weighing worktree: " .. dir .. "\n" .. vim.trim(r.stderr or ""), WARN)
      end
      if job.cancelled or job.discard then return done("Hunk weighing cancelled") end
      if err then done(); return notify(err, WARN) end
      results[key] = results[key] or {}
      results[key][cache_key] = result
      view.ribbons.refresh()
      done(finish_message(result))
    end)
  end
  local function check(cb)
    job.check = run({ "sh", "-c", view.check }, { cwd = dir, detach = true, stdout = false, stderr = false }, function(r)
      job.check = nil
      if job.cancelled then return finish() end
      if r.code < 0 or (r.signal or 0) ~= 0 then return finish("The check could not finish while weighing hunks") end
      cb(r.code == 0)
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
    check(function(passed)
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

return M
