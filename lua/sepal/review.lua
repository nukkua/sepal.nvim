-- sepal.review — what a task changed, in a tab: before | after in diff mode, its files in a location
-- list, hunks to weigh or copy, and comments on lines that go back to the agent as a reply

local M = {}
local git = require("sepal.git")

local function sepal() return require("sepal") end
local function C() return require("sepal").config() end
local function notify(...) return sepal().notify(...) end
local WARN = vim.log.levels.WARN
local function plural(n, word) return ("%d %s%s"):format(n, word, n == 1 and "" or "s") end

-- a read-only scratch buffer with lines; q closes the tab it's in
local function scratch(lines, name, ft)
  local b = vim.api.nvim_create_buf(false, true)
  vim.bo[b].bufhidden = "wipe"
  vim.api.nvim_buf_set_lines(b, 0, -1, false, lines)
  vim.bo[b].modifiable = false
  if name then pcall(vim.api.nvim_buf_set_name, b, name) end -- taken: the same task in another tab
  if ft then vim.bo[b].filetype = ft end
  vim.keymap.set("n", "q", function() if not pcall(vim.cmd.tabclose) then sepal().close() end end, { buffer = b, desc = "Close it" })
  return b
end

local reviews = {}

function M.weigh()
  local view = reviews[vim.api.nvim_get_current_tabpage()]
  if not view then return notify("Open a Sepal task review to weigh its hunks", WARN) end
  require("sepal.weigh").toggle(view)
end

-- the places an ask's answer lists, in its order, as the quickfix list: under the answer, the first
-- one open beside it. file: a window of yours, for the code to look like it (the tab copied the inbox's)
local function places(e, file)
  local items = {}
  for _, p in ipairs(require("sepal.agent").places(e.answer)) do
    local rel = p.path:gsub("^/.*/" .. vim.pesc(e.id) .. "/", "") -- in its worktree, gone by now
    local path = vim.fs.joinpath(e.root, rel)
    if vim.fn.filereadable(path) == 1 then items[#items + 1] = { filename = path, lnum = p.lnum, text = p.text } end
  end
  if #items == 0 then return end
  local title = e.title or e.id
  -- read again: the same list, not one more over yours (:colder)
  vim.fn.setqflist({}, vim.fn.getqflist({ title = 0 }).title == title and "r" or " ", { title = title, items = items })
  local answer = vim.api.nvim_get_current_win()
  vim.cmd("rightbelow vsplit")
  local code = vim.api.nvim_get_current_win()
  if file then
    for _, o in ipairs(vim.list_extend({ "wrap", "linebreak", "winhighlight", "foldmethod", "foldenable", "foldtext" }, require("sepal.agent").LOOK)) do
      vim.wo[code][o] = vim.wo[file][o]
    end
  end
  vim.cmd(("edit +%d %s"):format(items[1].lnum, vim.fn.fnameescape(items[1].filename))) -- not :cfirst: 'switchbuf' could leave the tab
  vim.cmd("botright copen " .. math.min(#items, 10))
  vim.wo[answer].winfixbuf = true -- ]q from the answer goes to the window before it, the code's
  vim.api.nvim_set_current_win(code)
  vim.api.nvim_set_current_win(answer)
end

-- everything the task changed, in a new tab: the file before | after in diff mode, all its files in
-- the after window's location list (]q [q or ]l [l next file, ]c next change, gf the file in your
-- work tree). An ask's answer with its places, an orchestrate's reply with its plan
function M.show(e)
  -- read-only: an answer, no diff; a swarm that lands as a whole has one once a task is in it
  local ro = e.kind == "ask" or e.kind == "orchestrate" and not (e.whole and e.result)
  if ro and not (e.answer or e.verdict) then return notify("no answer yet") end
  if not ro and not e.result then return notify("no changes yet") end
  if ro then
    local file = require("sepal.agent").file_win()
    sepal().tabnew()
    local text = e.verdict and (e.answer and e.answer .. "\n\n---\n\n" or "") .. "# Verified\n\n" .. e.verdict or e.answer -- v's verdict under its plan (:Sepal qf's has no answer)
    vim.api.nvim_win_set_buf(0, scratch(vim.split(text, "\n"), nil, "markdown"))
    vim.wo.wrap, vim.wo.linebreak = true, true -- not the inbox's nowrap (a tab copies it)
    if e.kind == "ask" then places(e, file) end
    return
  end
  local a, z = e.base0 or e.base, e.result
  -- the two diffs run concurrently; once the file list is in, one cat-file starts for every
  -- file's before and after contents, overlapping the -U0 diff and the window setup below
  local spec_idx = { {}, {} } -- rev side (after, before) -> file index -> batch index; binaries aren't read
  local st, first, cat, regular = git.review(e.root, a, z, function(s)
    local specs = {}
    for side, rev in ipairs({ z, a }) do
      for i, p in ipairs(s.paths) do
        if s.list[i]:sub(-7) == " binary" then spec_idx[side][i] = false
        else
          specs[#specs + 1] = rev .. ":" .. p
          spec_idx[side][i] = #specs
        end
      end
    end
    return git.files_start(e.root, specs)
  end)
  if st.files == 0 then return notify("no changes") end
  sepal().tabnew()
  local tab, new = vim.api.nvim_get_current_tabpage(), vim.api.nvim_get_current_win()
  vim.cmd("leftabove vsplit")
  local old = vim.api.nvim_get_current_win()
  local function gf() -- the same line: off a bit if you edited it since, or on the before side
    local rel, l = vim.b.sepal_path, vim.fn.line(".")
    local p = vim.fs.joinpath(e.root, rel)
    if not vim.uv.fs_stat(p) then return notify(rel .. " isn't in your work tree", WARN) end
    local buf = vim.fn.bufnr(p)
    if buf ~= -1 and vim.bo[buf].modified then
      local win = vim.fn.win_findbuf(buf)[1]
      if win then vim.api.nvim_set_current_win(win)
      else vim.cmd("tab sbuffer " .. buf) end
    else
      vim.cmd("tab drop " .. vim.fn.fnameescape(p))
    end
    pcall(vim.api.nvim_win_set_cursor, 0, { l, 0 })
  end
  local comments, cns = {}, vim.api.nvim_create_namespace("sepal.comments")
  -- gc: a note on this line, for gC to send back to the agent; on a selection, a longer one, in a buffer
  local function comment()
    local b, l = vim.api.nvim_get_current_buf(), vim.fn.line(".")
    local long, last = vim.api.nvim_get_mode().mode:match("^[vV\22]") ~= nil, l
    if long then
      l, last = math.min(l, vim.fn.line("v")), math.max(l, vim.fn.line("v"))
      vim.cmd.normal({ vim.keycode("<Esc>"), bang = true })
    end
    local before = vim.startswith(vim.api.nvim_buf_get_name(b), ("sepal://%s/base/"):format(e.id))
    local path = vim.b[b].sepal_path
    local at = path .. ":" .. l .. (last > l and "-" .. last or "") .. (before and " (before)" or "")
    local function add(text)
      text = vim.trim(text or "")
      if text == "" then return end
      comments[#comments + 1] = { path = path, text = at .. ": " .. text:gsub("\n", "\n  ") }
      if not vim.api.nvim_buf_is_valid(b) then return end
      local shown = {}
      for i, c in ipairs(vim.split(text, "\n")) do shown[i] = { { (i == 1 and "✎ " or "  ") .. c, "SepalAccent" } } end
      vim.api.nvim_buf_set_extmark(b, cns, last - 1, 0, { virt_lines = shown })
    end
    if long then return require("sepal.agent").compose(at, add) end
    vim.ui.input({ prompt = at .. ": " }, add)
  end
  -- gC: the comments as a reply (r): the agent addresses them, sepal checks again. A swarm's go each to the task
  -- that changed its file last. The ones not taken stay
  local function send()
    local agent = require("sepal.agent")
    if #comments == 0 then return notify("no comments yet: gc on a line adds one", WARN) end
    local by, order, left = {}, {}, {}
    for _, c in ipairs(comments) do
      local t = agent.owner(e, c.path)
      if not t then left[#left + 1] = c
      else
        if not by[t.id] then by[t.id] = {}; order[#order + 1] = t end
        table.insert(by[t.id], c)
      end
    end
    for _, t in ipairs(order) do
      local text = "Review comments on your changes (path:line: comment), address each one:\n"
        .. table.concat(vim.tbl_map(function(c) return "- " .. c.text end, by[t.id]), "\n")
      if not agent.feedback(t, text) then vim.list_extend(left, by[t.id]) end
    end
    comments = left
    if #left == 0 then return pcall(vim.cmd.tabclose) end
    notify("not sent, no task of it takes them: " .. table.concat(vim.tbl_map(function(c) return c.text end, left), " · "), WARN)
  end
  local function keys(b) -- the list is the after window's: from the before side too
    vim.keymap.set("n", "gf", gf, { buffer = b, desc = "The file in your work tree" })
    vim.keymap.set({ "n", "x" }, "gc", comment, { buffer = b, desc = "Comment on this line, or on the selection" })
    vim.keymap.set("n", "gC", send, { buffer = b, desc = "Send the comments to the agent" })
    vim.keymap.set("n", "gW", M.weigh, { buffer = b, desc = "Weigh hunks or cancel weighing" })
    for k, d in pairs({ ["]q"] = "lnext", ["[q"] = "lprevious" }) do
      vim.keymap.set("n", k, function() vim.api.nvim_win_call(new, function() pcall(vim.cmd, vim.v.count1 .. d) end) end, { buffer = b })
    end
  end
  local all = git.files_wait(cat) -- a missing side reads as ""
  local view = { root = e.root, id = e.id, base = a, result = z, check = e.check, paths = st.paths }
  reviews[tab] = view
  local function blob(rev, i)
    local idx = spec_idx[rev == a and 2 or 1][i]
    return idx and all[idx] or ""
  end
  local function line_ending(raw)
    if not raw:find("\r\n", 1, true) then return "unix" end
    return (raw:sub(1, 1) == "\n" or raw:find("[^\r]\n")) and "mixed" or "dos"
  end
  local function content(rev, i)
    if st.list[i]:match(" binary$") then return { "binary file" } end
    local raw = blob(rev, i)
    if raw == "" then return {} end
    if line_ending(raw) == "dos" then raw = raw:gsub("\r\n", "\n") end
    return vim.split((raw:gsub("\n$", "")), "\n")
  end
  -- the after side of each file, for the quickfix list to point at. Filled now: filling it later
  -- would move the list's line numbers; the before buffers are made lazily, from the same batch
  local group = vim.api.nvim_create_augroup("sepal.review." .. tab, { clear = true })
  local after, idx, busy = {}, {}, false
  for i, path in ipairs(st.paths) do
    local b = scratch(content(z, i), ("sepal://%s/result/%s"):format(e.id, path))
    vim.bo[b].bufhidden, vim.b[b].sepal_path = "hide", path
    keys(b)
    after[i], idx[b] = b, i
  end
  local dns, at = vim.api.nvim_create_namespace("sepal.decisions"), {}
  for i, p in ipairs(st.paths) do at[p] = i end
  view.blobs = function(path)
    local i = at[path]
    return all[spec_idx[2][i]], all[spec_idx[1][i]]
  end
  for _, d in ipairs(e.assumptions or {}) do -- each decision above the line it's about
    local p, l = require("sepal.agent").where(d)
    local b = p and after[at[p]]
    if b then
      l = math.max(1, math.min(l, vim.api.nvim_buf_line_count(b)))
      vim.api.nvim_buf_set_extmark(b, dns, l - 1, 0, { virt_lines_above = true, virt_lines = { { { "· " .. d, "SepalAccent" } } } })
    end
  end
  vim.api.nvim_create_autocmd("BufWinEnter", { group = group, callback = function(ev)
    local i = idx[ev.buf]
    if not i then return end
    local b, path = ev.buf, st.paths[i]
    if busy or not (vim.api.nvim_win_is_valid(old) and vim.api.nvim_win_is_valid(new)) then return end
    busy = true -- setting the windows' buffers below fires this again
    if vim.bo[b].filetype == "" then vim.bo[b].filetype = vim.filetype.match({ filename = path }) or "" end -- once shown: it may start a parser
    local w = vim.api.nvim_get_current_win()
    local before = scratch(content(a, i), ("sepal://%s/base/%s"):format(e.id, path), vim.bo[b].filetype)
    vim.b[before].sepal_path = path
    keys(before)
    -- after on the right, before on the left, whichever window the quickfix list opened it in
    local filename = path:gsub("%%", "%%%%")
    for _, s in ipairs({ { old, before, "base" }, { new, b, "result" } }) do
      vim.api.nvim_win_call(s[1], function() vim.cmd("diffoff"); vim.api.nvim_win_set_buf(s[1], s[2]); vim.cmd("diffthis") end)
      vim.wo[s[1]].winbar = "%#Comment# " .. s[3] .. " · %*" .. filename
    end
    if w == old then vim.api.nvim_set_current_win(new) end
    busy = false
  end })
  -- a hidden buffer stays in the diff (unless 'diffopt' has hiddenoff): every line would look changed
  vim.api.nvim_create_autocmd("BufWinLeave", { group = group, callback = function(ev)
    if not idx[ev.buf] then return end
    for _, w in ipairs(vim.fn.win_findbuf(ev.buf)) do vim.api.nvim_win_call(w, function() vim.cmd("diffoff") end) end
  end })
  vim.api.nvim_create_autocmd("TabClosed", { callback = function()
    if vim.api.nvim_tabpage_is_valid(tab) then return end
    reviews[tab] = nil
    for _, b in ipairs(after) do pcall(vim.api.nvim_buf_delete, b, { force = true }) end
    pcall(vim.api.nvim_del_augroup_by_id, group)
    return true
  end })
  local items = {}
  for i, b in ipairs(after) do items[i] = { bufnr = b, lnum = first[st.paths[i]] or 1 } end
  vim.fn.setloclist(new, {}, " ", { title = ("%s · +%d −%d · %s"):format(e.title or e.id, st.add, st.del, plural(st.files, "file")),
    items = items, quickfixtextfunc = function(info)
      local lines = {}
      for i = info.start_idx, info.end_idx do lines[#lines + 1] = st.list[i] end
      return lines
    end })
  vim.api.nvim_win_call(new, function() vim.cmd("botright lopen " .. math.min(st.files, 10)) end)
  local qb, ns = vim.fn.getloclist(new, { qfbufnr = 1 }).qfbufnr, vim.api.nvim_create_namespace("sepal.review")
  vim.api.nvim_buf_clear_namespace(qb, ns, 0, -1)
  for i, l in ipairs(st.list) do
    for c, d in l:gmatch("()%+%d+()") do vim.api.nvim_buf_set_extmark(qb, ns, i - 1, c - 1, { end_col = d - 1, hl_group = "SepalAdded" }) end
    for c, d in l:gmatch("()−%d+()") do vim.api.nvim_buf_set_extmark(qb, ns, i - 1, c - 1, { end_col = d - 1, hl_group = "SepalRemoved" }) end
  end
  vim.api.nvim_set_current_win(new)
  vim.cmd.lfirst()
  if C().diff_ribbons then
    local ribbons = sepal()._optional("diff_ribbons")
    if ribbons then
      view.ribbons = ribbons
      local function edit_hunk(hunk, reverse)
        local path = vim.b[hunk.after.buf].sepal_path
        if not regular[path] then return notify("Hunk actions require an existing text file on both sides", WARN) end
        local i = idx[hunk.after.buf]
        local before, after = blob(a, i), blob(z, i)
        local before_format, after_format = line_ending(before), line_ending(after)
        if before_format == "mixed" or after_format == "mixed"
          or (before ~= "" and after ~= "" and before_format ~= after_format)
          or (before == "" or before:sub(-1) == "\n") ~= (after == "" or after:sub(-1) == "\n") then
          return notify("Hunk actions cannot change file line endings", WARN)
        end
        local root = vim.uv.fs_realpath(e.root)
        local abs = root and vim.fs.joinpath(root, path)
        local file = abs and vim.uv.fs_lstat(abs)
        if not file or file.type ~= "file" or vim.uv.fs_realpath(abs) ~= abs then
          return notify("Hunk actions require a regular file in your work tree", WARN)
        end
        local buf = vim.fn.bufadd(abs)
        vim.fn.bufload(buf)
        local ok, err = ribbons.copy_hunk(hunk, buf, reverse)
        if not ok then return notify(err, WARN) end
        vim.bo[buf].buflisted = true
        notify((reverse and "Hunk reverted" or "Hunk applied") .. " in your work tree buffer · gf opens it; write to save")
      end
      -- its gutter float, opened in a tick attach schedules, takes 'winborder': a border would cover the panes' text
      local border = vim.o.winborder
      vim.o.winborder = ""
      local ok, err = pcall(ribbons.attach, old, new, { decorate = function(h)
        local weigh = package.loaded["sepal.weigh"]
        if weigh then return weigh.decorate(view, vim.b[h.after.buf].sepal_path, h) end
      end, actions = ribbons.copy_hunk and {
        apply = function(hunk) edit_hunk(hunk, false) end,
        revert = function(hunk) edit_hunk(hunk, true) end,
      } or nil })
      vim.schedule(function() vim.o.winborder = border end)
      if not ok then error(err, 0) end
    end
  end
end

return M
