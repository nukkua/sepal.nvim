-- sepal.inbox — every task of a repo and where it stands, kept in a JSON file per repo (so it
-- survives a restart), and :Sepal inbox, a buffer that lists them with keys to act on each.

local M = {}

local cache = {} -- root -> list of entries, newest first
local roots_version = 0

local function cfg() return require("sepal").config() end
-- SHA-256 of s in hex, as vim.fn.sha256 gives it: that one self-tests on its first call (hashing 1 MB,
-- ~3 ms), and the first call is the inbox's, as nvim starts
local bit = require("bit")
local band, bxor, bnot, ror, rshift, tobit, tohex = bit.band, bit.bxor, bit.bnot, bit.ror, bit.rshift, bit.tobit, bit.tohex
local K = { 0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
  0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
  0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
  0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
  0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
  0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2 }
local function sha256(s)
  local bits = #s * 8
  local hi, lo = math.floor(bits / 0x100000000), bits % 0x100000000
  s = s .. "\128" .. ("\0"):rep((55 - #s) % 64)
    .. string.char(rshift(hi, 24), band(rshift(hi, 16), 255), band(rshift(hi, 8), 255), band(hi, 255),
      rshift(lo, 24), band(rshift(lo, 16), 255), band(rshift(lo, 8), 255), band(lo, 255))
  local h = { 0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19 }
  local w = {}
  for i = 1, #s, 64 do
    for j = 0, 15 do
      local a, b, c, d = s:byte(i + j * 4, i + j * 4 + 3)
      w[j] = tobit(a * 0x1000000 + b * 0x10000 + c * 0x100 + d)
    end
    for j = 16, 63 do
      local x, y = w[j - 15], w[j - 2]
      w[j] = tobit(w[j - 16] + bxor(ror(x, 7), ror(x, 18), rshift(x, 3)) + w[j - 7] + bxor(ror(y, 17), ror(y, 19), rshift(y, 10)))
    end
    local a, b, c, d, e, f, g, hh = unpack(h)
    for j = 0, 63 do
      local t1 = tobit(hh + bxor(ror(e, 6), ror(e, 11), ror(e, 25)) + bxor(band(e, f), band(bnot(e), g)) + K[j + 1] + w[j])
      local t2 = tobit(bxor(ror(a, 2), ror(a, 13), ror(a, 22)) + bxor(band(a, b), band(a, c), band(b, c)))
      hh, g, f, e, d, c, b, a = g, f, e, tobit(d + t1), c, b, a, tobit(t1 + t2)
    end
    for k, v in ipairs({ a, b, c, d, e, f, g, hh }) do h[k] = tobit(h[k] + v) end
  end
  for k = 1, 8 do h[k] = tohex(h[k], 8) end
  return table.concat(h)
end

local keys = {}
function M.key(root)
  if not keys[root] then keys[root] = sha256(root) end
  return keys[root]
end
local function file(root) return vim.fs.joinpath(cfg().worktrees, M.key(root) .. ".json") end

-- several nvims can have this repo open: a task under way names the one running it, by its pid and
-- when that started (Linux: a pid is used again after a reboot)
local BUSY = { running = true, formatting = true, checking = true, queued = true }
local function token(pid)
  local f = io.open("/proc/" .. pid .. "/stat")
  local s = f and f:read("a")
  if f then f:close() end
  return pid .. ":" .. (s and vim.split(s:match(".*%) (.*)") or "", " ")[20] or "")
end
local ME = token(vim.uv.os_getpid())
local function alive(owner)
  local pid = tonumber(tostring(owner):match("^%d+"))
  return pid ~= nil and vim.uv.kill(pid, 0) == 0 and token(pid) == owner
end
-- another nvim is running e: here it's only shown
function M.foreign(e) return e.owner ~= nil and e.owner ~= ME and alive(e.owner) end

local bases, stamps = {}, {} -- root -> id -> each entry as the file last had it; root -> that file's stamp
local function stamp(path)
  local st = vim.uv.fs_stat(path)
  return st and table.concat({ st.ino, st.size, st.mtime.sec, st.mtime.nsec }, ":")
end
-- what's saved of e
local function plain(e)
  if e.activity == nil then return e end
  local c = {}
  for k, v in pairs(e) do if k ~= "activity" then c[k] = v end end
  return c
end

-- path's entries, nil when there are none to read; one that doesn't parse is moved aside, or the next save would replace it
local function read(path, legacy)
  local f = io.open(path)
  if not f then return nil end
  local ok, list = pcall(vim.json.decode, f:read("a"), { luanil = { object = true, array = true } })
  f:close()
  if not (ok and type(list) == "table") then
    if not legacy then
      local bad = path .. ".bad-" .. vim.uv.hrtime()
      vim.uv.fs_rename(path, bad)
      require("sepal").notify("the inbox file was damaged, kept as " .. bad, vim.log.levels.ERROR)
    end
    return nil
  end
  for _, e in ipairs(list) do
    -- its nvim quit while it ran: the agent was stopped with it
    if BUSY[e.status] and not (e.owner and alive(e.owner)) then e.status, e.owner = "interrupted", nil end
    e.task, e.spec, e.reply = e.task or e.spec or "", nil, nil -- older inboxes saved the task as spec, and its reply
    if e.status == "split" then e.status, e.swarm, e.split = "swarmed", e.split, nil end -- older inboxes: split was renamed swarmed
    if e.kind == "btw" or e.kind == "guide" then e.kind = "ask"
    elseif e.kind == "auto" then e.kind = nil end
  end
  return list
end

local watch -- below

function M.list(root)
  if cache[root] then return cache[root] end
  local path = file(root)
  stamps[root] = stamp(path)
  local list = read(path)
  if not list and not stamps[root] then
    -- legacy fallback (path-named inbox shared by every repo), don't copy: new data goes through M.key
    list = vim.tbl_filter(function(e) return type(e) == "table" and e.root == root end,
      read(vim.fs.joinpath(cfg().worktrees, (root:gsub("[^%w]", "-")) .. ".json"), true) or {})
  end
  list = list or {}
  bases[root] = {}
  for _, e in ipairs(list) do
    if e.owner == ME then e.status, e.owner = "interrupted", nil end -- nothing runs here before its inbox is loaded
    bases[root][e.id] = vim.deepcopy(e)
  end
  cache[root] = list
  roots_version = roots_version + 1
  watch(root, path)
  return list
end

-- whether a nvim that ran one of list's tasks quit without saving it
local function orphaned(list)
  for _, e in ipairs(list) do
    if e.owner ~= nil and e.owner ~= ME and not alive(e.owner) then return true end
  end
  return false
end

-- take in what another nvim saved since: its new entries, those it dropped, those it changed and
-- this one didn't (in place: a run holds on to its entry). True when something changed
local function merge(root)
  local path, list, base = file(root), cache[root], bases[root]
  local st = stamp(path)
  -- the same file still has news when the nvim running a task in it died
  if st == stamps[root] and not orphaned(list) then return false end
  local disk = read(path)
  if not disk then return false end
  stamps[root] = st
  local theirs, mine, moved = {}, {}, false
  for _, d in ipairs(disk) do theirs[d.id] = d end
  for i = #list, 1, -1 do
    local e = list[i]
    local d, b = theirs[e.id], base[e.id]
    mine[e.id] = true
    if b and e.owner ~= ME and not vim.deep_equal(d, b) and vim.deep_equal(plain(e), b) then
      moved = true
      if d then
        for k in pairs(e) do e[k] = nil end
        for k, v in pairs(vim.deepcopy(d)) do e[k] = v end
      else table.remove(list, i) end
    end
    base[e.id] = d
  end
  for _, d in ipairs(disk) do
    if not mine[d.id] and not base[d.id] then -- in base: dropped here, not saved yet
      local at = 1
      while list[at] and list[at].id > d.id do at = at + 1 end -- ids start with their time: newest first
      table.insert(list, at, vim.deepcopy(d))
      base[d.id], moved = d, true
    end
  end
  return moved
end

-- fn while no other nvim saves path. It's held for a read and a write, a few ms
-- shortcut: after 100 ms it goes on without the lock, a crash's leftover is taken over after 2 s
local function locked(path, fn)
  local lock, got = path .. ".lock", nil
  for _ = 1, 100 do
    local _, err
    got, _, err = vim.uv.fs_mkdir(lock, 448)
    if got then break end
    if err == "ENOENT" then vim.fn.mkdir(cfg().worktrees, "p")
    elseif err ~= "EEXIST" then break
    else
      local st = vim.uv.fs_stat(lock)
      if st and os.time() - st.mtime.sec > 2 then vim.uv.fs_rmdir(lock) else vim.uv.sleep(1) end
    end
  end
  local ok, err = pcall(fn)
  if got then vim.uv.fs_rmdir(lock) end
  if not ok then error(err, 0) end
end

local batching, pending = 0, { roots = {}, render = false } -- >0: saves and renders wait (see M.batch)

local function save(root)
  if batching > 0 then pending.roots[root] = true return end
  local list, path = M.list(root), file(root)
  locked(path, function()
    merge(root)
    local keep, base = {}, {}
    for i, e in ipairs(list) do
      e.owner = BUSY[e.status] and (e.owner or ME) or nil
      keep[i] = plain(e)
      local b = bases[root][e.id]
      base[e.id] = b and vim.deep_equal(b, keep[i]) and b or vim.deepcopy(keep[i])
    end
    local tmp = path .. ".tmp-" .. vim.uv.os_getpid() -- renamed over it: a crash or a full disk never leaves half a file
    local f, err = io.open(tmp, "w")
    local ok = f
    if f then
      ok, err = f:write(vim.json.encode(keep))
      local closed, why = f:close()
      if ok and not closed then ok, err = nil, why end
    end
    if ok then ok, err = vim.uv.fs_rename(tmp, path) end
    if not ok then
      os.remove(tmp)
      return require("sepal").notify("could not save the inbox: " .. tostring(err), vim.log.levels.ERROR)
    end
    bases[root], stamps[root] = base, stamp(path)
  end)
end

M.save = save

-- what the statusline shows (sepal.status): tasks running, ready to land, needing you
local COUNTS = { running = 1, formatting = 1, checking = 1, queued = 1, ready = 2, planned = 2, needs = 3, failed = 3, error = 3 }
function M.counts_raw(root)
  local n1, n2, n3 = 0, 0, 0
  for _, e in ipairs(cache[root] or {}) do
    local i = COUNTS[e.status]
    if i == 1 then n1 = n1 + 1
    elseif i == 2 then n2 = n2 + 1
    elseif i == 3 then n3 = n3 + 1 end
  end
  return n1, n2, n3
end
M.COUNTS = COUNTS -- tests check it names only known statuses
function M.roots_ver() return roots_version end
M.cache = cache

local draw -- below
local counted -- the counts at the last render: User SepalChanged fires only when they move
local function render() -- in a batch only flagged, drawn once at its end
  if batching > 0 then pending.render = true return end
  draw()
  -- render runs on every tool call of every running task; the counts move a few times a task
  local sig = {}
  for root in pairs(cache) do
    local n1, n2, n3 = M.counts_raw(root)
    sig[#sig + 1] = root .. n1 .. "," .. n2 .. "," .. n3
  end
  if #sig > 1 then table.sort(sig) end
  sig = table.concat(sig, ";")
  if sig == counted then return end
  counted = sig
  vim.api.nvim_exec_autocmds("User", { pattern = "SepalChanged", modeline = false })
  vim.cmd.redrawstatus({ bang = true })
end

-- run fn with saves and renders deferred: each pending root is saved once and the inbox redrawn
-- once, when the outermost batch ends (also when fn errors, before it's rethrown)
function M.batch(fn)
  batching = batching + 1
  local ok, err = pcall(fn)
  batching = batching - 1
  if batching == 0 then
    local p = pending
    pending = { roots = {}, render = false }
    for root in pairs(p.roots) do save(root) end
    if p.render then render() end
  end
  if not ok then error(err, 0) end
end

-- after any change to an entry: save, and redraw the inbox if it's open
function M.changed(e)
  if e.status ~= "running" or not e.activity then save(e.root) end
  render()
end

function M.add(e) table.insert(M.list(e.root), 1, e); M.changed(e) end

function M.remove(e)
  local l = M.list(e.root)
  for i, x in ipairs(l) do if x.id == e.id then table.remove(l, i) break end end
  save(e.root)
  render()
end

function M.find(root, id)
  for _, e in ipairs(M.list(root)) do if e.id == id then return e end end
end

-- the inbox buffer ---------------------------------------------------------------------------

local STATUS = {
  queued = { "…", "queued", "SepalDim" },
  running = { "⋯", "running", "SepalAccent" },
  formatting = { "⋯", "formatting", "SepalAccent" },
  checking = { "⋯", "checking", "SepalAccent" },
  landed = { "✔", "landed", "SepalOk" },
  ready = { "●", "ready", "SepalReady" },
  nochange = { "○", "no changes", "SepalDim" },
  failed = { "✘", "check failed", "SepalError" },
  error = { "✘", "failed", "SepalError" },
  needs = { "▲", "needs you", "SepalWarn" },
  stopped = { "◌", "stopped", "SepalWarn" },
  interrupted = { "◌", "interrupted", "SepalWarn" },
  undone = { "↺", "undone", "SepalRemoved" },
  answered = { "◆", "answered", "SepalReady" }, -- an ask
  planned = { "◇", "planned", "SepalReady" }, -- an orchestrate: its plan waits for s
  swarmed = { "⇉", "swarmed", "SepalDim" }, -- an orchestrate whose tasks were made
  merged = { "↳", "merged", "SepalDim" }, -- a swarm's task, in the result its swarm lands as a whole
}
M.STATUS = STATUS
-- why a task needs you, in a few words, and the keys that settle it, by what its why starts with
-- (saved with it: old inboxes have it too)
local NEEDS = {
  { "it changed existing tests", "not landed: the old tests fail", "<CR> reads its test edits · L lands it anyway · r tells it what to fix" },
  { "it overlaps your edits", "not landed: overlaps your edits", "L lands it with conflict markers · r tells it what to do" },
  { "unsaved changes in", "not landed: you have unsaved files", "save them, then L lands it" },
  { "it overlaps other tasks of its swarm", "not merged: overlaps its swarm", "r tells it what to do" },
  { "verify: not ok", "verify rejected a task", "s sends each task what to fix · v verifies again" },
}
-- both of them for e, nil when it doesn't need you
function M.needs(e)
  if e.status ~= "needs" then return end
  for _, n in ipairs(NEEDS) do
    if vim.startswith(e.why or "", n[1]) then return n[2], n[3] end
  end
  if e.whole and not e.landed then return "not landed: its check fails", "r on a task tells it what to fix · L lands it anyway" end
  if e.kind == "orchestrate" then return "landed, but its check fails", "fix it in your work tree · v verifies its tasks" end
  if e.landed and e.checked == false then return "landed, but the check now fails", "r tells it to fix it · U takes it back out" end
  if e.landed then return "landed, but not checked again", "run the check yourself · U takes it back out" end
end
M.LIVE = { running = true, formatting = true, checking = true } -- these spin in the inbox and the panel
local OVER = { landed = true, nochange = true, undone = true, swarmed = true, merged = true } -- nothing left to do: dimmed

-- list as its trees, newest first, in three groups: what waits for you or just ended, what's in progress, what's done. A swarm's
-- tasks are under it in the plan's order (a swarm's in it too), all in the group of the one that needs you most.
-- Each a list of rows { e, lead, under }: the branch before its name and before the lines below it; a task that
-- waits for others is { wait = its plan item, lead }. A tree whose first row has news = true is only there for having just ended
local RECENT = 600 -- s: a task that ended since then is news (its decisions are to read), after that it's history
local GROUPS = { "to look at", "in progress", "done" }
local GROUP = { needs = 1, failed = 1, error = 1, stopped = 1, interrupted = 1, ready = 1, planned = 1,
  queued = 2, running = 2, formatting = 2, checking = 2 }
function M.trees(list)
  local agent, by, parent, out = require("sepal.agent"), {}, {}, { {}, {}, {} }
  for _, e in ipairs(list) do by[e.id] = e end
  for _, e in ipairs(list) do
    for _, id in ipairs(e.swarm or {}) do if by[id] and not parent[id] then parent[id] = e end end
  end
  local function add(e, tree, lead, under)
    tree[#tree + 1] = { e = e, lead = lead, under = under }
    local group, subs = agent.asking(e) and 1 or GROUP[e.status] or 3, {}
    for i, id in ipairs(e.swarm or {}) do
      if id and parent[id] == e then subs[#subs + 1] = by[id]
      elseif not id and e.plan and e.plan[i] then subs[#subs + 1] = { wait = e.plan[i] } end
    end
    for i, x in ipairs(subs) do
      local last = i == #subs
      local l = under .. (last and "└ " or "├ ")
      if x.wait then
        tree[#tree + 1], group = { wait = x.wait, lead = l }, math.min(group, 2)
      else group = math.min(group, add(x, tree, l, under .. (last and "  " or "│ "))) end
    end
    -- its tasks are in but it didn't get to its end (a quit, a verify that failed): L or c is yours
    if group == 3 and e.whole and e.status == "swarmed" then group = 1 end
    return group
  end
  for _, e in ipairs(list) do
    if not parent[e.id] then
      local tree = {}
      local group = add(e, tree, "", "")
      if group == 3 then
        tree[1].news = vim.iter(tree):any(function(r) return r.e and os.time() - (r.e.ended or r.e.time or os.time()) < RECENT end)
      end
      table.insert(out[tree[1].news and 1 or group], tree)
    end
  end
  return out
end
local SPIN, frame, timer, ticks = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }, 1, nil, 0
function M.spin() return SPIN[frame] end
function M.tick() return ticks end
local function cfg_icon(...) return require("sepal").icon(...) end
local NS = vim.api.nvim_create_namespace("sepal.inbox")
local HELP = "<CR> diff  L land  r reply  o chat  dd drop  g? all keys"
local KEYS_NS = vim.api.nvim_create_namespace("sepal.inbox.keys")
-- the keys you'd press next on e (the same guards as agent.lua's); g? lists every key
function M.keys(e)
  if M.foreign(e) then return "runs in another Neovim  g? all keys" end
  local agent, k = require("sepal.agent"), {}
  local function add(on, key) if on then k[#k + 1] = key end end
  local live, ro = agent.running(e) or e.status == "queued", e.kind == "ask" or e.kind == "orchestrate"
  add(agent.asking(e), "a answer")
  add(not live and (ro and e.answer or not ro and e.result), ro and "<CR> read" or "<CR> diff")
  add(e.kind == "orchestrate" and e.status == "planned", "s swarm")
  add(e.rejected, "s send back")
  add(not live and (not ro or e.whole) and e.result and e.status ~= "merged" and e.status ~= "landed" and not (e.landed and e.landed.to == e.result), "L land")
  add(not live and (e.status == "landed" or e.landed ~= nil), "U undo")
  add(not live and vim.tbl_contains({ "interrupted", "stopped", "error" }, e.status), "c continue")
  add(live or e.session or e.result or e.answer, "r reply")
  local chat = package.loaded["sepal.chat"]
  add(live or chat and chat.get(e.id), live and "o watch" or "o chat")
  add(live or #agent.at_work(e) > 0, "x stop")
  return table.concat(k, "  ") .. "  g? all keys"
end
local row_ids = {} -- keep the inbox's row map in Lua: reading vim.b copies it on every cursor move
local heads = {} -- row -> true for each task's first line, where its fold starts

-- over the help line: the keys for the task under the cursor (every key on no task)
local function keys_hint(b, w)
  vim.api.nvim_buf_clear_namespace(b, KEYS_NS, 0, 1)
  if not vim.api.nvim_win_is_valid(w) or vim.api.nvim_win_get_buf(w) ~= b or vim.bo[b].modified then return end
  local id = row_ids[vim.api.nvim_win_get_cursor(w)[1]]
  local e = id and M.find(vim.b[b].sepal_inbox, id)
  if not e then return end
  local text = M.keys(e)
  vim.api.nvim_buf_set_extmark(b, KEYS_NS, 0, 0, { virt_text = { { text .. (" "):rep(math.max(0, #HELP - #text)), "SepalDim" } },
    virt_text_pos = "overlay" })
end
-- an orchestrate's plan item under it: "    2. [sonnet] title"; edit the model in it (or dd it) and :w
local PLAN = "^%s+(%d+)%.%s*%[([^%]]*)%]"
local function plan_line(i, p)
  return ("%d. [%s] %s%s"):format(i, p.model or "default", p.title, (p.swarm and " (swarm)" or "") .. (p.after and " (after " .. table.concat(p.after, ", ") .. ")" or ""))
end

local function strwidth(s) return not s:find("[^\32-\126]") and #s or vim.api.nvim_strwidth(s) end
local function ago(t, now)
  local n = now or os.time()
  local s = n - (t or n)
  if s >= 86400 then return math.floor(s / 86400) .. "d" end
  if s >= 3600 then return math.floor(s / 3600) .. "h" end
  if s >= 60 then return math.floor(s / 60) .. "m" end
  return "now"
end
-- the next unix time at which ago(t) changes: the 1 s tick redraws only then
local function next_age_change(t, now)
  local n = now or os.time()
  t = t or n
  local s = n - t
  if s < 0 then return t + 60 end
  if s >= 86400 then return t + (math.floor(s / 86400) + 1) * 86400 end
  if s >= 3600 then return t + (math.floor(s / 3600) + 1) * 3600 end
  if s >= 60 then return t + (math.floor(s / 60) + 1) * 60 end
  return t + 60
end
local fit_c, fit_n = {}, 0 -- render calls it per entry per column: memoized by w.."\0"..s
local function fit(s, w)
  local k = w .. "\0" .. s
  local v = fit_c[k]
  if not v then
    if fit_n > 4096 then fit_c, fit_n = {}, 0 end
    s = s:gsub("\n", " ")
    if not s:find("[^\32-\126]") then
      if #s > w then v = w >= 1 and (s:sub(1, w - 1) .. "…") or "…"
      else v = s .. string.rep(" ", w - #s) end
    else
      local sw = vim.api.nvim_strwidth(s)
      if sw > w then
        s = vim.fn.strcharpart(s, 0, w - 1) .. "…"
        sw = vim.api.nvim_strwidth(s)
      end
      v = s .. string.rep(" ", math.max(0, w - sw))
    end
    fit_c[k], fit_n = v, fit_n + 1
  end
  return v
end

M.ago, M.fit = ago, fit

-- the colored parts of a line's facts (with checks: also ✔ ✘), byte spans { from, to, hl }: memoized
-- like fit, render runs on every tool call
local SPANS = { { "()%+%d+()", "+", "SepalAdded" }, { "()−%d+()", "−", "SepalRemoved" }, { "()✔()", "✔", "SepalOk" }, { "()✘()", "✘", "SepalError" } }
local span_c, span_n = {}, 0
local function spans(s, checks)
  local k = (checks and "1" or "0") .. s
  local v = span_c[k]
  if v then return v end
  if span_n > 4096 then span_c, span_n = {}, 0 end
  v = {}
  for i = 1, checks and 4 or 2 do
    local p = SPANS[i]
    if s:find(p[2], 1, true) then for a, z in s:gmatch(p[1]) do v[#v + 1] = { a, z, p[3] } end end
  end
  span_c[k], span_n = v, span_n + 1
  return v
end

-- the facts after a task's status as columns: { "feat", "✻", "opus 5.5", "+42", "−8", "✔", "2m", "Edit a.lua" }, and the
-- logo's color; its files and check are under it
local GAP = { "", "  ", " ", "  ", " ", " ", "  ", "  " }
local AGE = 7 -- the age's column
local function facts(e, now, C)
  local s = e.stat and e.stat.files > 0 and e.stat
  local doing = M.foreign(e) and "in another Neovim" or e.status == "running" and e.activity or M.needs(e) or ""
  local logo, hl, name = require("sepal.panel").who(e, C)
  return { require("sepal").LABEL[e.kind or "implement"], logo, strwidth(name) > 24 and fit(name, 24) or name,
    s and "+" .. s.add or "", s and "−" .. s.del or "", e.checked == true and "✔" or e.checked == false and "✘" or "",
    ago(e.time, now), strwidth(doing) > 40 and fit(doing, 40) or doing }, hl
end

-- the lines under an entry: what you should read
local function details(e)
  local d = {}
  if e.next_reply then d[#d + 1] = "↳ reply waiting for its turn to end: " .. e.next_reply:gsub("\n.*", "…") end
  if e.why then d[#d + 1] = e.why end
  local _, next_ = M.needs(e)
  if next_ then d[#d + 1] = "→ " .. next_ end
  if e.error then d[#d + 1] = e.error end
  if e.format_left then d[#d + 1] = "· " .. e.format_left end
  if e.check and e.checked ~= nil then d[#d + 1] = (e.checked and "✔ " or "✘ ") .. e.check end
  if (e.status == "failed" or e.status == "needs") and e.check_out then
    if e.status == "needs" and e.checked then d[#d + 1] = "✘ the same check with the old tests:" end -- it passed with its own
    for _, l in ipairs(vim.list_slice(vim.split(vim.trim(e.check_out), "\n"), 1, 3)) do d[#d + 1] = "│ " .. l end
  end
  for _, a in ipairs(e.rejected or {}) do d[#d + 1] = ("✘ %d: %s"):format(a[1], a[2]) end
  if e.status == "swarmed" then d[#d + 1] = ("→ swarmed into %d task%s, under it"):format(#(e.swarm or {}), #(e.swarm or {}) == 1 and "" or "s") end
  if e.verdict and e.status == "swarmed" then d[#d + 1] = "✔ verified · <CR> reads it" end
  if e.status == "planned" or e.status == "swarmed" then
    for i, p in ipairs(e.plan or {}) do d[#d + 1] = plan_line(i, p) .. (e.swarm and e.swarm[i] == false and " · waiting" or "") end
  end
  for _, a in ipairs(e.assumptions or {}) do d[#d + 1] = "· " .. a end
  for _, c in ipairs(e.conflicts or {}) do d[#d + 1] = "conflict markers in " .. c end
  for _, f in ipairs(e.stat and e.stat.list or {}) do d[#d + 1] = "  " .. f end
  -- an error or a note can span lines, a buffer line can't
  local out = {}
  for _, l in ipairs(d) do
    if l:find("\n", 1, true) then vim.list_extend(out, vim.split(l, "\n", { plain = true }))
    else out[#out + 1] = l end
  end
  return out
end

local opened = {} -- task id -> whether its fold was open at the last redraw: tasks start folded
local drawn -- true once drawn: the timer may move its spinners
local next_age, last_now = math.huge, 0 -- when the first shown age rolls over (a minute at most), and when the draw happened
local spun = {} -- the rows drawn with a spinner
local prev_inbox -- the last draw's rows, for patching only those that changed
local inbox_buf -- kept, not searched for: render runs on every tool call of every running task
local function buf() return inbox_buf and vim.api.nvim_buf_is_valid(inbox_buf) and inbox_buf or nil end
-- the buffer is edited like oil: a task's line is known by its text past the status icon (which spins)
local ids = {} -- that text -> the ids of the tasks drawn with it (two tasks can read the same)
local function tkey(l) return l and l:match("^%S+ (.*)$") end
local function head(b, row) return ids[tkey(vim.api.nvim_buf_get_lines(b, row - 1, row, false)[1])] end
-- the inbox's own writes are no change of yours: u never undoes them
local function quiet(b, f)
  local ul = vim.bo[b].undolevels
  vim.bo[b].undolevels = -1
  f()
  vim.bo[b].undolevels, vim.bo[b].modified = ul, false
end

local function spin(b)
  if #spun == 0 then return end
  local f = SPIN[frame]
  local fs = { f }
  quiet(b, function()
    for _, row in ipairs(spun) do
      vim.api.nvim_buf_set_text(b, row - 1, 0, row - 1, #f, fs)
      if prev_inbox and prev_inbox.buf == b and prev_inbox.lines[row] then
        prev_inbox.lines[row] = f .. prev_inbox.lines[row]:sub(#f + 1)
      end
    end
  end)
end

local function same_marks(a, b)
  if a == b then return true end
  if not a or not b or #a ~= #b then return false end
  for i = 1, #a do
    local x, y = a[i], b[i]
    if x[1] ~= y[1] or x[2] ~= y[2] or x[3] ~= y[3] or (x[4] == true) ~= (y[4] == true) then return false end
  end
  return true
end

local wake = assert(vim.uv.new_timer()) -- nothing runs: the next redraw of what's shown, or its ages would stop
-- the file's watcher says nothing of a nvim that was killed: look for its tasks, then redraw if it's time to
local function refresh()
  local moved, n = false, os.time()
  for root, list in pairs(cache) do
    if orphaned(list) then moved = merge(root) or moved end
  end
  if moved or n < last_now or n >= next_age then render(); return true end
end

draw = function()
  local now = os.time()
  last_now = now
  local panel = package.loaded["sepal.panel"] -- the side panel shows the same tasks: it redraws with the inbox
  local live = panel and panel.render() or false
  local b = buf()
  local w = b and vim.fn.win_findbuf(b)[1]
  local root = w and vim.b[b].sepal_inbox
  local list = w and M.list(root) or {}
  for _, e in ipairs(list) do
    if M.LIVE[e.status] then live = true break end
  end
  next_age = now + 60 -- at least once a minute: a task stops being news and a plan's limit resets with no event
  local shown = live or w or panel and panel.shown()
  if shown then -- integer arithmetic over the cache: any age either view shows rolls over on time
    for _, l in pairs(cache) do
      for _, e in ipairs(l) do
        local n = next_age_change(e.time, now)
        if n < next_age then next_age = n end
      end
    end
  end
  -- one timer spins both while a task they show runs, and stops when none does
  if live and not timer then
    timer = assert(vim.uv.new_timer())
    timer:start(100, 100, vim.schedule_wrap(function()
      frame, ticks = frame % #SPIN + 1, ticks + 1
      -- every change redraws at once, so a tick only moves the spinners; once a turn (1s) a whole
      -- redraw moves the ages — only when one actually rolled over since the last draw
      if frame == 1 and refresh() then return end
      if package.loaded["sepal.panel"] then package.loaded["sepal.panel"].spin() end
      local b = buf()
      if drawn and b and vim.fn.win_findbuf(b)[1] and not vim.bo[b].modified then spin(b) end
    end))
  elseif not live and timer then
    timer:stop(); timer:close(); timer = nil
  end
  wake:stop()
  if shown and not live then wake:start((next_age - now) * 1000, 0, vim.schedule_wrap(function() if not refresh() then render() end end)) end
  -- hidden, it stays loaded: skip it (every tool call of every task redraws); M.open redraws when shown
  if not w then drawn, prev_inbox = nil, nil; return end -- what it showed is stale now: no tick may touch it
  if vim.bo[b].modified then prev_inbox = nil; return end -- your edits wait for :w (or u): a redraw would throw them away
  local lines, rows, marks, spins, plans = { HELP, "" }, {}, {}, {}, {}
  local row_marks, fold_ranges, spin_rows = {}, {}, {}
  local function mark(row, col, end_col, hl)
    local m = row_marks[row]
    if not m then m = {}; row_marks[row] = m end
    m[#m + 1] = { col, end_col, hl }
  end
  local function line_mark(row, hl)
    local m = row_marks[row]
    if not m then m = {}; row_marks[row] = m end
    m[#m + 1] = { 0, -1, hl, true }
  end
  mark(1, 0, #HELP, "SepalDim")
  if #list == 0 then lines[#lines + 1] = "no tasks yet: :Sepal task" end
  local flat, titled, over = {}, {}, nil -- the tasks as listed; index -> the group that starts there (only with more than one); done's first row
  if w then
    local groups, used = M.trees(list), 0
    for _, trees in ipairs(groups) do used = used + (#trees > 0 and 1 or 0) end
    for g, trees in ipairs(groups) do
      if used > 1 and #trees > 0 then titled[#flat + 1] = { g, ("%s (%d)"):format(GROUPS[g], #trees) } end
      for _, tree in ipairs(trees) do
        for _, r in ipairs(tree) do if r.e then flat[#flat + 1] = r end end
      end
    end
  end
  -- every column padded to its widest value in the list, so every line is the same width
  local cols, logo_hl, wid, C = {}, {}, { 0, 0, 0, 0, 0, 0, 0, 0 }, cfg()
  for i, r in ipairs(flat) do
    cols[i], logo_hl[i] = facts(r.e, now, C)
    for c = 1, #wid do wid[c] = math.max(wid[c], strwidth(cols[i][c])) end
  end
  local new_heads = {}
  for i, r in ipairs(flat) do
    if titled[i] then
      lines[#lines + 1] = titled[i][2]
      mark(#lines, 0, #lines[#lines], "SepalTitle")
      if titled[i][1] == 3 then over = #lines end
    end
    local e = r.e
    local st = STATUS[e.status] or { "?", e.status, "Normal" }
    local icon = M.LIVE[e.status] and SPIN[frame] or cfg_icon(e.status, st[1])
    local title = ("%s %s  "):format(icon, fit(r.lead .. (e.title or ""), 40))
    local pre, f, at = title .. fit(st[2], 12) .. "  ", "", nil
    local hrow = #lines + 1
    for c = 1, #wid do
      if c == AGE then at = #pre + #f end
      local from = #pre + #f
      if wid[c] > 0 then f = f .. (f == "" and "" or GAP[c]) .. fit(cols[i][c], wid[c]) end
      if c <= 3 then mark(hrow, from, #pre + #f, c == 2 and logo_hl[i] or "SepalDim") end -- its kind, logo and model
    end
    lines[hrow] = pre .. f
    if M.LIVE[e.status] then spins[#spins + 1] = hrow; spin_rows[hrow] = true end
    rows[hrow], marks[hrow], new_heads[hrow] = e.id, true, true
    mark(hrow, 0, #icon, st[3])
    if OVER[e.status] then mark(hrow, #icon + 1, #title, "SepalDim") end
    mark(hrow, #title, #pre, st[3])
    mark(hrow, at, #pre + #f, "SepalDim") -- the age and what it's doing
    for _, m in ipairs(spans(f, true)) do mark(hrow, #pre + m[1] - 1, #pre + m[2] - 1, m[3]) end
    for _, d in ipairs(details(e)) do
      lines[#lines + 1] = "    " .. d; rows[#lines] = e.id
      if d:match("^· ") then -- nor a decision: what you read, plain text after an accent bullet
        plans[#lines] = true
        mark(#lines, 4, 4 + #"·", "SepalAccent")
      elseif d:match("^  ") then -- a file: dimmed, its counts colored like a diff
        for _, m in ipairs(spans(d)) do mark(#lines, 3 + m[1], 3 + m[2], m[3]) end
      elseif e.status == "planned" and lines[#lines]:match(PLAN) then -- nor these: what s makes, the model to edit in color
        plans[#lines] = true
        local aa, zz = lines[#lines]:find("%[[^%]]*%]")
        mark(#lines, aa - 1, zz, "SepalAccent")
      end
    end
    if #lines > hrow then fold_ranges[#fold_ranges + 1] = { hrow, #lines, e.id } end
  end
  if over then fold_ranges[#fold_ranges + 1] = { over, #lines, "done" } end -- one closed line, its tasks' folds inside
  for row = 3, #lines do
    if not marks[row] and not plans[row] and lines[row]:sub(1, 4) == "    " then line_mark(row, "SepalDim") end
  end
  spun = spins
  drawn = true
  local same = prev_inbox and prev_inbox.buf == b and prev_inbox.win == w and prev_inbox.root == root
    and #lines == #prev_inbox.lines
  local unchanged = same
  if same then
    for row = 1, #lines do
      if rows[row] ~= prev_inbox.rows[row] or (new_heads[row] == true) ~= (prev_inbox.heads[row] == true) then same, unchanged = false, false break end
      if unchanged then
        local line_same
        if spin_rows[row] then
          line_same = lines[row]:sub(#SPIN[frame] + 1) == prev_inbox.lines[row]:sub(#SPIN[frame] + 1)
        else
          line_same = lines[row] == prev_inbox.lines[row]
        end
        if not line_same or not same_marks(row_marks[row], prev_inbox.row_marks[row]) then unchanged = false end
      end
    end
  end
  if unchanged then return spin(b) end -- only the spinners moved: every frame is 3 bytes, so the other marks and folds stay put
  local function set_marks(row)
    for _, m in ipairs(row_marks[row] or {}) do
      if m[4] then vim.api.nvim_buf_set_extmark(b, NS, row - 1, 0, { line_hl_group = m[3] })
      else vim.api.nvim_buf_set_extmark(b, NS, row - 1, m[1], { end_col = m[2], hl_group = m[3] }) end
    end
  end
  if same then
    quiet(b, function()
      for row = 1, #lines do
        local line_same = lines[row] == prev_inbox.lines[row]
        if not line_same or not same_marks(row_marks[row], prev_inbox.row_marks[row]) then
          -- not set_lines: it takes the line out of its fold, which ends up gone
          vim.api.nvim_buf_set_text(b, row - 1, 0, row - 1, -1, { lines[row] })
          vim.api.nvim_buf_clear_namespace(b, NS, row - 1, row)
          set_marks(row)
        end
      end
    end)
    ids = {}
    for row, id in pairs(rows) do
      if marks[row] then local k = tkey(lines[row]); ids[k] = ids[k] or {}; table.insert(ids[k], id) end
    end
    row_ids, heads = rows, new_heads
    keys_hint(b, w)
    prev_inbox = { buf = b, win = w, root = root, lines = lines, rows = rows, heads = heads, row_marks = row_marks }
    return
  end
  -- each task is a fold (za/zc/zo/zM/zR); the lines change on every redraw, so its state is kept by task
  local pos = vim.api.nvim_win_get_cursor(w)
  local cur, off -- the task under the cursor and how far under its line: the cursor stays on it when rows move
  vim.api.nvim_win_call(w, function()
    local level = 0 -- 1 inside done's fold
    for row, l in ipairs(vim.api.nvim_buf_get_lines(b, 0, -1, false)) do -- by its text: your edits move the rows
      if vim.startswith(l, GROUPS[3] .. " (") and vim.fn.foldlevel(row) > 0 then
        opened.done, level = vim.fn.foldclosed(row) == -1, 1
      end
      local on = ids[tkey(l)]
      if on and row <= pos[1] then cur, off = vim.tbl_contains(on, row_ids[row]) and row_ids[row] or on[1], pos[1] - row end
      -- no fold (nothing under it yet, or a new window) isn't an open one
      if on and vim.fn.foldlevel(row) > level and not (level == 1 and not opened.done) then
        opened[vim.tbl_contains(on, row_ids[row]) and row_ids[row] or on[1]] = vim.fn.foldclosed(row) == -1
      end
    end
  end)
  quiet(b, function() vim.api.nvim_buf_set_lines(b, 0, -1, false, lines) end)
  ids = {}
  for row, id in pairs(rows) do
    if marks[row] then local k = tkey(lines[row]); ids[k] = ids[k] or {}; table.insert(ids[k], id) end
  end
  vim.api.nvim_buf_clear_namespace(b, NS, 0, -1)
  for row = 1, #lines do set_marks(row) end
  row_ids, heads = rows, new_heads
  for row in pairs(new_heads) do
    if cur and rows[row] == cur then
      while off > 0 and rows[row + off] ~= cur do off = off - 1 end -- it has fewer lines now
      vim.api.nvim_win_set_cursor(w, { row + off, pos[2] })
      break
    end
  end
  keys_hint(b, w)
  prev_inbox = { buf = b, win = w, root = root, lines = lines, rows = rows, heads = heads, row_marks = row_marks }
  vim.api.nvim_win_call(w, function()
    local cmds = { "silent! normal! zE" }
    for _, fr in ipairs(fold_ranges) do
      cmds[#cmds + 1] = ("%d,%dfold"):format(fr[1], fr[2])
      if opened[fr[3]] then cmds[#cmds + 1] = fr[1] .. "foldopen" end
    end
    vim.cmd(table.concat(cmds, "\n"))
  end)
end
M.render = function() render() end
-- show what another nvim saved in root's inbox since it was read
function M.sync(root)
  if cache[root] and merge(root) then render() end
end
local polls = {} -- path -> its watcher: a stat a second, off the main loop
watch = function(root, path)
  if polls[path] then return end
  polls[path] = assert(vim.uv.new_fs_poll())
  polls[path]:start(path, 1000, vim.schedule_wrap(function() M.sync(root) end))
end
-- nvim quits: what it was running is cut short, and the other nvims see it
function M.leave()
  for root, list in pairs(cache) do
    local cut = false
    for _, e in ipairs(list) do
      if BUSY[e.status] and not M.foreign(e) then e.status, e.owner, cut = "interrupted", nil, true end
    end
    if cut then save(root) end
  end
end
-- one render after this loop iteration, however many ask: an agent's events come in bursts (a
-- read of its output is many lines), each a tool call that would redraw both views
local soon = false
function M.render_soon()
  if soon then return end
  soon = true
  vim.schedule(function() soon = false; render() end)
end

-- the entry under the cursor in the inbox
function M.current()
  local b = vim.api.nvim_get_current_buf()
  if b ~= inbox_buf then return end
  local row = vim.api.nvim_win_get_cursor(0)[1]
  local id = row_ids[row]
  if vim.bo[b].modified then -- edited: rows moved, find the task line at or above the cursor
    id = nil
    for r = row, 1, -1 do if head(b, r) then id = head(b, r)[1] break end end
  end
  return id and M.find(vim.b[b].sepal_inbox, id)
end

-- the copies of a :w, in order, as drafts one at a time (sepal.task holds one): the next opens
-- once the open draft (also one you had before the :w) is sent or discarded. An answered ask
-- copies into an implement draft, its question and answer as context
local function drafts(queue)
  local d = require("sepal").draft()
  if d then
    return vim.api.nvim_create_autocmd("BufWipeout", { buffer = d, once = true,
      callback = function() vim.schedule(function() drafts(queue) end) end })
  end
  local e = table.remove(queue, 1)
  if not e then return end
  local sepal = require("sepal")
  if e.kind == "ask" and e.answer then sepal.implement(e) else sepal.task(nil, vim.split(e.task, "\n"), e.kind, e.agent) end
  if queue[1] then drafts(queue) end
end

-- :w in the inbox: a task whose line is gone is dropped, a line put twice (yyp) opens a new task
-- with that task's text, to add to and send (an answered ask: an implement draft, see sepal.implement). Under a planned orchestrate, its plan is what its
-- plan lines say now: the [model] in each, their order, and a deleted line drops that task. An
-- edited or added · decision goes to the task's chat to redo
local function write(b)
  local root, seen, copies = vim.b[b].sepal_inbox, {}, {}
  M.sync(root)
  local cur, plans, decs = nil, {}, {} -- the task the lines are under; id -> { { item, model } } read under it; id -> its · texts
  for _, l in ipairs(vim.api.nvim_buf_get_lines(b, 0, -1, false)) do
    local k = tkey(l)
    if ids[k] then
      seen[k] = (seen[k] or 0) + 1
      if seen[k] > #ids[k] then copies[#copies + 1], cur = ids[k][1], nil
      else cur = ids[k][seen[k]]; plans[cur], decs[cur] = plans[cur] or {}, decs[cur] or {} end
    else
      local i, m = l:match(PLAN)
      local d = l:match("^%s*· (.*)$")
      if cur and i then table.insert(plans[cur], { tonumber(i), m })
      elseif cur and d then table.insert(decs[cur], d) end
    end
  end
  local by = {}
  for _, e in ipairs(M.list(root)) do by[e.id] = e end
  local agent = require("sepal.agent")
  M.batch(function()
    for id, got in pairs(plans) do
      local e = by[id]
      if e and e.status == "planned" and e.plan then
        local plan, used = {}, {} -- used: old number -> new
        for _, g in ipairs(got) do
          local p = e.plan[g[1]]
          if p and not used[g[1]] then
            p = vim.deepcopy(p)
            p.model = agent.model_of(g[2])
            plan[#plan + 1] = p
            used[g[1]] = #plan
          end
        end
        for i, p in ipairs(plan) do -- renumbered; one dropped or moved below it isn't waited for
          local after = vim.tbl_filter(function(k) return k < i end, vim.tbl_map(function(k) return used[k] or i end, p.after or {}))
          p.after = #after > 0 and after or nil
        end
        if not vim.deep_equal(plan, e.plan) then e.plan = plan; save(root) end
      end
    end
    local gone = {}
    for k, list in pairs(ids) do
      for i = (seen[k] or 0) + 1, #list do gone[#gone + 1] = list[i] end
    end
    vim.bo[b].modified = false
    local dropping = {}
    for _, id in ipairs(gone) do local e = by[id]; if e then dropping[#dropping + 1] = e end end
    agent.drop_many(dropping) -- a running one stays
    drawn, prev_inbox = nil, nil
    render()
  end)
  local notify = require("sepal").notify
  local known = {} -- a line that is another task's (its own line went, or a copy) is no edit of this one's
  for _, e in pairs(by) do for _, a in ipairs(e.assumptions or {}) do known[a] = true end end
  for id, got in pairs(decs) do
    local e, was = by[id], by[id] and by[id].assumptions or {}
    local new = vim.tbl_filter(function(d) return not known[d] and vim.trim(d) ~= "" end, got)
    local old = vim.tbl_filter(function(a) return not vim.tbl_contains(got, a) end, was)
    local msg = {}
    if #got == #was then
      for i, a in ipairs(was) do
        if got[i] ~= a and vim.tbl_contains(new, got[i]) then msg[#msg + 1] = ("- was: %s\n  now: %s"):format(a, got[i]) end
      end
    elseif #new > 0 then -- which one became which can't be told
      for _, a in ipairs(old) do msg[#msg + 1] = "- no longer: " .. a end
      for _, d in ipairs(new) do msg[#msg + 1] = "- now: " .. d end
    elseif e and #old > 0 then notify(e.title .. ": a deleted · line sends nothing: edit it to say what you want instead, or r")
    end
    if e and #msg > 0 then
      if e.kind and e.status ~= "planned" then notify(e.title .. ": not sent, edit its tasks' decisions or r")
      elseif agent.feedback(e, "Change these decisions, keep everything else:\n" .. table.concat(msg, "\n")) then
        e.assumptions = vim.tbl_filter(function(d) return not known[d] or vim.tbl_contains(was, d) end, got)
        save(root)
      end
    end
  end
  local queue = {}
  for _, id in ipairs(copies) do queue[#queue + 1] = M.find(root, id) end
  -- scheduled: :w puts you back in the inbox after BufWriteCmd, the draft should keep focus
  if queue[1] then vim.schedule(function() drafts(queue) end) end
  if #queue > 1 then require("sepal").notify(#queue .. " copies: each opens its draft once the one before is sent or discarded") end
end

-- m: on a planned orchestrate, the model of the plan item under the cursor (on its own line: of all
-- of them); on any other task, the model its next run uses (a queued one starts on it)
local function pick_model()
  local b, e = vim.api.nvim_get_current_buf(), M.current()
  local notify = require("sepal").notify
  if not e then return end
  if vim.bo[b].modified then return notify("your edits come first: :w (or u)") end
  if M.foreign(e) then return notify("it runs in another Neovim") end
  local sepal = require("sepal")
  if e.status == "planned" then
    local i = tonumber(vim.api.nvim_get_current_line():match(PLAN) or nil)
    local which = {}
    for k in ipairs(e.plan) do if not i or k == i then which[#which + 1] = k end end
    if #which == 0 then return end
    local cur = false
    if i then cur = e.plan[i].model end
    return sepal.pick_model((i and ("task %d"):format(i) or "every task") .. " model", cur, function(m)
      m = require("sepal.agent").model_of(m)
      for _, k in ipairs(which) do e.plan[k].model = m end
      M.changed(e)
    end)
  end
  if e.status == "swarmed" then -- the model v verifies on
    return sepal.pick_model(e.title .. " verify model", e.verify_model or sepal.config().models.verify, function(m)
      e.verify_model = m
      M.changed(e)
      notify(("%s: verifies on %s"):format(e.title, m or "default"))
    end)
  end
  sepal.pick_model(e.title .. " model", e.agent and e.agent.model, function(m)
    local function kind(x) return vim.inspect(x.agent and x.agent.cmd) end -- a chat is its agent's
    local before = kind(e)
    local picked
    if m then
      for _, x in ipairs(sepal.config().agents or {}) do -- an agent's model: the run is that agent's
        if x.model == m then picked = require("sepal.agent").agent_of(x) break end
      end
    end
    if picked then
      e.agent = picked
    else
      local a = vim.deepcopy(e.agent or {})
      a.model = m
      e.agent = a
    end
    if before ~= kind(e) then e.session = nil end -- one agent can't resume the other's chat
    M.changed(e)
    notify(("%s: %s · %s"):format(e.title, m or "default",
      e.status == "queued" and "it starts on it" or "its next run (r, c) uses it"))
  end)
end

-- the keys that act on a task, in b (the inbox, the panel); current() is the one under its cursor
function M.actions(b, current)
  local agent = require("sepal.agent")
  local function map(key, f, desc)
    vim.keymap.set("n", key, function()
      local e = current()
      if e then M.sync(e.root); e = M.find(e.root, e.id) end -- another nvim may have it by now
      if e then f(e) end
    end, { buffer = b, desc = desc, nowait = true })
  end
  map("<CR>", require("sepal.review").show, "Show what the task changed")
  map("L", agent.land, "Land it in your work tree (a swarm: all of it)")
  map("U", agent.undo, "Take a landed task (a swarm: all of it) back out") -- u is vim's undo: the buffer is edited
  map("B", agent.branch, "Make a branch of its result")
  map("r", agent.reply, "Reply: the agent continues this task")
  map("c", agent.resume, "Continue a task that was cut short (quit, stopped, crashed)")
  map("o", agent.open, "Watch the agent or open the task's chat")
  map("x", agent.stop, "Stop it (a swarm: all its tasks)")
  map("a", agent.answer, "Answer what the agent asks permission for")
  map("s", agent.swarm, "Swarm a plan into its tasks, or send back what verify rejected")
  map("S", agent.split, "Split a feat into a swarm")
  map("v", agent.verify, "Verify a ready or landed task, or a swarm's tasks")
end

function M.open(root)
  local b = buf()
  if not b then
    b = vim.api.nvim_create_buf(false, true)
    inbox_buf = b
    row_ids, heads = {}, {}
    vim.bo[b].bufhidden = "hide"
    vim.bo[b].filetype, vim.bo[b].buftype = "sepal-inbox", "acwrite"
    vim.api.nvim_buf_set_name(b, "sepal://inbox")
    vim.api.nvim_create_autocmd("BufWriteCmd", { buffer = b, callback = function() write(b) end })
    vim.api.nvim_create_autocmd({ "CursorMoved", "TextChanged" }, { buffer = b, callback = function() keys_hint(b, vim.api.nvim_get_current_win()) end })
    M.actions(b, M.current)
    local o = function(desc) return { buffer = b, desc = desc, nowait = true } end
    vim.keymap.set("n", "m", pick_model, o("Pick the model of the task's next run"))
    vim.keymap.set("n", "C", function() require("sepal").clean() end, o("Drop the tasks that are over"))
    vim.keymap.set("n", "q", function() require("sepal").close() end, o("Close the inbox"))
    vim.keymap.set("n", "g?", function()
      local l = {}
      for _, m in ipairs(vim.api.nvim_buf_get_keymap(b, "n")) do l[#l + 1] = ("%-5s %s"):format(m.lhs, m.desc) end
      table.sort(l)
      l[#l + 1] = "It's a buffer: yyp copies a task, :w applies your edits, u undoes them, za folds"
      vim.api.nvim_echo({ { table.concat(l, "\n") } }, false, {})
    end, o("Show every key"))
    -- on a task's line, also the lines under it (open fold or not): left alone, :w reads them as the task's above.
    -- A swarm's tasks are under it
    vim.keymap.set("n", "dd", function()
      local row = vim.api.nvim_win_get_cursor(0)[1]
      if not head(b, row) then return vim.cmd("normal! " .. vim.v.count1 .. "dd") end
      local last, own = row, {}
      local e = M.current()
      for _, trees in ipairs(e and M.trees(M.list(vim.b[b].sepal_inbox)) or {}) do
        for _, tree in ipairs(trees) do
          local depth -- of e, while its own rows go by
          for _, r in ipairs(tree) do
            if depth and #r.lead <= depth then depth = nil end
            if depth and r.e then own[r.e.id] = true end
            if r.e == e then depth = #r.lead end
          end
        end
      end
      for i, l in ipairs(vim.api.nvim_buf_get_lines(b, row, -1, false)) do
        if l:sub(1, 4) ~= "    " and not vim.iter(head(b, row + i) or {}):any(function(id) return own[id] end) then break end
        last = last + 1
      end
      vim.cmd(("%d,%ddelete"):format(row, last))
    end, o("Drop the task and what is under it, on :w"))
  end
  vim.b[b].sepal_inbox = root
  local w = vim.fn.bufwinid(b)
  if w == -1 then
    w = vim.api.nvim_open_win(b, true, { split = "below", win = -1, height = 12 })
    opened.done = nil -- what's done starts out of the way each time
  end
  vim.api.nvim_set_current_win(w)
  vim.wo[w].wrap, vim.wo[w].cursorline = false, true
  vim.wo[w].foldmethod, vim.wo[w].foldenable, vim.wo[w].foldtext = "manual", true, "" -- foldtext "": a closed task shows as its own line
  -- a list, not code: no gutter, no fold dots, no Folded band over closed tasks
  vim.wo[w].number, vim.wo[w].relativenumber, vim.wo[w].signcolumn, vim.wo[w].foldcolumn = false, false, "no", "0"
  vim.wo[w].fillchars, vim.wo[w].winhighlight = "fold: ,eob: ", "Folded:SepalInboxFolded"
  render()
  if vim.api.nvim_buf_line_count(b) >= 3 then vim.api.nvim_win_set_cursor(w, { heads[4] and not heads[3] and 4 or 3, 0 }) end -- the first task, not its group's title
  vim.fn.winrestview({ topline = 1 }) -- keep the key help in view
end

-- reset clears cache in place: sepal.status reads it as M.cache, which a new table leaves stale
M._t = { sha256 = sha256, reset = function()
  for k in pairs(cache) do cache[k] = nil end
  drawn, ids, prev_inbox = nil, {}, nil
  row_ids, heads = {}, {}
  roots_version = roots_version + 1
end }

return M
