-- sepal.transport.mcp — an MCP server (stdio, a JSON object per line) sepal gives an ACP session
-- (session/new's mcpServers): tools whose answers are a fraction of what the agent would read
-- otherwise. outline_file: a file's definitions (treesitter), to read only the part it needs (a short
-- file: all of it), and the ranges of lines it then asks for. find_symbol:
-- where a name is defined and used, definitions first. get_definition: a name's full source. search_code: a
-- regex's lines, each with the definition it's in. review_changes: what the uncommitted changes touch, and the
-- uses they may have broken. Run as
-- `nvim --clean -l mcp.lua <cwd>`, its process the agent's: it blocks on purpose. $SEPAL_RTP: your
-- 'runtimepath', for its parsers. $SEPAL_MCP_PROFILE: a file that gets a line per call (its time, its
-- answer's bytes, about 4 a token, and what was asked): what to tune the tools by. A small repo skips the
-- search tools (M.SMALL). $SEPAL_DELEGATE: a writable task's socket for a fresh subagent.

local M = {}
M.MAX = 60 -- lines of an answer: past it, a count of the rest
M.BODY = 150 -- lines of a definition shown in full: a cut one costs the agent another read
M.AROUND = 60 -- lines of matches with context: past it, only the matches (hidden ones, the agent asked again)
M.WHOLE = 4000 -- bytes of a search's long lines shown whole: a cut one costs the agent a read
M.CALLER = 40 -- lines of a caller shown in full: past it, half that around the use
M.SHORT = 120 -- lines of a file outline answers with its source: about an outline and a read of it, a turn less
M.OUTLINE = 200 -- entries of an outline: past it, the line to continue from
M.SMALL = 150000 -- bytes of a repo's text up to which it gets no tools: a grep is as cheap there, their schemas cost every turn
M.FOLD = 12 -- source lines in a row a line stands for when an earlier answer had them
M.SAME = 200 -- bytes of an answer worth a line instead when it's unchanged since its last time

local script = arg and arg[0] and arg[0]:match("mcp%.lua$")
M.cwd = script and arg[1] or vim.uv.cwd()

local function clip(s, n)
  if #s <= n then return s end
  n = n - 1
  while n > 0 and s:byte(n + 1) >= 0x80 and s:byte(n + 1) < 0xC0 do n = n - 1 end -- whole characters
  return s:sub(1, n) .. "…"
end
local function cut(s, n) return clip(vim.trim(s), n) end
-- a line a word was found on, cut around the word: a long line's start may not have it
local function about(s, word)
  s = vim.trim(s)
  local at = #s > 120 and s:find(word, 1, true) or 1
  if at <= 80 then return cut(s, 120) end
  local from = at - 40
  while s:byte(from) >= 0x80 and s:byte(from) < 0xC0 do from = from - 1 end
  return "…" .. cut(s:sub(from), 120)
end
-- s as valid UTF-8: a file in another encoding (read as latin1) mustn't break the answer's JSON
-- (LPeg: every file read and every grep passes here, and Lua patterns took 30 times as long)
local R = vim.lpeg.R
local TAIL = R("\128\191")
local VALID = (R("\0\127") ^ 1 + R("\194\223") * TAIL + R("\224\239") * TAIL * TAIL + R("\240\244") * TAIL * TAIL * TAIL) ^ 0 * -1
local function utf8(s)
  if VALID:match(s) then return s end
  return vim.iconv(s, "latin1", "utf-8") or (s:gsub("[\128-\255]", "?"))
end
-- the repo-relative paths this session asked about or was shown: a capped list puts them first
local seen = {}
local sent = {} -- "tool item" → its last answer (again, below)
local function rel(p)
  local pre = M.cwd .. "/"
  if p:sub(1, #pre) == pre then p = p:sub(#pre + 1) end
  return (p:gsub("^%./", ""))
end
-- A single path copied from an answer can contain the separators, even before :10-20,30.
local function exists(p) return vim.uv.fs_stat(p:sub(1, 1) == "/" and p or vim.fs.joinpath(M.cwd, p)) end
local function pieces(s)
  local sep = "[%s,]+"
  if s:find(sep) then
    if exists(s) then return { s } end
    local file, ranges = s:match("^(.+)(:%d+[%d,%-]*)$")
    if file and exists(file) then
      local parts = vim.split(ranges, ",", { trimempty = true })
      parts[1] = file .. parts[1]
      return parts
    end
  end
  local out, start = {}, 1
  for i, path, range, after in s:gmatch('()"([^"]+)"(:?[%d%-]*)()') do
    vim.list_extend(out, vim.split(s:sub(start, i - 1), sep, { trimempty = true }))
    out[#out + 1], start = path .. range, after
  end
  return vim.list_extend(out, vim.split(s:sub(start), sep, { trimempty = true }))
end
local function split_paths(s)
  local all = pieces(s)
  for i = 2, #all do -- a.lua:1-9,20-30: the second range is a.lua's too
    local file, first, last = all[i - 1]:match("^(.+):%d+%-%d*$"), all[i]:match("^(%d+)%-?(%d*)$")
    if file and first then all[i] = ("%s:%s-%s"):format(file, first, all[i]:find("-", 1, true) and last or first) end
  end
  return all
end
local function capped(lines, what)
  if #lines <= M.MAX then return table.concat(lines, "\n") end
  local n = #lines - M.MAX
  return table.concat(vim.list_slice(lines, 1, M.MAX), "\n") .. ("\n… %d more %s"):format(n, what)
end

-- the node types that are definitions in most grammars: function_declaration, method_definition,
-- class_specifier, struct_item, arrow_function…
local KINDS = { ["function"] = true, method = true, class = true, struct = true, interface = true, trait = true,
  impl = true, enum = true, module = true, mod = true, namespace = true, record = true, protocol = true, alias = true }
local NOT = { call = true, body = true, name = true, identifier = true, parameters = true, expression = true, item_list = true }
-- the types the words get wrong: JS's `x = function () {}`, a constructor (Lua's table_constructor isn't one), C's
-- typedef, Rust's macro_rules!; a call of a generic function and a function's type are uses
local EXACT = { function_expression = true, constructor_declaration = true, type_definition = true, macro_definition = true,
  generic_function = false, function_type = false }
local DEEP = 200 -- nodes down a walk goes: a 30000-term expression nests that deep, a definition never, and Lua's stack ends
local function definition(t)
  local cached = EXACT[t]
  if cached ~= nil then return cached end
  local yes = false
  for w in t:gmatch("[^_]+") do -- whole words: table_constructor isn't a struct
    if NOT[w] then EXACT[t] = false; return false end
    yes = yes or KINDS[w] or false
  end
  EXACT[t] = yes
  return yes
end

-- a file's lines and (lazily) its tree, kept while its size and mtime hold: an agent asks about the
-- same files again (outline, then definitions in it), and parsing a long one is most of an answer's time
local files, call_files = {}, nil
local function content(src)
  src = utf8(src)
  local lines = vim.split(src, "\n", { plain = true })
  if lines[#lines] == "" then lines[#lines] = nil end
  if src:find("\r\n", 1, true) then -- CRLF: a \r a line is two characters of JSON each, and nothing to read
    for i, l in ipairs(lines) do lines[i] = l:gsub("\r$", "") end
  end
  return { src = src, lines = lines }
end
local function load(file, st)
  if call_files and call_files[file] ~= nil then return call_files[file] or nil end
  st = st or vim.uv.fs_stat(file)
  if not st or st.type ~= "file" then
    if call_files then call_files[file] = false end
    return nil
  end
  local c = files[file]
  if c and c.sec == st.mtime.sec and c.nsec == st.mtime.nsec and c.size == st.size then
    if call_files then call_files[file] = c end
    return c
  end
  local f = io.open(file)
  if not f then
    if call_files then call_files[file] = false end
    return nil
  end
  c = content(f:read("a") or "")
  f:close()
  c.sec, c.nsec, c.size, files[file] = st.mtime.sec, st.mtime.nsec, st.size, c
  if call_files then call_files[file] = c end
  return c
end
local function binary(c) return c.src:sub(1, 8000):find("%z") ~= nil end -- as git tells one

-- c's tree's root, or nil without a parser for it
-- the filetypes whose parser has another name: the plugin that registers them isn't loaded here (--clean)
local LANG = { typescriptreact = "tsx", javascriptreact = "javascript", cs = "c_sharp", sh = "bash" }
-- a Vue or Svelte file's scripts alone, the rest blanks: every definition keeps its line and byte. nil without one
local function scripts(src)
  local out, at, lang = {}, 1, "javascript"
  while true do
    local _, open, attrs = src:find("<script([^>]*)>", at)
    local close = open and src:find("</script>", open, true)
    if not close then break end
    if attrs:find("lang=[\"']tsx?[\"']") then lang = attrs:find("tsx") and "tsx" or "typescript" end
    out[#out + 1] = src:sub(at, open):gsub("[^\n]", " ")
    out[#out + 1] = src:sub(open + 1, close - 1)
    at = close
  end
  if at == 1 then return nil end
  out[#out + 1] = src:sub(at):gsub("[^\n]", " ")
  return table.concat(out), lang
end
local function root(c, file)
  if c.root == nil and #c.src > 1000000 then c.root = false end -- generated or minified: seconds of parsing for no outline worth it
  if c.root == nil then
    local ft = vim.filetype.match({ filename = file, contents = c.lines }) or ""
    local lang = LANG[ft] or vim.treesitter.language.get_lang(ft)
    local src = c.src
    if ft == "vue" or ft == "svelte" then
      local only, of = scripts(src)
      if only then src, lang, c.script = only, of, vim.split(only, "\n", { plain = true }) end
    end
    -- no injections: only the file's own tree is read, and a broken injections query of yours fails the parser
    local ok, parser = pcall(vim.treesitter.get_string_parser, src, lang or "", { injections = { [lang or ""] = "" } })
    local parsed = lang and ok and parser and select(2, pcall(parser.parse, parser))
    c.parser, c.root = parser, type(parsed) == "table" and parsed[1] and parsed[1]:root() or false
  end
  return c.root or nil
end

-- the tracked files named like a path that isn't one: a wrong directory costs a line, not a search
local function elsewhere(path)
  local name = vim.fs.basename((path:gsub(":%d+%-?%d*$", "")))
  if not name:find("%w") or name:find("[*?%[]") then return "" end
  local r = vim.system({ "git", "-c", "core.quotePath=false", "ls-files", "-co", "--exclude-standard", "--", "*/" .. name, name }, { cwd = M.cwd, text = true }):wait()
  local found = r.code == 0 and vim.split(r.stdout or "", "\n", { trimempty = true }) or {}
  if #found == 0 then return "" end
  return "; there is: " .. table.concat(vim.list_slice(found, 1, 5), ", ") .. (#found > 5 and " …" or "")
end

-- Stop at a whole entry, leaving room for the next one's path:line.
local function outline(base, nlines, entries, from)
  local out = { ("%s: %d lines"):format(base, nlines) }
  local bytes, last = #out[1], from - 1
  for i, e in ipairs(entries) do
    local row, finish = e:match("^%s*(%d+)%-?(%d*)")
    if tonumber(row) >= from then
      bytes = bytes + #e + 1
      if #out > M.OUTLINE or (#out > 1 and bytes + #base + 60 > M.BYTES) then
        out[#out + 1] = ("… %d more definitions: outline_file %s:%s for them"):format(#entries - i + 1, base, row)
        return table.concat(out, "\n")
      end
      out[#out + 1], last = e, math.max(last, tonumber(finish) or tonumber(row)) -- one inside another ends before it
    end
  end
  if nlines - last > 40 then
    out[#out + 1] = ("no definition starts in the last %d lines, to read them: outline_file %s:%d-"):format(nlines - last, base, last + 1)
  end
  return table.concat(out, "\n")
end

-- the line a definition starts on, with the lines its parameters go on over: its signature without a read
local function signature(lines, row, most) -- most: lines it can go on over
  local s, n = vim.trim(lines[row] or ""), row
  while s:match("[(,]$") and select(2, s:gsub("%(", "")) > select(2, s:gsub("%)", "")) and n - row < (most or 6) and lines[n + 1] do
    n = n + 1
    s = s .. (s:match("%($") and "" or " ") .. vim.trim(lines[n])
  end
  return (s:gsub(",%s*%)", ")"))
end

-- a definition node's name node: its name field, or the identifier its declarators end in (C's `int *f(void)`)
local function name_of(node)
  local n = node:field("name")[1]
  while not n do
    node = node:field("declarator")[1]
    if not node then return nil end
    n = node:field("name")[1] or (node:type():find("identifier") and node)
  end
  return n
end

-- without a tree (no parser for it, a Vue or Svelte file's script): a definition is a line a keyword starts
-- after its modifiers, its block what's indented under it
local WORDS = { def = true, class = true, ["function"] = true, func = true, fn = true, fun = true, struct = true, enum = true,
  trait = true, interface = true, impl = true, module = true, sub = true, proc = true, object = true, defmodule = true,
  defp = true, type = true, macro = true, protocol = true, extension = true, namespace = true, record = true, mod = true }
local MODS = { pub = true, export = true, default = true, async = true, static = true, public = true, private = true,
  protected = true, internal = true, abstract = true, final = true, open = true, override = true, unsafe = true,
  extern = true, ["local"] = true, inline = true, sealed = true, partial = true, data = true, suspend = true, virtual = true }
local function keyword(line)
  local it = line:gmatch("%S+")
  for tok in it do
    local w = tok:match("^[%a_]+")
    if WORDS[w] then return tok == w and (it() or ""):match("^[%a_(*]") and w or nil end
    if not MODS[w] then return nil end
  end
end
local function block(lines, row)
  local ind, last = #lines[row]:match("^%s*"), row
  for i = row + 1, #lines do
    local l = lines[i]
    if l:find("%S") then
      local cur = #l:match("^%s*")
      if cur <= ind then
        -- a line at the same indent that closes it is its last, unless it opens again: `) -> int:`, `} else {`, a `{` of its own
        if cur < ind or not (l:match("^%s*[%]}){]") or l:match("^%s*end%f[%W]")) then break end
        last = i
        if not l:match("[:{(,]%s*$") then break end
      else last = i end
    end
  end
  return last
end

-- formats whose treesitter grammars have no definitions: skip parsing them
local NO_DEFS = { md = true, txt = true, json = true, jsonc = true, yaml = true, yml = true, toml = true,
  xml = true, svg = true, html = true, css = true, ini = true, cfg = true, conf = true, csv = true,
  lock = true, po = true, pot = true, map = true, snap = true }
local function ext_of(p)
  local e = p:match("%.([^./]+)$")
  return e and e:lower() or nil
end

-- c's outline entries ("12-40: its line", a definition inside one indented), nil without any, c.names: its
-- top-level definitions' names, and c.places: each entry's { first, last, text, name }, a doc's section without
-- a last or a name. Kept with c
local function entries_of(c, file)
  if c.outline ~= nil then return c.outline or nil end
  local lines, entries, names, named, helpers, places = c.lines, {}, {}, {}, {}, {}
  local function add(depth, first, last, name, node)
    local text = cut(signature(lines, first), 120)
    entries[#entries + 1] = ("%s%d%s: %s"):format(("  "):rep(depth), first, last > first and "-" .. last or "", text)
    places[#places + 1] = { first = first, last = last, text = text, name = name, node = node }
  end
  local ext = ext_of(file)
  local doc = ext == "md" or ext == "txt" -- no definitions in their trees: no parse (most of the answer's time)
  local top = not doc and not NO_DEFS[ext] and root(c, file)
  if top then
    local rows = {}
    local function walk(node, depth, room, level) -- room: the levels left to list
      if level > DEEP then return end
      for i = 0, node:named_child_count() - 1 do -- named: punctuation and keywords are most nodes, none a definition
        local child, d, left = node:named_child(i), depth, room
        local t = child:type()
        if definition(t) then
          local row, col, last, lastcol = child:range()
          if lastcol == 0 and last > row then last = last - 1 end
          local line = lines[row + 1] or ""
          local name = name_of(child) or t:find("impl") and child:field("type")[1] -- a Rust impl: its type
          -- Keep a callback labelled by a string argument (a test, a keymap), not a string in an unrelated expression.
          local before = line:sub(1, col)
          local callback = not name and (depth > 0 or node:type():find("argument")) and not before:find("[=:]%s*$")
            and not before:find("[\"'`]%s*,%s*$") and (row == last or vim.trim(before) ~= "")
          -- a field's type inside one (C's `struct item *next;`): a use, not a definition
          local use = depth > 0 and not child:field("body")[1] and not t:find("function") and not t:find("method")
          if not rows[row] and not callback and not use then
            rows[row] = true
            local n = name and vim.treesitter.get_node_text(name, c.src)
              or before:match("([%a_][%w_.]*)%s*[:=]%s*$")
              or line:match("^[%a%s]-([%a_][%w_.]*)%s*=[^=]")
            if n and n:find("%s") then n = nil end
            add(depth, row + 1, last + 1, n, child)
            if n and depth == 0 and not named[n] then
              named[n] = true
              -- what the file offers first (M.run, pub fn, export, a Type), its helpers after: a map is cut
              local api = n:find("[.:]") or n:find("^%u") or line:find("^%s*pub") or line:find("^%s*export") or line:find("^%s*public")
              table.insert(api and names or helpers, n)
            end
          end
          d = depth + 1
          -- a namespace or module holds the file: the classes in it still list their methods
          if not (t:find("namespace") or t:find("mod")) then left = room - 1 end
        end
        if left > 0 and t ~= "comment" and child:named_child_count() > 0 then walk(child, d, left, level + 1) end
      end
    end
    walk(top, 0, 2, 0)
  end
  if #entries == 0 and not doc then
    local inside = {} -- the indents of the definitions a line is in
    for i, l in ipairs(lines) do
      local w = keyword(l)
      if w then
        local ind = #l:match("^%s*")
        while inside[1] and inside[#inside] >= ind do inside[#inside] = nil end
        if #inside < 2 then
          local last = block(lines, i)
          local n = l:match("%f[%a_]" .. w .. "%s+([%a_][%w_.]*[?!]?)")
          add(#inside, i, last, n)
          if n and #inside == 0 and not named[n] then named[n] = true; names[#names + 1] = n end
        end
        inside[#inside + 1] = ind
      end
    end
  end
  if #entries == 0 then -- docs: markdown headings outside fences, vimdoc tags at a line's ends
    local fence = false
    for i, l in ipairs(lines) do
      if l:match("^%s*```") then fence = not fence
      elseif not fence then
        local t = vim.trim(l)
        if l:match("^#+%s") or t:match("^%*[^%s*]+%*") or t:match("%*[^%s*]+%*$") then
          entries[#entries + 1] = ("%d: %s"):format(i, cut(l, 120))
          if doc then places[#places + 1] = { first = i, text = cut(l, 120) } end -- elsewhere a # is a comment
        end
      end
    end
  end
  c.outline, c.names, c.places = #entries > 0 and entries or false, vim.list_extend(names, helpers), places
  return c.outline or nil
end

-- the innermost of c's places that holds the lines first to last, or nil: a named one, if any (a callback's
-- first line says little)
local function place_at(c, file, first, last)
  entries_of(c, file)
  local at, outer
  for _, p in ipairs(c.places) do
    if p.first > first then break end
    if last <= (p.last or math.huge) and (p.name or not (at and at.name)) then
      outer = p.name and at and at.name and (outer and outer .. " > " or "") .. at.name or nil
      at = p
    end
  end
  return at, outer -- the names it's inside of, if any: "M.acquire" of its local done
end

-- lines first to last of c, as get_definition gives them; past an answer's lines or bytes, where to go on from
local function read(base, c, first, last)
  if last < first then return nil, ("%s:%d-%d: a range goes from its first line to its last"):format(base, first, last) end
  first, last = math.max(first, 1), math.min(last, #c.lines)
  if first > last then return nil, ("%s: no such lines, it has %d"):format(base, #c.lines) end
  local out, bytes, stop = {}, 0, last
  for i = first, last do
    local l = clip(c.lines[i], 400) -- a minified line
    bytes = bytes + #l + 1
    if #out > 0 and (#out >= M.TOTAL - 2 or bytes > M.BYTES - 500) then stop = i - 1; break end
    out[#out + 1] = l
  end
  return ("%s:%d-%d\n%s"):format(base, first, stop, table.concat(out, "\n"))
    .. (stop < last and ("\n… %d more lines: outline_file %s:%d-%d"):format(last - stop, base, stop + 1, last) or "")
end

-- a directory: its directories with their files' count (and names, when they fit a line), its files with their lines' count and top-level
-- names (a repo map: Gauthier 2023, aider), without the ignored ones in a repo. One answer instead of an ls and an outline per file
M.NAMES = 400000 -- bytes of a directory's files parsed for their names: past it, their lines only
local function map(base, dir, glob) -- glob: the files it matches instead, by their paths
  local r = vim.system({ "git", "ls-files", "-zco", "--exclude-standard", "--", glob or "." }, { cwd = dir, text = true }):wait()
  local dirs, order, here = {}, {}, {}
  if r.code == 0 then
    for p in (r.stdout or ""):gmatch("[^%z]+") do
      local d = not glob and p:match("^([^/]+)/")
      if not d then here[#here + 1] = p
      else
        if not dirs[d] then dirs[d] = {}; order[#order + 1] = d end
        table.insert(dirs[d], p:sub(#d + 2))
      end
    end
  elseif not glob then -- no repo: what's there, hidden ones out
    for n, t in vim.fs.dir(dir) do
      if n:sub(1, 1) ~= "." then
        if t == "directory" then order[#order + 1] = n else here[#here + 1] = n end
      end
    end
    table.sort(order); table.sort(here)
  end
  if #order + #here == 0 then
    if glob then return nil, "no such file: " .. glob end
    return ("%s/: no files"):format(base)
  end
  local out, parsed = {}, 0
  for _, d in ipairs(order) do
    local names = dirs[d] and table.concat(dirs[d], " ")
    out[#out + 1] = names and ("%s/ %d file%s%s"):format(d, #dirs[d], #dirs[d] == 1 and "" or "s", #names <= 100 and ": " .. names or "") or d .. "/"
  end
  for _, n in ipairs(here) do
    local file = vim.fs.joinpath(dir, n)
    local st = vim.uv.fs_stat(file)
    local c = st and st.size <= 1000000 and load(file, st)
    if not c or binary(c) then out[#out + 1] = ("%s (%s)"):format(n, st and ("%d KB"):format(math.ceil(st.size / 1000)) or "gone")
    else
      if c.outline == nil and #c.src <= 100000 and parsed + #c.src <= M.NAMES then
        parsed = parsed + #c.src
        entries_of(c, file)
      end
      local names = ""
      for i, name in ipairs(c.names or {}) do
        if #names + #name > 100 then names = names .. (i == 1 and ": …" or " …"); break end
        names = names .. (i == 1 and ": " or " ") .. name
      end
      out[#out + 1] = ("%s %d%s"):format(n, #c.lines, names)
    end
  end
  return base .. (glob and "" or "/") .. " (file lines: top-level names)\n" .. capped(out, "(outline_file one of its directories)")
end

-- who uses the few definitions a range of lines holds whole: after reading one, the agent searched for its callers, a turn
local function callers_of(base, c, file, first, last)
  entries_of(c, file)
  local names, out = {}, {}
  for _, p in ipairs(c.places or {}) do
    if p.name and p.last and p.last > p.first and first <= p.first and p.last <= last then names[#names + 1] = p end
  end
  if #names > 2 then return "" end
  for _, p in ipairs(names) do
    local def = M.definition(p.name, { path = ("%s:%d-%d"):format(base, p.first, p.first) })
    local used = def and def:match("\n(used in: [^\n]*)$")
    if used then out[#out + 1] = ("\n%s %s"):format(p.name, used) end
  end
  return table.concat(out)
end

function M.outline(path)
  if path == "" then return nil, "a path: a file, a directory, path:<first>-<last> for its lines, or path:<line> to continue an outline" end
  local file = path:sub(1, 1) == "/" and path or vim.fs.joinpath(M.cwd, path)
  local from, base, to = 1, path, nil
  local c = load(file)
  if not c then -- not a file as given: a directory, a range of lines, or path:<line> continues an outline
    local st = vim.uv.fs_stat(file)
    if st and st.type == "directory" then return map((path:gsub("/+$", "")), file) end
    local p, n, dash, e = path:match("^(.-):(%d+)(%-?)(%d*)$")
    local f = p and (p:sub(1, 1) == "/" and p or vim.fs.joinpath(M.cwd, p))
    c = f and load(f)
    if not c and path:find("[*?%[]") then return map(path, M.cwd, rel(path)) end
    if not c then return nil, "no such file: " .. path .. elsewhere(path) end
    file, from, base, to = f, tonumber(n), p, dash == "-" and (tonumber(e) or math.huge) or nil
  end
  base = rel(base) -- an absolute path costs its length in every header
  if binary(c) then return ("%s: binary, %d KB"):format(base, math.ceil(#c.src / 1000)) end
  seen[base] = true
  if to then
    local text, err = read(base, c, from, to)
    return text and text .. callers_of(base, c, file, from, to), err
  end
  if from > math.max(#c.lines, 1) then return nil, ("%s: no such lines, it has %d"):format(base, #c.lines) end
  local lines = c.lines
  if #lines <= M.SHORT and #c.src <= 100 * M.SHORT then -- the outline and the read that follows it in one answer; a minified line isn't short
    local out = {}
    for i, l in ipairs(lines) do out[i] = ("%d: %s"):format(i, l) end
    return ("%s: %d lines, short: all of it\n"):format(base, #lines) .. table.concat(out, "\n")
  end
  local entries = entries_of(c, file)
  if not entries then
    if #c.src > 100 * M.SHORT and #c.src / #lines > 400 then return ("%s: %d lines, %d KB, generated or minified: search it, don't read it"):format(base, #lines, #c.src / 1000) end
    if c.root == false then return nil, "no treesitter parser for " .. base .. ": read it instead" end
    return ("%s: %d lines, no definitions found: read it"):format(base, #lines)
  end
  return outline(base, #lines, entries, from)
end

-- the word a name ends in, a Ruby method's ? or ! too, and a pattern for it that ends where it does
local function last_word(name) return name:match("[%w_$-]+[?!]?$") end
local function whole(word, chars) return vim.pesc(word) .. (word:find("[?!]$") and "" or "%f[^" .. (chars or "%w_$-") .. "]") end

-- byte lookup tables for hot grep/defines loops (avoids per-line pattern/substring allocations)
local WORD_CHAR, DEF_SPAN = {}, {}
for i = 0, 255 do
  local ch = string.char(i)
  if ch:find("^[%w_]$") then WORD_CHAR[i] = true end
  if ch:find("^[%w_%s.:*&]$") then DEF_SPAN[i] = true end
end
-- a line that defines name: a keyword before it, or name = / name: at its start
local DEFINES = { ["function"] = true, def = true, class = true, fn = true, func = true, struct = true, type = true,
  interface = true, enum = true, trait = true, impl = true, ["local"] = true, const = true, let = true, var = true,
  module = true, macro = true }
local function make_defines(name)
  local e = whole(name, "%w_")
  local go_pat = "^%s*func%s*%b()%s*" .. e .. "%s*%("
  local assign_eq = "^%s*[%w_.:]-%f[%w_]" .. e .. "%s*=%f[^=>]"
  local assign_col = "^%s*[%w_.:]-%f[%w_]" .. e .. "%s*:%f[^:]"
  local method_call = "^%s*[%w_.:]-%f[%w_]" .. e .. ":[%w_]+%s*[({\"']"
  local starts_word = WORD_CHAR[name:byte(1)] ~= nil
  local check_end = not name:find("[?!]$")
  return function(text)
    if text:find("func", 1, true) and text:find(go_pat) then return true end -- Go receiver before the name
    if starts_word then
      local i = 1
      while true do
        local s, fin = text:find(name, i, true)
        if not s then break end
        if not WORD_CHAR[text:byte(s - 1)] and (not check_end or not WORD_CHAR[text:byte(fin + 1)]) then
          local j = s - 1
          while j >= 1 and DEF_SPAN[text:byte(j)] do j = j - 1 end
          if j < s - 1 then
            for w in text:sub(j + 1, s - 1):gmatch("[%w_]+") do
              if DEFINES[w] then return true end
            end
          end
        end
        i = s + 1
      end
    end
    return (text:find("=", 1, true) and text:find(assign_eq) ~= nil)
      or (text:find(":", 1, true) and text:find(assign_col) ~= nil and not text:find(method_call))
      or false
  end
end

local function is_doc(p) return p:match("%.md$") or p:match("%.txt$") or p:find("^docs?/") end
-- a call's path: { paths: git's pathspecs, ranged: whether one has lines, has(p, n): whether p's line n is asked
-- for, missing: what isn't there, none: nothing is }, or nil and why not. One filter, before any cap
local function search_paths(path)
  local want, specs, gone = { paths = split_paths(path or "") }, {}, {}
  for i, p in ipairs(want.paths) do
    local file, first, dash, last = p:match("^(.-):(%d+)(%-?)(%d*)$")
    if file and not exists(p) then
      first, last = tonumber(first), dash == "-" and tonumber(last) or math.huge
      if last < first then return nil, p .. ": a range goes from its first line to its last" end
      want.paths[i], want.ranged = file, true
    else file, first, last = p, 0, math.huge end
    local there = exists(file)
    if not there and not file:find("[*?%[]") and file:sub(1, 1) ~= ":" then gone[#gone + 1] = file end
    local pat = vim.fs.normalize(file, { expand_env = false })
    pat = pat == M.cwd and "%." or vim.pesc(rel(pat))
    if not there then pat = pat:gsub("%%([*?])", { ["*"] = ".*", ["?"] = "." }):gsub("%%%[(.-)%%%]", "[%1]") end -- git's globs: * takes a / too
    specs[i] = { pat == "%." and "" or "^" .. pat .. "%f[/%z]", first, last }
  end
  -- docs asked for by path: code doesn't leave them out, a miss there costs a turn
  want.docs = #want.paths > 0 and vim.iter(want.paths):all(function(p) return is_doc(rel(p) .. "/") or is_doc(rel(p)) end)
  want.none = #gone > 0 and #gone == #want.paths
  want.missing = #gone > 0 and "no such file: " .. table.concat(gone, ", ") .. (#gone == 1 and elsewhere(gone[1]) or "") or nil
  function want.has(p, n)
    for _, x in ipairs(specs) do
      if n >= x[2] and n <= x[3] and p:find(x[1]) then return true end
    end
    return #specs == 0
  end
  return want
end

-- git grep -w's lines for words, one process for all of them: words[i] → its lines, or nil and an error
local function git_grep(words, path)
  -- one pattern: several -e are a regexec each a line (a minute on 600000 lines, measured); a name's $ is no anchor
  -- --untracked: the files the agent just made too, ignored ones out
  local args = { "git", "-c", "core.quotePath=false", "grep", "--no-color", "--no-column", "--untracked", "-n", "-I", "-w", "--full-name", #words == 1 and "-F" or "-E", "-e",
    #words == 1 and words[1] or (table.concat(words, "|"):gsub("[$?]", "\\%0")), "--" }
  local want, bad = search_paths(path)
  if not want then return nil, bad end
  local r = vim.system(vim.list_extend(args, want.paths), { cwd = M.cwd, text = true }):wait()
  if r.code > 1 then return nil, vim.trim(r.stderr or "git grep failed") end
  local all = vim.split(r.stdout or "", "\n", { trimempty = true })
  if utf8(r.stdout or "") ~= r.stdout then all = vim.tbl_map(utf8, all) end -- a line at a time: the others keep their characters
  if want.ranged then
    all = vim.tbl_filter(function(l)
      local p, n = l:match("^(.-):(%d+):")
      return p and want.has(p, tonumber(n))
    end, all)
  end
  if #words == 1 then return { [words[1]] = all } end
  if #all > 20000 then return nil end -- a word on every line among them: sorting them out costs more than a grep each
  local by, starts = {}, {}
  for idx, l in ipairs(all) do starts[idx] = l:match("^.-:%d+:()") end -- only the text, not a match in the path or line number
  for _, w in ipairs(words) do
    local list = {}
    for idx, l in ipairs(all) do
      local i = starts[idx]
      while i do
        local s, e = l:find(w, i, true)
        if not s then break end
        if not WORD_CHAR[l:byte(s - 1)] and not WORD_CHAR[l:byte(e + 1)] then list[#list + 1] = l; break end
        i = s + 1
      end
    end
    by[w] = list
  end
  return by
end

-- a call's words grepped ahead, together (M.handle): a git grep per name is most of a several-name call
local ahead

-- a capped list's order: the session's files, a definition's directory, other code, tests, docs (the end
-- of a long answer is what an agent uses least, Liu et al. 2023 "Lost in the Middle")
local DATA = { po = true, pot = true, lock = true, map = true, cache = true, snap = true, svg = true, csv = true } -- made, not written
local function is_test(p) return p:find("%f[%w]tests?%f[%W]") or p:find("%f[%w]spec%f[%W]") or p:find("_test%.") or p:find("_spec%.") end
local function rank(p, dirs)
  if seen[p] then return 0 end
  if is_test(p) then return 3 end
  if is_doc(p) then return 4 end
  if DATA[p:match("%.(%w+)$")] or p:find("%.min%.") or p:find("%-lock%.") then return 5 end
  return dirs[vim.fs.dirname(p)] and 1 or 2
end
local function ranked(rows, dirs)
  local key = {}
  for i, x in ipairs(rows) do key[x] = rank(x.path, dirs) * 1e9 + i end -- i: a stable sort, a path's rows together
  table.sort(rows, function(a, b) return key[a] < key[b] end)
end

-- rows' order when they're too many, and how many to show: of the data files' (translations, locks) a few, the
-- rest is counted by file
local function fit(rows, dirs, max)
  local n = 0
  for _, x in ipairs(rows) do if rank(x.path, dirs) == 5 then n = n + 1 end end
  if #rows > max or n > 5 then ranked(rows, dirs) end
  return math.min(max, #rows - math.max(0, n - 5))
end

-- rows so that their first max have some of every file's (the data files' stay last), not all of the first ones'
local function spread(rows, max)
  local n, take, order, total = {}, {}, {}, 0
  for _, x in ipairs(rows) do
    local p = x.path
    if n[p] or rank(p, {}) ~= 5 then
      if not n[p] then n[p], take[p] = 0, 0; order[#order + 1] = p end
      n[p], total = n[p] + 1, total + 1
    end
  end
  if total <= max then return rows end
  while max > 0 do -- a line each a round
    for _, p in ipairs(order) do
      if max > 0 and take[p] < n[p] then take[p], max = take[p] + 1, max - 1 end
    end
  end
  local first, rest = {}, {}
  for _, x in ipairs(rows) do
    local left = take[x.path] or 0
    table.insert(left > 0 and first or rest, x)
    take[x.path] = left - 1
  end
  return vim.list_extend(first, rest)
end

-- where word is defined and used, as git grep sees it: two lists of path:lnum:text
M.ROWS = 5000 -- lines with a word looked at: an answer shows 60, and a `return` has a line in every function
local function grep(word, only, path)
  local by, err = ahead
  if not by or not by[word] then by, err = git_grep({ word }, path) end
  if not by then return nil, err end
  local defs, uses = {}, {}
  local lines = by[word]
  if #lines > M.ROWS then uses.more = #lines - M.ROWS end
  if only and uses.more then -- a frequent name: don't lose the requested files to the cap
    local first, rest = {}, {}
    for _, l in ipairs(lines) do
      local p, n = l:match("^(.-):(%d+):")
      local part = p and only.has(p, tonumber(n)) and first or rest
      if #part < M.ROWS then part[#part + 1] = l end
    end
    lines = vim.list_extend(first, rest)
  end
  local defines = make_defines(word)
  for i, l in ipairs(lines) do
    if i > M.ROWS then break end
    local p, n, text = l:match("^(.-):(%d+):(.*)$")
    if p then
      local row = { path = p, lnum = tonumber(n), text = text }
      local at = #text > 400 and text:find(word, 1, true) -- a minified line: what's around the word, not a megabyte of patterns
      table.insert(defines(at and text:sub(math.max(1, at - 200), at + 200) or text) and defs or uses, row)
    end
  end
  return defs, uses
end

local function unexamined(uses)
  return ("%d matches not examined; narrow with search_code"):format(uses.more)
end

-- the rows f keeps: vim.tbl_filter also goes through a list's fields (uses.more), which aren't rows
local function keep(f, rows)
  return vim.tbl_filter(f, vim.list_slice(rows))
end

-- the word of a name (M.foo: foo), or nil and why it isn't one
local function word_of(name)
  local word = name:match("^[%w_.:$-]+[?!]?$") and last_word(name)
  if not word or not word:find("[%w_]") then return nil, "a name: letters, digits, _ . : $ - (one identifier, not a pattern)" end
  if name:find("[^:]:%d+$") then return nil, name .. ": a line, not a name: outline_file path:<line> reads it" end
  return word
end

-- the edits (a letter more, less, other, or two swapped) from a to b
local function distance(a, b)
  local two, one = nil, {}
  for j = 0, #b do one[j] = j end
  for i = 1, #a do
    local row = { [0] = i }
    for j = 1, #b do
      local x, y = a:byte(i), b:byte(j)
      row[j] = math.min(one[j] + 1, row[j - 1] + 1, one[j - 1] + (x == y and 0 or 1))
      if i > 1 and j > 1 and x == b:byte(j - 1) and a:byte(i - 1) == y then row[j] = math.min(row[j], two[j - 2] + 1) end
    end
    two, one = one, row
  end
  return one[#b]
end
-- the identifiers an edit or two from word. With one part more than edits, a part of it is intact: git greps those
local function typo(word)
  local most = #word >= 6 and 2 or 1
  if #word < 4 or word:find("[^%w_]") then return "" end
  local parts, size = {}, math.floor(#word / (most + 1))
  for i = 0, most do parts[#parts + 1] = word:sub(i * size + 1, i == most and #word or (i + 1) * size) end
  local r = vim.system({ "git", "grep", "--no-color", "--no-column", "--untracked", "-ohiI", "-E", "[A-Za-z0-9_]*(" .. table.concat(parts, "|") .. ")[A-Za-z0-9_]*" },
    { cwd = M.cwd, text = true, timeout = 2000 }):wait() -- a big repo's: a hint isn't worth more
  local far, names = {}, {}
  for w in (r.code == 0 and r.stdout or ""):gmatch("[^\n]+") do
    if not far[w] then
      far[w] = math.abs(#w - #word) <= most and distance(w:lower(), word:lower()) or math.huge
      if far[w] <= most then names[#names + 1] = w end
    end
  end
  if #names == 0 then return "" end
  table.sort(names, function(a, b) return far[a] < far[b] or far[a] == far[b] and a < b end)
  return "; near it: " .. table.concat(vim.list_slice(names, 1, 5), ", ")
end
-- the identifiers word is part of, any case, most used first: a name it got nearly right costs a line, not a search
local function near(word)
  local r = vim.system({ "git", "grep", "--no-color", "--no-column", "--untracked", "-ohiI", "-E", "[A-Za-z0-9_]*" .. word:gsub("[$.?]", "\\%0") .. "[A-Za-z0-9_]*" }, { cwd = M.cwd, text = true }):wait()
  local n, names = {}, {}
  for w in (r.code == 0 and r.stdout or ""):gmatch("[^\n]+") do
    if not n[w] then n[w] = 0; names[#names + 1] = w end
    n[w] = n[w] + 1
  end
  if #names == 0 then return typo(word) end
  table.sort(names, function(a, b) return n[a] > n[b] or n[a] == n[b] and a < b end)
  return "; near it: " .. table.concat(vim.list_slice(names, 1, 5), ", ")
end

M.PARSED = 1500000 -- bytes of the files parsed to say it: about 0.3 s, an agent's next question costs more
-- rows as lines, cut around word, each with the definition it's in. A shared path is said once;
-- past max, the rest's count by file (paged: and its first line), and a file cut short says so. around: that many lines before and after each too, while M.AROUND has room
-- room: the bytes of rows past 120 characters to show whole before cutting them
local function placed(out, rows, word, max, paged, around, room)
  local rest, n = {}, {}
  if #rows > max then
    local order, at = {}, {}
    for i = max + 1, #rows do
      local p = rows[i].path
      if not n[p] then n[p], at[p] = 0, rows[i].lnum; order[#order + 1] = p end
      n[p] = n[p] + 1
    end
    for i = 1, math.min(#order, 20) do rest[i] = order[i] .. (paged and (":%d (%d)"):format(at[order[i]], n[order[i]]) or " " .. n[order[i]]) end
    if #order > 20 then rest[21] = ("%d more files"):format(#order - 20) end
    rows = vim.list_slice(rows, 1, max)
  end
  local parsed, i = 0, 1
  while i <= #rows do
    local path, j = rows[i].path, i
    while rows[j + 1] and rows[j + 1].path == path do j = j + 1 end
    local file = vim.fs.joinpath(M.cwd, path)
    local c = load(file)
    parsed = parsed + (c and #c.src or 0) -- cached or not: the answer mustn't follow the cache
    local cut_short, shown = n[path], j - i + 1
    if cut_short then out[#out + 1] = ("%s (%d of %d):"):format(path, shown, shown + cut_short)
    elseif shown > 1 or around then out[#out + 1] = path .. ":" end
    local at_last -- the row before's definition: the same one's range isn't said again
    local pre, last = (cut_short or shown > 1 or around) and "  " or path .. ":", 0
    local function lines_to(to) -- what follows the last line said, up to to
      for l = last + 1, to do out[#out + 1] = ("  %d- %s"):format(l, clip(c.lines[l], 120)) end
      last = math.max(last, to)
    end
    for k = i, j do
      local row, p, outer = rows[k]
      local near = around and c and k * (2 * around + 2) <= M.AROUND
      if c and parsed <= M.PARSED then p, outer = place_at(c, file, row.lnum, row.lnum) end
      local where = ""
      if p and p.first ~= row.lnum then -- on its first line: the line says it
        if p ~= at_last or p.name then
          where = (" in %s%s"):format(outer and outer .. " > " or "", p.name or clip(p.text:gsub("%s+", " "), 36))
            .. (p == at_last and "" or (" (%d%s)"):format(p.first, p.last and "-" .. p.last or ""))
        end
        at_last = p
      end
      if near then last = math.max(last, row.lnum - around - 1); lines_to(row.lnum - 1) end
      local text = vim.trim(row.text)
      if #text > 120 and #text <= (room or 0) then room = room - #text else text = about(text, word) end
      out[#out + 1] = ("%s%d%s: %s"):format(pre, row.lnum, where, text)
      if near then
        last = row.lnum
        lines_to(math.min(row.lnum + around, #c.lines, k < j and rows[k + 1].lnum - 1 or math.huge))
      end
    end
    i = j + 1
  end
  if #rest > 0 then out[#out + 1] = (paged and "… more (" .. paged .. "): " or "… more: ") .. table.concat(rest, ", ") end
end

-- what a use of word looks like; member: M.handle's, so x.handle or x->handle, not any handle
local function use_of(word, member) return (member and "[.:>]" or "%f[%w_$]") .. whole(word) end

-- A Lua module commonly calls itself M in foo.lua or foo/init.lua and foo at its call sites.
local function qualified(defs, name, word)
  local exact = "%f[%w_$]" .. whole(name)
  local module = name:match("([%w_-]+)%.[%w_$-]+$")
  local exported = "%f[%w_$]M%." .. whole(word)
  return vim.tbl_filter(function(d)
    if d.text:find(exact) then return true end
    if module and d.text:find(exported) then
      local file = d.path:gsub("/init%.lua$", ".lua")
      return vim.fs.basename(file) == module .. ".lua"
    end
  end, defs)
end

-- the definitions that only name word again (local x = M.x, a test's M.x = stub) are uses when something else
-- defines it: they'd bury it
local function demote(defs, uses, word)
  local w = "%f[%w_$]" .. vim.pesc(word)
  local alias, stub = "^[^=(]*=%s*%S-" .. w .. "[;,]?%s*$", "^%s*[%w_.]+[.:]" .. vim.pesc(word) .. "%s*=[^=]"
  local real, again = {}, {}
  for _, d in ipairs(defs) do
    table.insert((d.text:find(alias) or is_test(d.path) and d.text:find(stub)) and again or real, d)
  end
  if #real == 0 or #again == 0 then return defs end
  vim.list_extend(uses, again)
  table.sort(uses, function(a, b) return a.path < b.path or a.path == b.path and a.lnum < b.lnum end)
  return real
end

-- whether c's tree has a comment or a string there: "comment", "string" or nil
local function quoted(top, row, col)
  local at = top and top:named_descendant_for_range(row, col, row, col)
  local kind = at and at:type() or ""
  return kind:find("comment") and "comment" or kind:find("string") and "string" or nil
end
-- whether (row, col) is a data key in a table/object/struct literal or keyword argument
-- (not a method/function value like `{ greet = function() end }`, not a computed key, not the value side)
local KEY_NODE = { field = true, pair = true, field_initializer = true, keyed_element = true,
  keyword_argument = true, initializer_pair = true }
local function table_key(top, row, col)
  local at = top and top:named_descendant_for_range(row, col, row, col)
  local p = at and at:parent()
  if not p then return false end
  if p:type() == "literal_element" or p:type() == "field_designator" then p = p:parent() end
  if not p or not KEY_NODE[p:type()] or p:named_child_count() < 2 then return false end
  local first = p:child(0)
  if first and first:type() == "[" then return false end
  local key = p:field("name")[1] or p:field("key")[1] or p:field("field")[1] or p:named_child(0)
  if not key or key:type():find("computed") or key:type() == "subscript_designator" then return false end
  local cur, is_key = at, false
  while cur and not cur:equal(p) do
    if cur:equal(key) then is_key = true; break end
    cur = cur:parent()
  end
  if not is_key then return false end
  local val = p:field("value")[1] or p:named_child(1)
  return not (val and definition(val:type()))
end
-- the definitions that are one: a doc line, a string/comment, a data table/object key, and Lua's `local a, b`
-- are uses when something else defines it (in the files asked for, if any: a key or code in a string may be all there is)
local function genuine(defs, uses, word, only)
  local real, moved, parsed, path, any = {}, {}, 0, nil, false
  for _, d in ipairs(defs) do
    local doc = is_doc(d.path)
    local file = vim.fs.joinpath(M.cwd, d.path)
    local c = not doc and parsed <= M.PARSED and load(file)
    if c and d.path ~= path then parsed, path = parsed + #c.src, d.path end
    local top, i, said = c and root(c, file), 1, doc
    while top do
      local s, e = d.text:find(use_of(word), i)
      if not s then break end
      said = quoted(top, d.lnum - 1, s - 1) ~= nil or table_key(top, d.lnum - 1, s - 1)
      if not said then break end
      i = e + 1
    end
    local forward = d.path:find("%.lua$") and d.text:gsub("%-%-.*", ""):find("^%s*local%s+[%w_]+[%w_,%s]*$")
    table.insert((said or forward) and moved or real, d)
    any = any or not (said or forward) and (not only or only.has(d.path, d.lnum))
  end
  if not any or #moved == 0 then return defs end
  vim.list_extend(uses, moved)
  table.sort(uses, function(a, b) return a.path < b.path or a.path == b.path and a.lnum < b.lnum end)
  return real
end

local NEXT_PAGE = "search_code path:<line>"
function M.symbols(name, args, of) -- of: the names asked at once, they share an answer's lines
  local word, why = word_of(name)
  if not word then return nil, why end
  args = type(args) == "table" and args or {}
  local path = args.path
  local want, bad = search_paths(path)
  if not want or want.none then return nil, bad or want.missing end
  local defs, uses = grep(word, nil, path)
  if not defs then return nil, uses end
  local all = #defs + #uses
  if args.code and not want.docs then
    local function code(rows) return keep(function(x) return not is_doc(x.path) end, rows) end
    local more = uses.more
    defs, uses = code(defs), code(uses)
    uses.more = more
  end
  if #defs + #uses == 0 then
    local missing = want.missing and "\n" .. want.missing or ""
    if all > 0 then return ("%s: only in docs, %d lines%s"):format(word, all, missing) end
    if path and path:find("%S") then return word .. ": not found in " .. path .. missing end
    return word .. ": not found in the repo" .. near(word)
  end
  defs = genuine(defs, uses, word)
  if #defs == 0 then -- a C function: no keyword before the name, its tree says it's one
    local parsed, rest = 0, { more = uses.more }
    for _, u in ipairs(uses) do
      local file = vim.fs.joinpath(M.cwd, u.path)
      local c = parsed <= M.PARSED and load(file)
      if c and u.path ~= rest.path then parsed, rest.path = parsed + #c.src, u.path end
      local p = c and parsed <= M.PARSED and place_at(c, file, u.lnum, u.lnum)
      table.insert(p and p.first == u.lnum and p.name and last_word(p.name) == word and defs or rest, u)
    end
    uses = rest
  end
  local bare = 0
  local exact = name ~= word and qualified(defs, name, word) or {}
  defs = demote(#exact > 0 and exact or defs, uses, word)
  if name ~= word then -- M.land: x.land and x->land, not every land; none so: all of them
    local member = keep(function(u) return u.text:find(use_of(word, true)) end, uses)
    if #member > 0 then
      bare, member.more = #uses - #member, uses.more
      uses = member
    end
  end
  local dirs, out, max = {}, {}, math.floor(M.MAX / (of or 1))
  for _, d in ipairs(defs) do dirs[vim.fs.dirname(d.path)] = true end
  if #defs > 0 then out[#out + 1] = "defined:"; placed(out, defs, word, fit(defs, dirs, max), NEXT_PAGE) end
  if #uses > 0 then
    out[#out + 1] = ("used (%d):"):format(#uses)
    placed(out, uses, word, fit(uses, dirs, math.max(max - #defs, 10)), NEXT_PAGE)
  end
  if bare > 0 then out[#out + 1] = ("not listed: %d lines with %s but no .%s: find_symbol %s"):format(bare, word, word, word) end
  if want.missing then out[#out + 1] = want.missing end
  if uses.more then out[#out + 1] = "… more: " .. unexamined(uses) end
  return table.concat(out, "\n")
end

-- the line range of the smallest definition node covering row (0-based), the outer of two starting on a line
-- (C's function_definition, not its function_declarator), or nil
local function range(c, file, row)
  local top = root(c, file)
  if not top then return nil end
  local line = c.lines[row + 1] or ""
  local s0 = (line:find("%S") or 1) - 1
  local e0 = #(line:gsub("%s+$", ""))
  -- jump straight to the node spanning row in C, check its ancestors top-down, then walk only its subtree
  local at = top:named_descendant_for_range(row, s0, row, math.max(s0, e0)) or top
  local best, chain, n = nil, {}, 0
  local p = at
  while p do
    n = n + 1
    chain[n] = p
    p = p:parent()
  end
  for i = n, 1, -1 do
    local node = chain[i]
    if definition(node:type()) then
      local sr, sc, er = node:range()
      if not best or sr ~= best[1] then best = { sr, er, sc, node } end
      if best[1] == row then return best end -- any descendant on row shares sr, so best cannot change
    end
  end
  local function walk(node, level)
    if level > DEEP then return end
    local count = node:named_child_count()
    if count == 0 then return end
    local from, to = 0, count
    while from < to do
      local mid = math.floor((from + to) / 2)
      local _, _, er = node:named_child(mid):range()
      if er < row then from = mid + 1 else to = mid end
    end
    for i = from, count - 1 do
      local child = node:named_child(i)
      local sr, sc, er = child:range()
      if sr > row then return end
      if definition(child:type()) then
        if not best or sr ~= best[1] then best = { sr, er, sc, child } end
        if sr == row then return end
        walk(child, level + 1)
        return
      end
      walk(child, level + 1)
    end
  end
  walk(at, n)
  return best
end

-- the definitions directly inside node as outline entries, and the lines they cover
local function inside(c, node)
  local out, covered = {}, 0
  local function walk(n, level)
    if level > DEEP then return end
    for i = 0, n:named_child_count() - 1 do
      local child = n:named_child(i)
      if definition(child:type()) then
        local row, _, last, lastcol = child:range()
        if lastcol == 0 and last > row then last = last - 1 end
        out[#out + 1] = ("  %d%s: %s"):format(row + 1, last > row and "-" .. last + 1 or "", cut(signature(c.lines, row + 1), 120))
        covered = covered + last - row + 1
      else walk(child, level + 1) end
    end
  end
  walk(node, 0)
  return out, covered
end

-- the definitions word is used in, outside the ones shown: the def/ref graph's next hop (Ouyang et al. 2024,
-- RepoGraph), the agent's next question answered in a line: each with the lines that use it. And where each is:
-- { path, first, last, lines, the use's line }
M.CALLERS = 8
local function used_in(word, uses, shown, member, defs_only, prefer_member)
  local names, have, more, at_of, big, looked = {}, {}, false, {}, {}, 0
  local pat, mem_pat = use_of(word, member), not member and prefer_member and use_of(word, true) or nil
  local code, code_bare, tests, tests_bare = {}, {}, {}, {} -- a doc has no callers, a test's say less
  for _, u in ipairs(uses) do
    if not is_doc(u.path) and not NO_DEFS[ext_of(u.path)] and u.text:find(pat) then
      local is_mem = not mem_pat or u.text:find(mem_pat) ~= nil
      if is_test(u.path) then table.insert(is_mem and tests or tests_bare, u)
      else table.insert(is_mem and code or code_bare, u) end
    end
  end
  local ordered = vim.list_extend(code, code_bare)
  vim.list_extend(ordered, tests)
  vim.list_extend(ordered, tests_bare)
  for _, u in ipairs(ordered) do
    if looked >= 20 or #names >= M.CALLERS then more = true; break end
    local skip = false
    for _, s in ipairs(shown) do skip = skip or (s[1] == u.path and s[2] <= u.lnum and u.lnum <= s[3]) end
    looked = looked + (skip and 0 or 1)
    local file = vim.fs.joinpath(M.cwd, u.path)
    local c = not skip and load(file)
    -- a parse is most of the cost: none past 100 KB (a 5000-line test file is ~50 ms). Not a count of new
    -- parses: the answer would follow the cache, and an unchanged one would no longer repeat as a line
    if c and #c.src > 100000 then -- where, unparsed: a "more" alone costs the agent a search
      if not big[u.path] then big[#big + 1] = u.path; big[u.path] = { u.lnum, 0 } end
      big[u.path][2] = big[u.path][2] + 1
    elseif c then
      local r = range(c, file, u.lnum - 1)
      if not r and c.script and not (c.script[u.lnum] or ""):find("%S") then names[#names + 1] = ("%s:%d"):format(u.path, u.lnum) end -- a template's
      local top, hit = r and root(c, file), false
      if top then
        local i = 1
        while true do
          local s, e = u.text:find(pat, i)
          if not s then break end
          local col = s - 1 + (member and 1 or 0)
          local at = top:named_descendant_for_range(u.lnum - 1, col, u.lnum - 1, col)
          if at and not at:type():find("string") and not at:type():find("comment")
            and not (defs_only and table_key(top, u.lnum - 1, col)) then
            hit = true
            break
          end
          i = e + 1
        end
      end
      if hit then
        -- in a callback: the named definition around it says where (and its other callbacks are the same place)
        local node, n = r[4], name_of(r[4])
        while not n and node:parent() do
          node = node:parent()
          n = definition(node:type()) and name_of(node) or nil
        end
        local row = n and node:start() or r[1] -- no name around it: its path:line alone
        local at_line = ("%s:%d"):format(u.path, u.lnum)
        local had = have[u.path .. row]
        if had then names[had] = names[had]:gsub("%)?$", "," .. u.lnum .. "%0", 1)
        else
          have[u.path .. row] = #names + 1
          local function text(x) return cut(vim.treesitter.get_node_text(x, c.src):gsub("%s+", " "), 60) end
          local name, up = n and text(n), n and node:parent()
          while up do -- a local helper alone doesn't say whose it is
            local of = definition(up:type()) and name_of(up)
            if of then name = text(of) .. " > " .. name end
            up = up:parent()
          end
          names[#names + 1] = name and ("%s (%s)"):format(name, at_line) or at_line
          local _, _, last, lastcol = (n and node or r[4]):range()
          at_of[#at_of + 1] = { u.path, row + 1, lastcol == 0 and last > row and last or last + 1, c.lines, u.lnum }
        end
      end
    end
  end
  for _, p in ipairs(big) do
    local first, n = big[p][1], big[p][2]
    names[#names + 1] = ("%s:%d"):format(p, first) .. (n > 1 and (" and %d more there"):format(n - 1) or "")
  end
  if #names == 0 then return more and ("used in: no function in the first %d uses, for the rest: find_symbol %s"):format(looked, word) or nil end
  return "used in: " .. table.concat(names, ", ") .. (more and " … more: find_symbol " .. word or ""), at_of
end

-- the uses that can be of mine's definitions of word (mine: the files asked for that have one), when other files
-- define it too: their own, chat.add for chat.lua's, and, unless it's a Lua local or an M.add, those in files
-- without a definition of their own
local function uses_from(mine, word, defs, uses)
  local theirs, open, members = {}, false, {}
  for _, d in ipairs(defs) do
    if not mine[d.path] then theirs[d.path] = true
    elseif not d.text:find("^%s*local ") and not d.text:find("%f[%w_$]M[.:]" .. whole(word)) then open = true end
  end
  if not next(theirs) then return uses, 0 end
  for p in pairs(mine) do
    local module = vim.fs.basename((p:gsub("/init%.lua$", ".lua"))):gsub("%.%w+$", "")
    members[#members + 1] = "%f[%w_$]" .. vim.pesc(module) .. "[\"'()%]]*[.:]" .. whole(word)
  end
  local own = {}
  for _, u in ipairs(uses) do
    local ok = mine[u.path] or open and not theirs[u.path]
    if not ok then
      for _, m in ipairs(members) do
        if u.text:find(m) then ok = true; break end
      end
    end
    if ok then own[#own + 1] = u end
  end
  own.more = uses.more
  return own, #uses - #own
end

-- cheap pre-parse hint so functions/types aren't lost past the parse cap behind dozens of assignments
local DEF_KW = { ["function"] = true, def = true, class = true, fn = true, func = true, struct = true, type = true,
  interface = true, enum = true, trait = true, impl = true, module = true, macro = true, protocol = true,
  namespace = true, record = true, mod = true, object = true, sub = true, proc = true, fun = true }
local function def_hint(text)
  for w in text:gmatch("[%a_]+") do
    if DEF_KW[w] then return 0 end
  end
  if text:find("=>", 1, true) then return 0 end
  return text:find("^%s") and 2 or 1
end

-- whether a treesitter definition node starting on line defines word (not an unrelated function on the same line)
local function defines_node(c, line, r, word)
  local node = r[4]
  local n = name_of(node)
  if n then
    local text = vim.treesitter.get_node_text(n, c.src):gsub("%b<>", ""):gsub("%b[]", "")
    if last_word(vim.trim(text)) == word then return true end
    if node:type() == "type_definition" then
      local ty = node:field("type")[1]
      local tn = ty and name_of(ty)
      if tn and last_word(vim.treesitter.get_node_text(tn, c.src)) == word then return true end
    end
    return false
  end
  if node:type():find("impl") then
    for _, f in ipairs({ "type", "trait" }) do
      local tn = node:field(f)[1]
      local text = tn and vim.treesitter.get_node_text(tn, c.src):gsub("%b<>", "")
      if text and last_word(vim.trim(text)) == word then return true end
    end
  end
  local i, pat = 1, use_of(word)
  while true do
    local s, e = line:find(pat, i)
    if not s or e > r[3] then return false end
    if not line:sub(e + 1, r[3]):find("[{;,]") then return true end
    i = e + 1
  end
end

-- the full source of name's definitions: each as path:start-end, then its lines
function M.definition(name, args)
  local word, why = word_of(name)
  if not word then return nil, why end
  local path = type(args) == "table" and type(args.path) == "string" and args.path:find("%S") and args.path or nil
  local only, bad = nil, nil
  if path then
    only, bad = search_paths(path)
    if not only then return nil, bad end
  end
  local defs, uses = grep(word, only)
  if not defs then return nil, uses end
  local lines_with = #defs + #uses + (uses.more or 0)
  defs = genuine(defs, uses, word, only)
  -- the definitions defines() can't see (a C function: no keyword before the name, or `{ greet = function }`)
  local found, loose, checked, word_pat = {}, {}, 0, use_of(word)
  for _, u in ipairs(uses) do
    if checked >= 40 then break end
    local file = vim.fs.joinpath(M.cwd, u.path)
    local c = not NO_DEFS[ext_of(u.path)] and load(file)
    if c and (#defs == 0 or #c.src <= 100000) then -- a parse is most of the cost: past 100 KB only as the last resort
      checked = checked + 1
      local r = range(c, file, u.lnum - 1)
      if r and r[1] == u.lnum - 1 then
        local n = name_of(r[4])
        local _, e = u.text:find(word_pat)
        if n and last_word(vim.treesitter.get_node_text(n, c.src)) == word then found[#found + 1] = u
        elseif e and e <= r[3] and u.text:sub(e + 1, r[3]):match("^%s*[=:]%s*[%a%s]*$") then loose[#loose + 1] = u end
      end
    end
  end
  vim.list_extend(defs, found)
  vim.list_extend(defs, loose)
  local other, all = nil, defs
  if word ~= name and #defs > 0 then
    local exact = qualified(defs, name, word)
    if #exact > 0 then defs = exact
    else -- a name it got nearly right (M.stat, there is M.stat_bg): said, before some other stat
      local like = not only and near(name) or ""
      if (like .. ","):find(" " .. name .. ",", 1, true) then like = "" end
      other = ("no %s%s. Others named %s:"):format(name, like, word)
    end
  end
  if #defs > 5 then -- definitions before assignments, and the session's files first, tests and docs last
    local key = {}
    for i, x in ipairs(defs) do key[x] = (def_hint(x.text) * 10 + rank(x.path, {})) * 1e9 + i end
    table.sort(defs, function(a, b) return key[a] < key[b] end)
  end
  local starts, others, had, looked, more_defs = {}, {}, {}, 0, false
  for _, d in ipairs(defs) do
    if looked >= 40 then more_defs = true; break end
    if not had[d.path .. d.lnum] and (not only or only.has(d.path, d.lnum)) then
      had[d.path .. d.lnum] = true
      looked = looked + 1
      local file = vim.fs.joinpath(M.cwd, d.path)
      local c = load(file)
      if c then
        local row = d.lnum - 1
        local r = range(c, file, row)
        local is_def = r and r[1] == row and defines_node(c, c.lines[d.lnum] or "", r, word)
          or not root(c, file) and keyword(d.text) ~= nil
        local item = { d = d, c = c, lines = c.lines, r = r, row = row, is_def = is_def }
        if is_def then starts[#starts + 1] = item else others[#others + 1] = item end
      end
    end
  end
  if #others > 1 then -- top-level bindings before local assignments inside functions
    local top_lvl, inner = {}, {}
    for _, it in ipairs(others) do
      local col0 = ((it.lines[it.d.lnum] or ""):find("%S") or 1) - 1
      local enclosed = it.r and (it.r[1] < it.row or it.r[3] <= col0)
      table.insert(enclosed and inner or top_lvl, it)
    end
    others = vim.list_extend(top_lvl, inner)
  end
  local primary = #starts > 0 and starts or others
  local out, shown, rest, methods = {}, {}, {}, #starts > 0
  local full = #primary > 5 and 3 or 5 -- many of a name: it wants one of them, so fewer in full and the rest's lines to pick by
  for _, it in ipairs(primary) do
    local d, lines, r, row = it.d, it.lines, it.r, it.row
    local first, last, body
    if it.is_def and r and r[1] == row then -- the node starts on the line
      first, last = r[1] + 1, r[2] + 1
      body = vim.list_slice(lines, first, last)
    elseif r then -- the line is only inside one (or another node starts on the line): just that line
      first, last = d.lnum, d.lnum
      body = { lines[d.lnum] or "" }
    else -- no node around it: its block by indentation
      first, last = d.lnum, block(lines, d.lnum)
      body = vim.list_slice(lines, first, last)
    end
    local note, within = "", false
    for _, s in ipairs(shown) do within = within or (s[4] and s[1] == d.path and s[2] <= first and last <= s[3]) end
    if within then body = nil -- in one shown in full (a class's constructor): not again
    elseif #shown >= full then rest[#rest + 1] = d; body = nil
    elseif #body > M.MAX then
      -- a long class, impl or module: its members' signatures say more than its first lines (a skeleton: Zhang et
      -- al. 2024, AutoCodeRover's class signatures); a long function: its start
      local members, covered = {}, 0
      if it.is_def and r and r[1] == row then members, covered = inside(it.c, r[4]) end
      if covered * 2 >= #body then
        note = (": %d lines, its definitions (get_definition one, or read its lines)"):format(#body)
        body = { lines[first], capped(members, "definitions") }
        within = true -- not in full: one inside it still shows
      elseif #body > M.BODY then
        body = vim.list_slice(body, 1, M.BODY)
        body[#body + 1] = ("… %d more lines, read %s:%d-"):format(last - first - M.BODY + 1, d.path, first + M.BODY)
      end
    end
    if body then
      for k, l in ipairs(body) do if #l > 400 then body[k] = about(l, word) end end -- a minified line: the name's part of it
      out[#out + 1] = ("%s:%d-%d%s\n%s"):format(d.path, first, last, note, table.concat(body, "\n"))
      shown[#shown + 1] = { d.path, first, last, not within, math.min(last, first + M.BODY - 1) } -- the last: a cut one's
      seen[d.path] = true
      if methods then
        local n = r and r[1] == row and name_of(r[4])
        local is_method = r and r[1] == row and (r[4]:type():find("method")
          or n and vim.treesitter.get_node_text(n, it.c.src):find("[.:]")
          or not n and (lines[d.lnum] or ""):sub(1, r[3]):find("[%w_][.:]" .. vim.pesc(word)))
        if not is_method then methods = false end
      end
    end
  end
  if #out == 0 then -- why, and the next step: an answer that only says no costs a turn
    if uses.more then return name .. ": no definition in the matches examined\n" .. unexamined(uses) end
    if #defs > 0 and only then
      local at = {}
      for i = 1, math.min(#defs, 5) do at[i] = ("%s:%d"):format(defs[i].path, defs[i].lnum) end
      local one = #only.paths == 1 and only.paths[1] or nil
      local c, like = one and load(vim.fs.joinpath(M.cwd, rel(one))), {}
      if c then entries_of(c, one) end
      for _, p in ipairs(c and c.places or {}) do
        if #like < 5 and p.name and last_word(p.name) ~= word and p.name:lower():find(word:lower(), 1, true) then like[#like + 1] = ("%s (%d)"):format(p.name, p.first) end
      end
      local miss = ("%s: %s%s; defined at: %s%s"):format(word, only.none and only.missing or "no definition in " .. path, #like > 0 and ", near it there: " .. table.concat(like, ", ") or "",
        table.concat(at, ", "), #defs > 5 and " …" or "")
      if #like > 0 then return miss end
      -- what it would ask for next: its uses there (if any non-comment code uses), or the definition(s) when few
      local used = not only.none and M.symbols(name, { path = path }) or ""
      local real_use = false
      if used:find("^used %(") then
        for l in used:gmatch("\n([^\n]+)") do
          local txt = l:match(":%s*(.+)$")
          if txt and not txt:find("^%-%-") and not txt:find("^//") and not txt:find("^#") then real_use = true; break end
        end
      end
      if real_use then return miss .. "\n" .. used end
      return #defs <= 2 and miss .. "\n" .. M.definition(name, { callers = args.callers }) or miss
    end
    if lines_with > 0 then return ("%s: no definition found, %d lines with it: find_symbol %s"):format(word, lines_with, word) end
    return word .. ": not found in the repo" .. near(word)
  end
  if other then table.insert(out, 1, other) end
  if #rest > 0 then
    out[#out + 1] = ("%d more (path picks one):"):format(#rest)
    placed(out, rest, word, 10)
  end
  local extra = {}
  if #starts > 0 then
    for _, it in ipairs(others) do
      local d, inside_shown = it.d, false
      for _, s in ipairs(shown) do
        if s[4] and s[1] == d.path and s[2] <= d.lnum and d.lnum <= s[3] then inside_shown = true; break end
      end
      if not inside_shown then extra[#extra + 1] = d end
    end
    if #extra > 0 then
      out[#out + 1] = ("%d assignment%s (path picks one):"):format(#extra, #extra == 1 and "" or "s")
      placed(out, extra, word, 5)
    end
  end
  local dropped = 0
  if only then
    local mine = {}
    for _, d in ipairs(all) do if only.has(d.path, d.lnum) then mine[d.path] = true end end
    uses, dropped = uses_from(mine, word, all, uses)
    if only.missing then out[#out + 1] = only.missing end
  end
  local callers, at = used_in(word, uses, shown, word ~= name, #starts > 0, methods)
  out[#out + 1] = callers
  local total = 0
  local ask = type(args) == "table" and args.callers and at or {}
  for _, x in ipairs(vim.tbl_filter(function(x) -- one inside another that comes whole: not again
    return not vim.iter(ask):any(function(y) return y ~= x and y[1] == x[1] and y[2] <= x[2] and x[3] <= y[3] and y[3] - y[2] < M.CALLER end)
  end, ask)) do
    local p, first, last, lines, use = unpack(x)
    if last - first >= M.CALLER then -- a long one: around the use
      first = math.max(first, use - math.floor(M.CALLER / 4))
      last = math.min(last, use + math.floor(M.CALLER / 4))
    end
    total = total + last - first + 1
    if total > M.TOTAL then out[#out + 1] = "… the answer is full: read the other callers' lines"; break end
    local body = vim.list_slice(lines, first, last)
    for k, l in ipairs(body) do if #l > 400 then body[k] = about(l, word) end end
    out[#out + 1] = ("%s:%d-%d\n%s"):format(p, first, last, table.concat(body, "\n"))
    shown[#shown + 1] = { p, first, last, true, last }
  end
  if type(args) == "table" and args.callers then -- docs, strings, top-level uses, a big file's: unsaid, the agent searches again
    local pat = use_of(word, true)
    local left = keep(function(u)
      for _, s in ipairs(shown) do if s[4] and s[1] == u.path and s[2] <= u.lnum and u.lnum <= s[5] then return false end end
      return word == name or u.text:find(pat) ~= nil
    end, uses)
    if #left > 0 then out[#out + 1] = "its other uses:"; placed(out, left, word, fit(left, {}, 20), NEXT_PAGE) end
    if word == name and not only and not more_defs and #rest == 0 and #extra <= 5 and #left <= 20 and not uses.more then -- unsaid, it asks find_symbol to be sure: a turn
      out[#out + 1] = ("That is every line with %s in the repo, docs and tests too: no search needed."):format(word)
    end
  end
  -- only before a signature changes: a path already said which one is meant
  if dropped > 0 and args.callers then out[#out + 1] = ("not listed: %d lines with %s, other files define it too: find_symbol %s"):format(dropped, word, word) end
  if uses.more then out[#out + 1] = "… more: " .. unexamined(uses) end
  return table.concat(out, "\n")
end

-- the lines a regex matches, each with the definition it's in: a grep, and the read that asks what it hit
function M.search(pattern, args)
  if not pattern:find("%S") then return nil, "a pattern: a regex, or text" end
  args = type(args) == "table" and args or {}
  local want, bad = search_paths(args.path)
  if not want or want.none then return nil, bad or want.missing end
  local paths, around = want.paths, args.context and args.context > 0 and math.min(args.context, 10) or nil
  local function run(kind)
    return vim.system(vim.list_extend({ "git", "-c", "core.quotePath=false", "grep", "--no-color", "--no-column", "--untracked", "-n", "-I", "--full-name", kind, "-e", pattern, "--" }, paths),
      { cwd = M.cwd, text = true }):wait()
  end
  local r, head
  local regex = pattern:find("[\\^$.*+?()[{|]") ~= nil
  if not regex then
    r, head = run("-F"), ""
  else
    for _, kind in ipairs({ "-P", "-E", "-F" }) do -- a git without PCRE; then no regex at all (`foo(`): its text
      r, head = run(kind), kind == "-F" and "not a regex, searched as text\n" or ""
      if r.code <= 1 then break end
    end
  end
  if r.code > 1 then return nil, vim.trim(r.stderr or "git grep failed") end
  if r.code == 1 and head == "" and regex then -- `run(a, b)`: a regex, but its text was meant
    local plain = run("-F")
    if plain.code == 0 then r, head = plain, "no line matches the regex, searched as text\n" end
  end
  local rows, docs = {}, 0
  for l in (r.stdout or ""):gmatch("[^\n]+") do
    local p, n, text = l:match("^(.-):(%d+):(.*)$")
    if p and args.code and not want.docs and is_doc(p) then docs = docs + 1
    elseif p and (not want.ranged or want.has(p, tonumber(n))) then rows[#rows + 1] = { path = p, lnum = tonumber(n), text = utf8(text) } end -- a line at a time: the others keep their characters
  end
  if #rows == 0 then
    -- another dialect's escapes match nothing without an error: said, or it reads as "not in the repo"
    local hint = pattern:find("%%[%p%a]") and "; it's a Perl regex: \\ escapes, not %"
      or pattern:find("\\[|<>]") and "; it's a Perl regex: | is or, \\b a word's edge (\\| \\< \\> are plain characters)" or ""
    return head .. "no line matches" .. (#paths > 0 and " in " .. args.path or "") .. (docs > 0 and (", %d in docs"):format(docs) or "") .. hint
      .. (want.missing and "\n" .. want.missing or "")
  end
  -- a name find_symbol just listed (agents ask both at once before a rename): the same lines, once
  local name = #paths == 0 and not args.code and not around and pattern:gsub("\\b", ""):match("^[%w_]+$")
  local told = name and sent["find_symbol " .. name]
  if told and #told.text <= M.BYTES and not told.text:find("\n… more", 1, true)
    and not vim.iter(rows):any(function(x) return not x.text:find(use_of(name)) end) and told.text == M.symbols(name) then
    return ("%s: the lines find_symbol listed, no others"):format(name)
  end
  local word = "" -- the pattern's longest literal: what a long line is cut around
  for w in pattern:gsub("\\%a", " "):gmatch("[%w_]+") do if #w > #word then word = w end end
  local out = {}
  if around and #rows * (2 * around + 2) > M.AROUND then ranked(rows, {}) end -- the context goes to code first
  local max = fit(rows, {}, M.MAX)
  placed(out, spread(rows, max), word, max, "path:<line> goes on from it", around, M.WHOLE)
  if want.missing then out[#out + 1] = want.missing end
  return head .. table.concat(out, "\n")
end

-- what the uncommitted changes touch: first the uses of what changed its signature or went, the ones a check may
-- not catch and the agent would grep for a name at a time, then each file's changed definitions
M.USES = 8 -- uses shown of each
-- a place's whole signature, however long: its line and node up to the body, without comments. No body in the
-- tree (an empty one, no parser): its lines, a one-liner's without what follows its parameters
local function signature_of(p, c)
  if p.sig then return p.sig end
  local s, body = {}, nil
  if p.node then
    local row, col = p.node:start()
    s[1] = c.lines[row + 1]:sub(1, col)
    local field = p.node:field("body")[1]
    for child in p.node:iter_children() do
      local kind = child:type()
      body = field and child:equal(field) or not field and child:named() and (kind:find("body") or kind:find("block"))
      if body then break end
      if not kind:find("comment") then s[#s + 1] = vim.treesitter.get_node_text(child, c.src) end
    end
  end
  local text = table.concat(s, " ")
  if not body then
    text = signature(c.lines, p.first, math.huge)
    local _, e = text:find(p.name, 1, true)
    local params = p.first == p.last and e and text:match("^.-%b()", e + 1)
    if params then text = text:sub(1, e) .. params end
  end
  p.sig = vim.trim(text:gsub("%s+", " "))
  return p.sig
end
-- the same signature, laid out another way or not
local function same_signature(p, c, q, d)
  local function bare(s) return (s:gsub("%s+", ""):gsub(",([)%]}])", "%1")) end
  return bare(signature_of(p, c)) == bare(signature_of(q, d))
end
-- an old signature and its new one as an answer says them: around where they part when that's past the cut
local function parted(p, c, q, d)
  if p.text ~= q.text then return p.text, q.text end
  local a, b, i = signature_of(p, c), signature_of(q, d), 1
  while a:byte(i) == b:byte(i) and i <= #a do i = i + 1 end
  i = math.max(1, i - 40)
  while i > 1 and a:byte(i) and a:byte(i) >= 0x80 and a:byte(i) < 0xC0 do i = i - 1 end
  local pre = i > 1 and "…" or ""
  return pre .. cut(a:sub(i), 120), pre .. cut(b:sub(i), 120)
end
-- the name a line at the left margin gives a value: `M.MAX = 60`, `export const MAX: number = 60`, `#define MAX 60`
-- shortcut: not one in a class or a table, when a removed one's uses are missed
local SETTINGS = { toml = true, ini = true, cfg = true, conf = true, properties = true, env = true } -- keys, not names code uses
local function value(l)
  local name = "^[%w_$%s]-%f[%w_$]([%a_$][%w_.$]*)%s*"
  if l:find("^%s") then return nil end
  return l:match(name .. "=[^=>]") or l:match(name .. ":[^=]+=[^=>]") or l:match("^#%s*define%s+([%w_]+)")
end
-- each place's up, the one it's in, and of, the names it's in: which of two functions of a name is which
local function nest(places)
  local up
  for _, p in ipairs(places) do
    while up and (up.last or 0) < (p.last or p.first) do up = up.up end
    p.up, p.of = up, up and up.of .. (up.name or up.text) .. " > " or ""
    up = p
  end
end
-- the line an unchanged line was before the diff's hunks
local function before(hunks, lnum)
  local was = lnum
  for _, h in ipairs(hunks) do if h[3] < lnum then was = was + h[2] - h[4] end end
  return was
end
-- whether u's line uses the bare name pat finds, by c's tree: not in a comment; a local isn't a field or in a string either
local function uses_bare(c, u, pat, lexical)
  local top, i = c and root(c, vim.fs.joinpath(M.cwd, u.path)), 1
  while true do
    local s, e = u.text:find(pat, i)
    if not s then return false end
    local kind = quoted(top, u.lnum - 1, s - 1)
    local field = (" " .. u.text:sub(1, s - 1)):find("[^.][.:]$") -- not a `..name`
    if kind ~= "comment" and not (lexical and (field or kind)) then return true end
    i = e + 1
  end
end
-- immutable git blobs parsed by review_changes, cached by "<oid>\0<ext>" so repeated calls skip reparsing HEAD
local old_blobs = {}
function M.changes(path, args)
  local base = type(args) == "table" and args.base or "HEAD"
  local paths = { "--", path ~= "" and path or ".", ":(exclude).sepal" }
  local function git(args, stdin)
    local r = vim.system(vim.list_extend({ "git", "--no-optional-locks" }, args), { cwd = M.cwd, stdin = stdin }):wait()
    if r.code ~= 0 then return nil, vim.trim(r.stderr or "git failed") end
    return r.stdout or ""
  end
  local commit = "HEAD"
  if base ~= "HEAD" then
    commit = git({ "rev-parse", "--verify", "--quiet", "--end-of-options", base .. "^{commit}" })
    if not commit then return nil, "no such commit: " .. base end
    commit = vim.trim(commit)
  end
  local diff, err = git(vim.list_extend({ "diff", commit, "--raw", "-z", "--no-renames", "--no-ext-diff", "--no-abbrev", "--relative" }, paths))
  local new = diff and git(vim.list_extend({ "ls-files", "-zo", "--exclude-standard" }, paths))
  if not new then return nil, err or "git ls-files failed" end
  local list, ask, asked_oid = {}, {}, {}
  for oid, s, p in diff:gmatch(":%d+ %d+ (%x+) %x+ (%u)%z([^%z]+)%z") do
    local key = s ~= "A" and (oid .. "\0" .. (ext_of(p) or "")) or nil
    list[#list + 1] = { path = p, status = s, key = key }
    if key and not old_blobs[key] and not asked_oid[oid] then
      asked_oid[oid] = true
      ask[#ask + 1] = oid .. "\n"
    end
  end
  for p in new:gmatch("[^%z]+") do list[#list + 1] = { path = p, status = "A" } end
  if #list == 0 and path ~= "" and not exists(path) and not path:find("[*?%[]") then return nil, "no such file: " .. path .. elsewhere(path) end
  if #list == 0 then return "no changes since " .. base .. (path ~= "" and " in " .. path or "") end

  if #ask > 0 then -- one process for all uncached old blobs
    local olds, at = git({ "cat-file", "--batch" }, table.concat(ask)) or "", 1
    local by_oid = {}
    for _ = 1, #ask do
      local head, e = olds:match("^([^\n]*)\n()", at)
      if not head then break end
      local oid, size = head:match("^(%x+) %a+ (%d+)$")
      size = size and tonumber(size)
      if oid and size then by_oid[oid] = olds:sub(e, e + size - 1) end
      at = size and e + size + 1 or e
    end
    for _, f in ipairs(list) do
      if f.key and not old_blobs[f.key] then
        local raw = by_oid[f.key:match("^%x+")]
        if raw then old_blobs[f.key] = content(raw) end
      end
    end
  end
  local touched, broken, mine, adds, dels = {}, {}, {}, 0, 0 -- mine: the lines the changes wrote
  for _, f in ipairs(list) do
    local file, old = vim.fs.joinpath(M.cwd, f.path), f.key and old_blobs[f.key] or nil
    local c = f.status ~= "D" and load(file) or nil
    seen[f.path] = true
    if c and binary(c) or old and binary(old) then touched[#touched + 1] = f.path .. " binary"
    else
      local function text(x) return x and #x.lines > 0 and table.concat(x.lines, "\n") .. "\n" or "" end
      local add, del, places, had = 0, 0, {}, {}
      local hunks = vim.text.diff(text(old), text(c), { result_type = "indices" })
      for _, h in ipairs(hunks) do
        local _, gone, first, n = unpack(h)
        add, del = add + n, del + gone
        local fm = mine[f.path]
        if n > 0 and not fm then fm = {}; mine[f.path] = fm end
        for l = first, first + n - 1 do fm[l] = true end
        for l = first, old and c and first + math.max(n, 1) - 1 or -1 do
          local p = place_at(c, file, l, n == 0 and l + 1 or l) -- only deleted: between two lines
          if p and not had[p] then had[p] = true; places[#places + 1] = p end
        end
      end
      adds, dels = adds + add, dels + del
      if c then entries_of(c, file) end
      touched[#touched + 1] = not c and ("%s deleted −%d"):format(f.path, del)
        or not old and ("%s new, %d lines%s"):format(f.path, #c.lines, #c.names > 0 and ": " .. cut(table.concat(c.names, " "), 100) or "")
        or ("%s +%d −%d"):format(f.path, add, del)
      for _, p in ipairs(places) do
        touched[#touched + 1] = ("  %d%s: %s"):format(p.first, p.last and p.last > p.first and "-" .. p.last or "", p.text)
      end
      if old then entries_of(old, file) end
      local now, taken, changed = {}, {}, {} -- name → its places; the ones an old one is now; old → new
      if c then nest(c.places) end
      if old then nest(old.places) end
      for _, p in ipairs(c and c.places or {}) do
        if p.name then now[p.name] = vim.list_extend(now[p.name] or {}, { p }) end
      end
      local function pair(p, same)
        for _, q in ipairs(now[p.name] or {}) do
          if same(q) then taken[q] = true; return q end
        end
      end
      -- as it was; else another signature in the same place; else moved as it was
      local left = vim.tbl_filter(function(p)
        return p.name and not pair(p, function(q) return q.of == p.of and same_signature(q, c, p, old) end)
      end, old and old.places or {})
      for _, p in ipairs(left) do changed[p] = pair(p, function(q) return not taken[q] and q.of == p.of end) end
      for _, p in ipairs(left) do
        local q = changed[p]
        local word = (q or not pair(p, function(x) return not taken[x] and same_signature(x, c, p, old) end)) and word_of(p.name)
        if word then
          local was, is = p.text, nil
          if q then was, is = parted(p, old, q, c) end
          broken[#broken + 1] = { path = f.path, name = p.name, word = word, was = was, is = is, p = q, up = p.up, hunks = hunks }
        end
      end
      -- a constant gone: no definition node, so by its line
      if old and not is_doc(f.path) and not SETTINGS[f.path:match("%.(%w+)$")] then
        local still = {}
        for _, l in ipairs(c and c.lines or {}) do still[value(l) or ""] = true end
        for _, p in ipairs(old.places) do still[p.name or ""] = true end -- a function: above
        for _, h in ipairs(hunks) do
          for l = h[1], h[1] + h[2] - 1 do
            local name = value(old.lines[l])
            local word = name and not still[name] and not now[name] and word_of(name)
            if word then
              still[name] = true
              broken[#broken + 1] = { path = f.path, name = name, word = word, was = cut(old.lines[l], 120), hunks = hunks }
            end
          end
        end
      end
    end
  end

  local out = { ("%d file%s changed since %s, +%d −%d"):format(#list, #list == 1 and "" or "s", base, adds, dels) }
  local some = vim.list_slice(broken, 1, 30) -- past it: named, a grep's pattern has its limits
  ahead = #some > 0 and git_grep(vim.list.unique(vim.tbl_map(function(b) return b.word end, some))) or nil
  local uses_of, clear = {}, {}
  local trees, parsed = {}, 0
  local function tree(p) -- p's file, while parsing it is worth telling a comment
    if trees[p] == nil then
      local c = parsed <= M.PARSED and load(vim.fs.joinpath(M.cwd, p)) or false
      trees[p], parsed = c, parsed + (c and #c.src or 0)
    end
    return trees[p] or nil
  end
  for _, b in ipairs(some) do
    local defs, uses = grep(b.word)
    local rows, done, pat, lexical = {}, 0, use_of(b.word, b.word ~= b.name), b.was:find("^local ") ~= nil
    for _, u in ipairs(defs and uses or {}) do
      -- a Lua local's uses are its file's, in the definition it was in; defines() doesn't see a C function's own line
      local own = b.p and u.path == b.path and u.lnum == b.p.first
      local wrote = mine[u.path] and mine[u.path][u.lnum]
      local was = lexical and b.up and not wrote and before(b.hunks, u.lnum)
      if u.text:find(pat) and not own and (u.path == b.path or not lexical) and not (was and (was < b.up.first or was > b.up.last))
        and (b.word ~= b.name or uses_bare(tree(u.path), u, pat, lexical)) then
        if wrote then done = done + 1 else rows[#rows + 1] = u end
      end
    end
    if not defs or uses.more then uses_of[#uses_of + 1] = b.name .. ": incomplete: " .. (defs and unexamined(uses) or uses) end
    if #rows == 0 then
      if defs and not uses.more then clear[#clear + 1] = b.name .. (done > 0 and (" (%d on lines you changed)"):format(done) or "") end
    else
      uses_of[#uses_of + 1] = b.p and ("%s: %s:%d is %s, was %s"):format(b.name, b.path, b.p.first, b.is, b.was)
        or ("%s: gone from %s%s"):format(b.name, b.path, defs[1] and (", defined at %s:%d"):format(defs[1].path, defs[1].lnum) or "")
      local shown = {}
      placed(shown, rows, b.word, M.USES)
      for _, l in ipairs(shown) do uses_of[#uses_of + 1] = "  " .. l end
    end
  end
  ahead = nil
  if #broken > #some then
    uses_of[#uses_of + 1] = "not looked up: " .. table.concat(vim.tbl_map(function(b) return b.name end, vim.list_slice(broken, 31, 60)), " ") .. (#broken > 60 and " …" or "")
  end
  if #uses_of > 0 then
    out[#out + 1] = "check these uses, their definition changed or went:\n" .. capped(uses_of, "lines (ask for one path)")
  end
  if #clear > 0 then out[#out + 1] = "changed or gone, no use left to check: " .. cut(table.concat(clear, ", "), 400) end
  if #broken > 0 then out[#out + 1] = "touched:" end
  out[#out + 1] = capped(touched, "lines (ask for one path)")
  return table.concat(out, "\n")
end

-- Only this server waits: the editor runs and stops the subagent with the parent turn.
function M.delegate(task, args)
  if not args.tasks and not task:find("%S") then return nil, "give the subagent a task" end
  local request = vim.json.encode(args) .. "\n"
  if #request > 65536 then return nil, "shorten the task (64 KiB maximum)" end
  local pipe, answer, done = vim.uv.new_pipe(), "", false
  pipe:connect(vim.env.SEPAL_DELEGATE, function(err)
    if err then done = true; return end
    pipe:write(request)
    pipe:read_start(function(_, data)
      if data then answer = answer .. data else done = true end
    end)
  end)
  vim.wait(2147483647, function() return done end, 50)
  pipe:close()
  if answer == "" then return nil, "delegation unavailable or cancelled" end
  local r = vim.json.decode(answer)
  if not r.results then return nil, r.error end
  local lines, failed = {}, false
  for i, item in ipairs(r.results) do
    local prefix = #r.results == 1 and "" or ("%d. %s"):format(i, item.error and "failed: " or "")
    lines[i] = prefix .. clip(item.error or item.text, math.floor(4000 / #r.results))
    if item.error then failed = true end
  end
  local text = table.concat(lines, "\n")
  if failed then return nil, text end
  return text
end

-- the repo tools only read: clients may run them unasked
local READ = { readOnlyHint = true, destructiveHint = false, idempotentHint = true, openWorldHint = false }
local function schema(props, required)
  return { type = "object", properties = props, required = required, additionalProperties = false }
end
local PART = { task = { type = "string", description = "self-contained instructions; sees your files, not your chat" },
  edit = { type = "boolean", description = "true to apply changes to your worktree; default read-only" },
  difficulty = { type = "string", enum = { "easy", "medium", "hard" } } }
local SEARCH_PATH = { type = "string", description = "paths, globs, or file:a-b (space-separated)" }
local CODE = { type = "boolean", description = "skip docs" }
local NAMES = { type = "string", description = "space-separated names (foo.bar narrows)" }
local TOOLS = { -- resent every turn, so keep schemas terse (contract.lua gives usage rules)
  { name = "delegate", fn = "delegate", arg = "task", whole = true, git = true,
    description = "For work with thousands of lines to read in independent shares; less is cheaper done yourself. Send tasks together: independent parts run in parallel; after waits for earlier changes. Sepal chooses agents by difficulty. Returns brief results in order. For one part use task instead of tasks.",
    inputSchema = schema(vim.tbl_extend("force", PART, { tasks = { type = "array", minItems = 1, maxItems = 16,
      items = schema(vim.tbl_extend("force", PART, { after = { type = "array", items = { type = "integer", minimum = 1 },
        description = "only needed earlier task numbers (1-based)" } }), { "task" }) } })) },
  { name = "outline_file", fn = "outline", arg = "path",
    description = "File outline (whole if <=" .. M.SHORT .. " lines), dir map, or file:a-b line ranges.",
    inputSchema = schema({ path = { type = "string", description = "paths, globs, or file:a-b,c-d (space-separated; quote spaces)" } }, { "path" }) },
  { name = "find_symbol", fn = "symbols", arg = "name", git = true,
    description = "All uses of a symbol (and definition lines) with enclosing fn; use get_definition for source.",
    inputSchema = schema({ name = NAMES, path = SEARCH_PATH, code = CODE }, { "name" }) },
  { name = "get_definition", fn = "definition", arg = "name", git = true,
    description = "Symbol source and callers directly, no find_symbol first.",
    inputSchema = schema({ name = NAMES, path = SEARCH_PATH,
      callers = { type = "boolean", description = "include callers' source and all uses" } }, { "name" }) },
  { name = "search_code", fn = "search", arg = "pattern", git = true, whole = true,
    description = "Regex grep with enclosing fn/heading.",
    inputSchema = schema({ pattern = { type = "string", description = "Perl regex" },
      path = SEARCH_PATH, code = CODE, context = { type = "integer", minimum = 0, maximum = 10, description = "lines around match; saves a read" } }, { "pattern" }) },
  { name = "review_changes", fn = "changes", arg = "path", git = true, edit = true,
    description = "Uncommitted changes by definition and leftover uses of changed/removed symbols.",
    inputSchema = schema({ path = { type = "string", description = "file or dir" },
      base = { type = "string", description = "commit or branch (default HEAD)" } }) },
}

-- the tools this server offers: git's need a repo, $SEPAL_MCP_TOOLS (names, comma-separated) narrows them,
-- $SEPAL_MCP_READONLY=1 drops edit-only tools (review_changes) while preserving small-repo skipping
local repos = {}
local function offered()
  local only = vim.env.SEPAL_MCP_TOOLS and vim.split(vim.env.SEPAL_MCP_TOOLS, "[%s,]+", { trimempty = true })
  local ro = not only and vim.env.SEPAL_MCP_READONLY == "1"
  local repo = repos[M.cwd] or (vim.fs.root(M.cwd, ".git") ~= nil and true or false)
  if repo then repos[M.cwd] = true end
  return vim.tbl_filter(function(t)
    return (repo or not t.git) and (t.name ~= "delegate" or (vim.env.SEPAL_DELEGATE or "") ~= "")
      and (not ro or not t.edit) and (not only or vim.tbl_contains(only, t.name))
  end, TOOLS)
end

-- a repo with too little text for the tools to pay
local is_small
local function small()
  if script and is_small ~= nil then return is_small end
  local r = vim.system({ "git", "ls-files", "-zco", "--exclude-standard" }, { cwd = M.cwd, text = true }):wait()
  if r.code ~= 0 then return false end
  local n = 0
  for p in r.stdout:gmatch("[^%z]+") do
    local file = vim.fs.joinpath(M.cwd, p)
    local st = vim.uv.fs_stat(file)
    local f = st and st.type == "file" and st.size > 0 and io.open(file)
    if f then
      if not (f:read(8000) or ""):find("%z") then n = n + st.size end -- a demo's GIF isn't text to search
      f:close()
    end
    if n > M.SMALL then
      if script then is_small = false end
      return false
    end
  end
  if script then is_small = true end
  return true
end
local function listed()
  if vim.env.SEPAL_MCP_TOOLS or not small() then return offered() end
  return vim.tbl_filter(function(t) return t.name == "delegate" end, offered())
end

-- why args don't fit t's schema, or nil: checked before any work
local function invalid(t, args)
  if args ~= nil and type(args) ~= "table" then return "arguments: an object" end
  local s = t.inputSchema
  for k, v in pairs(args or {}) do
    if not s.properties[k] then return ("unknown argument %s: %s takes %s"):format(k, t.name, table.concat(vim.fn.sort(vim.tbl_keys(s.properties)), ", ")) end
    local kind = s.properties[k].type
    if kind == "array" then
      if type(v) ~= "table" or not vim.islist(v) then return k .. ": an array" end
    elseif kind == "integer" then
      if type(v) ~= "number" or v % 1 ~= 0 then return k .. ": a whole number" end
    elseif type(v) ~= kind then return k .. ": a " .. kind end
  end
  for _, k in ipairs(s.required or {}) do
    if (args or {})[k] == nil then return "missing argument " .. k end
  end
end

M.TOTAL = 300 -- lines of a whole call's answer: past it, the rest of the names or paths are listed
M.BYTES = 24000 -- bytes of a whole call's answer: long lines (minified files) cap it before lines do

-- the server's instructions, naming only the tools it lists
function M.instructions()
  local names = vim.tbl_map(function(t) return t.name end, listed())
  if #names == 0 then return nil end
  local note = ""
  if names[1] == "delegate" then
    table.remove(names, 1)
    note = "Use delegate only for thousands of lines to read in independent shares."
  end
  if #names == 0 then return note end
  return vim.trim(note .. " Repo tools: " .. table.concat(names, ", ") .. ".")
end

-- each tool and item's last answer this session: the same again is a line, not its text (an observation it
-- still has: Lindenbauer et al. 2025, observation masking), and one its edits changed is their diff, when that's
-- under half of it; asked once more, it lost it (compaction): in full
local function again(key, text)
  local was = sent[key]
  if #text < M.SAME then sent[key] = nil; return text end
  sent[key] = { text = text }
  if not was or was.noted then return text end
  local tool, what = key:match("^(%S+) (.*)$")
  if was.text == text then
    sent[key].noted = true
    return ("%s: unchanged since your last %s of it, the same answer: ask again for it in full"):format(what, tool)
  end
  local diff = vim.trim(vim.text.diff(was.text .. "\n", text .. "\n", { ctxlen = 1 }))
  if #diff * 2 > #text then return text end
  sent[key].noted = true
  return ("%s: changed since your last %s of it, that answer's diff: ask again for it in full\n%s"):format(what, tool, diff)
end

-- text without the runs of source lines this session's answers had (a definition in a range it read, a caller it
-- was shown): `again` across tools. The same number and text only, so one an edit moved or changed comes again.
-- And the lines it does show, to add to had once it's sent
local had = {} -- path → line number → its text
local function fold(text)
  local lines, out, new, i = vim.split(text, "\n", { plain = true }), {}, {}, 1
  local function flush(from, l) -- the run of known lines that ends before l
    local n = #out - from
    if n >= M.FOLD then
      for _ = 1, n do out[#out] = nil end
      out[#out + 1] = ("… %d-%d: unchanged since an earlier answer showed you them: ask again for them in full"):format(l - n, l - 1)
    end
  end
  while i <= #lines do
    local head = lines[i]
    local path, first, last = head:match("^(.+):(%d+)%-(%d+)$")
    local short_path, short_n
    if not path then short_path, short_n = head:match("^(.+): (%d+) lines, short: all of it$") end
    out[#out + 1], i = head, i + 1
    if path and exists(path) then
      local old, from = had[path] or {}, #out
      local l = tonumber(first)
      while l <= tonumber(last) and lines[i] and not lines[i]:find("^… %d+ more lines") do
        if old[l] ~= lines[i] then
          flush(from, l)
          out[#out + 1], from = lines[i], #out + 1
          new[#new + 1] = { path, l, lines[i] }
        else out[#out + 1] = lines[i] end
        l, i = l + 1, i + 1
      end
      flush(from, l)
    elseif short_path and exists(short_path) then
      local old, from, stop = had[short_path] or {}, #out, tonumber(short_n)
      local l = 1
      while l <= stop and lines[i] do
        local num, body = lines[i]:match("^(%d+): (.*)$")
        if tonumber(num) ~= l then break end
        if old[l] ~= body then
          flush(from, l)
          out[#out + 1], from = lines[i], #out + 1
          new[#new + 1] = { short_path, l, body }
        else out[#out + 1] = lines[i] end
        l, i = l + 1, i + 1
      end
      flush(from, l)
    end
  end
  return table.concat(out, "\n"), new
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
      return { name = t.name, description = t.description, inputSchema = t.inputSchema,
        annotations = t.name == "delegate" and { readOnlyHint = false, idempotentHint = false } or READ,
        _meta = { ["anthropic/alwaysLoad"] = true } }
    end, listed()) })
  elseif msg.method == "tools/call" then
    for _, t in ipairs(offered()) do
      if t.name == p.name then
        local args = p.arguments or {}
        local bad = invalid(t, args)
        if bad then return ok({ content = { { type = "text", text = bad } }, isError = true }) end
        local a = args[t.arg]
        -- several at once: a model turn costs more than any answer here
        local all = t.whole and { a } or t.arg == "path" and split_paths(a or "") or vim.split(a, "[%s,]+", { trimempty = true })
        if t.arg == "name" then all = vim.list.unique(all) end
        local each = vim.list_slice(all, 1, 8)
        local texts, failed, used, bytes, left = {}, 0, 0, 0, vim.list_slice(all, 9) -- past 8: named, not dropped
        if t.arg == "name" and #each > 1 then
          local words = {}
          for _, x in ipairs(each) do words[#words + 1] = word_of(x) end
          ahead = #words > 0 and git_grep(vim.list.unique(words), t.fn == "symbols" and args.path) or nil
        end
        local list, answers, add_had = #each > 0 and each or { "" }, {}, {}
        call_files = {}
        for i, x in ipairs(list) do
          local done, text, err = pcall(M[t.fn], x, args, #list)
          if not done then text, err = nil, tostring(text) end
          if t.fn == "symbols" and #list > 1 and text then
            if answers[text] then text = x .. ": same as " .. answers[text] else answers[text] = x end
          end
          local key = ("%s %s%s"):format(t.name, x == "" and "." or x, t.arg ~= "path" and args.path and " in " .. args.path or "") .. (args.callers and " with callers" or "")
            .. (args.code and " without docs" or "") .. (args.context and " with context " .. args.context or "") .. (args.base and " since " .. args.base or "")
          local was = sent[key]
          local new = {}
          if text and t.name ~= "delegate" then
            local full = text
            text = again(key, full)
            if text == full and (t.fn == "outline" or t.fn == "definition") then
              local folded
              folded, new = fold(full)
              if folded ~= full and sent[key] and not was then text, sent[key].noted = folded, true end -- asked again: in full
            end
          end
          local body = text or err or ""
          if t.name == "find_symbol" and #list > 1 and (vim.startswith(body, "defined:") or vim.startswith(body, "used (")) then body = x .. ":\n" .. body end
          local n = select(2, body:gsub("\n", "")) + 1
          failed = failed + (text and 0 or 1)
          if i > 1 and (used + 1 + n > M.TOTAL or bytes + #body > M.BYTES - 500) then -- the first item always shows
            sent[key] = was -- not shown: asked again, it's no repeat
            left = vim.list_extend(vim.list_slice(list, i), left)
            break
          end
          for _, item in ipairs(new) do add_had[#add_had + 1] = item end
          texts[#texts + 1] = body
          bytes = bytes + #body + 2
          used = used + (i > 1 and 1 or 0) + n
        end
        ahead, call_files = nil, nil
        if #left > 0 then texts[#texts + 1] = "… the answer is full: ask again for: " .. table.concat(left, " ") end
        local text = table.concat(texts, "\n\n")
        if #text > M.BYTES then
          local n = M.BYTES
          while text:byte(n + 1) and text:byte(n + 1) >= 0x80 and text:byte(n + 1) < 0xC0 do n = n - 1 end -- whole characters
          text = text:sub(1, n) .. ("\n… cut at %d bytes: ask for fewer names or paths, or read the lines"):format(n)
        else
          for _, item in ipairs(add_had) do had[item[1]] = had[item[1]] or {}; had[item[1]][item[2]] = item[3] end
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
    local reply
    if ok and type(msg) == "table" then -- a bug here answers as an error: the session keeps its tools
      local done, r = pcall(M.handle, msg)
      reply = done and r or not done and msg.id ~= nil and { jsonrpc = "2.0", id = msg.id, error = { code = -32603, message = tostring(r) } }
    end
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
