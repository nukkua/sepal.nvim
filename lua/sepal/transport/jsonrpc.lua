-- sepal.transport.jsonrpc — JSON-RPC 2.0 with a process over its stdio, one JSON object per line
-- (ACP's framing, not LSP's Content-Length headers: vim.lsp.rpc doesn't fit)

local M = {}

-- argv run in cwd. h.on_request(method, params, reply) for the peer's requests (reply(result) or
-- reply(nil, { code, message })), h.on_notify(method, params), h.on_exit(code, stderr). Every
-- callback runs on the main loop. The rpc, or nil, why when argv can't run
function M.start(argv, cwd, h, env)
  local rpc, pending, id, closed = {}, {}, 0, false
  local partial, err = "", {}
  local proc
  local function send(msg)
    if closed then return false end
    return pcall(proc.write, proc, vim.json.encode(msg) .. "\n")
  end
  local function handle(line)
    local ok, msg = pcall(vim.json.decode, line, { luanil = { object = true, array = true } })
    if not ok or type(msg) ~= "table" then return end -- not a message: an agent's stray log line
    if type(msg.method) == "string" and msg.id ~= nil then
      local answered = false
      h.on_request(msg.method, msg.params, function(result, e)
        if answered then return end
        answered = true
        send(e and { jsonrpc = "2.0", id = msg.id, error = e } or { jsonrpc = "2.0", id = msg.id, result = result == nil and vim.NIL or result })
      end)
    elseif type(msg.method) == "string" then
      h.on_notify(msg.method, msg.params)
    elseif msg.id ~= nil then
      local cb = pending[msg.id]
      pending[msg.id] = nil
      if cb then cb(msg.result, msg.error) end
    end
  end
  local ok, p = pcall(vim.system, argv, { cwd = cwd, env = env, stdin = true,
    stdout = function(_, data)
      if not data then return end
      -- plain finds, from where the last one ended: a pattern retries from every byte of a line
      -- with no newline after it, seconds for a tool call's 64KB of output
      local s, lines, from = partial .. data, {}, 1
      local nl = s:find("\n", #partial + 1, true)
      while nl do
        lines[#lines + 1] = s:sub(from, nl - 1)
        from = nl + 1
        nl = s:find("\n", from, true)
      end
      partial = s:sub(from)
      if #lines > 0 then vim.schedule(function() for _, l in ipairs(lines) do handle(l) end end) end
    end,
    stderr = function(_, data) if data then err[#err + 1] = data end end,
  }, function(out)
    vim.schedule(function()
      closed = true
      if partial ~= "" then handle(partial); partial = "" end
      h.on_exit(out.code, table.concat(err)) -- first: why it exited, before the requests it leaves unanswered
      for k, cb in pairs(pending) do pending[k] = nil; cb(nil, { code = -32000, message = "the agent exited" }) end
    end)
  end)
  if not ok then return nil, tostring(p):match("[^\n]*") end
  proc = p
  -- cb(result, err) once the peer answers (or exits)
  function rpc.request(method, params, cb)
    id = id + 1
    pending[id] = cb
    if not send({ jsonrpc = "2.0", id = id, method = method, params = params }) then
      pending[id] = nil
      vim.schedule(function() cb(nil, { code = -32000, message = "the agent exited" }) end)
    end
  end
  function rpc.notify(method, params) send({ jsonrpc = "2.0", method = method, params = params }) end
  function rpc.kill() if not closed then pcall(proc.kill, proc, 15) end end
  return rpc
end

return M
