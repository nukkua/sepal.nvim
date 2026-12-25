-- sepal.chat — an ACP agent's runs as a read-only buffer (o in the inbox): what it was asked, its
-- replies and its tool calls, as they come. Kept while nvim runs; a term agent shows its terminal

local M = {}
local bufs = {} -- task id -> its chat buffer
local pend = {} -- task id -> chunks batched for 10 ms from the first arrival
local str = vim.fn.has("nvim-0.13") == 1 -- the buffer API takes a string itself, no split table

local function live(id)
  local b = bufs[id]
  return b and vim.api.nvim_buf_is_valid(b) and b or nil
end

local function buf(id)
  local b = live(id)
  if b then return b end
  b = vim.api.nvim_create_buf(false, true)
  vim.bo[b].bufhidden, vim.bo[b].filetype, vim.bo[b].modifiable = "hide", "markdown", false
  pcall(vim.api.nvim_buf_set_name, b, "sepal://chat/" .. id)
  bufs[id] = b
  return b
end

-- write what pend[id] holds at the chat's end in one go: its chunks are copied once, not per chunk
local function flush(id)
  local p = pend[id]
  if not p then return end
  pend[id] = nil
  local b = live(id)
  if not b then return end
  local n = vim.api.nvim_buf_line_count(b)
  local follow = {}
  for _, w in ipairs(vim.fn.win_findbuf(b)) do
    if vim.api.nvim_win_get_cursor(w)[1] == n then follow[#follow + 1] = w end
  end
  vim.bo[b].modifiable = true
  local t = table.concat(p)
  vim.api.nvim_buf_set_text(b, n - 1, -1, n - 1, -1, str and t or vim.split(t, "\n", { plain = true }))
  vim.bo[b].modifiable = false
  for _, w in ipairs(follow) do vim.api.nvim_win_set_cursor(w, { vim.api.nvim_buf_line_count(b), 0 }) end
end

function M.get(id)
  flush(id) -- a caller reading it right after add sees everything
  return live(id)
end

-- text added where the chat ends (a reply comes in chunks); a window at its end follows it
function M.add(id, text)
  buf(id)
  local p = pend[id]
  if p then
    p[#p + 1] = text
    return
  end
  p = { text }
  pend[id] = p
  vim.defer_fn(function()
    if pend[id] == p then flush(id) end -- get or forget may have ended this batch
  end, 10)
end

function M.forget(id)
  pend[id] = nil
  local b = live(id)
  bufs[id] = nil
  if b then pcall(vim.api.nvim_buf_delete, b, { force = true }) end
end

return M
