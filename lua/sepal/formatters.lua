-- sepal.formatters — what formats a task's changed files (session.lua's format step): the format option, else
-- the repo's Format files command (auto: each tool on its language). Read from your work tree, never the
-- task's worktree: an agent can't pick what sepal runs.

local M = {}

local function set(s) local out = {}; for x in s:gmatch("%S+") do out[x] = true end return out end
local WEB = "js jsx mjs cjs ts tsx mts cts vue css json jsonc graphql"
local PRETTIER, BIOME = set(WEB .. " scss less html md mdx yaml yml svelte astro"), set(WEB)
local PY, LUA, GO, RUST, C = set("py pyi"), set("lua"), set("go"), set("rs"), set("c h cc cpp cxx hh hpp hxx")

-- Suggest only installed tools, preferring the version pinned by the repo.
function M.detect(root)
  local has, out = {}, {}
  for name in vim.fs.dir(root) do has[name] = true end
  local function text(name)
    local f = has[name] and io.open(vim.fs.joinpath(root, name))
    if not f then return "" end
    local s = f:read("a")
    f:close()
    return "\n" .. (s or "")
  end
  local function add(tool, args, exts)
    for _, dir in ipairs({ "node_modules/.bin", ".venv/bin", "venv/bin" }) do -- the version the repo pins
      local p = has[dir:match("^[^/]+")] and vim.fs.joinpath(root, dir, tool)
      if p and vim.fn.executable(p) == 1 then
        out[#out + 1] = { name = tool, cmd = vim.fn.shellescape(p) .. args, exts = exts }
        return
      end
    end
    if vim.fn.executable(tool) == 1 then out[#out + 1] = { name = tool, cmd = tool .. args, exts = exts } end
  end
  if has["stylua.toml"] or has[".stylua.toml"] then add("stylua", "", LUA) end
  local ok, pkg = pcall(vim.json.decode, text("package.json"))
  local prettier = ok and type(pkg) == "table" and pkg.prettier ~= nil
  for name in pairs(has) do prettier = prettier or name:find("^%.prettierrc") ~= nil or name:find("^prettier%.config%.") ~= nil end
  if has["biome.json"] or has["biome.jsonc"] then add("biome", " format --write --no-errors-on-unmatched", BIOME)
  elseif prettier then add("prettier", " --write --ignore-unknown", PRETTIER) end
  local py = text("pyproject.toml")
  if py:find("\n%[tool%.black%]") then add("black", " -q", PY)
  elseif py:find("\n%[tool%.ruff%.format%]") or (text("ruff.toml") .. text(".ruff.toml")):find("\n%[format%]") then
    add("ruff", " format --force-exclude", PY)
  end
  if has["go.mod"] then add("gofmt", " -w", GO) end
  if has["Cargo.toml"] and vim.fn.executable("rustfmt") == 1 then
    -- through stdin: given a file, rustfmt formats the modules it declares too, which the task didn't touch
    out[#out + 1] = { name = "rustfmt", exts = RUST, cmd = ([[f() { for x; do [ -s "$x" ] && o=$(rustfmt --edition %s < "$x") && printf '%%s\n' "$o" > "$x"; done; }; f]])
      :format(text("Cargo.toml"):match('\n%s*edition%s*=%s*"(%d+)"') or "2021") }
  end
  if has[".clang-format"] or has["_clang-format"] then add("clang-format", " -i", C) end
  return out
end

-- cmd is a shell command its files are added to, exts the extensions it gets (nil: every file)
function M.list(root)
  local cmd = require("sepal").config().format
  if cmd == nil then
    cmd = require("sepal.project").command(root, "Format files")
    if cmd == "auto" then return M.detect(root) end
  end
  return cmd and { { name = cmd, cmd = cmd } } or {}
end

-- those of paths that f formats
function M.of(f, paths)
  if not f.exts then return paths end
  return vim.tbl_filter(function(p) return f.exts[(p:match("%.([^./]+)$") or ""):lower()] end, paths)
end

-- as shown: "stylua, gofmt", nil when there's none
function M.names(list)
  return list[1] and table.concat(vim.tbl_map(function(f) return f.name end, list), ", ") or nil
end

return M
