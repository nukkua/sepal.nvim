-- nvim -l tests/mcp_bench.lua [repo] [files]  (from the repo root)
-- sepal's MCP tools over a repo's tracked files (yours: its languages and sizes), called as an agent calls them.
-- Prints what breaks (errors, answers over the cap, slow calls, outlined functions get_definition doesn't find)
-- and what an answer costs (bytes, about 4 a token) against the files it stands for. Exits 1 on an error or
-- an answer over the cap: measure with it before and after a change to the tools.
vim.opt.rtp:prepend(vim.fn.getcwd())
local mcp = require("sepal.transport.mcp")
local repo, max = vim.fs.normalize(arg[1] or "."), tonumber(arg[2]) or 150
mcp.cwd = vim.fn.fnamemodify(repo, ":p"):gsub("/$", "")
local n, errors, over, slow, id = 0, {}, {}, {}, 0
local function call(name, args)
  id, n = id + 1, n + 1
  local t = vim.uv.hrtime()
  local ok, r = pcall(mcp.handle, { id = id, method = "tools/call", params = { name = name, arguments = args } })
  local ms, what = (vim.uv.hrtime() - t) / 1e6, name .. " " .. vim.json.encode(args)
  local text = ok and r.result and r.result.content[1].text
  if not text then errors[#errors + 1] = what .. ": " .. (ok and vim.json.encode(r) or tostring(r)); return "" end
  if r.result.isError and text:match("^[^\n]*%.lua:%d+: ") then errors[#errors + 1] = what .. ": " .. text:sub(1, 200) end -- a Lua error, not a miss
  if #text > mcp.BYTES + 100 then over[#over + 1] = ("%d bytes: %s"):format(#text, what) end
  if ms > 150 then slow[#slow + 1] = ("%4.0f ms %s"):format(ms, what:sub(1, 120)) end
  return text
end

local tracked = vim.system({ "git", "ls-files", "-z" }, { cwd = mcp.cwd }):wait()
assert(tracked.code == 0, tracked.stderr)
local files = vim.split(tracked.stdout, "\0", { plain = true, trimempty = true })
assert(#files > 0 and max > 0, "no tracked files to benchmark")
math.randomseed(1) -- the same files every run: a change to the tools is what moves the numbers
while #files > max do table.remove(files, math.random(#files)) end
local outlined, of, names = 0, 0, {}
for _, f in ipairs(files) do
  local st = vim.uv.fs_stat(mcp.cwd .. "/" .. f)
  local text = call("outline_file", { path = f })
  if st and st.type == "file" and text:match("^[^\n]*: %d+ lines\n") then -- an outline, not a short file whole
    outlined, of = outlined + #text, of + st.size
    for row, line in text:gmatch("\n *(%d+)[%d-]*: ([^\n]+)") do
      local name = line:match("^[%a ]-%f[%a]f[unctio]+ ([%a_][%w_.:]*)%s*[(<%[]") -- function, func, fn
        or line:match("^func %b() ([%a_][%w_]*)%(") -- Go method
        or line:match("^[%a ]-%f[%a]def ([%a_][%w_]*)%(")
        or line:match("^([%a_][%w_.]*) = function%(")
      if name then names[#names + 1] = { name, f, row } end
    end
  end
end
local found, asked, bytes, missed, narrowed = 0, 0, 0, {}, 0
for i = 1, #names, math.max(1, math.floor(#names / 400)) do
  local name, f, row = unpack(names[i])
  local text = call("get_definition", { name = name, path = f })
  if not text:find("\n") and text:find("unchanged since your last", 1, true) then text = call("get_definition", { name = name, path = f }) end
  asked, bytes = asked + 1, bytes + #text
  local at = ("%s:%s-"):format(f, row)
  if text:find(at, 1, true) or text:find(("  %s: "):format(row), 1, true) then found = found + 1
  elseif vim.startswith(call("get_definition", { name = name, path = at .. row }), at) then narrowed = narrowed + 1
  else missed[#missed + 1] = ("%s %s:%s"):format(name, f, row) end
  if i % 5 == 0 then call("find_symbol", { name = name }); call("search_code", { pattern = vim.pesc(name) .. "\\(" }) end
end
call("outline_file", { path = "." })
call("review_changes", {})
for _, junk in ipairs({ "", " ", "..", "/etc/passwd", "a b c d e f g h i j", ("x"):rep(5000), "%s%d(", "[", "é", "-e", "-", "M.", "$", ":", files[1] and files[1] .. ":999999" or ":1" }) do
  call("outline_file", { path = junk }); call("find_symbol", { name = junk }); call("get_definition", { name = junk, path = junk })
  call("search_code", { pattern = junk, path = junk }); call("review_changes", { path = junk })
end

print(("%s: %d files, %d calls, %d errors, %d over the cap, %d slower than 150 ms"):format(vim.fs.basename(mcp.cwd), #files, n, #errors, #over, #slow))
print(("outline_file    %.1f%% of its files' bytes (%d of %d)"):format(100 * outlined / math.max(1, of), outlined, of))
print(("get_definition  %d of %d outlined functions found at their line, %d bytes each; %d more by line range"):format(found, asked, bytes / math.max(1, asked), narrowed))
if asked == 0 then print("  no function lookups tested") end
for what, list in pairs({ error = errors, ["over the cap"] = over, slow = slow, ["not found"] = missed }) do
  for i = 1, math.min(#list, 10) do print(("  %s: %s"):format(what, list[i])) end
end
os.exit(#errors + #over == 0 and 0 or 1)
