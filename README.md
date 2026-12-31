# sepal.nvim

Delegate, verify, land. You write a task in Neovim and an agent (Claude by default, or any agent with
an ACP adapter or a terminal UI) works on it in a separate Git worktree, leaving your files alone while it works. sepal runs the task's check and can land the
result as unstaged changes, or wait for you to review it first. Keep working while the agent runs,
or open its chat to watch it.

In auto mode, an ACP agent can delegate parts of a big task to fresh subagents. You can also ask a read-only question or get an implementation guide.
The inbox keeps tasks, check results and agent decisions across restarts; review a task's diff there
or use the Git tools you already use.

## Demo

[![Sepal demo: draft a swarm, run two tasks in parallel, then land and review the checked changes](doc/demo.gif)](doc/demo.mp4)

[Watch the MP4](doc/demo.mp4) or try the same workflow with a simulated agent:
`nvim -u tests/demo.lua` from this repository.

## Requirements

- Neovim 0.12+
- an agent: Claude's [ACP](https://agentclientprotocol.com) adapter (`claude-agent-acp`, the default), any other agent with an ACP adapter (`pi-acp`, `codex-acp`, `opencode acp`, Antigravity's `agy acp`…), or any CLI agent in a terminal (see Agents)
- Git with `git cat-file --batch -Z` support, and a Git repo to work in
- `sh` for checks and worktree preparation
- optional: [fff.nvim](https://github.com/dmtrKovalenko/fff.nvim) to pick files for a task
- optional: [fidget.nvim](https://github.com/j-hui/fidget.nvim) for progress and info notifications
- optional: [which-key.nvim](https://github.com/folke/which-key.nvim) names a task draft's `<c-c>` keys "sepal"
- optional: `notify-send` (Linux) or `osascript` (macOS) for desktop notifications
- optional: [blink.cmp](https://github.com/Saghen/blink.cmp) for skill completion (see Skills)
- optional: [diff-ribbons.nvim](https://github.com/nukkua/diff-ribbons.nvim) for review ribbons, hunk actions and weighing hunks against a check
- optional: `wl-paste` (Wayland), `pngpaste` (macOS), or `xclip` (X11) to paste clipboard images

## Install

```lua
-- vim.pack
vim.pack.add({ "https://github.com/nukkua/sepal.nvim" })

-- lazy.nvim
{ "nukkua/sepal.nvim", opts = {} }
```

sepal runs `claude-agent-acp` by default (install it with `npm i -g @agentclientprotocol/claude-agent-acp`).
For another agent, set `cmd` to its ACP adapter, e.g. `require("sepal").setup({ cmd = { "pi-acp" } })`,
or list several in `agents` (see Agents). If a model name set by sepal (such as the default
`models.btw = "sonnet"`) isn't available to your agent, set that kind's model. Run
`:checkhealth sepal` to check your setup: it starts each agent and asks it which protocol it speaks.

## Tutorial

Five minutes, in any git repo of yours.

**1. Add two keys.**

```lua
vim.keymap.set({ "n", "x" }, "<leader>as", ":Sepal task<cr>", { desc = "Agent: new task" })
vim.keymap.set("n", "<leader>ai", "<cmd>Sepal inbox<cr>", { desc = "Agent: inbox" })
```

**2. Write a task.** Select the code you mean (or don't) and press `<leader>as`, then pick what kind of task it is:
`f` feat (one agent, no delegation), `n` auto (the agent can delegate through sepal), `s` swarm (plan
separate tasks), `b` btw (a question) or `g` guide (a guide you code from).
Each kind shows what it does and the logo and model of its agent;
with several `agents` you pick the agent next (see Agents). `<CR>` repeats the last choice marked with `●`
(initially feat). A buffer opens above your code:

```
Goal: Finish queued tasks in ThreadPool::shutdown() before stopping, refuse new ones.

Done when: make test

Selection: src/pool.cpp:40-52
...

Files:
- @src/pool.cpp
```

`Done when:` is the check: a shell command that has to pass. sepal tells the agent to run only
narrower tests, then runs the check itself after the agent's turn. On failure it sends 40 lines of the output
(cut, its first lines saying what failed, then its end; all of it in `.sepal/check.log`) to the agent for up to `retries` more tries; a retry
that fails the same way ends the retries early. Leave the line empty or delete it to use the `check`
option (unset by default: no check).

Run `:SepalConfig` once per repo. Edit the two commands, then `:w` to save or `:q!` to cancel:

```text
Format: prettier --write --ignore-unknown
Done when: npm test
```

`Format` gets the changed files as arguments. `Done when` runs in the worktree. Clear either
value or type `off` to disable it. `:w` updates `Format files:` and `Tests:` in the root `AGENTS.md`
(creating it if needed), keeping the rest of the file. You can also edit those lines by hand:

```markdown
- Format files: `prettier --write --ignore-unknown`
- Tests: `npm test`
```

The editor suggests `auto` for installed formatters the repo declares (see How it works), and a
check from Makefile, package.json, Cargo, Go or pytest. **Suggestions don't run until you save.**
Existing commands in `CLAUDE.md` still work where `AGENTS.md` has no entry (`Test:` also works).
Global `format` and `check` options take priority if set.

A feat, an auto task or a swarm with the feat template starts with that `Done when:`. Change it
for just this task, or delete the line to skip the repo check. The draft names the formatter
above the task. `<c-c><c-f>` adds more files.

Fields you leave empty (`Done when:` or `Files:` with nothing under it, say) aren't sent; code in a ``` block is
sent as it is. An empty `Goal:` sends nothing.

**3. Send it.** `<c-c><c-c>`. The buffer closes and you get `working on it: Finish queued tasks…`.
Keep coding. You can send more tasks, and they run in parallel, each in its own worktree (up to
`max_running`, the rest wait as `queued`). Outside a git repo, or if your work tree can't be saved,
the task comes back in its buffer.

**4. It lands.** When the check passes and the change applies cleanly:

```
✔ landed: Finish queued tasks… · 2 files +31 −4 · make test ✔
· shutdown() blocks until the queue is empty
· tasks submitted after shutdown() throw std::runtime_error
```

The changes are now in your files, unstaged. The lines starting with `·` are the decisions the
agent made on its own. To review before landing, send with `<c-c><c-w>` instead: the result waits
as `ready` in the inbox until you press `L`.

**5. Review it like a teammate's change.** `git diff`, gitsigns, fugitive: whatever you use. Don't
like it? `:Sepal undo` takes it back out. Your own edits since the task started stay in both
cases where they merge cleanly; overlapping edits can leave conflict markers. Save any modified
buffers for affected files before landing or undoing.

**6. When something needs you,** you get a warning instead. Open `<leader>ai`:

```
<CR> diff  U undo  r reply  o chat  g? all keys

✔ Finish queued tasks on shutdown           landed        +31 −4  ✔  2m
    ✔ make test
    · shutdown() blocks until the queue is empty
✘ flaky test                                check failed  +3  −1  ✘  5m
    ✘ make test
    │ FAIL test_timeout (expected 100ms, got 140ms)
▲ rename Config                             needs you     +40 −40    9m
    it overlaps your edits in src/config.rs: L lands it with conflict markers
```

The top line shows the main keys for the task under the cursor, and `g?` lists them all. Tasks with
nothing left to do are dimmed. The rest is a buffer's: `u`, `za`, `q` work as anywhere in vim.

The inbox is edited like a buffer, as in oil.nvim: `dd` a task's line (it takes the lines under it too) and `:w` drops it (running tasks stay),
`u` before `:w` takes it back. Copy a line (`yyp`) and `:w` opens a new task with that task's text,
to add to and send. Several copies open their drafts one after another, each once the one before is
sent or discarded. For a ready, landed, check-failed, needs-you or stopped task with a chat, edit a
`·` decision and `:w` sends the change back to that chat. `u` before `:w` takes it back; changing
the number of `·` lines doesn't send anything.

Under each task are the lines worth reading: why it needs you, the error, its check, the first lines of a
failing check, the `·` decisions, conflict markers it left, its files with their `+`/`−` counts. A
running task shows what its agent is on (`Edit src/pool.cpp`).

- `r` opens a reply to a task with a chat ("the timeout is 200ms on CI"). `<c-c><c-c>` sends it;
  `<c-c><c-k>` discards it. The agent continues in the same chat. For a feat or auto task, sepal checks the
  result again and lands only what's new, following the task's landing mode. While the agent works, the
  reply waits and is sent when its turn ends, before the check; until then it shows under the task.
- `c` continues a task that was cut short (Neovim quit, `x`, a timeout, the agent crashed): what it had done
  is kept and the agent picks up in the same chat; one whose agent never started starts over. One cut
  short while sepal ran its check only has the check run again, on what the agent had finished (with
  `prepare` and a fresh `retries` budget), and the agent isn't sent anything unless it fails.
- `o` shows the agent's chat, live while it works (when it asks a permission, `o` answers it like `a`, also in the panel). See Watching.
- `O` (also in the panel) shows the task as a graph in a tab of its own: its box, then its stages (queued, running,
  formatting, checking, landed) with the one it's at marked, or where it failed or was cut short, redrawn as it
  moves. Those done read in the past (`✔ ran`), those to come as what's left to do (`○ check`). A stage it doesn't have (no formatter, no check) isn't shown. On a swarm with a plan: the plan (see Swarm).
- `a` answers a task that asks for a permission (`▲ … · a in :Sepal inbox answers`): pick one of
  the agent's options. See Permissions.
- `x` stops a running or queued task (including preparation, formatting or checking, with every process they started; work so far is kept).
- `m` picks the model of the task's next run: a queued task starts on it; `r` and `c` use it
  for tasks that have already started. Picking a model from `agents` also selects that agent.
  Switching to an agent with another `cmd` clears the task's saved session, since the new agent
  can't resume it. On a planned swarm, `m` picks a plan item's model (all of them on the plan's own
  line); on a swarmed plan, it picks the verification model.
- `M` edits the agents themselves (`:Sepal models`), in a buffer edited like the inbox: one line per
  agent as `key name cmd provider model transport` (`-` for an empty field; the provider is the part of
  the model before the `/`, as in `devin/fusion`; transport `acp` (`-`) or `term`; a dim header names
  each field). Edit lines, `dd` one to delete the agent, add a line for a new one; `:w` checks every
  line (a cmd, a known transport, no provider without a model) and saves the list, keeping each
  agent's other fields (`env`, `mode`, `readonly_mode`, `options`, the `term` patterns) and extra `cmd` arguments. It is kept in `agents.json` in the `worktrees` directory,
  which wins over the `agents` option from then on; delete that file to go back to it. `q` closes.
- `L` lands a task, `U` takes a landed one back out, `C` drops the tasks that are over (`:Sepal clean`).
- `B` makes branch `sepal/<id>` of a task's result instead: one commit titled like the task, on the
  `HEAD` it started from (with what you hadn't committed then), ready to push for a PR.
- `<CR>` reviews what the task changed in a new tab: each file's `base` and `result` side by side, all of them
  in a location list (it looks like the quickfix one) with their `+`/`−` counts (`]q` `[q` or `]l` `[l` next file, `]c` next change, `gf` the file in
  your work tree, `q` closes). A decision that ends in `(path:line)` shows above that line.
  `gc` comments on the line under the cursor, `gC` sends the comments to the task's chat as a reply
  (`path:line: comment` each), like `r`: the agent addresses them and the check runs again.
  With [diff-ribbons.nvim](https://github.com/nukkua/diff-ribbons.nvim), ribbons connect matching
  changes across the panes. With hunk actions supported, `:DiffRibbonsApply` applies the current hunk and
  `:DiffRibbonsRevert` reverses it in your local buffer (`gf` opens it; write to save). These
  actions do not change the task result or stage anything. They require an existing text file
  and refuse overlapping edits or changes to file line endings.
  With a recent diff-ribbons.nvim and Neovim's internal diff (`diffexpr` unset),
  `gW` (or `:Sepal weigh`) runs the task's check on the full
  result and then once per eligible text hunk with just that hunk reverted. If the check still
  passes, the ribbon becomes a thin line: **this check** didn't need that hunk, not proof the
  change is unnecessary. This runs in a disposable worktree without the task's prepare step;
  press `gW` again to cancel. Results are reused when reopening that revision in the same
  Neovim session. Unsupported changes (such as binaries) are skipped; a failing baseline
  leaves the ribbons unchanged.
- Each task is a fold, closed until you open it (a swarm's starts open): `za` collapses or expands
  the lines under it, `zM`/`zR` all of them.
  `q` closes the inbox.

That's all of it: write, send, keep working, read the `·` lines.

### Btw

`b` instead of `f` asks the agent something about the project ("where are retries configured?").
The buffer is just a line for the question and `Files:`. Write it and send it with `<c-c><c-c>` (a
btw is sent as you wrote it: no `<c-c><c-w>`, no `<c-c><c-s>`). It runs on a cheaper model (sonnet by default, see
`models`), read-only in a throwaway worktree of your work tree (removed after), and it doesn't
wait for a `max_running` slot. You get the start of the answer as a notification, and
`<CR>` in the inbox shows all of it. Nothing it does lands. `r` asks a follow-up and `o` opens its chat. Copying its line (`yyp`, `:w`) turns the answer into
a feat: a draft with the question and the answer under `Asked:`/`Answer:` as context,
you write the `Goal:` and send it. The draft keeps the btw's agent; `<c-c><c-a>` picks another model.

For a new ACP question naming a symbol like `load_item`, `fooBar` or `run()`, sepal tries `find_symbol`
locally on the snapshot. If the result fits in 2,400 bytes, it sends those source lines (plus the function's
body when there is a single short multi-line definition and both fit in 3,200 bytes) with the question
instead of attaching its MCP server for that turn (`agy` keeps the server attached, since its lazy
schemas are cheap while follow-up reads are not). If its matches in docs are what makes it too long, they
are left out and the question says so. The agent still has its own tools. A miss, a long
result or a timeout keeps the usual tools. An existing `Context:` section, `$SEPAL_MCP_TOOLS` or a
small repo skips this shortcut. Edits and follow-ups are unchanged.

### Guide

`g` is a btw for a change you want to write yourself: describe the bug, feature or change and send it
with `<c-c><c-c>`. It runs like a btw (read-only in your repo, no worktree, no check, nothing lands) but
answers with an implementation guide for a senior engineer new to the code: TL;DR, mental model, a
change plan of steps (where, what, why, watch out), verification and open decisions. `<CR>` in the inbox
reads it. Its model is `models.guide` (unset: the agent's default).

### Delegation

Use **feat** (`f`) to keep the work with one agent. Only **auto** (`n`) gives the agent sepal's
`delegate` tool. Both use `models.implement` and give you one result. Auto controls delegation, not
landing: `<c-c><c-w>` still waits for your review. Use **swarm** (`s`) to see the plan and manage
separate tasks yourself.

In auto, sepal asks the ACP agent to work alone unless it needs to read
about 10,000 lines or more in 2 to 4 independent parts. Then it should use only sepal's MCP tool
`delegate`. If the tool is missing or fails, the agent should finish the work itself. Sepal disables
Claude's built-in `Agent`/`Task` via `claude-agent-acp` (and `ScheduleWakeup`, `ReportFindings`, `ListAgents` and
`SendMessage`, no use in a task's session, whose descriptions cost about 3,200 tokens a turn); other adapters are instructed not to launch
subagents, but may not enforce it.

The threshold comes from Go, Python and JavaScript repos: under about
5,000 lines a single agent cost about half, over 11,000 it cost 2 to 3 times more, and in between it depended on the repo
(`tests/split_tasks.lua` measures it on yours).
One call takes a `task` or up to 16 `tasks`. Independent parts run in parallel, each with its own chat and
checkout of the task's current files. `after: [1, 2]` waits for parts 1 and 2 and sees their changes.
A failed part skips its dependents, not unrelated work. The caller gets brief results in order (about 4 KB
total), not the workers' conversations. The task's chat (`o`) shows which models took which parts.
The panel lists the parts under the task's card while they work and after, until you quit Neovim: number, logo, model
and state, then `in parallel` or `after 1, 2` (the parts it waits for) and its files.

Workers only investigate unless given `edit: true`. Successful edits without conflicts go back to the
**task's worktree**, never directly to your files. You get one check, diff and undo. The waiting parent
lends its slot, so `max_running = 1` runs the parts sequentially. The task's permissions, timeout, reported-cost
budget and stop apply to its workers too. Workers, a swarm's tasks, read-only
sessions and terminal agents can't delegate.

By default workers use the caller's agent. To route them automatically, set `models.delegate` to agent keys,
names or model IDs from your `agents`. For example, with DeepSeek keyed `d` and Opus keyed `o`:

```lua
models = { delegate = { easy = "d", medium = "d", hard = "o" } },
```

The agent rates each part rather than picking a model. Missing difficulty defaults to `easy`.
The same mapping applies to the explicit swarm planner; you can still change its picks before starting.

### Swarm

`s` swarm (`orchestrate` in the `models` keys and the Lua API) lets you plan and review separate tasks. Write it like a feat
(with `task_sharpen` set it starts as just your idea and `Files:`, and `<c-c><c-s>` writes it) and
send it: `<c-c><c-c>` plans it, `<c-c><c-w>` plans it and has its tasks wait for `L`. The agent reads
your repo (read-only, like a btw, on `models.orchestrate`) and plans it. It decides how many tasks
there are (as few as the work needs), what each one does and checks, and each one's difficulty
(with `models.delegate`) or model (otherwise, from `agents` or the default). A multi-task swarm waits in the inbox
as `planned`, its plan unfolded:

```
◇ planned      1m   retries for the client    make test
    1. [opus] Retry with backoff in client.ts
    2. [haiku] Document the retry option
```

- `m` on an item changes its model: one of your `agents`' models (each agent's key, as in `:Sepal task`, or its number; the task then runs on that
  agent), one of the `models` option's (numbered after the agents), `d` default (the swarm agent's
  configured model, otherwise the feat's default) or `o` one you type (`d` and `o` move to `-` and
  `/` when an agent uses those keys). `m`
  on the swarm's own line changes all of them. You can also edit the `[model]` in the line and `:w`.
  `dd` an item (or move it) and `:w` drops (or reorders) it.
- `s` swarms it: each item becomes a task of its own, run with its model and checked with its
  `Done when:` (the swarm's own if it has none). Each is told the plan's other tasks, so it does only
  its part. All of them start from one snapshot of your work
  tree, run in parallel up to `max_running`, and land the way you sent the swarm (`<c-c><c-c>` by
  themselves, `<c-c><c-w>` on `L`). The swarm stays as `swarmed`.
- A task that needs another's changes waits for it: the planner lists the earlier tasks it needs
  in `"after"` (plan.json), shown as `(after 1)` on its line. It starts once all of those have
  landed, from your work tree with their changes in it; the rest start at `s`. Example: 1 adds
  retry to the client, 2 adds the `--retry` flag to the CLI, 3 documents both and is
  `"after": [1, 2]`: 1 and 2 start together at `s`, 3 once both have landed. Reordering or
  dropping items with `:w` renumbers them, and a task is never after a later one. The planner keeps
  tasks separable when it can (one task does both halves rather than two chained) and uses `"after"`
  only when a task can't do without another's changes.
- Once all of a swarm's tasks have landed, sepal runs the swarm's `Done when:` once on them together
  (a throwaway worktree of your work tree, with `prepare`): `✔` on the swarm when it passes; when it
  fails the swarm `needs` you, with the end of the output. Nothing is taken back.
- No single check is trusted alone: with `models.verify` set (or a verify model picked with `m`), once
  that check passes (or there is none) the tasks are verified by themselves, like `v` below. The swarm
  stays `swarmed` only if both pass. Unset, no agent runs until you press `v`.
- `o` (or `:Sepal graph`) on a swarm with a plan shows the plan as a graph in a tab of its own: the planner's box on top
  (its logo, model and status) with arrows down to the tasks it can start at once, then a column per
  step, the tasks side by side in one are separable, each box with what its agent will do, its logo,
  model and status, centered and redrawn as they move. On any other task, `O` shows its stages.
- `v` once a swarm is swarmed and its tasks are over: the planner verifies them, in its own chat (read-only,
  in your repo). It gets each task's instructions, its status, any check outcome and the diff
  of any saved result (past 30 kB in all, the `git diff` command for what doesn't fit), and says whether the task did what it was asked and what to ask of
  it if not, also when it weakened a test to pass or went beyond its task. A task it rejects (in
  `verdict.json`; a plain reply is only shown) makes the swarm `needs` you, and an ok doesn't
  outvote a failed check. `<CR>` reads the verdict under the swarm. It runs on `models.verify`
  (unset: the planner's model); `m` on the swarm picks another model. `v` on a ready or landed task: `models.verify`, or
  when unset you pick a model (an agent's model runs on that agent) and a new btw on it reviews the
  task's diff against its task, in a chat of its own; the task stays as it is.
- `r` asks for a different plan, `<CR>` reads the agent's whole reply. A reply without a `Plan:`
  list fails; `r` asks again.

### Best of n

Set `tournament` to two or more models (`{ "opus", "sonnet", "gpt-5" }`; an `agents` entry with that
model, key or name runs it, else the task's agent with that model); unset, `<c-c><c-n>` runs on every
model of your `agents`. `<c-c><c-n>` in a feat runs it once per model, in parallel. When all are over,
of those that pass the check the one with the fewest hunks the check passes without wins (each is
weighed like `gW`, one after the other), then the fewest changed lines, files and retries (test files, like `tests/` or `*_test.*`,
count in neither: adding tests doesn't lose): it lands by itself, the others are dropped. If none passes, they all stay in the inbox. It only runs
when you ask for it with that key: a task whose check fails gets its `retries`, `tournament` set or not.

Set `escalate` to a stronger model (or an `agents` key or name): a feat whose check still
fails after its retries (or fails the same way twice) runs once more on it, in a fresh worktree of
where it started, with the task and the check's last output but not the first try's chat or changes.
It doesn't when you stopped it, when it already runs on that model, or once it has escalated; if it
fails again, the task is `failed` with the stronger try's result. The inbox entry keeps both tries'
metrics and their total (`escalated`).

If the plan has only one task, it doesn't wait in the inbox for `s`: the task starts at once,
still landing the way you sent the swarm (`<c-c><c-c>` by itself, `<c-c><c-w>` on `L`).

To try it by hand, run `nvim -u tests/demo.lua`: a throwaway repo with a fake agent that plans two
tasks. `SEPAL_DEMO_REAL=1 nvim -u tests/demo.lua` uses Claude's ACP adapter instead.

## Setup

`setup()` is optional. These are the defaults:

```lua
require("sepal").setup({
  cmd = { "claude-agent-acp" }, -- the agent: an ACP adapter's argv (see Agents)
  check = nil,         -- the check for tasks without a `Done when:` line, e.g. "make test"
  format = nil,        -- nil: this repo's Format files (:SepalConfig); a shell command: with it, in every repo; false: never
  retries = 1,         -- when the check fails, the agent gets its output and this many more tries (a retry that fails the same way ends them early)
  tournament = nil,    -- models for a best of n, { "opus", "sonnet" }: <c-c><c-n> runs a feat on each (see Best of n)
  escalate = nil,      -- a model (or an agents key or name) a feat whose check still fails after its retries reruns on once, from scratch (see Best of n)
  land = "auto",       -- fallback when no mode was chosen (e.g. :Sepal qf); "manual" waits for L
  prepare = nil,       -- shell command run in each new worktree first ($SEPAL_ROOT is your repo)
  worktrees = vim.fs.joinpath(vim.fn.stdpath("state"), "sepal"), -- where worktrees and the inbox live
  task_sharpen = nil,  -- argv: sepal's prompt on stdin -> finished task on stdout (see Tasks)
  max_running = 3,     -- concurrent feats (at least 1, or nil for no limit); the rest wait as "queued"
  timeout = nil,       -- minutes an agent's turn may run before it's stopped (what it did is kept); a feat's agent is told; nil: no limit
  budget = nil,        -- US dollars a turn may spend before it's stopped (when the agent reports its cost); nil: no limit
  models = { btw = "sonnet" }, -- each task kind's model; implement = nil: the agent's default; guide: g's; orchestrate: the swarm planner's; verify: v's, and verifies a landed swarm by itself (nil: only on v, the planner's; on a ready or landed task v asks which)
  agents = nil,        -- agents :Sepal task asks you to pick from (see Agents)
  permissions = "worktree", -- the agent's permission requests: "worktree" allows those inside the task's worktree and asks the rest, "ask", "allow"
  panel_width = 46,    -- :Sepal panel's width: columns, or a share of the editor's: "30%" (or 0.3)
  sakura = true,       -- blossom colors for sepal's accents; false: use theme links for those groups
  diff_ribbons = true, -- use the optional diff-ribbons.nvim gutter in task review
  highlights = {},     -- Sepal* group -> nvim_set_hl spec, over everything: { SepalOk = { fg = "#a3be8c" } }
  icons = {},          -- inbox status -> icon: { landed = "✔", running = "~" }
  skills = {},         -- name -> SKILL.md path or text, over ~/.claude/skills and ~/.pi/agent/skills; /name in a task makes the agent use it: { how = "~/.claude/skills/how/SKILL.md" }
})
```

### Agents

sepal talks to agents through a transport, with nothing agent-specific in sepal: `acp` (the
default) for any agent with an [Agent Client Protocol](https://agentclientprotocol.com) adapter,
`term` for any CLI agent in a terminal. With `agents`, `:Sepal task` asks which agent after the
kind: by its `key`, or `1`, `2`… (its place in the list) without one. With only one agent, it is
used without asking; unset, `cmd` is used. An agent's `model` wins over the kind's entry in
`models`.

An `agents` entry with `transport` runs any other agent, with nothing agent-specific in sepal:

```lua
agents = {
  { key = "c", name = "Claude", transport = "acp", cmd = { "npx", "-y", "@agentclientprotocol/claude-agent-acp" },
    mode = "acceptEdits", readonly_mode = "plan" },
  { key = "x", name = "Codex", transport = "acp", cmd = { "codex-acp" } },
  { key = "o", name = "OpenCode", transport = "acp", cmd = { "opencode", "acp" } },
  { key = "a", name = "Antigravity", cmd = "agy", model = "helium:high", readonly_mode = "plan" }, -- runs agy acp in its auto mode
  { key = "t", name = "Some CLI", transport = "term", cmd = { "some-agent" },
    idle = "^%s*>%s*$", blocked = "Allow%?", submit = "\r", idle_ms = 1500 },
}
```

(Check each adapter's install instructions for its command.) Each entry takes `cmd` (a command
string or argv), `transport` (`"acp"` when unset), `model`, `name` (picker label), `key`, `env`
(the agent's environment), `mode`, `readonly_mode` and `options` (an ACP session's other config
options, id -> value, e.g. `{ effort = "low" }` for `claude-agent-acp`: lower effort
answers sooner, but levels don't match across models: try yours again when you change model; `{ fast = "on" }` its fast mode, the same model sooner at a higher price; one it
doesn't offer warns). A config from before transports, with
`cmd = "claude"` or `"pi"`, runs `claude-agent-acp` or `pi-acp` instead, and `cmd = "agy"`
Antigravity's `agy acp`, in its `auto` mode unless `mode` (or `readonly_mode`, for read-only runs) says otherwise (claude's
`--permission-mode` becomes `mode` and its `--effort` the `effort` option; other `args` are
dropped).

- `transport = "acp"`: any agent with an [Agent Client Protocol](https://agentclientprotocol.com)
  adapter (protocol version 1). sepal offers it no file system or terminal of its own: it works in
  the task's worktree with its own tools and sepal's MCP server's. Apart from [delegate](#delegation),
  the tools are read-only (allowed like a search; a client may run them unasked; `$SEPAL_MCP_TOOLS`, names comma-separated, narrows them; `$SEPAL_MCP_PROFILE`, a file, gets a line per call: its time, its answer's bytes and what was asked): `outline_file` lists a file's functions as `start-end: signature` (treesitter, a Vue or Svelte file's script included, or keywords and indentation without a
  parser for it; a file of 120 lines or fewer comes whole;
  a doc without definitions lists its markdown headings or vimdoc tags; at 200 entries or the byte limit it gives the `path:<line>` to
  continue from), gives the lines of `path:10-40,90-120` and maps a directory: its files with their line counts and top-level names, its directories with their files' names when they fit a line, `find_symbol` where
  a name is defined and used, each use with the function it's in (`M.acquire > done`: a local one's owner too; several names share the answer's lines, identical results shown once).
  `get_definition` gives a name's full source (a long class comes as its members' signatures; past 5 of a name, 3 and the rest's lines to pick from) and the definitions using it with the lines that do (`callers: true`: their source too, a long one's around the use, then every other line with the name, and that it's all of them when it is).
  Both need a git repo and see new files that aren't ignored. Both prefer `foo`'s definition for `foo.name` (in Lua, also `M.name` in `foo.lua` or `foo/init.lua`), but look for `.name` uses on any receiver. `get_definition` labels alternatives.
  Each takes several names or paths in one call. A single existing path can contain spaces; in a list or for a deleted file,
  double-quote it (`"app config.lua":10-20 other.lua`). `find_symbol`, `get_definition` and `search_code` accept `path`: files, directories or globs (`lua/` for just the plugin, `file:10` from line 10, `file:10-40,90-120` for those ranges); one that isn't there is said. `code: true` leaves docs out of `find_symbol` and `search_code` (unless `path` is only docs), `context: 2` shows that many lines around each match of `search_code` (about 60 lines an answer, then only the matches).
  `search_code` greps a Perl regex (one that matches nothing is searched as text, and another dialect's escapes are pointed out) and
  says which definition or doc section each match is in, with its lines (too many: some of every file, and the `path:<line>` to go on from; long lines come whole up to 4,000 bytes an answer, then cut around the match).
  Follow `… more` from `find_symbol` with `search_code` and the given `path:<line>`. If not all matches were examined, the tools say so.
  A cut list puts the files the session asked about first, tests and docs
  last; a miss names
  what is near it (the file elsewhere, identifiers containing it; a name defined outside `path`: its code uses there, or up to two definitions). A repo with 150 KB of text or less skips these search tools, not `delegate`: a grep is as cheap there
  (`$SEPAL_MCP_TOOLS` offers those it names anyway). By default, search tools are attached only on read-only runs (`btw`, `guide`, `orchestrate`), where they cut tokens across Claude, Pi and Antigravity; `feat` and `auto` edits skip them (`auto` keeps `delegate`), because every model measured edited on fewer tokens without them. `$SEPAL_MCP_TOOLS` overrides this too.
  pi never starts a session's servers (`pi-acp` passes them on unread), so sepal runs pi through its
  own wrapper (`pi/pi`, a shim around `$PI_ACP_PI_COMMAND` or `pi`) whose extension registers it.
  The panel shows its tool calls, its `usage_update`s fill
  the context bar, and `o` opens a read-only chat of the run (its thinking quoted as it streams, kept while Neovim runs). A model is
  set through the session's model option when the adapter offers that model (`claude-agent-acp`
  takes `opus`, `sonnet`, `haiku` or a full id, `claude-haiku-5-5` being the one it names Haiku 5.5;
  `pi-acp` its `provider/model` ids, or the id alone when one provider has it: `fusion`;
  `agy acp` its `model` and `thought_level` options: `helium:high`, `hydrogen:low`, or a listed id
  like `gemini-helium-low`); one it doesn't
  offer warns `▲ …: the agent has no model sonnet: it runs on devin/fusion` and the task runs on
  the agent's own. Each turn is a
  session; the next one (a retry, `r`, `c`) loads it when the adapter can, else starts a new one
  with the task again. Its permission requests follow `permissions` (see Permissions).
- `transport = "term"`: any CLI agent in a hidden terminal (`o` shows it). The task is pasted in
  (bracketed paste, so its lines stay one prompt), then `submit` (default `"\r"`). Its turn is over
  once its screen has been quiet for `idle_ms` (default 1500) with its last line matching the Lua
  pattern `idle` (default `^%s*>%s*$`). A last
  line matching `blocked` warns that it needs you, answered in the terminal (`:Sepal open`). A slow
  tool can look idle: the check is the judge.

Instead of sepal parsing its reply, such an agent writes files in its worktree's `.sepal/` (it
never lands, branches or shows in a diff): `result.md` (a summary line, then a `- ` line per
decision: the `·` lines), a swarm planner's `plan.json` (`[{ "title", "goal", "done_when", "model",
"files", "context", "shared", "after" }]`; `context`: the lines the planner already read that the task needs, each
`path:start-end what is there`, sent as a `Context` section its agent reads instead of searching again; `shared`
(optional): the signatures, names and formats it shares with other tasks, sent as a `Shared` section to keep exactly; one that is invalid is an error, `r` asks again; a model none of your agents has runs on the
default, said in its assumptions) and a verify's `verdict.json`. When
one is missing, its reply is read instead (a `Plan:` list, `Assumptions:` lines). Btw, guide, swarm and verify runs are
read-only: in a throwaway worktree of your work tree (removed after), so your repo stays as it is
whatever the agent does; on ACP the writes it asks for are denied (except to `.sepal/`; Claude or agy in `auto` doesn't ask), and with
`readonly_mode` the session switches to that mode of the agent's if it has one (in Claude's plan
mode it can't write `.sepal/`: its reply is read instead).

Claude through its ACP adapter runs on the Agent SDK, which draws from your Claude plan's limits
as of this writing.

#### Tokens left

Every ACP agent whose adapter reports `usage_update` (and, on a Claude plan, `quota/status_update`) is told what it has
left so it can pace a long task and finish before it runs out (terminal agents don't report usage):

```
context: 371955 of 400000 tokens left · 5-hour limit: 79% left · Weekly limit: 87% left
```

The context is the numbers of the [context bar](#context-bar): the session's real window, higher again after a
compaction. The limits are your Claude plan's, once Claude Code reports them (never with an API key). Delivery uses the
best channel each adapter supports, from one shared file written by `acp.lua`:

- **Claude (`claude-agent-acp`)**: a session [hook](https://code.claude.com/docs/en/hooks) (`PostToolBatch`, plus
  `SessionStart` on `compact`) prints the line after every tool call, including edits; your own settings aren't touched
  and internal subagents don't get it.
- **Pi (`pi-acp`)**: sepal's `pi/sepal.ts` extension appends the line to each top-level `tool_result` (even on edits
  without MCP), falling back to pi's own `getContextUsage()` before the first `usage_update` arrives.
- **Other ACP adapters (`agy`, `codex-acp`, `opencode acp`, …)**: sepal's MCP server appends the line to tool answers
  when attached (read-only runs and `delegate`), and `acp.lua` appends it to subsequent `session/prompt` turns (retries,
  `r`, `c`) whenever usage or quota is known.

It's advice, not a limit: `timeout` and `budget` are what stops a turn. Off for any agent via `SEPAL_TOKENS_LEFT=off`
in the agent's `env` or your shell's (for Claude, `CLAUDE_CODE_TOTAL_TOKENS_REMINDER` in `env` is also honored;
`"padded-countdown"` uses Claude Code's own counter instead, undocumented):

```lua
env = { SEPAL_TOKENS_LEFT = "off" }
```

What is known about it:

- On sepal's transport, two small edits of this repo, Opus 5.6, 5 runs with the line and 5 without: all right, $0.156
  against $0.185 a run. Too few and too short to call a gain: they show it does no harm. `nvim -l tests/left_agents.lua` measures
  it again, on your own tasks too (it spends your quota).
- ProgramBench, long coding tasks in one 1M window, Anthropic's
  [system card](https://www.anthropic.com/document/claude-opus-5-6-sonnet-5-6-system-card) (8.10.1): shown its remaining context, Opus 5.6 goes from 78.6% to 95.4% and Sonnet 5.6 from
  80.5% to 92.6%; Opus 5.5 stays at 91%. Without it Opus 5.6 ran out of context before submitting on 52% of the tasks.
  That harness is mini-swe-agent, not Claude Code (which compacts): expect less here, least on short tasks.
- [Budget-Aware Tool-Use](https://arxiv.org/abs/2511.17006): the budget left after each tool result, on search agents:
  12.6% to 14.6% on BrowseComp, and the same accuracy for 31% less cost (Gemini 2.5 Pro).
- [BAGEN](https://arxiv.org/abs/2606.00198): agents judge their remaining budget badly by themselves, and too optimistically.
- The risk: a model that sees little left may [do less or stop early](https://platform.claude.com/docs/en/build-with-claude/task-budgets).
  sepal tells it at the start that a full context is compacted and the work goes on.
- Its cost: about 45 tokens each time, some $0.08 per 100 at Opus 5.6's API prices (an estimate).

### Colors

Everything sepal draws uses its own groups, linked to your colorscheme's: `SepalTitle` (Title),
`SepalAccent` (Special), `SepalInfo` (DiagnosticInfo), `SepalDim` (Comment), `SepalAdded`, `SepalRemoved`, `SepalInboxFolded`, `SepalPanelTitle` (@markup.strong), and
`SepalShimmer` (SepalPanelTitle: the light running over a working task in the panel). With
`sakura = true` (the default) the title, accent, info and shimmer groups use cherry-blossom colors, a
lighter set on a dark background and a deeper one on a light background. The states don't follow
the theme: `SepalOk` (✔ landed) is green, `SepalReady` (● ready, answered, planned: waiting for you) blue,
`SepalError` (✘ failed) red, `SepalWarn` (▲ needs you, ◌ stopped, interrupted) amber and undone uses `SepalRemoved`,
lighter on a dark background. A model's logo (and its name in the graph) takes its provider's
color: `SepalClaude` terracotta, `SepalOpenai` green, `SepalDeepseek` blue, swe/devin gray (`SepalDim`). A colorscheme that defines a `Sepal*`
group wins over sepal's defaults, and the `highlights` option wins over everything.

### Statusline

`require("sepal").status()` shows the tasks of the repo you're in: running (by their model's
provider logo, `~` until it's known), ready to land (`●`) and needing you (`▲`), e.g. `✻2 ●1 ▲1`,
or nothing when there are none. A
missed notification still shows there. sepal fires `User SepalChanged` and redraws the statusline
when the counts move.
Running includes queued, formatting and checking tasks; ready includes planned swarms; needing you
includes check failures and agent errors. `icons` overrides status icons and the provider logos
(`devin`, `pi`, `claude`, `openai`, `gemini`, `deepseek`, `opencode`, `antigravity`).

```lua
-- lualine
sections = { lualine_x = { require("sepal").status } }
-- plain statusline
vim.o.statusline = "%f %= %{v:lua.require'sepal'.status()}"
```

## Commands

| Command              | Does                                                                     |
| -------------------- | ------------------------------------------------------------------------ |
| `:[range]Sepal [task]` | write a task (with a range: those lines go in as a `Selection:`)         |
| `:SepalConfig`       | edit this repo's formatter and `Done when`; `:w` saves to `AGENTS.md` |
| `:Sepal inbox`       | every task of this repo and where it stands                              |
| `:Sepal panel`       | a board at the right: each task, what its agent is doing, a summary (toggle) |
| `:Sepal land`        | land the newest eligible task with a saved result (see How it works)     |
| `:Sepal undo`        | take the newest landed task back out                                     |
| `:Sepal open`        | watch the newest running task or task with a chat, in its agent         |
| `:Sepal stop`        | stop running and queued tasks, and close their chats                    |
| `:Sepal why`         | which landed task wrote the line under the cursor, and what it decided (see Why is this line here?) |
| `:Sepal models`      | edit the `agents` as a buffer: one line per agent, `:w` saves and keeps them (agents.json) |
| `:Sepal diagnostics` | send all diagnostics in the current file to one agent to fix, without a picker or draft |
| `:Sepal qf`          | the quickfix list as a planned swarm: one task per file, with its lines (`s` swarms it) |
| `:Sepal graph`       | the newest task's stages as a graph, or the plan of the swarm it's part of (`O` on any task in the inbox) |
| `:Sepal weigh`       | in a task review, weigh the hunks against its check (again to cancel) |
| `:Sepal clean`       | drop landed, no changes, undone, stopped, interrupted, answered and swarmed tasks |
| `:Sepal status`      | say how many tasks are running, ready and need you (the statusline's counts) |

For a one-key fix, map `:Sepal diagnostics`:

```lua
vim.keymap.set("n", "<leader>ad", "<cmd>Sepal diagnostics<cr>", { desc = "Agent: fix file diagnostics" })
```

Save the file first. This starts a feat with the default agent, `check` and `land`. It sends
Neovim's current diagnostics from all sources, with the repo-relative path, ranges, severity,
source, code, message and nearby numbered lines. Nothing starts for an ignored file, a file
outside this repo or a buffer with no diagnostics.

`:Sepal qf` opens the inbox with one plan item per file, containing its quickfix entries as
`lnum: text`. Use `m` to set models and `s` to start it, even if there's only one item. Its check
comes from `check` or the repo's `Tests:` command; landing follows `land`.

### Why is this line here?

`:Sepal why` is a blame for agent changes: on a line in your file, a float shows the landed task that wrote it, its
goal, its check, what the agent said and the decisions it made. Run it again to enter the float: `<CR>` opens
the task's diff, `o` its chat, `r` replies to it, `q` closes.

```lua
vim.keymap.set("n", "<leader>aw", "<cmd>Sepal why<cr>", { desc = "Agent: why is this line here" })
```

It compares contents, so it works with unsaved edits and after you commit. A line you changed since isn't
the task's anymore. Tasks you undo or drop (`dd`, `C`) are forgotten, and it doesn't follow renamed files.

## How it works

1. **Start**: your work tree (uncommitted and untracked files too) is saved as a commit, through a
   temporary index. Your own index and branches aren't touched. The agent gets a worktree of that
   commit, so it starts from the saved files on disk, not unsaved Neovim buffers: a warning names
   the files with unsaved changes.
2. **Work**: the agent runs in the worktree with the task, plus a few rules from sepal: it's alone, it
   should make the smallest complete change that follows the codebase's conventions and cover new
   non-trivial logic with a small test. It shouldn't commit, push, switch branches or run the full
   check itself. It reports anything left undone or unchecked and the decisions it made.
3. **Format**: after each turn of the agent sepal runs the configured formatter in the worktree.
   Without a command it skips this step. Set `Format: auto` in `:SepalConfig` to run each installed
   tool on the files of its language. The repo root declares the tools; sepal prefers the version
   in `node_modules` or `.venv`.

   | Formatter | Declared by |
   | --- | --- |
   | `stylua` | `stylua.toml` |
   | `biome`, else `prettier` | `biome.json`; `.prettierrc*`, `prettier.config.*`, `prettier` in `package.json` |
   | `black`, else `ruff` | `[tool.black]`; `[tool.ruff.format]` in `pyproject.toml`, `[format]` in `ruff.toml` |
   | `gofmt` | `go.mod` |
   | `rustfmt` | `Cargo.toml` |
   | `clang-format` | `.clang-format` |

   A command instead of `auto` gets every changed file after it, whatever its type
   (`my-formatter --write ./a.x ./b.y`), so it must be a command that takes files, not one for the whole repo.
   The `format` option is the same for every repo; `format = false` turns formatting off.

   A file that wasn't formatted before the task is left as the agent wrote it, so the diff only has the task's
   lines; the panel, the inbox and the task's graph (`O`) say how many were. A formatter's exit code doesn't fail the task (one that can't run is a warning): the check decides.
4. **Check**: sepal runs `Done when:` in the worktree itself. If it fails, the agent gets 40 lines of the output
   (cut, its first failures, then its end; all of it in `.sepal/check.log`) and `retries` more tries (a retry that fails the
   same way ends them early).
5. **Land**: the change is applied to your work tree as unstaged changes, a three-way merge per file
   (`git merge-file` for overlapping text edits), so cleanly merging edits are kept. In auto mode
   this happens on its own, but only when it's clean. If changes conflict or an affected buffer
   has unsaved changes, it waits as "needs you". Landing and undo handle executable bits and
   symlinks without merging through them. Manual landing can leave text conflict markers; where
   markers aren't possible (e.g. binary, symlink or delete/modify conflicts), it keeps your version.
6. The worktree is removed and the result stays as a commit (`refs/sepal/<id>/*`) until you drop
   the task. The inbox is saved per repo, so it survives a restart. A task that was running when
   Neovim quit (including queued, formatting or checking tasks) shows as "interrupted", and `c` continues it
   with what it had done so far (one cut short in its format or check reruns just those). If its initial
   snapshot never finished, send it again. While tasks run, `:qa` is refused as with unsaved changes;
   `:qa!` quits and stops them. Several Neovims can share a repo: each shows the others' tasks, and one
   that runs elsewhere can only be watched and stopped there. A damaged inbox file is kept next to the
   new one, as `….json.bad-…`.

Tasks move through `queued`, `running`, `formatting` (when the repo has a formatter), `checking`, then `ready` (manual landing) or `landed`.
No diff gives `no changes`, without running the check; exhausted checks give `check failed`; agent/setup errors give `failed`;
unsafe automatic landing gives `needs you`. Stopping gives `stopped`, undo gives `undone`.
Questions and guides finish as `answered`; a swarm becomes `swarmed` when its tasks start.
`L` / `:Sepal land` can also apply saved results from failed, stopped, interrupted or undone tasks:
it does not rerun the check. Dropping a task removes its refs, chat and pasted images, not landed edits.

## Tasks

| Key          | Action                                                                 |
| ------------ | ---------------------------------------------------------------------- |
| `<c-c><c-c>` | send the task and close the buffer; it lands by itself once it passes  |
| `<c-c><c-w>` | send the task and close the buffer; it waits in the inbox for `L`      |
| `<c-c><c-n>` | feat: send it as a best of n on the `tournament` models (see Best of n) |
| `<c-c><c-s>` | feat or auto: have `task_sharpen` sharpen it (clearer, not bigger); swarm: write it (`u` undoes) |
| `<c-c><c-a>` | pick the model it runs on (your agents' models by each agent's key, as in `:Sepal task`, or its number; the models option's; default `d` or one you type `o`, which move to `-` and `/` when an agent uses those keys; an agents' model runs on that agent) |
| `<c-c><c-f>` | add a file under `Files:` (fff.nvim if installed, else a prompt)       |
| `<c-c><c-p>` | paste the clipboard's image (wl-paste, xclip or pngpaste)             |
| `<c-c><c-k>` | discard the task                                                       |
| `<c-c><c-r>` | bring back the last draft you closed or discarded, in place of this one's text (`u` undoes) |

A dim line on top of the task shows who will work on it (the provider's logo and the model, or
the agent's name) and lists these keys, like the one on top of the inbox. A swarm's
`<c-c><c-c>` and `<c-c><c-w>` plan it (see Swarm); a btw or guide has only `<c-c><c-c>`. While
`task_sharpen` works, a spinner shows there; if you edit the task meanwhile, its answer is dropped
rather than overwriting your text.

`:'<,'>Sepal task` puts the selected lines in the task as a `Selection: path:10-20` code block and
lists the file. With a draft open, the selection is added to it. Closing the window drops the
draft, so `:Sepal task` always starts a new one; `<c-c><c-r>` in it brings the old text back (the last
one's, until you quit Neovim).

A pasted image is saved under `stdpath("cache")/sepal` and listed under `Files:` by its path; the
agent is allowed to read it. It stays while its task is in the inbox (`r` may need it again) and is
deleted with the task; images of discarded drafts go after a day.

### Skills

`skills` names skills a task can force: agents may already pick your skills on their own, and
`/name` as a word in the task makes the agent use that one. Below the task, once per skill, a `SKILL.md`
file is named for the agent to read (`Skill /name: read <path> first…`, so the files next to it still
work; the agent is allowed to read that folder), and a skill given as text is sent along
(`Skill /name:` and the text). Each value is
a path to a `SKILL.md` or the skill's text itself. Your Claude and Pi user skills
(`~/.claude/skills/<name>/SKILL.md`, `~/.pi/agent/skills/<name>/SKILL.md`) are found by name
without listing them. The roots follow `$CLAUDE_CONFIG_DIR` and `$PI_CODING_AGENT_DIR`. Claude's skill
wins over Pi's with the same name; an entry in `skills` wins over both:

```lua
require("sepal").setup({ skills = { how = "~/.claude/skills/how/SKILL.md", terse = "Answer in one line." } })
```

Typing `/` at the start of a word in the draft pops up the skill names (its `'omnifunc'`, `<c-x><c-o>`).
When blink.cmp is loaded, it handles the popup instead. Add the `sepal.blink` source for slash
completion with skill previews:

```lua
sources = { default = { "lsp", "path", "buffer", "sepal" }, providers = { sepal = { name = "sepal", module = "sepal.blink" } } }
```

### Writing the task for you

Set `task_sharpen` to a command that reads a prompt on stdin and prints the task. sepal writes
the prompt, so give it only the command. A swarm starts as just your idea and `Files:`, and
`<c-c><c-s>` has the command write the task from it. A feat or auto task keeps its fields, and `<c-c><c-s>`
sharpens them: clearer, not bigger. The command reads the code, names the real files and functions
in `Goal:`, adds `Constraints:` only where they must hold, makes `Done when:` one command that
proves it (keeping yours unless wrong), keeps your `Files:` and a `Selection:` block, and adds
nothing you didn't ask for. The answer replaces the buffer; `u` undoes it:

```lua
require("sepal").setup({
  task_sharpen = { "claude", "-p", "--model", "opus", "--effort", "medium",
    "--no-session-persistence", "--tools=Read,Grep,Glob" },
})
```

## Worktrees need your dependencies

A new worktree has your tracked and untracked files, but not ignored ones like `node_modules`,
`target` or `.env`. Without `prepare`, sepal links your repo's `node_modules`, `.venv`, `venv` and
`.env` into it, when they're there. Use `prepare` for anything else (it replaces those links).
Whatever either makes isn't counted as the agent's work:

```lua
require("sepal").setup({ prepare = 'ln -s "$SEPAL_ROOT/node_modules" node_modules' })
require("sepal").setup({ prepare = "cp $SEPAL_ROOT/.env . && cargo fetch" })
```

## Permissions

In feat and auto, the agent works in its own worktree, so sepal answers its permission requests by
`permissions`: `"worktree"` (the default) allows those whose paths are all inside the task's
worktree (and reads of paths listed as `- @/abs/path`, such as pasted images, and of a forced
skill's folder) and asks you about the rest, `"ask"` asks about all, `"allow"` allows all. A
request without paths (a shell command) is asked about under `"worktree"`. Asking warns
`▲ …: Bash: npm test · a in :Sepal inbox answers`, and the card says it needs you; `a` on the task
picks one of the agent's options. Read-only runs (btw, guide, swarm planning, verify) have their
writes denied, except to `.sepal/`; their other requests (a shell command) follow `permissions`
like a feat's. A `term` agent asks in its terminal: `o` shows it.

An agent only asks when its own mode makes it: Claude in `auto` (your `defaultMode` may be that) or
`bypassPermissions` never does, nor agy in `auto` (its default here), and Pi never asks. Give the agent a `mode` for feats so it asks and
`permissions` decides, e.g. Claude's `acceptEdits` (edits allowed, the rest asked):

```lua
agents = { { cmd = { "claude-agent-acp" }, mode = "acceptEdits", readonly_mode = "plan" } },
```

With one agent it's used without asking, like `cmd`. A mode the agent doesn't have warns
`▲ …: the agent has no mode yolo: it runs in its own`.

## Watching

Each task runs its agent as a process sepal talks to, no tmux needed. `o` in the inbox, or
`:Sepal open`, shows the run's chat in a float: your prompt, the agent's messages and its tool
calls (`● Edit src/pool.cpp`; a btw's or guide's chat leaves them out), following along while it works, then the
`result.md` it wrote, whole. `q` hides it and the agent keeps
going, and so does `:Sepal open` itself, so one key toggles it. Its top line shows the task, what
it's doing, its model and `q hides`; the rest looks like your own windows (no border, your numbers and
sign column). The chat is kept while Neovim runs; after a restart, a swarm
shows its answer and `r` continues the task in its session. A `term` agent's `o` shows its
terminal instead, where you can type to it (`q` in normal mode hides it too).

sepal follows the agent through the transport's events: what tool it's on, when it asks for
something, its context usage and cost, and when its turn is over. Then it runs the check.

While you're in an agent or a chat, sepal's notifications wait and show once you leave it. With
fidget.nvim, info goes there (warnings and errors stay in `vim.notify`), and fidget's window is
hidden while you're in an agent, the inbox or with the panel open. A warning or error while
Neovim isn't focused (your terminal reports focus) is also a desktop notification.

With `timeout` or `budget` set, a turn that runs longer, or spends more (when the agent reports a
cost in US dollars in its `usage_update`), is stopped with a warning: what
it did so far is kept, and `c` continues it.

At most `max_running` implementation tasks (3 by default) run at once, including preparation,
formatting and checking; the rest wait as `queued`. Btw, guide and swarm planning/verification bypass this limit.

## Panel

`:Sepal panel` toggles a board at the right that only shows; your cursor stays where it is. Its
header counts the tasks by state (running, queued, need you, ready, answered, planned, landed).
Each task is a card, its icon at the margin in its state's color and the rest indented under its title: its title and age, the logo and model
working on it, its state with what to do about it (`r in :Sepal inbox to fix it`), the try
(`try 2/2`) and the check, its `+`/`−` counts, what the agent is doing right now, a swarm's tasks with their models (once swarmed, the plan's card says `swarmer` and its tasks sit under it, two lines each: logo, model with its thinking level and state, then the files it changes, instead of as their own cards), the parts an auto task delegated (the same two lines, see Delegation), why it needs you or its error, a short summary of
what the agent said, and how many decisions there are to read. A working card's icon spins and a
light runs over its state. `o` opens the chat of the task under the cursor, `q` closes the panel. To act on a task, use the inbox.

### Context bar

A task's card in the panel shows its context window: a 10-cell bar, the tokens used
against the window, and the percent, e.g. `██████░░░░ 120k/200k · 60%`. It has the color of the
task's status, and turns amber at 70% and red at 90%; past the window it says `over the limit`. The panel header shows the bar of the running
task closest to its limit, among running tasks with a reported limit, e.g.
`████████░░ 80% · fullest of 3: <title>` (with one such task,
just `80% context · <title>`). Queued tasks aren't paused at a limit: the bar only shows it.
The numbers are the agent's own, never estimates:

An ACP agent's `usage_update` (`used` against `size`, the model's window); with no window
size there is no bar, only the count: `42k · no limit: the agent reported none`. A `term` agent
reports none.

### Claude's limits

The panel header also shows what your Claude plan has left, for the session (its 5-hour limit) and the week:
`claude session 87% left · week 85% left`, amber once 70% is used and red at 90%. Claude Code reports them while a
task runs (never with an API key), so the line appears with the first Claude run after Neovim starts, stays as the
last run left it, and drops a limit once it resets.

Nothing shows until the agent reports its first usage. The last count stays on the card (and in the
inbox store) after the task finishes.

The card's status line also shows what the task cost, e.g. `$0.46`, and how long its runs took, e.g.
`2m 05s`; both are saved with the task. The cost is the agent's `usage_update` `cost` in USD, which ACP
reports as the session's total so far: a retry, `r` or `c` that resumes the session adds only what's
new, one that starts a new session adds its own. An agent that reports no cost shows none.

## Health

`:checkhealth sepal` checks Neovim, git, `cmd`, `check`, `format`, `retries`, `escalate`, `land`, `prepare`,
`timeout`, `budget`, `max_running`, `models`, `agents` (each one's transport and executable; an ACP agent is started
and asked its protocol version and whether it can resume sessions), `permissions`, swarm models,
`task_sharpen`, `panel_width`, `sakura`, `highlights`, `icons`, fidget.nvim and fff.nvim. It
checks that Git is executable, not that it supports `cat-file --batch -Z`. It also reports where
worktrees and the inbox live.

## Lua

`require("sepal")`: `.pick(range)` is `:Sepal task`; `.task(range, lines, kind, agent)` opens a draft
without the picker (`kind`: `"implement"`, `"auto"`, `"btw"`, `"guide"` or `"orchestrate"`); `.inbox()`, `.panel()`,
`.land()`, `.undo()`, `.open()`, `.stop()`, `.clean()`, `.diagnostics()`, `.qf()`, `.weigh()`, `.why()`, `.models()` and `.graph()` are the commands;
`.status()` is the statusline; `.draft()` is the open task draft's buffer (nil when none).

## Tests

```sh
nvim -l tests/run.lua                         # all of them, with a fake ACP agent: no real agent needed
SEPAL_TEST="lands" nvim -l tests/run.lua      # only the tests whose name contains it
SEPAL_DEMO_CHECK=1 nvim --headless -u tests/demo.lua  # the swarm demo, draft to two landed tasks
```

If your Git config uses `diff3` or `zdiff3`, run the suite with
`GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=merge.conflictStyle GIT_CONFIG_VALUE_0=merge nvim -l tests/run.lua`
so the conflict-marker test sees the expected marker style.

Designed and developed with AI-assisted implementation. I defined the requirements, workflows, and desired behavior.

## License

[MIT](LICENSE)
