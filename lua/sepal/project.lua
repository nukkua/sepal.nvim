-- sepal.project — the two commands a repo declares in AGENTS.md (or CLAUDE.md): Format files and Tests.
local M = {}

local function read(path)
  if (vim.uv.fs_stat(path) or {}).type ~= "file" then return {} end
  local ok, lines = pcall(vim.fn.readfile, path)
  return ok and lines or {}
end

local function field(lines, key)
  local pat = "^[ \t%-%*]*" .. (key == "Tests" and "Tests?" or key) .. ":[^`]*`([^`]+)`"
  for _, line in ipairs(lines) do
    local cmd = line:match(pat)
    if cmd then return cmd end
  end
end

function M.command(root, key)
  local cmd = field(read(vim.fs.joinpath(root, "AGENTS.md")), key)
  if cmd then return cmd ~= "off" and cmd or nil, "AGENTS.md" end
  cmd = field(read(vim.fs.joinpath(root, "CLAUDE.md")), key)
  if cmd then return cmd ~= "off" and cmd or nil, "CLAUDE.md" end
  return nil
end

return M
