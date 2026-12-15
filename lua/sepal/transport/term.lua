-- sepal.transport.term — any CLI agent in a hidden terminal: a prompt is typed into it, its turn is
-- over when it's been quiet for idle_ms and its last screen line matches idle. A blocked match is
-- a permission only the terminal answers (:Sepal open). It never reads an agent's files.

local M = {}

-- the last non-empty line of b
local function last(b)
  local ls = vim.api.nvim_buf_get_lines(b, math.max(vim.api.nvim_buf_line_count(b) - 200, 0), -1, false)
  for i = #ls, 1, -1 do
    if vim.trim(ls[i]) ~= "" and not ls[i]:match("^%[Process exited") then return ls[i] end
  end
  return ""
end

function M.start(o)
  local a, emit = o.agent, o.on_event
  local idle, blocked, submit, idle_ms = a.idle or "^%s*>%s*$", a.blocked, a.submit or "\r", a.idle_ms or 1500
  local b = vim.api.nvim_create_buf(false, true)
  -- started in a hidden window the size of the float :Sepal open shows it in: no redraw on show
  local win = vim.api.nvim_open_win(b, false, { relative = "editor", row = 0, col = 0, hide = true, focusable = false,
    width = vim.o.columns, height = math.max(vim.o.lines - vim.o.cmdheight, 1) })
  local over, cancelled, timer = false, false, vim.uv.new_timer()
  local function stop() over = true; if not timer:is_closing() then timer:stop(); timer:close() end end
  local ok, chan = pcall(vim.api.nvim_win_call, win, function()
    return vim.fn.jobstart(require("sepal.transport").argv(a.cmd), { term = true, cwd = o.cwd, env = a.env,
      on_exit = vim.schedule_wrap(function(_, code) stop(); emit({ type = "exit", code = code, stderr = vim.api.nvim_buf_is_valid(b) and last(b) or "" }) end) })
  end)
  pcall(vim.api.nvim_win_close, win, true)
  if not ok or chan <= 0 then
    stop()
    pcall(vim.api.nvim_buf_delete, b, { force = true })
    return nil, "could not run " .. tostring(require("sepal.transport").argv(a.cmd)[1])
  end
  vim.bo[b].bufhidden = "hide"
  -- ready: at its idle line, waiting for a prompt; busy: since a prompt, until quiet at the idle line again
  local state, queued, tick, quiet_since, was_blocked = "starting", {}, -1, vim.uv.now(), false
  local function send(text)
    state, tick = "busy", vim.api.nvim_buf_get_changedtick(b)
    vim.api.nvim_chan_send(chan, "\27[200~" .. text .. "\27[201~") -- a bracketed paste: a multi-line prompt stays one turn
    vim.defer_fn(function() if not over and not cancelled then vim.api.nvim_chan_send(chan, submit) end end, 50) -- a paste, then its submit
  end
  emit({ type = "started" })
  timer:start(100, 100, vim.schedule_wrap(function()
    if over or not vim.api.nvim_buf_is_valid(b) then return end
    local t = vim.api.nvim_buf_get_changedtick(b)
    if t ~= tick then tick, quiet_since = t, vim.uv.now(); return end
    if vim.uv.now() - quiet_since < idle_ms then return end
    local l = last(b)
    local blocking = blocked and l:find(blocked) ~= nil
    if blocking and not was_blocked then emit({ type = "permission", title = l, kind = "other", paths = {}, options = {} }) end
    was_blocked = blocking
    if not l:find(idle) then return end
    if state == "busy" then state = "ready"; emit({ type = "turn_end", reason = "done" })
    elseif state == "starting" then state = "ready" end
    if state == "ready" and #queued > 0 then send(table.remove(queued, 1)) end
  end))
  return {
    prompt = function(text)
      if over or cancelled then return end
      if state == "ready" then send(text) else queued[#queued + 1] = text end
    end,
    cancel = function()
      cancelled, queued = true, {}
      if state ~= "busy" then return vim.fn.jobstop(chan) end
      vim.api.nvim_chan_send(chan, "\3")
    end,
    close = function() stop(); pcall(vim.fn.jobstop, chan); pcall(vim.api.nvim_buf_delete, b, { force = true }) end,
    session_id = function() return nil end,
    buf = function() return vim.api.nvim_buf_is_valid(b) and b or nil end,
  }
end

return M
