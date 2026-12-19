-- sepal.transport.mcp — an MCP server (stdio, a JSON object per line) sepal gives every ACP session
-- (session/new's mcpServers): tools whose answers are a fraction of what the agent would read
-- otherwise. outline_file: a file's definitions (treesitter), to read only the part it needs (a short
-- file: all of it). find_symbol:
-- where a name is defined and used, definitions first. get_definition: a name's full source. Run as
-- `nvim --clean -l mcp.lua <cwd>`, its process the agent's: it blocks on purpose. $SEPAL_RTP: your
-- 'runtimepath', for its parsers. $SEPAL_MCP_PROFILE: a file that gets a line per call (its time, its
-- answer's bytes, about 4 a token, and what was asked): what to tune the tools by.

local M = {}
M.MAX = 60 -- lines of an answer: past it, a count of the rest
M.SHORT = 120 -- lines of a file outline answers with its source: about an outline and a read of it, a turn less
M.OUTLINE = 200 -- entries of an outline: past it, the line to continue from
M.SAME = 200 -- bytes of an answer worth a line instead when it's unchanged since its last time

local script = arg and arg[0] and arg[0]:match("mcp%.lua$")
M.cwd = script and arg[1] or vim.uv.cwd()

local function cut(s, n)
  s = vim.trim(s)
  return #s > n and s:sub(1, n - 1) .. "…" or s
end
-- the repo-relative paths this session asked about or was shown: a capped list puts them first
local seen = {}
local function rel(p)
  local pre = M.cwd .. "/"
  return p:sub(1, #pre) == pre and p:sub(#pre + 1) or p
end
local function capped(lines, what)
  if #lines <= M.MAX then return table.concat(lines, "\n") end
  local n = #lines - M.MAX
  return table.concat(vim.list_slice(lines, 1, M.MAX), "\n") .. ("\n… %d more %s"):format(n, what)
end

-- the node types that are definitions in most grammars: function_declaration, method_definition,
-- class_specifier, struct_item, arrow_function…
local KINDS = { ["function"] = true, method = true, class = true, struct = true, interface = true, trait = true,
  impl = true, enum = true, module = true, namespace = true }
local NOT = { call = true, body = true, name = true, identifier = true, parameters = true, expression = true, item_list = true }
local function definition(t)
  local yes = false
  for w in t:gmatch("[^_]+") do -- whole words: table_constructor isn't a struct
    if NOT[w] then return false end
    yes = yes or KINDS[w] or false
  end
  return yes
end

-- a file's lines and (lazily) its tree, kept while its size and mtime hold: an agent asks about the
-- same files again (outline, then definitions in it), and parsing a long one is most of an answer's time
local files = {}
local function load(file)
  local st = vim.uv.fs_stat(file)
  if not st or st.type ~= "file" then return nil end
  local key = ("%d.%d.%d"):format(st.mtime.sec, st.mtime.nsec, st.size)
  if files[file] and files[file].key == key then return files[file] end
  local f = io.open(file)
  if not f then return nil end
  local src = f:read("a") or ""
  f:close()
  local lines = vim.split(src, "\n", { plain = true })
  if lines[#lines] == "" then lines[#lines] = nil end
  files[file] = { key = key, src = src, lines = lines }
  return files[file]
end

-- c's tree's root, or nil without a parser for it
local function root(c, file)
  if c.root == nil then
    local lang = vim.treesitter.language.get_lang(vim.filetype.match({ filename = file, contents = c.lines }) or "")
    local ok, parser = pcall(vim.treesitter.get_string_parser, c.src, lang or "")
    local parsed = lang and ok and parser and select(2, pcall(parser.parse, parser))
    c.parser, c.root = parser, type(parsed) == "table" and parsed[1] and parsed[1]:root() or false
  end
  return c.root or nil
end

-- entries from line `from` on, capped: past M.OUTLINE, the path:line of the next one
local function outline(base, nlines, entries, from)
  local shown = {}
  for _, e in ipairs(entries) do
    local row = tonumber(e:match("^%s*(%d+):"))
    if row and row >= from then shown[#shown + 1] = e end
  end
  local head = ("%s: %d lines"):format(base, nlines)
  if #shown == 0 then return head end
  if #shown <= M.OUTLINE then return head .. "\n" .. table.concat(shown, "\n") end
  local nextrow = shown[M.OUTLINE + 1]:match("^%s*(%d+):")
  return head .. "\n" .. table.concat(vim.list_slice(shown, 1, M.OUTLINE), "\n")
    .. ("\n… %d more definitions: outline_file %s:%s for them"):format(#shown - M.OUTLINE, base, nextrow)
end

function M.outline(path)
  local file = path:sub(1, 1) == "/" and path or vim.fs.joinpath(M.cwd, path)
  local from, base = 1, path
  local c = load(file)
  if not c then -- not a file as given: path:<line> continues an outline
    local p, n = path:match("^(.-):(%d+)$")
    local f = p and (p:sub(1, 1) == "/" and p or vim.fs.joinpath(M.cwd, p))
    c = f and load(f)
    if not c then return nil, "no such file: " .. path end
    file, from, base = f, tonumber(n), p
  end
  seen[rel(base)] = true
  local lines = c.lines
  if #lines <= M.SHORT then -- the outline and the read that follows it in one answer
    local out = {}
    for i, l in ipairs(lines) do out[i] = ("%d: %s"):format(i, l) end
    return ("%s: %d lines, short: all of it\n"):format(base, #lines) .. table.concat(out, "\n")
  end
  local entries = c.outline
  if not entries then
    local doc = file:match("%.md$") or file:match("%.txt$") -- no definitions in their trees: no parse (most of the answer's time)
    local top = not doc and root(c, file)
    if top then
      entries = {}
      local seen = {}
      local function walk(node, depth)
        for i = 0, node:named_child_count() - 1 do -- named: punctuation and keywords are most nodes, none a definition
          local child, d = node:named_child(i), depth
          if definition(child:type()) then
            local row = child:start()
            if not seen[row] then
              seen[row] = true
              entries[#entries + 1] = ("%s%d: %s"):format(("  "):rep(depth), row + 1, cut(lines[row + 1] or "", 120))
            end
            d = depth + 1
          end
          if d < 2 then walk(child, d) end
        end
      end
      walk(top, 0)
      if #entries == 0 then entries = nil end
    end
    if not entries then -- docs: markdown headings outside fences, vimdoc tags at a line's ends
      entries = {}
      local fence = false
      for i, l in ipairs(lines) do
        if l:match("^%s*```") then fence = not fence
        elseif not fence then
          local t = vim.trim(l)
          if l:match("^#+%s") or t:match("^%*[^%s*]+%*") or t:match("%*[^%s*]+%*$") then
            entries[#entries + 1] = ("%d: %s"):format(i, cut(l, 120))
          end
        end
      end
      if #entries == 0 then
        if not top and not doc then return nil, "no treesitter parser for " .. base .. ": read it instead" end
        return ("%s: %d lines, no definitions found: read it"):format(base, #lines)
      end
    end
    c.outline = entries
  end
  return outline(base, #lines, entries, from)
end

-- a line that defines name: a keyword before it, or name = / name: at its start
local DEFINES = { "function", "def", "class", "fn", "func", "struct", "type", "interface", "enum", "trait", "impl",
  "local", "const", "let", "var", "module", "macro" }
local function defines(text, name)
  local e = vim.pesc(name)
  for _, k in ipairs(DEFINES) do
    if text:find(k, 1, true) and text:find("%f[%w_]" .. k .. "%f[^%w_][%w_%s.:*&]-%f[%w_]" .. e .. "%f[^%w_]") then return true end
  end
  return text:find("^%s*[%w_.:]-%f[%w_]" .. e .. "%f[^%w_]%s*[=:]") ~= nil
end

-- git grep -w's lines for words, one process for all of them: words[i] → its lines, or nil and an error
local function git_grep(words)
  local args = { "git", "grep", "-n", "-I", "-w", "--full-name" }
  for _, w in ipairs(words) do vim.list_extend(args, { "-e", w }) end
  local r = vim.system(args, { cwd = M.cwd, text = true }):wait()
  if r.code > 1 then return nil, vim.trim(r.stderr or "git grep failed") end
  local all = vim.split(r.stdout or "", "\n", { trimempty = true })
  if #words == 1 then return { [words[1]] = all } end
  local by = {}
  for _, w in ipairs(words) do
    by[w] = vim.tbl_filter(function(l) -- l has w as a whole word, like -w: no word character around it
      local i = 1
      while true do
        local s, e = l:find(w, i, true)
        if not s then return false end
        if not l:sub(s - 1, s - 1):match("[%w_]") and not l:sub(e + 1, e + 1):match("[%w_]") then return true end
        i = s + 1
      end
    end, all)
  end
  return by
end

-- a call's words grepped ahead, together (M.handle): a git grep per name is most of a several-name call
local ahead

-- a capped list's order: the session's files, a definition's directory, other code, tests, docs (the end
-- of a long answer is what an agent uses least, Liu et al. 2023 "Lost in the Middle")
local function rank(p, dirs)
  if seen[p] then return 0 end
  if p:find("%f[%w]tests?%f[%W]") or p:find("%f[%w]spec%f[%W]") or p:find("_test%.") or p:find("_spec%.") then return 3 end
  if p:match("%.md$") or p:match("%.txt$") or p:find("^docs?/") then return 4 end
  return dirs[vim.fs.dirname(p)] and 1 or 2
end
local function ranked(rows, dirs)
  local key = {}
  for i, x in ipairs(rows) do key[x] = rank(x.path, dirs) * 1e9 + i end -- i: a stable sort, a path's rows together
  table.sort(rows, function(a, b) return key[a] < key[b] end)
end

-- where word is defined and used, as git grep sees it: two lists of path:lnum:text
local function grep(word)
  local by, err = ahead and ahead[word] and ahead or git_grep({ word })
  if not by then return nil, err end
  local defs, uses = {}, {}
  for _, l in ipairs(by[word]) do
    local p, n, text = l:match("^(.-):(%d+):(.*)$")
    if p then
      local row = { path = p, lnum = tonumber(n), text = text }
      table.insert(defines(text, word) and defs or uses, row)
    end
  end
  return defs, uses
end

function M.symbols(name)
  if not name:match("^[%w_.:$-]+$") then return nil, "a name: letters, digits, _ . : $ -" end
  local word = name:match("[%w_$-]+$") -- M.foo: foo
  local defs, uses = grep(word)
  if not defs then return nil, uses end
  if #defs + #uses == 0 then return word .. ": not found in tracked files" end
  if #defs + 2 * #uses + 2 > M.MAX then -- it may be cut (a path line per use at most): the rows most needed first
    local dirs = {}
    for _, d in ipairs(defs) do dirs[vim.fs.dirname(d.path)] = true end
    ranked(defs, dirs)
    ranked(uses, dirs)
  end
  local out = {}
  local function row(x) return ("%s:%d: %s"):format(x.path, x.lnum, cut(x.text, 160)) end
  if #defs > 0 then out[#out + 1] = "defined:"; vim.list_extend(out, vim.tbl_map(row, defs)) end
  if #uses > 0 then
    out[#out + 1] = ("used (%d):"):format(#uses)
    local i = 1
    while i <= #uses do -- a file's uses under its path once: paths are most of a long list's tokens
      local j = i
      while uses[j + 1] and uses[j + 1].path == uses[i].path do j = j + 1 end
      if j == i then out[#out + 1] = row(uses[i])
      else
        out[#out + 1] = uses[i].path .. ":"
        for k = i, j do out[#out + 1] = ("  %d: %s"):format(uses[k].lnum, cut(uses[k].text, 160)) end
      end
      i = j + 1
    end
  end
  return capped(out, "lines (narrow it with your grep)")
end

-- the line range of the smallest definition node covering row (0-based), or nil
local function range(c, file, row)
  local top = root(c, file)
  if not top then return nil end
  local best
  local function walk(node)
    for i = 0, node:named_child_count() - 1 do
      local child = node:named_child(i)
      local sr, sc, er = child:range()
      if sr <= row and row <= er and definition(child:type()) then
        if not best or er - sr < best[2] - best[1] then best = { sr, er, sc, child } end
        walk(child)
        return
      end
      if sr <= row and row <= er then walk(child) end
    end
  end
  walk(top)
  return best
end

-- the definitions word is used in, outside the ones shown: the def/ref graph's next hop (Ouyang et al. 2024,
-- RepoGraph), the agent's next question answered in a line.
M.CALLERS = 8
local function used_in(word, uses, shown, member)
  local names, have, more = {}, {}, false
  local pat = (member and "[.:]" or "%f[%w_$]") .. vim.pesc(word) .. "%f[^%w_$-]" -- M.handle: x.handle, not any handle
  for i, u in ipairs(uses) do
    if i > 20 or #names >= M.CALLERS then more = true; break end
    local skip = not u.text:find(pat)
    for _, s in ipairs(shown) do skip = skip or (s[1] == u.path and s[2] <= u.lnum and u.lnum <= s[3]) end
    local file = vim.fs.joinpath(M.cwd, u.path)
    local c = not skip and load(file)
    -- a parse is most of the cost: none past 100 KB (a 5000-line test file is ~50 ms). Not a count of new
    -- parses: the answer would follow the cache, and an unchanged one would no longer repeat as a line
    if c and #c.src > 100000 then more = true
    elseif c then
      local r = range(c, file, u.lnum - 1)
      local col = u.text:find(pat) - 1 + (member and 1 or 0)
      local at = r and root(c, file):named_descendant_for_range(u.lnum - 1, col, u.lnum - 1, col)
      if at and not at:type():find("string") and not at:type():find("comment") and not have[u.path .. r[1]] then
        have[u.path .. r[1]] = true
        local n = r[4]:field("name")[1] -- an anonymous function: its path:line alone
        local at_line = ("%s:%d"):format(u.path, r[1] + 1)
        names[#names + 1] = n and ("%s (%s)"):format(cut(vim.treesitter.get_node_text(n, c.src):gsub("%s+", " "), 60), at_line) or at_line
      end
    end
  end
  if #names == 0 then return nil end
  return "used in: " .. table.concat(names, ", ") .. (more and " … more: find_symbol " .. word or "")
end

-- the full source of name's definitions: each as path:start-end, then its lines
function M.definition(name, args)
  if not name:match("^[%w_.:$-]+$") then return nil, "a name: letters, digits, _ . : $ -" end
  local word = name:match("[%w_$-]+$")
  local defs, uses = grep(word)
  if not defs then return nil, uses end
  local only = type(args) == "table" and type(args.path) == "string" and args.path or nil
  if word ~= name then -- M.greet: the definitions saying M.greet, if any, not every greet
    local exact = vim.tbl_filter(function(d) return d.text:find("%f[%w_$]" .. vim.pesc(name) .. "%f[^%w_$-]") ~= nil end, defs)
    if #exact > 0 then defs = exact end
  end
  if #defs == 0 then -- a definition defines() missed: a line a definition node starts on
    local found = {}
    for i = 1, math.min(#uses, 40) do
      local u = uses[i]
      local file = vim.fs.joinpath(M.cwd, u.path)
      local c = load(file)
      if c then
        local r = range(c, file, u.lnum - 1)
        local col = u.text:find("%f[%w_$]" .. vim.pesc(word) .. "%f[^%w_$-]")
        if r and r[1] == u.lnum - 1 and col and col <= r[3] + 1 then found[#found + 1] = u end
      end
    end
    defs = found
  end
  local starts, others, seen, looked = {}, {}, {}, 0
  for _, d in ipairs(defs) do
    if looked >= 40 then break end
    if not seen[d.path .. d.lnum] and (not only or d.path == only) then
      seen[d.path .. d.lnum] = true
      looked = looked + 1
      local file = vim.fs.joinpath(M.cwd, d.path)
      local c = load(file)
      if c then
        local row = d.lnum - 1
        local r = range(c, file, row)
        local item = { d = d, lines = c.lines, r = r, row = row }
        if r and r[1] == row then starts[#starts + 1] = item else others[#others + 1] = item end
      end
    end
  end
  vim.list_extend(starts, others)
  local out, shown = {}, {}
  for i = 1, math.min(#starts, 5) do
    local it = starts[i]
    local d, lines, r, row = it.d, it.lines, it.r, it.row
    local first, last, body
    if r and r[1] == row then -- the node starts on the line
      first, last = r[1] + 1, r[2] + 1
      body = vim.list_slice(lines, first, last)
    elseif r then -- the line is only inside one: just that line
      first, last = d.lnum, d.lnum
      body = { lines[d.lnum] or "" }
    else -- no node around it: the line and the 19 after
      first, last = d.lnum, math.min(d.lnum + 19, #lines)
      body = vim.list_slice(lines, first, last)
    end
    if #body > M.MAX then body = vim.list_slice(body, 1, M.MAX); body[#body + 1] = ("… %d more lines, read %s:%d-"):format(last - first - M.MAX + 1, d.path, first + M.MAX) end
    out[#out + 1] = ("%s:%d-%d\n%s"):format(d.path, first, last, table.concat(body, "\n"))
    shown[#shown + 1] = { d.path, first, last }
    seen[d.path] = true
  end
  if #out == 0 then return word .. (only and ": no definition in " .. only or ": not found in tracked files") end
  out[#out + 1] = used_in(word, uses, shown, word ~= name)
  return table.concat(out, "\n")
end

-- every tool reads the repo, nothing else: clients may run them unasked
local READ = { readOnlyHint = true, destructiveHint = false, idempotentHint = true, openWorldHint = false }
local function schema(props, required)
  return { type = "object", properties = props, required = required, additionalProperties = false }
end
local TOOLS = {
  { name = "outline_file", fn = "outline", arg = "path",
    description = "A file's functions, classes and methods with line numbers, no bodies (docs: headings or vimdoc tags)."
      .. " Use before reading a long file; one of " .. M.SHORT .. " lines or fewer comes whole, numbered.",
    inputSchema = schema({ path = { type = "string", description = "paths relative to the repo, space-separated; path:<line> continues a long outline" } }, { "path" }) },
  { name = "find_symbol", fn = "symbols", arg = "name", git = true,
    description = "Where names are defined and used in tracked files, definitions first, as path:line: text."
      .. " Pick it over get_definition to see the callers.",
    inputSchema = schema({ name = { type = "string", description = "names, space-separated" } }, { "name" }) },
  { name = "get_definition", fn = "definition", arg = "name", git = true,
    description = "The full source of names' definitions in tracked files, each as path:start-end then its lines."
      .. " Pick it over find_symbol to read the code; M.name picks M's.",
    inputSchema = schema({ name = { type = "string", description = "names, space-separated" },
      path = { type = "string", description = "only this file's, relative to the repo" } }, { "name" }) },
}

-- the tools this server offers: git's need a repo, $SEPAL_MCP_TOOLS (names, comma-separated) narrows them
local function offered()
  local only = vim.env.SEPAL_MCP_TOOLS and vim.split(vim.env.SEPAL_MCP_TOOLS, "[%s,]+", { trimempty = true })
  local repo = vim.fs.root(M.cwd, ".git") ~= nil
  return vim.tbl_filter(function(t) return (repo or not t.git) and (not only or vim.tbl_contains(only, t.name)) end, TOOLS)
end

-- why args don't fit t's schema, or nil: checked before any work
local function invalid(t, args)
  if args ~= nil and type(args) ~= "table" then return "arguments: an object" end
  local s = t.inputSchema
  for k, v in pairs(args or {}) do
    if not s.properties[k] then return ("unknown argument %s: %s takes %s"):format(k, t.name, table.concat(vim.fn.sort(vim.tbl_keys(s.properties)), ", ")) end
    if type(v) ~= s.properties[k].type then return k .. ": a " .. s.properties[k].type end
  end
  for _, k in ipairs(s.required) do
    if (args or {})[k] == nil then return "missing argument " .. k end
  end
end

M.TOTAL = 300 -- lines of a whole call's answer: past it, the rest of the names or paths are listed
M.BYTES = 24000 -- bytes of a whole call's answer: long lines (minified files) cap it before lines do

-- the server's instructions, naming only the tools it offers
function M.instructions()
  local say = { outline_file = "outline_file maps a long file", find_symbol = "find_symbol finds where a name is defined and used",
    get_definition = "get_definition reads its full source" }
  local parts = vim.tbl_map(function(t) return say[t.name] end, offered())
  if #parts == 0 then return nil end
  return "Cheaper than grep and reading whole files: " .. table.concat(parts, ", ") .. "; then read only the lines you need."
end

-- each tool and item's last answer this session: the same again is a line, not its text (an observation it
-- still has: Lindenbauer et al. 2025, observation masking); asked once more, it lost it (compaction): in full
local sent = {}
local function again(key, text)
  if #text < M.SAME then return text end
  local h = vim.fn.sha256(text)
  if sent[key] and sent[key].hash == h and not sent[key].noted then
    sent[key].noted = true
    return ("%s: unchanged since your last %s of it, the same answer: ask again for it in full"):format(key:match("^%S+ (.*)$"), key:match("^%S+"))
  end
  sent[key] = { hash = h }
  return text
end

-- an answer to msg, or nil for a notification
function M.handle(msg)
  if msg.id == nil then return nil end
  local function ok(result) return { jsonrpc = "2.0", id = msg.id, result = result } end
  local p = type(msg.params) == "table" and msg.params or {}
  if msg.method == "initialize" then
    return ok({ protocolVersion = p.protocolVersion or "2025-06-18", capabilities = { tools = vim.empty_dict() },
      serverInfo = { name = "sepal", version = "1" }, instructions = M.instructions() })
  elseif msg.method == "tools/list" then
    -- alwaysLoad: Claude Code defers MCP tools behind its ToolSearch otherwise, a model turn (~2s) before their first call
    return ok({ tools = vim.tbl_map(function(t)
      return { name = t.name, description = t.description, inputSchema = t.inputSchema, annotations = READ,
        _meta = { ["anthropic/alwaysLoad"] = true } }
    end, offered()) })
  elseif msg.method == "tools/call" then
    for _, t in ipairs(offered()) do
      if t.name == p.name then
        local bad = invalid(t, p.arguments)
        if bad then return ok({ content = { { type = "text", text = bad } }, isError = true }) end
        local a = p.arguments[t.arg]
        -- several at once: a model turn costs more than any answer here
        -- shortcut: a path with spaces splits too, quote-aware splitting if one ever needs outlining
        local all = vim.split(type(a) == "string" and a or "", "[%s,]+", { trimempty = true })
        local each = vim.list_slice(all, 1, 8)
        local texts, failed, used, left = {}, 0, 0, vim.list_slice(all, 9) -- past 8: named, not dropped
        if t.arg == "name" and #each > 1 then
          local words = {}
          for _, x in ipairs(each) do words[#words + 1] = x:match("^[%w_.:$-]+$") and x:match("[%w_$-]+$") or nil end
          ahead = #words > 0 and git_grep(words) or nil
        end
        local list = #each > 0 and each or { "" }
        for i, x in ipairs(list) do
          local done, text, err = pcall(M[t.fn], x, p.arguments)
          if not done then text, err = nil, tostring(text) end
          if text then text = again(("%s %s%s"):format(t.name, x, t.arg ~= "path" and p.arguments.path and " in " .. p.arguments.path or ""), text) end
          local body = text or err or ""
          local n = select(2, body:gsub("\n", "")) + 1
          failed = failed + (text and 0 or 1)
          if i > 1 and used + 1 + n > M.TOTAL then -- the first item always shows
            left = vim.list_extend(vim.list_slice(list, i), left)
            break
          end
          texts[#texts + 1] = body
          used = used + (i > 1 and 1 or 0) + n
        end
        ahead = nil
        if #left > 0 then texts[#texts + 1] = "… the answer is full: ask again for: " .. table.concat(left, " ") end
        local text = table.concat(texts, "\n\n")
        if #text > M.BYTES then
          local n = M.BYTES
          while text:byte(n + 1) and text:byte(n + 1) >= 0x80 and text:byte(n + 1) < 0xC0 do n = n - 1 end -- whole characters
          text = text:sub(1, n) .. ("\n… cut at %d bytes: ask for fewer names or paths, or read the lines"):format(n)
        end
        return ok({ content = { { type = "text", text = text } }, isError = failed == math.max(#each, 1) })
      end
    end
    return { jsonrpc = "2.0", id = msg.id, error = { code = -32602, message = "no such tool: " .. tostring(p.name) } }
  elseif msg.method == "ping" then return ok(vim.empty_dict()) end
  return { jsonrpc = "2.0", id = msg.id, error = { code = -32601, message = "sepal doesn't offer " .. tostring(msg.method) } }
end

if script then -- run as the server, not required
  if vim.env.SEPAL_RTP then vim.o.runtimepath = vim.env.SEPAL_RTP end
  local stdin, stdout = io.stdin, io.stdout
  local prof = vim.env.SEPAL_MCP_PROFILE and io.open(vim.env.SEPAL_MCP_PROFILE, "a")
  for line in stdin:lines() do
    local t = vim.uv.hrtime()
    local ok, msg = pcall(vim.json.decode, line, { luanil = { object = true, array = true } })
    local reply = ok and type(msg) == "table" and M.handle(msg)
    if prof and reply and reply.result and reply.result.content then
      local r = reply.result
      prof:write(("%8.1f ms %6d bytes%s  %s %s\n"):format((vim.uv.hrtime() - t) / 1e6, #r.content[1].text, r.isError and " error" or "",
        msg.params.name, vim.json.encode(msg.params.arguments)))
      prof:flush()
    end
    if reply then
      stdout:write(vim.json.encode(reply), "\n")
      stdout:flush()
    end
  end
end

return M
