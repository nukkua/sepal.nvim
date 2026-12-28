-- sepal.project — the two commands a repo declares. :SepalConfig suggests missing ones;
-- only :w puts them in AGENTS.md, where both sepal and the agent can read them.
local M = {}
local api = vim.api
local NS = api.nvim_create_namespace("sepal.config")

local function read(path)
  if (vim.uv.fs_stat(path) or {}).type ~= "file" then return {} end
  local ok, lines = pcall(vim.fn.readfile, path)
  return ok and lines or {}
end

-- Keep the bullet, spelling, and any instructions around the first inline command.
local function field(lines, key)
  local pat = "^([ \t%-%*]*" .. (key == "Tests" and "Tests?" or key) .. ":[^`]*`)([^`]+)(`.*)$"
  for i, line in ipairs(lines) do
    local before, cmd, after = line:match(pat)
    if cmd then return cmd, i, before, after end
  end
end

local function configured(root, key, lines)
  local cmd = field(lines or read(vim.fs.joinpath(root, "AGENTS.md")), key)
  if cmd then return cmd, "AGENTS.md" end
  return field(read(vim.fs.joinpath(root, "CLAUDE.md")), key), "CLAUDE.md"
end

function M.command(root, key)
  local cmd, source = configured(root, key)
  if cmd and cmd ~= "off" then return cmd, source end
  return nil
end

local function suggest_check(root)
  local function at(name) return table.concat(read(vim.fs.joinpath(root, name)), "\n") end
  if ("\n" .. at("Makefile")):match("\ntest:") then return "make test" end
  local ok, pkg = pcall(vim.json.decode, at("package.json"))
  local t = ok and type(pkg) == "table" and type(pkg.scripts) == "table" and pkg.scripts.test
  if type(t) == "string" and not t:match("no test specified") then return "npm test" end
  if vim.uv.fs_stat(vim.fs.joinpath(root, "Cargo.toml")) then return "cargo test" end
  if vim.uv.fs_stat(vim.fs.joinpath(root, "go.mod")) then return "go test ./..." end
  if vim.uv.fs_stat(vim.fs.joinpath(root, "pytest.ini")) or at("pyproject.toml"):match("%[tool%.pytest") then return "pytest" end
end

local function update(buf, key, value)
  local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
  local old, i, before, after = field(lines, key)
  if value == "" then value = "off" end
  if old == value then return end
  if i then
    api.nvim_buf_set_lines(buf, i - 1, i, false, { before .. value .. after })
  else
    local start = #lines == 1 and lines[1] == "" and 0 or -1
    api.nvim_buf_set_lines(buf, start, -1, false, { "- " .. key .. ": `" .. value .. "`" })
  end
end

-- Use a normal file buffer for the write (encoding, line endings, backups). Never
-- write someone else's unsaved edits or apply a stale form over a newer file.
local function save(b, path, original)
  local form = api.nvim_buf_get_lines(b, 0, -1, false)
  local fmt = form[1]:match("^Format:%s*([^`%c]-)%s*$")
  local check = (form[2] or ""):match("^Done when:%s*([^`%c]-)%s*$")
  if #form ~= 2 or not fmt or not check then error("Expected Format: and Done when: (one line each, no backticks)", 0) end
  local st, _, code = vim.uv.fs_lstat(path)
  if st and (st.type ~= "file" or vim.fn.filereadable(path) == 0) or not st and code ~= "ENOENT" then error("Cannot safely write " .. path, 0) end
  local buf = vim.fn.bufadd(path)
  vim.fn.bufload(buf)
  local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
  if vim.bo[buf].modified or not vim.deep_equal(original, read(path)) or not vim.deep_equal(lines, #original == 0 and { "" } or original) then
    error("AGENTS.md changed: save or reload it and reopen :SepalConfig", 0)
  end
  if vim.bo[buf].readonly then error("AGENTS.md is read-only", 0) end
  update(buf, "Format files", fmt)
  update(buf, "Tests", check)
  if vim.bo[buf].modified then api.nvim_buf_call(buf, function() vim.cmd("silent write") end) end
  vim.bo[b].modified = false
  return api.nvim_buf_get_lines(buf, 0, -1, false)
end

function M.open()
  local root = vim.fs.root(vim.fn.getcwd(), ".git")
  if not root then return require("sepal").notify("not in a git repository", vim.log.levels.WARN) end
  local path = vim.fs.joinpath(root, "AGENTS.md")
  local name = "sepal://config" .. root
  local b = vim.fn.bufnr(name)
  if b ~= -1 and api.nvim_buf_get_name(b) == name then return api.nvim_set_current_win(vim.fn.win_findbuf(b)[1]) end
  local original = read(path)
  local tools = require("sepal.formatters")
  local names = tools.names(tools.detect(root))
  local fmt = configured(root, "Format files", original) or (names and "auto") or ""
  local check = configured(root, "Tests", original) or suggest_check(root) or ""
  b = api.nvim_create_buf(false, true)
  vim.bo[b].buftype, vim.bo[b].bufhidden, vim.bo[b].filetype = "acwrite", "wipe", "sepal-config"
  api.nvim_buf_set_name(b, name)
  api.nvim_buf_set_lines(b, 0, -1, false, { "Format: " .. fmt, "Done when: " .. check })
  vim.bo[b].modified = false
  local help = {
    { { ":w saves to AGENTS.md  ·  empty or off disables  ·  q closes", "SepalDim" } },
    { { "Format gets changed files as arguments" .. (names and "  ·  auto: " .. names .. " by file type" or ""), "SepalDim" } },
  }
  local opts = require("sepal").config()
  if opts.format ~= nil or opts.check then
    help[#help + 1] = { { "Global options take priority:" .. (opts.format ~= nil and " format" or "") .. (opts.check and " check" or ""), "SepalWarn" } }
  end
  api.nvim_buf_set_extmark(b, NS, 1, 0, { virt_lines = help })
  api.nvim_create_autocmd("BufWriteCmd", { buffer = b, callback = function() original = save(b, path, original) end })
  vim.keymap.set("n", "q", function() require("sepal").close() end, { buffer = b, nowait = true, desc = "Close repo config" })
  api.nvim_open_win(b, true, { split = "above", win = 0, height = 3 + #help })
end

return M
