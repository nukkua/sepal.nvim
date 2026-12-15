-- sepal.chat — an ACP agent's runs as a read-only buffer (o in the inbox): what it was asked, its
-- replies and its tool calls, as they come. Kept while nvim runs; a term agent shows its terminal

local M = {}
local bufs = {} -- task id -> its chat buffer

function M.get(id)
  local b = bufs[id]
  return b and vim.api.nvim_buf_is_valid(b) and b or nil
end

local function buf(id)
  local b = M.get(id)
  if b then return b end
  b = vim.api.nvim_create_buf(false, true)
  vim.bo[b].bufhidden, vim.bo[b].filetype, vim.bo[b].modifiable = "hide", "markdown", false
  vim.b[b].sepal_agent = true -- like the agent's terminal: :Sepal open from here leaves it
  pcall(vim.api.nvim_buf_set_name, b, "sepal://chat/" .. id)
  vim.keymap.set("n", "q", function() require("sepal").close() end, { buffer = b, desc = "Hide the chat" })
  bufs[id] = b
  return b
end

-- text added where the chat ends (a reply comes in chunks); a window at its end follows it
function M.add(id, text)
  local b = buf(id)
  local n = vim.api.nvim_buf_line_count(b)
  local follow = {}
  for _, w in ipairs(vim.fn.win_findbuf(b)) do
    if vim.api.nvim_win_get_cursor(w)[1] == n then follow[#follow + 1] = w end
  end
  local lines = vim.split(vim.api.nvim_buf_get_lines(b, n - 1, n, false)[1] .. text, "\n", { plain = true })
  vim.bo[b].modifiable = true
  vim.api.nvim_buf_set_lines(b, n - 1, n, false, lines)
  vim.bo[b].modifiable = false
  for _, w in ipairs(follow) do vim.api.nvim_win_set_cursor(w, { vim.api.nvim_buf_line_count(b), 0 }) end
end

function M.forget(id)
  local b = M.get(id)
  bufs[id] = nil
  if b then pcall(vim.api.nvim_buf_delete, b, { force = true }) end
end

return M
