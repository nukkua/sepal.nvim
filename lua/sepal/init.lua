-- sepal — delegate, verify, land. You write a task next to your code; the agent works on it alone
-- in a git worktree (so your files never change under you), sepal runs the task's check itself
-- (`Done when:`), and the result lands in your work tree as unstaged changes, reviewed with the git
-- tools you already use. You hear about it when it's landed or when something needs you;
-- :Sepal inbox lists every task. See sepal.agent for a task's life, sepal.git for the git side.

local M = {}


local C = {
  cmd = { "claude-agent-acp" }, -- the agent: an ACP adapter's argv (Claude's by default), run in each task's worktree
  check = nil,         -- the check for tasks without a `Done when:` line, e.g. "make test"; nil: no check
  format = nil,        -- what formats the files each agent's turn changed, before the check; nil: the formatters the repo declares (sepal.formatters), each on its language's files; a shell command: it, on every file (added after it), in every repo; false: none. A file that wasn't formatted before the task is left alone
  retries = 1,         -- when the check fails, the agent gets its output and this many more tries
  tournament = nil,    -- models for a best of n, { "opus", "sonnet" }: <c-c><c-n> in a feat runs it on each, and a failed check runs one in place of the retry; of those that pass, the fewest hunks the check passes without win, then the fewest changed lines (nil: <c-c><c-n> runs on your agents' models)
  escalate = nil,      -- a model (or an agents entry's key or name) a feat whose check still fails after its retries runs on once, from a fresh worktree, instead of failing; with it set a failed check never runs a best of n
  land = "auto",       -- "auto": a task that passes lands by itself; "manual": it waits in the inbox for L
  prepare = nil,       -- shell command run in each new worktree before the agent, $SEPAL_ROOT is your repo
  worktrees = vim.fs.joinpath(vim.fn.stdpath("state"), "sepal"), -- where worktrees and the inbox live
  task_sharpen = nil,  -- argv: sepal's prompt on stdin -> finished task on stdout; <c-c><c-s> in a task runs it
  max_running = 3,     -- tasks running at once, the rest wait in a queue; nil: no limit
  timeout = nil,       -- minutes an agent's turn may run before sepal stops it (what it did is kept); a feat's agent is told; nil: no limit
  budget = nil,        -- US dollars an agent's turn may spend before sepal stops it (when it reports its cost); nil: no limit
  models = {},         -- task kind -> its model id: implement (nil: the agent's default), btw, guide, orchestrate (the swarm planner), verify (v on a swarm, by itself once it lands; nil: only on v, the planner's; v on a ready or landed task uses it, nil: asks)
  agents = nil,        -- the agents :Sepal task asks you to pick from, { cmd = { "pi-acp" }, model = "devin/fusion", name = "pi", key = "p" }; nil: cmd.
                       -- transport = "acp" (default: any ACP adapter) or "term" (any CLI in a terminal), see sepal.transport
  permissions = "worktree", -- an ACP agent's permission requests: "worktree" allows those inside the task's worktree, asks the rest; "ask"; "allow"
  panel_width = 46,    -- :Sepal panel's width: columns (46), a share of the editor's ("30%" or 0.3)
  sakura = true,       -- blossom pinks for sepal's accents; false: only your colorscheme's colors
  diff_ribbons = true, -- add a ribbon gutter to task review when diff-ribbons.nvim is installed
  highlights = {},     -- Sepal* group -> nvim_set_hl spec, over everything else: { SepalOk = { fg = "#a3be8c" } }
  icons = {},          -- inbox status -> icon: { landed = "✔", running = "~" }
  skills = {},         -- name -> a SKILL.md path or its text, over ~/.claude/skills and ~/.pi/agent/skills; /name in a task makes the agent use it: { how = "~/.claude/skills/how/SKILL.md" }
}
local MODELS = { btw = "sonnet" } -- a question needs no top-tier model
C.models = vim.tbl_extend("force", {}, MODELS)
local highlight -- below
-- a config from before transports ran claude and pi in a terminal, with their own flags: now
-- they run through their ACP adapters (an entry with a transport is left as it is); agy is Antigravity's CLI, its own adapter
local ADAPTERS = { claude = { "claude-agent-acp" }, pi = { "pi-acp" }, agy = { "agy", "acp" } }
local function migrate_cmd(c)
  local c1 = type(c) == "table" and c[1] or c
  local to = type(c1) == "string" and ADAPTERS[vim.fs.basename(c1)]
  if not to or (to[2] and type(c) == "table" and c[2] == to[2]) then return c end
  return vim.deepcopy(to)
end
function M._migrate(a)
  if type(a) ~= "table" or (a.transport and a.transport ~= "acp") then return a end
  local c = a.transport and a.cmd or migrate_cmd(a.cmd)
  -- agy runs feats in its auto mode, so it never asks to be approved
  if type(c) == "table" and type(c[1]) == "string" and vim.fs.basename(c[1]) == "agy" and c[2] == "acp" and not a.mode then
    a = vim.tbl_extend("force", a, { cmd = c, mode = "auto" })
  end
  if a.transport or c == a.cmd then return a end
  a = vim.tbl_extend("force", a, { cmd = c })
  -- claude's --permission-mode and --effort carry over as the adapter's mode and effort option
  local args, effort = type(a.args) == "table" and a.args or {}, a.effort
  for i, x in ipairs(args) do
    if x == "--permission-mode" and not a.mode then a.mode = args[i + 1] end
    if x == "--effort" then effort = args[i + 1] end
  end
  if c[1] == "claude-agent-acp" and effort then a.options = vim.tbl_extend("keep", a.options or {}, { effort = effort }) end
  a.args, a.effort = nil, nil
  return a
end
function M.setup(opts)
  local sakura, hl = C.sakura, C.highlights
  C = vim.tbl_extend("force", C, opts or {})
  C.models = vim.tbl_extend("force", MODELS, (opts or {}).models or {}) -- models = { implement = "opus" } keeps btw's
  -- agents.json (:Sepal models saved it) wins over the agents option; delete it to go back
  local aj = io.open(vim.fs.joinpath(C.worktrees, "agents.json"))
  if aj then
    local ok, data = pcall(vim.json.decode, aj:read("a"))
    aj:close()
    if ok and type(data) == "table" then C.agents = data end
  end
  C.cmd = migrate_cmd(C.cmd)
  if type(C.agents) == "table" then C.agents = vim.tbl_map(M._migrate, C.agents) end
  -- loading sepal set the colors already: again only when they're asked to change
  if C.sakura ~= sakura or not vim.deep_equal(C.highlights, hl) then highlight() end
end
function M.config() return C end

-- The planner rates the work, never names an executable. No scale: the caller keeps its agent.
function M.delegate_agent(difficulty)
  local scale = C.models.delegate
  if not scale then return end
  if type(scale) ~= "table" then return nil, "models.delegate must map difficulty to agents" end
  local name = scale[difficulty or "easy"] or scale.easy
  for _, a in ipairs(C.agents or {}) do
    if name and (a.key == name or a.name == name or a.model == name) then return a end
  end
  return nil, "no agent configured for models.delegate." .. (difficulty or "easy")
end

-- the models a swarm's tasks are picked from (m in the inbox too): your agents' (agents option), in order
function M.plan_models()
  local out = {}
  for _, a in ipairs(type(C.agents) == "table" and C.agents or {}) do
    if type(a.model) == "string" and a.model ~= "" and not vim.tbl_contains(out, a.model) then out[#out + 1] = a.model end
  end
  return out
end

-- sepal's colors are its own groups, linked to your colorscheme's by default: a colorscheme (or
-- :hi) that sets a Sepal* group wins over the links and over sakura; the highlights option wins over all
local LINKS = { SepalTitle = "Title", SepalAccent = "Special", SepalInfo = "DiagnosticInfo", SepalOk = false,
  SepalWarn = false, SepalError = false, SepalDim = "Comment", SepalAdded = "Added",
  SepalRemoved = "Removed", SepalInboxFolded = false, SepalReady = false, SepalPanelTitle = "@markup.strong",
  SepalClaude = false, SepalOpenai = false, SepalDeepseek = false, SepalShimmer = "SepalPanelTitle" }
-- groups with a color of their own instead of a link, whatever the theme or sakura: { on dark, on light }.
-- The states (✔ landed, ● ready for you, ✘ failed, ▲ needs you) must read as green, blue, red and amber everywhere
local FG = { SepalClaude = { "#d97757", "#d97757" }, SepalOpenai = { "#3fc59a", "#10a37f" }, SepalDeepseek = { "#6d8bff", "#4d6bfe" },
  SepalOk = { "#7ed491", "#1e8e3e" },
  SepalError = { "#f2777a", "#d32f2f" }, SepalWarn = { "#f0c674", "#b26a00" },
  SepalReady = { "#7aa6da", "#1565c0" } }
-- sakura: { on a dark background, on a light one }
local SAKURA = { SepalTitle = { "#ffb6c1", "#c2185b", bold = true }, SepalAccent = { "#ffb6c1", "#d81b60" },
  SepalInfo = { "#c49aa6", "#ad1457" }, SepalShimmer = { "#fff0f5", "#880e4f", bold = true } }
-- what sepal set each group to: a group that's empty or still sepal's is redefined, one your
-- colorscheme (or :hi) set is left alone, so setup() after :colorscheme doesn't undo it
local mine = {}
highlight = function()
  for name, link in pairs(LINKS) do
    local cur = vim.api.nvim_get_hl(0, { name = name })
    if vim.tbl_isempty(cur) or vim.deep_equal(cur, mine[name]) then
      local s = C.sakura and SAKURA[name] or FG[name]
      vim.api.nvim_set_hl(0, name, s and { fg = s[vim.o.background == "light" and 2 or 1], bold = s.bold } or { link = link or nil })
      mine[name] = vim.api.nvim_get_hl(0, { name = name })
    end
  end
  for name, spec in pairs(C.highlights or {}) do vim.api.nvim_set_hl(0, name, spec) end
end
highlight()
-- :colorscheme clears every group; a new background wants sakura's pinks for it
vim.api.nvim_create_autocmd("ColorScheme", { group = vim.api.nvim_create_augroup("sepal.hl", {}), callback = function() highlight() end })
vim.api.nvim_create_autocmd("OptionSet", { group = "sepal.hl", pattern = "background", callback = function() highlight() end })

-- a status's icon in the inbox: the icons option, else def
function M.icon(status, def) return (C.icons or {})[status] or def end

-- for your statusline: "✻2 ●1 ▲1" (running by their model's logo, ready to land, needs you) for the repo you're in, "" when
-- none. Cheap, it reads what's loaded; User SepalChanged fires (and the statusline redraws) when it moves
local loading = {} -- cwd -> true: its inbox is being loaded, once
local status_cwd, status_ver = {}, nil
local STATUS_PARTS = { { "running", "~" }, { "ready", "●" }, { "needs", "▲" } }
local function status_root(cwd, inbox) -- the repo cwd is in, from what's loaded
  local ver = inbox and inbox.roots_ver()
  if status_ver ~= ver then status_cwd, status_ver = {}, ver end
  local root = status_cwd[cwd]
  if not inbox then root = nil
  elseif root == nil then
    for r in pairs(inbox.cache) do
      if (cwd == r or vim.startswith(cwd, r .. "/")) and (not root or #r > #root) then root = r end
    end
    status_cwd[cwd] = root or false
  elseif root == false then root = nil end
  return root
end

-- the same counts for a statline of your own: nil until the inbox is loaded
function M.status_counts()
  local inbox = package.loaded["sepal.inbox"]
  local root = inbox and status_root(vim.fn.getcwd(), inbox)
  if not root then return nil end
  local n1, n2, n3 = inbox.counts_raw(root)
  return { running = n1, ready = n2, needs = n3 }
end

function M.status()
  -- the statusline draws before sepal's inbox is loaded: loading it (and git) waits until after the draw
  local cwd, inbox = vim.fn.getcwd(), package.loaded["sepal.inbox"]
  local root, c = status_root(cwd, inbox), M.status_counts()
  if not root then
    -- not loaded yet (a restart): find it outside the statusline, which can't run git
    if not loading[cwd] then
      loading[cwd] = true
      vim.schedule(function()
        require("sepal.git").root_bg(cwd, function(r)
          if r then local i = require("sepal.inbox"); i.list(r); i.render() end
        end)
      end)
    end
    return ""
  end
  local n1, n2, n3 = c.running, c.ready, c.needs
  if n1 == 0 and n2 == 0 and n3 == 0 then return "" end
  local out, by = {}, {}
  -- running ones by their model's logo ("✻2 ֎1"), "~" until it's known
  for _, e in ipairs(n1 > 0 and inbox.cache[root] or {}) do
    if inbox.COUNTS[e.status] == 1 then
      local l = e.model and require("sepal.panel").logo(e.model) or "◇"
      if l == "◇" then l = M.icon("running", "~") end
      if not by[l] then by[l] = 0; out[#out + 1] = l end
      by[l] = by[l] + 1
    end
  end
  for i, l in ipairs(out) do out[i] = l .. by[l] end
  for i = 2, 3 do
    local n = i == 2 and n2 or n3
    if n > 0 then out[#out + 1] = M.icon(STATUS_PARTS[i][1], STATUS_PARTS[i][2]) .. n end
  end
  return table.concat(out, " ")
end

-- every message is "what happened", shown under "sepal".
-- info goes to fidget if installed (corner, fades out); warnings/errors stay in vim.notify so they're not missed.
-- with the builtin vim.notify they're echoed with a colored icon; a notifier plugin gets plain text
-- o.icon: { text, hl } instead of the level's; o.key, o.ttl: fidget's (same key replaces, ttl in seconds)
local ICON = { [vim.log.levels.ERROR] = { "✘", "SepalError" }, [vim.log.levels.WARN] = { "▲", "SepalWarn" } }
local missing = {} -- module -> true when require failed; a changed runtimepath tries it again
local function optional(name)
  local m = package.loaded[name]
  if m ~= nil then return m end
  if missing[name] then return nil end
  local ok, mod = pcall(require, name)
  if ok then missing[name] = nil; return mod end
  missing[name] = true
end
M._optional = optional
vim.api.nvim_create_autocmd("OptionSet", { group = "sepal.hl", pattern = "runtimepath", callback = function() missing = {} end })
-- while you're in the agent (or a chat) they wait, shown once you leave it
local held = {}
-- nvim has the terminal's focus: FocusLost/FocusGained (a terminal that doesn't report focus: always)
local focused = true
vim.api.nvim_create_autocmd({ "FocusLost", "FocusGained" }, { group = vim.api.nvim_create_augroup("sepal.focus", {}),
  callback = function(ev) focused = ev.event == "FocusGained" end })
-- a warning while you're in another window: a desktop notification too (notify-send, or macOS' osascript)
local function desktop(msg)
  local argv = vim.fn.executable("notify-send") == 1 and { "notify-send", "sepal", msg }
    or vim.fn.executable("osascript") == 1 and { "osascript", "-e", ("display notification %q with title \"sepal\""):format(msg) }
  if argv then pcall(vim.system, argv) end
end
M._focus = function(f) focused = f end -- tests

function M.notify(msg, lvl, o)
  if not focused and (lvl or 0) >= vim.log.levels.WARN then desktop(msg) end
  if vim.b.sepal_agent then
    held[#held + 1] = { msg, lvl, o }
    if #held == 1 then
      vim.api.nvim_create_autocmd("BufEnter", { callback = function()
        if vim.b.sepal_agent then return end
        local h = held
        held = {}
        for _, n in ipairs(h) do M.notify(n[1], n[2], n[3]) end
        return true
      end })
    end
    return
  end
  lvl, o = lvl or vim.log.levels.INFO, o or {}
  local fidget = optional("fidget")
  if fidget and lvl <= vim.log.levels.INFO then
    return fidget.notify((o.icon and o.icon[1] .. " " or "") .. msg, lvl, { annote = "sepal", key = o.key, ttl = o.ttl })
  end
  if not (debug.getinfo(vim.notify, "S").source or ""):match("^@?vim/") then return vim.notify(msg, lvl, { title = "sepal" }) end
  local icon = o.icon or ICON[lvl] or { "●", "SepalInfo" }
  vim.api.nvim_echo({ { icon[1] .. " ", icon[2] }, { "sepal ", "SepalTitle" }, { msg } }, true, { err = lvl >= vim.log.levels.ERROR })
end

-- fidget spinner while waiting; returns done(msg), update(msg). done(msg) ends it showing msg,
-- done(true) ends it quietly (another notification follows), done() cancels it (a failure, which
-- gets its own warning). Without fidget: no spinner, done(msg) is a plain notification
local function progress(msg)
  local fp = optional("fidget.progress")
  if not fp then return function(final) if type(final) == "string" then M.notify(final) end end, function() end end
  local h = fp.handle.create({ title = "sepal", message = msg, lsp_client = { name = "sepal" } })
  return function(final)
    if not final then return h:cancel() end
    if type(final) == "string" then h.message = final end
    h:finish()
  end, function(m) h:report({ message = m }) end
end

M.progress = progress

-- in the agent (or a chat), the inbox, or with the panel open, fidget's window is noise: the panel already shows it.
-- It shows again (with what's current) once you leave
local hid_fidget = false
function M.fidget()
  local panel = package.loaded["sepal.panel"]
  local hide = vim.b.sepal_agent == true or vim.bo.filetype == "sepal-inbox" or (panel ~= nil and panel.shown())
  if hide == hid_fidget then return end -- only flip on a change, so your own suppress() isn't undone
  local n = optional("fidget.notification")
  if n then n.suppress(hide); hid_fidget = hide end
end
local fidget_pending = false
vim.api.nvim_create_autocmd({ "BufEnter", "WinClosed" }, { group = vim.api.nvim_create_augroup("sepal.fidget", {}),
  callback = function() -- scheduled: on WinClosed the window is still there
    if fidget_pending then return end
    fidget_pending = true
    vim.schedule(function() fidget_pending = false; M.fidget() end)
  end })

-- nvim's own tabline ends in an X no option hides: this draws the same one without it
function M.tabline()
  local tabs, cur, out = vim.api.nvim_list_tabpages(), vim.api.nvim_get_current_tabpage(), {}
  local width = math.max(math.floor((vim.o.columns + #tabs - 2) / #tabs), 6)
  for i, tab in ipairs(tabs) do
    local wins, modified = 0, false
    for _, w in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
      local c = vim.api.nvim_win_get_config(w)
      if c.focusable and not c.hide then
        wins, modified = wins + 1, modified or vim.bo[vim.api.nvim_win_get_buf(w)].modified
      end
    end
    local b = vim.api.nvim_win_get_buf(vim.api.nvim_tabpage_get_win(tab))
    local name, bt = vim.fn.bufname(b), vim.bo[b].buftype
    if bt == "quickfix" then name = vim.fn.win_gettype(vim.api.nvim_tabpage_get_win(tab)) == "loclist" and "[Location List]" or "[Quickfix List]"
    elseif name == "" then name = bt == "nofile" and "[Scratch]" or "[No Name]"
    else name = vim.fn.pathshorten(vim.fn.fnamemodify(name, ":~:.")) end
    local count, mod = wins > 1 and tostring(wins) or "", modified and "+" or ""
    local pre = #count + #mod
    local over = vim.fn.strchars(name) - (width - 2 - (pre > 0 and pre + 1 or 0))
    if over > 0 then name = vim.fn.strcharpart(name, over) end -- its end says more
    out[#out + 1] = ("%%#%s#%%%dT %s%s%s "):format(tab == cur and "TabLineSel" or "TabLine", i,
      count ~= "" and "%$Title$" .. count .. (tab == cur and "%#TabLineSel#" or "%#TabLine#") or "",
      pre > 0 and mod .. " " or "", (vim.fn.strtrans(name):gsub("%%", "%%%%")))
  end
  return table.concat(out) .. "%#TabLineFill#%T"
end

-- a new tab of sepal's: while one is open, nvim's default tabline is M.tabline (your own is left alone)
local TABLINE = "%!v:lua.require'sepal'.tabline()"
function M.tabnew()
  vim.cmd.tabnew()
  vim.t.sepal_tab = true
  if vim.o.tabline ~= "" then return end
  vim.o.tabline = TABLINE
  vim.api.nvim_create_autocmd("TabClosed", { group = vim.api.nvim_create_augroup("sepal.tabline", {}), callback = function()
    for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
      if vim.t[tab].sepal_tab then return end
    end
    if vim.o.tabline == TABLINE then vim.o.tabline = "" end
    return true
  end })
end

-- q in sepal's buffers: close the window; in the last one (E444: can't close it) show another buffer there
function M.close()
  local cur = vim.api.nvim_get_current_buf()
  local wins = vim.tbl_filter(function(w) return vim.api.nvim_win_get_config(w).relative == "" end, vim.api.nvim_tabpage_list_wins(0))
  if vim.api.nvim_win_get_config(0).relative ~= "" or #wins > 1 or vim.fn.tabpagenr("$") > 1 then -- a float (the agent) always closes
    vim.cmd.close()
  else -- back to the buffer before, unless that's another agent or chat: :Sepal open would bounce between them
    local alt = vim.fn.bufnr("#")
    local back = alt > 0 and alt ~= cur and vim.bo[alt].buflisted and not vim.b[alt].sepal_agent
    if not (back and pcall(vim.cmd.buffer, alt)) then vim.cmd.enew() end
  end
end

local draft_buf
function M._set_draft(b) draft_buf = b end -- sepal.task opens the draft
function M.draft() return draft_buf and vim.api.nvim_buf_is_valid(draft_buf) and vim.b[draft_buf].sepal_task and draft_buf or nil end

-- the task draft, picker and commands live in sepal.task, loaded the first time one is used: startup
-- parses only this file
setmetatable(M, { __index = function(t, k) require("sepal.task"); return rawget(t, k) end })

return M
