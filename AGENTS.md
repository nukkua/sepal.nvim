# sepal.nvim

A Neovim 0.12+ plugin: you write a task, an agent works on it alone in a git worktree, sepal runs its check and lands the result as unstaged changes. Losing or overwriting the user's edits is the worst bug it can have, blocking their editor the next.

## Commands

- Tests: `nvim -l tests/run.lua` from the repo root (a fake agent, no Claude Code needed; it includes the swarm demo, tests/demo.lua). `SEPAL_TEST=<part of a test name> nvim -l tests/run.lua` runs just those: plain text, not a pattern, and a name that matches nothing still exits 0 with `0/0 passed`, so read the count. The whole suite is split over up to 8 nvims.
- With a Git config that uses `diff3` or `zdiff3`, the conflict-marker test needs `GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=merge.conflictStyle GIT_CONFIG_VALUE_0=merge` in front.
- Lint: `selene lua plugin tests` (CI runs it); not on PATH: `nix run nixpkgs#selene -- lua plugin tests`.
- Format files: `nix run nixpkgs#stylua --` (sepal runs it on what a feat changed; a file that was not formatted before is left as it is).
- Measure before optimizing: process spawns are the main loop's cost. `SEPAL_PROFILE=<file>` on the test command samples the main loop.
- What Claude is told it has left (transport/acp.lua) is measured with `nvim -l tests/left_agents.lua [model] [runs] [tasks]` (it spends tokens too).

## Where things go

Every module opens with a comment saying what it's for: read that first. What it doesn't tell you:

- `require("sepal")` is init.lua (config, colors, notify); any other field loads task.lua, which defines the commands and the draft on the same table.
- agent.lua is only a facade over session.lua (a task's life), swarm.lua and contract.lua: put code in those.
- session.lua reads normalized transport events (listed in transport/init.lua) and `.sepal/` contract files, never anything specific to one agent: that belongs in its transport.
- Kinds are `implement`/`ask`/`orchestrate` in code, feat/ask/swarm in the UI. A saved feat has no `kind`; `verify` is a model override, not a kind.

## Rules

- Nothing new blocks the main loop: use git.lua's `_bg` functions, not `git.run` or `:wait()`, and one git process for many files or refs instead of one each. A test counts the blocking calls that are there on purpose: lower its baseline when one goes, never raise it.
- Land and undo go through `git.plan_bg`, which checks the files again in the tick its callback runs: apply the plan in that callback, never after another async step.
- Bulk inbox changes go in `inbox.batch(fn)` (one save per repo, one render).
- Several nvims write one inbox file: `save` merges what the others wrote, and `inbox.foreign(e)` is a task another one runs (never act on it, only show it).
- Inboxes and agents.json outlive the version that wrote them: `inbox.list` and `_migrate` must keep loading old ones. Paths under `worktrees` use `inbox.key(root)`; the path-named ones are read-only fallbacks, and the inbox one stays filtered by exact root (repos could share it).
- Optional plugins load through `optional(name)` in init.lua (`_optional` from other modules), never a bare `require`. The open draft is `require("sepal").draft()`: don't scan buffers for it.

## Changes that reach several files

- Anything a user sees (keys, commands, options, defaults, statuses): README.md and doc/sepal.txt together. A test compares the options, in order; nothing checks the rest.
- A status: `STATUS` and `COUNTS` in inbox.lua, `HINT` and `COUNTS` in panel.lua, the lists in task.lua's `land` and `clean`, the docs. Tests catch a missing hint or doc entry, not a missing count or list.
- A `.sepal/` file or its format: contract.lua's prompt, its reader and the prose fallback for agents that don't write the file, plus tests/fixtures/fake_acp.lua.

## Tests

- Behavior is tested through the fake ACP agent: the `SEPAL_*` variables at the top of tests/fixtures/fake_acp.lua script what it does. Add a new one to `reset()` in tests/run.lua too, or it leaks into later tests.
- Each test starts clean (`isolate()`: no tasks, windows, buffers or config from the one before) and may run in any nvim of the split. One that goes on from the test above passes `true` as `test`'s third argument, and `SEPAL_TEST` must match both.
- Wait with `idle()` (tasks done) or `settled()` (a land or undo done), never a sleep.
