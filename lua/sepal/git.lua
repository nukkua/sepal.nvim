-- sepal.git — the git side of a task: its starting point, its worktree, its result, and landing it.
-- A task starts from what you see: your work tree, uncommitted and untracked files included, saved
-- as a commit through a temporary index (yours stays as it is). The agent works in a worktree of
-- that commit; its result is a commit too. Landing applies base -> result to your work tree as
-- unstaged changes, a three-way merge per file (git merge-file), so your edits meanwhile are kept.
-- Commits are kept alive by refs/sepal/<id>/*.

local M = {}

local ENV = { GIT_AUTHOR_NAME = "sepal", GIT_AUTHOR_EMAIL = "sepal@localhost",
  GIT_COMMITTER_NAME = "sepal", GIT_COMMITTER_EMAIL = "sepal@localhost" }

-- run git in dir: { code, stdout, stderr }
function M.run(dir, args, o)
  o = o or {}
  local ok, r = pcall(function()
    return vim.system(vim.list_extend({ "git", "-C", dir }, args), { text = not o.binary, env = o.env, stdin = o.stdin }):wait()
  end)
  return ok and r or { code = -1, stdout = "", stderr = tostring(r) }
end
-- the repo's top directory, as buffer names spell it (git resolves symlinks, a cwd reached
-- through one doesn't), or nil outside a repo
local roots = {} -- cwd -> its root: every :Sepal command asks; only found ones are kept (a `git init` later counts)
local ROOT_ARGS = { "rev-parse", "--show-toplevel" }
local function remember_root(cwd, r)
  local root = r.code == 0 and (r.stdout:gsub("\n$", "")) or nil
  if not root or root == "" then roots[cwd] = nil; return nil end
  local real = vim.uv.fs_realpath(cwd)
  if real and vim.startswith(real, root) and vim.endswith(cwd, real:sub(#root + 1)) then root = cwd:sub(1, #cwd - (#real - #root)) end
  roots[cwd] = root
  return root
end
function M.root(cwd)
  local known = roots[cwd]
  if known and vim.uv.fs_stat(vim.fs.joinpath(known, ".git")) then return known end
  return remember_root(cwd, M.run(cwd, ROOT_ARGS, { binary = true }))
end

-- git in dir off the main loop: on_done(r) runs on it
local function bg(dir, args, o, on_done)
  local ok, err = pcall(vim.system, vim.list_extend({ "git", "-C", dir }, args), { text = not (o and o.binary), env = o and o.env, stdin = o and o.stdin }, vim.schedule_wrap(on_done))
  if not ok then vim.schedule(function() on_done({ code = -1, stdout = "", stderr = tostring(err) }) end) end
end

-- M.root off the main loop, to cb(root or nil) on it
function M.root_bg(cwd, cb)
  local known = roots[cwd]
  if known and vim.uv.fs_stat(vim.fs.joinpath(known, ".git")) then return vim.schedule(function() cb(known) end) end
  bg(cwd, ROOT_ARGS, { binary = true }, function(r)
    cb(remember_root(cwd, r))
  end)
end

-- Only send excerpts from files the snapshot can include, not ignored files or symlink targets.
function M.file_bg(cwd, name, cb)
  M.root_bg(cwd, function(root)
    local path = root and vim.fs.relpath(root, name)
    local st = path and vim.uv.fs_lstat(name)
    if not st or st.type ~= "file" then return cb(nil) end
    bg(root, { "--literal-pathspecs", "ls-files", "-z", "--cached", "--others", "--exclude-standard", "--", path },
      { binary = true }, function(r) cb(r.code == 0 and r.stdout == path .. "\0" and path or nil) end)
  end)
end

-- a script of several git commands in dir, one process off the main loop, to cb(the commit it prints, or nil)
local function script_bg(dir, script, args, cb)
  local function on_done(r) cb(r.code == 0 and vim.trim(r.stdout) or nil) end
  if not pcall(vim.system, vim.list_extend({ "sh", "-c", script, "sh" }, args), { cwd = dir, text = true, env = ENV }, vim.schedule_wrap(on_done)) then
    vim.schedule(function() cb(nil) end)
  end
end

-- branch name at one commit of result's tree with msg, on top of the HEAD base was saved on (its
-- parent), off the main loop, to cb(err or nil)
function M.branch_bg(root, name, base, result, msg, cb)
  bg(root, { "commit-tree", result .. "^{tree}", "-p", base .. "^", "-m", msg }, { env = ENV }, function(r)
    if r.code ~= 0 then return cb(vim.trim(r.stderr)) end
    bg(root, { "branch", name, vim.trim(r.stdout) }, nil, function(b) cb(b.code ~= 0 and vim.trim(b.stderr) or nil) end)
  end)
end

-- $1: the temporary index, the rest: refs. A fresh repo has no index (it starts empty) and no HEAD (no parent)
local SNAPSHOT = [[
idx=$1; shift
trap 'rm -f "$idx"' EXIT
trap 'exit 1' HUP INT TERM
real=$(git rev-parse --git-path index) || exit
head=$(git rev-parse -q --verify HEAD)
cp "$real" "$idx" 2>/dev/null || rm -f "$idx"
export GIT_INDEX_FILE="$idx"
git add -A || exit
tree=$(git write-tree) || exit
commit=$(git commit-tree "$tree" -m sepal ${head:+-p "$head"}) || exit
if [ $# -gt 0 ]; then
  for ref; do printf 'update %s %s\n' "$ref" "$commit"; done | git update-ref --stdin || exit
fi
echo "$commit"]]

-- the work tree (untracked files too, ignored ones not) as a commit on top of HEAD, through a copy of
-- the index, to on_done (nil if git failed); refs: where to keep it. add -A reads the whole work tree,
-- so it runs in the background: sending a task answers at once
function M.snapshot(root, refs, on_done)
  script_bg(root, SNAPSHOT, vim.list_extend({ vim.fn.tempname() }, refs or {}), on_done)
end

-- a worktree of commit at dir, made in the background (checking out a big repo takes a while):
-- on_done(ok, err) runs on the main loop. Returns the git process, to stop it
function M.add_worktree(root, dir, commit, on_done)
  vim.fn.mkdir(vim.fs.dirname(dir), "p")
  return vim.system({ "git", "-C", root, "worktree", "add", "--detach", "-f", dir, commit }, { text = true },
    vim.schedule_wrap(function(r) on_done(r.code == 0, vim.trim(r.stderr or "")) end))
end

-- root's installed deps: ignored, so not in a fresh worktree; linked into dir when prepare isn't set.
-- True if any was
local DEPS = { "node_modules", ".venv", "venv", ".env" }
function M.link_deps(root, dir)
  local linked = false
  for _, d in ipairs(DEPS) do
    local src, dst = vim.fs.joinpath(root, d), vim.fs.joinpath(dir, d)
    if vim.uv.fs_stat(src) and not vim.uv.fs_lstat(dst) then linked = vim.uv.fs_symlink(src, dst) or linked end
  end
  return linked
end

-- the path is free at once (renamed aside: a retry or reply reuses it) and git's record of it goes;
-- deleting the checkout, slow in a big repo, happens in the background. Not `git worktree prune`:
-- it would delete the record of a worktree another `worktree add` is making right then
function M.remove_worktree(root, dir)
  local trash = ("%s.old-%d"):format(dir, vim.uv.hrtime())
  if vim.uv.fs_rename(dir, trash) then
    local f = io.open(trash .. "/.git")
    local admin = f and f:read("*l"):match("^gitdir: (.+)$")
    if f then f:close() end
    if admin then vim.fn.delete(admin, "rf") end
    local ok = pcall(vim.system, { "rm", "-rf", trash })
    if ok then return end
    dir = trash
  end
  if M.run(root, { "worktree", "remove", "--force", dir }).code == 0 then return end
  -- git couldn't (a half-made or already deleted worktree): delete it by hand, then drop git's record of it
  if vim.uv.fs_stat(dir) then vim.fn.delete(dir, "rf") end
  M.run(root, { "worktree", "prune" })
end

-- $1: the parent, $2: the ref, the rest: paths to leave out
local RESULT = [[
base=$1 ref=$2; shift 2
git add -A -- . ':!.sepal' || exit
[ $# -eq 0 ] || git reset -q -- "$@"
tree=$(git write-tree) || exit
commit=$(git commit-tree "$tree" -m sepal ${base:+-p "$base"}) || exit
git update-ref "$ref" "$commit"
echo "$commit"]]

-- what the agent left in its worktree, as a commit on top of base (nil if git failed), to on_done;
-- exclude: paths that aren't its work (what prepare made); .sepal/ (sepal.contract) never is. In the
-- background: add -A and the first write-tree of a big checkout take a while
function M.result(_, wt, base, ref, exclude, on_done)
  script_bg(wt, RESULT, vim.list_extend({ base or "", ref }, exclude or {}), on_done)
end

-- $1: wt (empty: none), $2: base, $3: ref, then (from, to) pairs of tasks' changes to fold onto base
local REBASE_BASE = [[
wt=$1 base=$2 ref=$3; shift 3
parent=$(git rev-parse -q --verify "$base^")
cur=$base
while [ $# -ge 2 ]; do
  from=$1 to=$2; shift 2
  if [ "$cur" = "$from" ]; then
    cur=$to
  else
    tree=$(git merge-tree --write-tree --merge-base="$from" "$cur" "$to") || exit 1
    cur=$(git commit-tree "$tree" -m sepal ${parent:+-p "$parent"}) || exit 1
  fi
done
if [ "$cur" != "$base" ]; then
  cur=$(git commit-tree "$cur^{tree}" -m sepal ${parent:+-p "$parent"}) || exit 1
fi
git update-ref "$ref" "$cur" || exit 1
[ -z "$wt" ] || git -C "$wt" reset -q "$cur" || exit 1
echo "$cur"]]

-- fold landed (from, to) deltas onto base into a commit at ref (keeping base's parent for
-- branch_bg) and move wt's HEAD/index ("": no worktree) to it without touching wt's files; to cb(commit or nil)
function M.rebase_base_bg(root, wt, base, ref, deltas, cb)
  local args = { wt, base, ref }
  for _, d in ipairs(deltas) do
    args[#args + 1] = d.from
    args[#args + 1] = d.to
  end
  script_bg(root, REBASE_BASE, args, cb)
end

-- the numstat of a -> b parsed: { files, add, del, list = { "path +1 −3", ... }, paths = { "path", ... } }
local ESC = { ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t" }
local function esc(c) return ESC[c] or ("\\%03o"):format(c:byte()) end
local function stat_of(s)
  local st = { files = 0, add = 0, del = 0, list = {}, paths = {} }
  for line in s:gmatch("[^%z]+") do
    local add, del, path = line:match("^(%S+)\t(%S+)\t(.*)$")
    local display = path:find("%c") and (path:gsub("%c", esc)) or path
    st.list[#st.list + 1] = display .. (tonumber(add) and (" +%s −%s"):format(add, del) or " binary")
    st.paths[#st.paths + 1] = path
    st.files, st.add, st.del = st.files + 1, st.add + (tonumber(add) or 0), st.del + (tonumber(del) or 0)
  end
  return st
end

local function unquote(path)
  if path:sub(1, 1) ~= '"' then return path end
  local out, i = {}, 2
  local escapes = { a = "\a", b = "\b", f = "\f", n = "\n", r = "\r", t = "\t", v = "\v" }
  while i < #path do
    local c = path:sub(i, i)
    if c == "\\" then
      local oct = path:sub(i + 1):match("^([0-7][0-7][0-7])")
      if oct then c, i = string.char(tonumber(oct, 8)), i + 4
      else c, i = escapes[path:sub(i + 1, i + 1)] or path:sub(i + 1, i + 1), i + 2 end
    else i = i + 1 end
    out[#out + 1] = c
  end
  return table.concat(out)
end

-- the -U0 diff of a -> b parsed: { [path] = line of its first change }
local function firsts_of(s)
  local t, regular = {}, {}
  local sec_start
  if s:sub(1, 11) == "diff --git " then sec_start = 1
  else
    local p = s:find("\ndiff --git ", 1, true)
    sec_start = p and p + 1 or nil
  end
  while sec_start do
    local nxt = s:find("\ndiff --git ", sec_start + 1, true)
    local sec_end = nxt and nxt or #s
    local p = s:find("\n+++ ", sec_start, true)
    if p and p < sec_end then
      local eol = s:find("\n", p + 1, true) or #s + 1
      local header = s:sub(p + 5, eol - 1)
      local path = unquote((header:gsub("\t$", ""))):match("^b/(.*)$")
      if path then
        local h = s:find("\n@@ ", eol, true)
        if h and h < sec_end then
          local heol = s:find("\n", h + 1, true) or #s + 1
          local n = s:sub(h + 1, heol - 1):match("^@@ %-%S+ %+(%d+)")
          if n then
            t[path] = math.max(1, tonumber(n))
            local meta = s:sub(sec_start, p)
            regular[path] = meta:match("\nindex %x+%.%.%x+ 100[67]%d%d\n") ~= nil
              or (meta:match("\nold mode 100[67]%d%d\n") and meta:match("\nnew mode 100[67]%d%d\n")) ~= nil
          end
        end
      end
    end
    sec_start = nxt and nxt + 1 or nil
  end
  return t, regular
end


local NUMSTAT = function(a, b) return { "diff", "--numstat", "-z", "--no-renames", a, b } end
local FIRSTS = function(a, b) return { "diff", "-U0", "--no-renames", "--no-color", "--no-ext-diff", "--src-prefix=a/", "--dst-prefix=b/", a, b } end

-- files and lines changed from a to b, to cb(st): the diff runs off the main loop
function M.stat_bg(root, a, b, cb)
  bg(root, NUMSTAT(a, b), nil, function(r) cb(stat_of(r.code == 0 and r.stdout or "")) end)
end

-- the paths a -> b modified, added and deleted, to cb(modified, added, deleted)
function M.changed_bg(root, a, b, cb)
  bg(root, { "diff", "--name-status", "-z", "--no-renames", a, b }, { binary = true }, function(r)
    local by = { M = {}, A = {}, D = {} }
    for st, p in (r.code == 0 and r.stdout or ""):gmatch("(%u)%z([^%z]+)%z") do
      local bucket = st == "T" and by.M or by[st]
      if bucket then table.insert(bucket, p) end
    end
    cb(by.M, by.A, by.D)
  end)
end

-- paths as they are in commit, written in worktree wt, to cb(ok). Its index stays, unless index: then paths
-- can be ones that commit doesn't have (deleted), and going back finds those the other one doesn't
function M.restore_bg(wt, commit, paths, cb, index)
  bg(wt, { "--literal-pathspecs", "restore", "--source=" .. commit, "--worktree", index and "--staged" or "--no-staged",
    "--pathspec-from-file=-", "--pathspec-file-nul" }, { stdin = table.concat(paths, "\0") }, function(r) cb(r.code == 0) end)
end

-- the tracked paths that differ in worktree wt from commit, to cb({ [path] = true }), nil if git failed
function M.differs_bg(wt, commit, cb)
  bg(wt, { "diff", "--name-only", "-z", "--no-renames", commit }, { binary = true }, function(r)
    if r.code ~= 0 then return cb(nil) end
    local out = {}
    for p in r.stdout:gmatch("[^%z]+") do out[p] = true end
    cb(out)
  end)
end

-- the diffs of changes = { { a, b } } (full hashes, b a commit), one git process off the main loop,
-- to cb({ [b] = diff }): an empty or failed one isn't there
function M.diffs_bg(root, changes, cb)
  local stdin, out, cur = {}, {}, nil
  for i, p in ipairs(changes) do stdin[i] = p[2] .. " " .. p[1] .. "\n"; out[p[2]] = {} end -- "commit parent": printed under commit's hash
  bg(root, { "diff-tree", "--stdin", "-p", "-M", "--no-color", "--no-ext-diff" }, { binary = true, stdin = table.concat(stdin) }, function(r)
    for l in (r.code == 0 and r.stdout or ""):gmatch("[^\n]*\n") do
      local id = l:sub(1, -2)
      if out[id] then cur = id elseif cur then table.insert(out[cur], l) end
    end
    for id, ls in pairs(out) do out[id] = #ls > 0 and table.concat(ls) or nil end
    cb(out)
  end)
end

-- a git process started, not waited: { p } or nil when it couldn't start
local function start(root, args, o)
  local ok, p = pcall(vim.system, vim.list_extend({ "git", "-C", root }, args), o or { text = true })
  return ok and p or nil
end
local function text(p)
  local r = p and p:wait() or { code = -1, stdout = "" }
  return r.code == 0 and r.stdout or ""
end

-- stat and firsts of a -> b at once: the two diffs run concurrently. on_stat(st) runs
-- once the numstat is in, while the -U0 diff may still run — for work that only needs the paths;
-- its return value is this call's third
function M.review(root, a, b, on_stat)
  local num, uni = start(root, NUMSTAT(a, b)), start(root, FIRSTS(a, b))
  local st = stat_of(text(num))
  local extra = on_stat(st)
  local first, regular = firsts_of(text(uni))
  return st, first, extra, regular
end

-- delete every ref under a list of prefixes, then cb() (at once when there is nothing): one
-- for-each-ref + one update-ref, off the main loop
function M.delete_refs_bg(root, prefixes, cb)
  cb = cb or function() end
  bg(root, vim.list_extend({ "for-each-ref", "--format=delete %(refname)" }, prefixes), nil, function(r)
    local refs = vim.trim(r.code == 0 and r.stdout or "")
    if refs == "" then return cb() end
    bg(root, { "update-ref", "--stdin" }, { stdin = refs .. "\n" }, function() cb() end) -- all of them in one go
  end)
end

-- dir's porcelain status ("" on failure) to cb, off the main loop
function M.status_bg(dir, cb)
  bg(dir, { "status", "--porcelain=v1", "-z", "--untracked-files=normal" }, { binary = true }, function(r)
    cb(r.code == 0 and r.stdout or "")
  end)
end

local function readb(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read("a")
  f:close()
  return s
end
local function writeb(path, s)
  local f, err = io.open(path, "wb")
  if not f then return nil, err end
  local ok, why = f:write(s)
  local closed, late = f:close() -- a full disk may only show here
  return ok and closed, why or late
end
-- cat-file --batch -Z's stdout parsed as a list in the specs' order: content, or nil where the
-- record's header was "<name> missing"/"<name> ambiguous" or the object isn't a blob
local function batch_of(s, n)
  local got, pos = {}, 1
  for i = 1, n do
    local eol = s:find("\0", pos, true)
    if not eol then break end
    local kind, size = s:sub(pos, eol - 1):match("^%x+ (%S+) (%d+)$")
    if not kind then pos = eol + 1 -- "<name> missing" / "<name> ambiguous"
    else
      size = tonumber(size)
      if kind == "blob" then got[i] = s:sub(eol + 1, eol + size) end
      pos = eol + size + 2 -- the content, then its NUL
    end
  end
  return got
end

-- cat-file --batch for specs, started not waited; files_wait's handle
function M.files_start(root, specs)
  if #specs == 0 then return nil end
  local p = start(root, { "cat-file", "--batch", "-Z" }, { stdin = table.concat(specs, "\0") .. "\0" })
  return p and { p = p, n = #specs } or nil
end

-- what files_start's process read: the parsed list (see batch_of)
function M.files_wait(h)
  local r = h and h.p:wait() or { code = -1, stdout = "" }
  return batch_of(h and r.code == 0 and r.stdout or "", h and h.n or 0)
end

-- the contents of many objects with one git process off the main loop, in specs' order (specs:
-- oids or names like rev:path), to cb(list) on it; nil where missing or not a blob
function M.files_bg(root, specs, cb)
  bg(root, { "cat-file", "--batch", "-Z" }, { binary = true, stdin = table.concat(specs, "\0") .. "\0" }, function(r)
    cb(batch_of(r.code == 0 and r.stdout or "", #specs))
  end)
end

-- what a file is right now, as plan and its freshness check see it: a git-ish mode
-- ("000000"/"120000"/"100755"/"100644"/"other") and its content (readlink or readb)
local function observe(path)
  local st = vim.uv.fs_lstat(path)
  local mode = not st and "000000" or st.type == "link" and "120000"
    or st.type == "file" and (bit.band(st.mode, 64) ~= 0 and "100755" or "100644") or "other"
  local cur = st and (st.type == "link" and vim.uv.fs_readlink(path) or st.type == "file" and readb(path)) or nil
  if st and cur == nil then mode = "other" end -- it can't be read: left alone, not taken for a deleted one
  return mode, cur
end

-- ":<mode> <mode> <old oid> <new oid> <status>\0<path>\0" per file -> the files, and the oids to read
local function parse_diff(s)
  local files, oids, seen = {}, {}, {}
  local raw = vim.split(s, "\0", { plain = true })
  for i = 1, #raw - 1, 2 do
    local oldmode, newmode, old, new, status = raw[i]:match("^:(%d+) (%d+) (%x+) (%x+) (%a)")
    if old then
      files[#files + 1] = { status = status, rel = raw[i + 1], old = old, new = new, oldmode = oldmode, newmode = newmode }
      -- a submodule's commits aren't in this repo: decide leaves gitlinks alone
      if status ~= "A" and oldmode ~= "160000" and not seen[old] then seen[old] = true; oids[#oids + 1] = old end
      if status ~= "D" and newmode ~= "160000" and not seen[new] then seen[new] = true; oids[#oids + 1] = new end
    end
  end
  return files, oids
end

-- 0.13+ (vim.async): at most one merge per core at a time, so landing many conflicting files doesn't
-- start hundreds of git processes (and their temp files) at once; before, every file's starts at once
local merges = vim.async and vim.async.semaphore(vim.uv.available_parallelism())
local task = vim.async and vim.async.run -- a task, not a blocking run: the baseline test counts .run(

local function merge3(root, c, cur, base, theirs, done)
  local function go(exit)
    local base_ = vim.fn.tempname()
    local t = { base_ .. ".1", base_ .. ".2", base_ .. ".3" }
    local function finish(r)
      for _, p in ipairs(t) do os.remove(p) end
      local merged = r.code >= 0 and r.code < 128 and r.stdout or nil
      c.content, c.conflict = merged or cur, r.code ~= 0 or not merged
      exit()
    end
    for i, s in ipairs({ cur, base, theirs }) do
      local ok, err = writeb(t[i], s)
      if not ok then -- git would merge a cut version
        c.failed = err or "could not write " .. t[i]
        return vim.schedule(function() finish({ code = -1, stdout = "" }) end)
      end
    end
    -- no wait: the merges run side by side (see decide); its temp files go when it exits
    if not pcall(vim.system, vim.list_extend({ "git", "-C", root },
      { "merge-file", "-p", "-L", "yours", "-L", "base", "-L", "sepal", t[1], t[2], t[3] }), { text = false }, vim.schedule_wrap(finish)) then
      vim.schedule(function() finish({ code = -1, stdout = "" }) end)
    end
  end
  if not merges then return go(done) end
  task(function()
    merges:with(function() vim.async.await(1, go) end)
    done()
  end):raise_on_error()
end

-- the change each file of files needs to apply a -> b, against blob (oid -> content); skipped ones
-- are left out, every kept one gets .seen (what it observed, for plan_bg's freshness check and
-- record_bg). changes.mine: a file, skipped ones too, wasn't as in a, so b -> a isn't its undo. The
-- merges run off the main loop: on_done(changes) when the last exits (at once when there are none)
local function decide(root, files, blob, on_done)
  local changes, pending = {}, 0
  local linked = {}
  local function linked_above(path)
    local dir, seen, res = vim.fs.dirname(path), {}, nil
    while dir ~= root and dir ~= vim.fs.dirname(dir) do
      if linked[dir] ~= nil then res = linked[dir]; break end
      seen[#seen + 1] = dir
      local p = vim.uv.fs_lstat(dir)
      if p and p.type == "link" then res = true; break end
      dir = vim.fs.dirname(dir)
    end
    for _, d in ipairs(seen) do linked[d] = res or false end
    return res == true
  end
  for _, f in ipairs(files) do
    local status, rel = f.status, f.rel
    local path = vim.fs.joinpath(root, rel)
    local mode, cur = observe(path)
    local old, new = status ~= "A" and blob[f.old] or nil, status ~= "D" and blob[f.new] or nil
    local c = { rel = rel, path = path, seen = { mode = mode, cur = cur } }
    c.mode = mode == f.oldmode and f.newmode or mode
    if mode ~= f.oldmode or cur ~= old then changes.mine = true end
    if linked_above(path) or mode == "other" or f.oldmode == "160000" or f.newmode == "160000" then
      c.conflict, c.preserve = true, true
    elseif mode == "120000" or f.oldmode == "120000" or f.newmode == "120000" then
      if cur == new and mode == f.newmode then c.skip = true
      elseif cur == old and mode == f.oldmode then c.content, c.mode = new, f.newmode
      else c.conflict, c.preserve = true, true end
    elseif status == "D" and mode ~= "000000" and mode ~= f.oldmode then
      c.conflict, c.preserve = true, true
    elseif cur == new then c.skip, c.content = mode == c.mode, cur -- content already like that; the mode may differ
    elseif cur == old then c.content = new -- you didn't touch it: take theirs (or delete)
    elseif new == nil or cur == nil then c.conflict, c.content = true, cur -- deleted on one side, changed on the other
    elseif (old or ""):find("\0", 1, true) or new:find("\0", 1, true) or cur:find("\0", 1, true) then c.conflict, c.content = true, cur -- binary
    elseif old == new then c.content = cur -- mode-only change: keep your text
    else
      pending = pending + 1
      merge3(root, c, cur, old or "", new, function()
        pending = pending - 1
        if pending == 0 then on_done(changes, true) end
      end)
    end
    if not c.skip then changes[#changes + 1] = c end
  end
  if pending == 0 then on_done(changes, false) end
end

-- what applying a -> b to the work tree would do, to cb({ { rel, path, content (nil: delete),
-- conflict } } — nil when a file kept changing under it after 3 tries, or nil and why when git
-- couldn't read a -> b or a merge couldn't be written: an empty plan would land nothing yet count as landed). The diff, the objects and
-- every merge run off the main loop; before cb each file is observed once more and cb runs in that
-- same tick, so what it checked and what the caller applies can't drift apart
function M.plan_bg(root, a, b, cb, tries)
  tries = tries or 0
  bg(root, { "diff", "--raw", "-z", "--no-renames", "--no-abbrev", a, b }, { binary = true }, function(r)
    if r.code ~= 0 then return cb(nil, vim.trim(r.stderr or ""):match("[^\n]*")) end
    local files, oids = parse_diff(r.stdout)
    local function check(changes, had_async)
      if not had_async then return cb(changes) end
      for _, c in ipairs(changes) do
        if c.failed then return cb(nil, c.failed) end
        local mode, cur = observe(c.path)
        if mode ~= c.seen.mode or cur ~= c.seen.cur then
          if tries >= 2 then return cb(nil) end
          return M.plan_bg(root, a, b, cb, tries + 1)
        end
      end
      cb(changes)
    end
    local function with_blobs(blob) decide(root, files, blob, check) end
    if #oids == 0 then return with_blobs({}) end
    bg(root, { "cat-file", "--batch", "-Z" }, { stdin = table.concat(oids, "\0") .. "\0", binary = true }, function(r)
      local list, blob = batch_of(r.code == 0 and r.stdout or "", #oids), {}
      for i, oid in ipairs(oids) do
        if not list[i] then return cb(nil, "git could not read " .. oid) end
        blob[oid] = list[i]
      end
      with_blobs(blob)
    end)
  end)
end

-- carry out a plan, to true, or nil and why. Every new version is written beside its file before any is
-- renamed over it: a full disk stops it with your files as they were
function M.apply(changes)
  local tmps, made = {}, {}
  local function mkdirp(dir)
    if not made[dir] then made[dir] = true; vim.fn.mkdir(dir, "p") end
  end
  local ok, err = pcall(function()
    local prefix = "/.sepal-" .. vim.uv.hrtime() .. "-"
    for i, c in ipairs(changes) do
      if not c.preserve and c.content ~= nil then
        local dir = vim.fs.dirname(c.path) -- the nearest that exists: a file this plan deletes may be in its way
        while (vim.uv.fs_stat(dir) or {}).type ~= "directory" do dir = vim.fs.dirname(dir) end
        local tmp = dir .. prefix .. i
        tmps[i] = tmp
        if c.mode == "120000" then assert(vim.uv.fs_symlink(c.content, tmp))
        else
          assert(writeb(tmp, c.content))
          local st = vim.uv.fs_lstat(c.path)
          local permissions = st and st.type == "file" and bit.band(st.mode, 511) or 420
          if (bit.band(permissions, 64) ~= 0) ~= (c.mode == "100755") then
            permissions = bit.band(permissions, bit.bnot(73)) + (c.mode == "100755" and 73 or 0)
          end
          if bit.band(assert(vim.uv.fs_lstat(tmp)).mode, 511) ~= permissions then assert(vim.uv.fs_chmod(tmp, permissions)) end
        end
      end
    end
    for i, c in ipairs(changes) do
      if tmps[i] then
        mkdirp(vim.fs.dirname(c.path))
        assert(vim.uv.fs_rename(tmps[i], c.path))
        tmps[i] = nil
      elseif not c.preserve then os.remove(c.path) end
    end
  end)
  for _, p in pairs(tmps) do os.remove(p) end
  if ok then return true end
  return nil, tostring(err)
end

-- the files an applied plan wrote, as they were and as it left them, in commits at refs before and after
-- (only those files are in them): one git process off the main loop, to cb(ok)
function M.record_bg(root, changes, before, after, cb)
  local out = {}
  local function commit(ref, version)
    out[#out + 1] = ("commit %s\ncommitter sepal <sepal@localhost> 0 +0000\ndata 0\ndeleteall\n"):format(ref)
    for _, c in ipairs(changes) do
      local mode, content = version(c)
      if not c.preserve and content ~= nil then
        if mode ~= "120000" and mode ~= "100755" then mode = "100644" end
        local path = c.rel:gsub('[%c"\\]', function(ch) return ("\\%03o"):format(ch:byte()) end)
        vim.list_extend(out, { ('M %s inline "%s"\ndata %d\n'):format(mode, path, #content), content, "\n" })
      end
    end
  end
  commit(before, function(c) return c.seen.mode, c.seen.cur end)
  commit(after, function(c) return c.mode, c.content end)
  bg(root, { "fast-import", "--quiet", "--force" }, { stdin = table.concat(out) }, function(r) cb(r.code == 0) end)
end

return M
