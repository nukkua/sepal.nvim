-- When is it worth splitting a task? SEPAL_SPLIT_REPO=<clone> SEPAL_AGENTS_TASKS=tests/split_tasks.lua
-- nvim -l tests/mcp_agents.lua haiku 1 solo,split  (it spends tokens). In any Go, Python, JavaScript or Lua repo, a guard is
-- broken (and -> or) in one file of each group, for the agent to find by reading and fix: independent parts whose size is known.
-- Tasks: SETS below. Right: the share of the groups fixed with nothing else changed.
local repo = assert(vim.env.SEPAL_SPLIT_REPO, "set SEPAL_SPLIT_REPO")
-- what comes before the and, when the or is plainly wrong: x.y runs when x is nil
local GUARD = { go = { "([%w_.]+) != nil (&&) (.*)", "||" }, js = { "%f[%w]([%w_.]+) (&&) (.*)", "||" },
  py = { "%f[%w]([%w_.]+) (and) (.*)", "or" }, lua = { "%f[%w]([%w_.]+) (and) (.*)", "or" } }
local broken, others = {}, {} -- the files with a guard to break, and those to read beside them
for _, p in ipairs(vim.fn.systemlist({ "git", "-C", repo, "ls-files" })) do
  local g = GUARD[p:match("%.(%w+)$")]
  local size = g and not p:lower():find("test") and not p:find("vendor/") and not p:find("examples?/") and vim.fn.getfsize(repo .. "/" .. p) or 0
  if size > 3000 and size < 30000 then
    local n, hits = 0, {}
    for l in io.lines(repo .. "/" .. p) do
      n = n + 1
      if #l < 200 and (l:match("^%s*}? ?e?l?s?e? ?if ") or l:match("^%s*elif ")) then
        local a, op, b = l:match(g[1])
        if a and b:find("%f[%w_]" .. vim.pesc(a) .. "[%.%[:]") and select(2, l:gsub(vim.pesc(op), "")) == 1 then hits[#hits + 1] = n end
      end
    end
    local f = { path = p, size = size, line = hits[math.ceil(#hits / 2)], from = g[1]:match("%((&&)%)") or "and", to = g[2] }
    table.insert(f.line and broken or others, f)
  end
end
table.sort(broken, function(x, y) return vim.fn.sha256(x.path) < vim.fn.sha256(y.path) end) -- from all over the repo
-- name, bytes a group, groups
local SETS = { { "small", 8000, 4 }, { "medium", 40000, 4 }, { "edge", 70000, 4 }, { "large", 110000, 4 }, { "pair", 110000, 2 }, { "many", 25000, 12 } }
local tasks, all = {}, broken
for _, b in ipairs(SETS) do
  local no, broken = 0, vim.list_slice(all)
  local list, setup, check = {}, {}, { "n=0" }
  for i = 1, b[3] do
    local at = vim.iter(ipairs(broken)):find(function(_, x) return x.size < b[2] * 1.15 end)
    local f = table.remove(broken, assert(at, "too few guards to break in " .. repo))
    local group, size = { f.path }, f.size
    while size < b[2] * 0.85 do
      no = no + 1
      local o = assert(others[no], "too few files in " .. repo)
      if size + o.size < b[2] * 1.15 then group[#group + 1], size = o.path, size + o.size end
    end
    table.sort(group)
    list[i] = ("%d. "):format(i) .. table.concat(group, " ")
    setup[i] = ("sed -i '%ds/%s/%s/' '%s'"):format(f.line, f.from, f.to, f.path)
    local same = vim.tbl_map(function(x) return ("diff -qw '%s' '../base/%s' >/dev/null"):format(x, x) end, group)
    check[#check + 1] = table.concat(same, " && ") .. " && n=$((n+1))"
  end
  -- a history of its own: git diff must not tell
  setup[#setup + 1] = "rm -rf .git && git init -q && git add -A && git -c user.name=x -c user.email=x@x commit -qm base"
  check[#check + 1] = "echo $n/" .. b[3]
  tasks[#tasks + 1] = { name = b[1], setup = table.concat(setup, " && "), check = table.concat(check, "\n"),
    edit = "Goal: each of these " .. b[3] .. " groups of files has exactly one logic bug: a condition somebody broke on one line of one of its files. The groups are"
      .. " unrelated. Find it by reading the code and fix that line only.\nFiles:\n" .. table.concat(list, "\n"),
    split = "Call sepal's delegate once, before you read anything, with " .. (b[3] > 4 and "4 tasks that share the groups out" or "one task per group") .. " (edit: true)." }
end
return { repo = repo, tasks = tasks }
