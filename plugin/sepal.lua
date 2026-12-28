if vim.g.loaded_sepal then return end
vim.g.loaded_sepal = true

vim.api.nvim_create_user_command("SepalConfig", function() require("sepal.project").open() end,
  { desc = "Sepal: edit this repo's formatter and Done when command" })

-- :[range]Sepal [task] writes a task for the agent (f feat, n auto, s swarm, b btw: a question about the project, g guide: a guide to write it yourself); :Sepal inbox lists every task (:Sepal panel shows them at the right); land, undo, open,
-- stop act on the newest one they apply to; clean drops the finished ones; qf plans the quickfix list as a swarm, a task per file; why says which landed task wrote the line under the cursor; graph shows the newest task's stages (or its swarm's plan) as a graph; status says how many are running, ready and need you
local SUB = { "task", "inbox", "panel", "land", "undo", "open", "stop", "clean", "diagnostics", "qf", "weigh", "why", "models", "graph", "status" }
vim.api.nvim_create_user_command("Sepal", function(o)
  local sub = o.fargs[1] or "task"
  local sepal = require("sepal")
  if not vim.tbl_contains(SUB, sub) then return sepal.notify("unknown subcommand " .. sub, vim.log.levels.ERROR) end
  if sub == "task" then return sepal.pick(o.range > 0 and { o.line1, o.line2 } or nil) end
  if sub == "status" then
    local c = sepal.status_counts()
    if not c or c.running + c.ready + c.needs == 0 then return sepal.notify("no sepal tasks here") end
    return sepal.notify(("running %d, ready %d, needs %d"):format(c.running, c.ready, c.needs))
  end
  sepal[sub]()
end, { nargs = "?", range = true, complete = function(lead)
  return vim.tbl_filter(function(k) return vim.startswith(k, lead) end, SUB)
end, desc = "Sepal: tasks for the agent" })
