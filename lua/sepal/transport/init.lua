-- sepal.transport — how sepal talks to an agent, whatever it is. The core (sepal.agent) only
-- calls a transport's start and reads the normalized events it emits; argv, terminals and
-- protocol messages stay in the transport.
--
-- start(o) -> handle, or nil, why. o: { cwd? (where the agent runs; nil: open(cwd) gives it later),
-- spawn? (where its process starts when cwd isn't known yet: the worktree is still being made),
-- agent (an agents entry), model?, readonly, resume? (a session id), delegate? (MCP socket),
-- no_mcp? (a question with its lookup already in the prompt), on_event(ev) }. handle:
-- { open?(cwd) (its session, after a warm start), prompt(text) (one turn), cancel() (the turn, not
-- the session), close() (the session and its process), buf()? (a terminal to watch) }.
-- Events (ev.type): started { session_id?, model? }, message { text } (a chunk), thought { text }
-- (a chunk of its thinking: the chat's, not the reply's), tool { id, title,
-- kind, status, paths }, permission { title, kind, paths, options, respond(kind?) },
-- usage { used, size, cost? }, quota { session?, week? } (the plan's limits, each { used (percent),
-- resets? (UTC, ISO 8601) }), turn_end { reason, error? }, exit { code, stderr }. A transport may
-- leave any out but turn_end and exit; the core does without the rest.

local M = {}
M.NAMES = { acp = true, term = true }

function M.start(name, o)
  if not M.NAMES[name] then return nil, ("unknown transport %s: acp or term"):format(vim.inspect(name)) end
  return require("sepal.transport." .. name).start(o)
end

-- the agent's argv: a string or a list
function M.argv(cmd) return vim.list_extend({}, type(cmd) == "string" and { cmd } or cmd or {}) end

return M
