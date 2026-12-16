-- sepal.transport.mcp — an MCP server (stdio, a JSON object per line) sepal gives every ACP session
-- (session/new's mcpServers): tools whose answers are a fraction of what the agent would read
-- otherwise. outline: a file's definitions (treesitter), to read only the part it needs. symbols:
-- where a name is defined and used, definitions first. Run as `nvim --clean -l mcp.lua <cwd>`, its
-- process the agent's: it blocks on purpose. $SEPAL_RTP: your 'runtimepath', for its parsers.

local M = {}
M.MAX = 60 -- lines of an answer: past it, a count of the rest

local script = arg and arg[0] and arg[0]:match("mcp%.lua$")
M.cwd = script and arg[1] or vim.uv.cwd()

local function cut(s, n)
  s = vim.trim(s)
  return #s > n and s:sub(1, n - 1) .. "…" or s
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

function M.outline(path)
  local file = path:sub(1, 1) == "/" and path or vim.fs.joinpath(M.cwd, path)
  local f = io.open(file)
  if not f then return nil, "no such file: " .. path end
  local src = f:read("a")
  f:close()
  local lang = vim.treesitter.language.get_lang(vim.filetype.match({ filename = file, contents = vim.split(src, "\n", { plain = true }) }) or "")
  local ok, parser = pcall(vim.treesitter.get_string_parser, src, lang or "")
  if not lang or not ok or not parser then return nil, "no treesitter parser for " .. path .. ": read it instead" end
  local lines = vim.split(src, "\n", { plain = true })
  if lines[#lines] == "" then lines[#lines] = nil end
  local out, seen = {}, {}
  local function walk(node, depth)
    for child in node:iter_children() do
      local d = depth
      if child:named() and definition(child:type()) then
        local row = child:start()
        if not seen[row] then
          seen[row] = true
          out[#out + 1] = ("%s%d: %s"):format(("  "):rep(depth), row + 1, cut(lines[row + 1] or "", 120))
        end
        d = depth + 1
      end
      if d < 2 then walk(child, d) end
    end
  end
  walk(parser:parse()[1]:root(), 0)
  if #out == 0 then return ("%s: %d lines, no definitions found: read it"):format(path, #lines) end
  return ("%s: %d lines\n"):format(path, #lines) .. capped(out, "definitions")
end

-- a line that defines name: a keyword before it, or name = / name: at its start
local DEFINES = { "function", "def", "class", "fn", "func", "struct", "type", "interface", "enum", "trait", "impl",
  "local", "const", "let", "var", "module", "macro" }
local function defines(text, name)
  local e = vim.pesc(name)
  for _, k in ipairs(DEFINES) do
    if text:find("%f[%w_]" .. k .. "%f[^%w_][%w_%s.:*&]-%f[%w_]" .. e .. "%f[^%w_]") then return true end
  end
  return text:find("^%s*[%w_.:]-%f[%w_]" .. e .. "%f[^%w_]%s*[=:]") ~= nil
end

function M.symbols(name)
  if not name:match("^[%w_.:$-]+$") then return nil, "a name: letters, digits, _ . : $ -" end
  local word = name:match("[%w_$-]+$") -- M.foo: foo
  local r = vim.system({ "git", "grep", "-n", "-I", "-w", "--full-name", "-e", word }, { cwd = M.cwd, text = true }):wait()
  if r.code > 1 then return nil, vim.trim(r.stderr or "git grep failed") end
  local defs, uses = {}, {}
  for l in (r.stdout or ""):gmatch("[^\n]+") do
    local p, n, text = l:match("^(.-):(%d+):(.*)$")
    if p then
      local row = ("%s:%s: %s"):format(p, n, cut(text, 160))
      if defines(text, word) then defs[#defs + 1] = row else uses[#uses + 1] = row end
    end
  end
  if #defs + #uses == 0 then return word .. ": not found in tracked files" end
  local out = {}
  if #defs > 0 then out[#out + 1] = "defined:"; vim.list_extend(out, defs) end
  if #uses > 0 then out[#out + 1] = ("used (%d):"):format(#uses); vim.list_extend(out, uses) end
  return capped(out, "lines (narrow it with your grep)")
end

local TOOLS = {
  { name = "outline", fn = M.outline, arg = "path",
    description = "A file's functions, classes and methods with their line numbers, nested, without their bodies."
      .. " Use it before reading a long file, then read only the lines you need.",
    inputSchema = { type = "object", properties = { path = { type = "string", description = "relative to the repo" } }, required = { "path" } } },
  { name = "symbols", fn = M.symbols, arg = "name",
    description = "Where a name (function, variable, type) is defined and used in the repo's tracked files: definitions"
      .. " first, then each use as path:line: text. One call instead of a grep and opening files to find the definition.",
    inputSchema = { type = "object", properties = { name = { type = "string" } }, required = { "name" } } },
}

-- an answer to msg, or nil for a notification
function M.handle(msg)
  if msg.id == nil then return nil end
  local function ok(result) return { jsonrpc = "2.0", id = msg.id, result = result } end
  local p = type(msg.params) == "table" and msg.params or {}
  if msg.method == "initialize" then
    return ok({ protocolVersion = p.protocolVersion or "2025-06-18", capabilities = { tools = vim.empty_dict() },
      serverInfo = { name = "sepal", version = "1" },
      instructions = "outline a long file before reading it whole; symbols finds where a name is defined and used." })
  elseif msg.method == "tools/list" then
    return ok({ tools = vim.tbl_map(function(t) return { name = t.name, description = t.description, inputSchema = t.inputSchema } end, TOOLS) })
  elseif msg.method == "tools/call" then
    for _, t in ipairs(TOOLS) do
      if t.name == p.name then
        local a = type(p.arguments) == "table" and p.arguments[t.arg]
        local done, text, err = pcall(t.fn, type(a) == "string" and a or "")
        if not done then text, err = nil, tostring(text) end
        return ok({ content = { { type = "text", text = text or err } }, isError = text == nil })
      end
    end
    return { jsonrpc = "2.0", id = msg.id, error = { code = -32602, message = "no such tool: " .. tostring(p.name) } }
  elseif msg.method == "ping" then return ok(vim.empty_dict()) end
  return { jsonrpc = "2.0", id = msg.id, error = { code = -32601, message = "sepal doesn't offer " .. tostring(msg.method) } }
end

if script then -- run as the server, not required
  if vim.env.SEPAL_RTP then vim.o.runtimepath = vim.env.SEPAL_RTP end
  local stdin, stdout = io.stdin, io.stdout
  for line in stdin:lines() do
    local ok, msg = pcall(vim.json.decode, line, { luanil = { object = true, array = true } })
    local reply = ok and type(msg) == "table" and M.handle(msg)
    if reply then
      stdout:write(vim.json.encode(reply), "\n")
      stdout:flush()
    end
  end
end

return M
