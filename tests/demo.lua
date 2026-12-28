-- nvim -u tests/demo.lua  (from the repo root): orchestrate in a throwaway repo against a fake
-- agent. SEPAL_DEMO_REAL=1 uses Claude's ACP adapter instead; SEPAL_DEMO_CHECK=1 (headless) runs one
-- orchestrate from draft to two landed tasks, then quits (0 ok, 1 failed).
vim.opt.rtp:prepend(vim.fn.getcwd())
vim.cmd.runtime("plugin/sepal.lua")

local sepal = require("sepal")
local agent = require("sepal.agent")
local inbox = require("sepal.inbox")
local git = require("sepal.git")

-- a scratch git repo: a small committed greet.txt, its sepal state in .sepal/ (gitignored, so a
-- task's snapshot of your work tree never picks it up)
local T = vim.fn.tempname()
vim.fn.mkdir(T, "p")
vim.fn.chdir(T)
vim.system({ "sh", "-c", [[git init -q && printf '.sepal/\n' > .gitignore && printf 'hello\n' > greet.txt
  && git add .gitignore greet.txt && git -c user.name=demo -c user.email=demo@demo commit -qm init]] },
  { cwd = T, text = true }):wait()
vim.cmd.edit("greet.txt")

-- a fake ACP agent, like tests/fixtures/fake_acp.lua but smaller: what it does reads the prompt:
-- "How to plan this" -> the plan below, "task N of" -> that item's edit, "How to answer this" ->
-- a plain answer, else the Goal is appended to greet.txt.
local fake = [=[
local function send(m) m.jsonrpc = "2.0"; io.stdout:write(vim.json.encode(m) .. "\n"); io.stdout:flush() end
local function update(sid, u) send({ method = "session/update", params = { sessionId = sid, update = u } }) end
local function write(p, s) local f = assert(io.open(p, "w")); f:write(s); f:close() end
for line in io.lines() do
  local ok, m = pcall(vim.json.decode, line)
  if ok and m.method == "initialize" then
    send({ id = m.id, result = { protocolVersion = 1, agentCapabilities = {} } })
  elseif ok and m.method == "session/new" then
    assert(vim.uv.chdir(m.params.cwd)) -- a warm start runs it in the repo, before its worktree is there
    send({ id = m.id, result = { sessionId = "demo", models = { currentModelId = "default",
      availableModels = { { modelId = "opus", name = "opus" }, { modelId = "sonnet", name = "sonnet" }, { modelId = "haiku", name = "haiku" } } } } })
  elseif ok and m.method == "session/set_model" then
    send({ id = m.id, result = vim.empty_dict() })
  elseif ok and m.method == "session/prompt" then
    local prompt, sid, reply = m.params.prompt[1].text, m.params.sessionId, nil
    local function tool(kind, path)
      update(sid, { sessionUpdate = "tool_call", toolCallId = path, title = "Edit " .. path, kind = kind, status = "completed" })
    end
    if prompt:find("How to plan this", 1, true) then
      reply = "Two tasks, one file each.\n\nPlan:\n1. [opus] Shout greet.txt\n   Goal: upper case greet.txt\n"
        .. "   Done when: grep -q HELLO greet.txt\n   Files:\n   - @greet.txt\n2. [haiku] Add NOTES.md\n"
        .. "   Goal: add NOTES.md\n   Done when: test -f NOTES.md\n   Files:\n   - @NOTES.md\n\n"
        .. "Assumptions:\n- the two halves are independent"
    elseif prompt:find("task 1 of", 1, true) then
      tool("edit", "greet.txt")
      local f = assert(io.open("greet.txt")); local t = f:read("a"); f:close()
      write("greet.txt", t:upper())
      reply = "Shouted greet.txt.\n\nAssumptions:\n- none"
    elseif prompt:find("task 2 of", 1, true) then
      tool("edit", "NOTES.md")
      write("NOTES.md", "demo notes\n")
      reply = "Added NOTES.md.\n\nAssumptions:\n- none"
    elseif prompt:find("How to answer this", 1, true) then
      reply = "sepal hands each task to an agent working alone in a git worktree, then lands the result.\n\nAssumptions:\n- none"
    else
      local f = assert(io.open("greet.txt", "a")); f:write((prompt:match("Goal: ([^\n]*)") or "") .. "\n"); f:close()
      reply = "Appended the goal to greet.txt.\n\nAssumptions:\n- none"
    end
    update(sid, { sessionUpdate = "agent_message_chunk", content = { type = "text", text = reply } })
    send({ id = m.id, result = { stopReason = "end_turn" } })
  elseif ok and m.id and m.method then
    send({ id = m.id, error = { code = -32601, message = "not here" } })
  end
end
]=]
local script = vim.fs.joinpath(T, ".sepal", "agent.lua")
vim.fn.mkdir(vim.fs.dirname(script), "p")
local f = assert(io.open(script, "w"))
f:write(fake)
f:close()
local cmd = { vim.v.progpath, "--clean", "-l", script }
local real = vim.env.SEPAL_DEMO_REAL == "1"
sepal.setup({
  cmd = real and { "claude-agent-acp" } or cmd,
  worktrees = vim.fs.joinpath(T, ".sepal"),
  agents = real and nil or {
    { cmd = cmd, name = "fake" },
    { cmd = cmd, model = "opus" },
    { cmd = cmd, model = "sonnet" },
    { cmd = cmd, model = "haiku" },
  },
})

vim.schedule(function()
  vim.api.nvim_echo({
    { "sepal demo", "SepalTitle" }, { " — a throwaway repo at " .. T },
    { "\n:Sepal task", "SepalAccent" }, { "  then s, write a Goal, <c-c><c-c> sends it" },
    { "\n:Sepal inbox", "SepalAccent" }, { "  m picks a plan task's model, s swarms it into tasks" },
    { "\n:Sepal panel", "SepalAccent" }, { "  the tasks and their agents at the right" },
  }, true, {})
end)

if vim.env.SEPAL_DEMO_CHECK ~= "1" then return end

-- headless: one orchestrate start to finish
vim.schedule(function()
  local ok, err = pcall(function()
    local root = assert(git.root(T), "no git repo at " .. T)
    local function newest() return inbox.list(root)[1] end
    -- an orchestrate draft, filled and sent with <c-c><c-c> (as tests/run.lua's send does)
    sepal.task(nil, nil, "orchestrate")
    local buf
    for _, b in ipairs(vim.api.nvim_list_bufs()) do if vim.b[b].sepal_task then buf = b end end
    assert(buf, "the task draft never opened")
    vim.api.nvim_buf_set_lines(buf, 0, -1, false,
      { "Goal: shout the greeting and leave notes", "", "Files:", "- @greet.txt" })
    vim.api.nvim_feedkeys(vim.keycode("<c-c><c-c>"), "tx", false)
    assert(vim.wait(30000, function()
      local e = newest()
      return e and e.status ~= "running" and e.status ~= "queued"
    end, 50), "the plan never came")
    local e = newest()
    assert(e.status == "planned" and #(e.plan or {}) == 2,
      ("expected a 2-task plan, got %s%s"):format(tostring(e and e.status), e and e.error and ": " .. e.error or ""))
    agent.swarm(e)
    local function done(x) return not vim.tbl_contains({ "running", "queued", "formatting", "checking", "ready" }, x.status) end -- ready: being landed
    assert(vim.wait(60000, function()
      local l = inbox.list(root)
      return l[1] and l[2] and done(l[1]) and done(l[2])
    end, 50), "the plan's tasks never finished")
    local l = inbox.list(root)
    assert(l[1].status == "landed" and l[2].status == "landed",
      ("expected both landed, got %s, %s"):format(l[1] and l[1].status, l[2] and l[2].status))
    local function expect(file, want)
      local h = io.open(vim.fs.joinpath(root, file))
      local got = h and h:read("a")
      if h then h:close() end
      assert(got == want, ("%s landed wrong:\n  expected: %q\n  got: %q"):format(file, want, got))
    end
    expect("greet.txt", "HELLO\n")
    expect("NOTES.md", "demo notes\n")
  end)
  if not ok then
    print("sepal demo check failed: " .. tostring(err))
    vim.fn.delete(T, "rf")
    return vim.cmd("cquit 1")
  end
  print("sepal demo: planned 2 tasks, both landed")
  vim.fn.delete(T, "rf")
  vim.cmd("qa!")
end)
