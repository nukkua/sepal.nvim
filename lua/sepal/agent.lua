-- sepal.agent — one table for what the rest of sepal calls: sepal.session (a task's life),
-- sepal.swarm (plans, swarms, verify) and sepal.contract (the prompts and what agents write back)

local session, swarm, contract = require("sepal.session"), require("sepal.swarm"), require("sepal.contract")
return setmetatable({}, { __index = function(_, k)
  local v = session[k]
  if v == nil then v = swarm[k] end
  if v == nil then v = contract[k] end
  return v
end })
