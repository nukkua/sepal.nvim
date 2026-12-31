# sepal.nvim

Give a coding agent a task in Neovim and keep editing. The agent works in a separate
Git worktree. sepal runs your check, then applies the result as **unstaged changes**
or waits for your review.

[![Demo: run two tasks in parallel and review the changes](doc/demo.gif)](doc/demo.mp4)

Try the demo with a simulated agent: run `nvim -u tests/demo.lua` from this repo.

## Install

You need Neovim 0.12+, `sh`, a Git repo and Git with `git cat-file --batch -Z` support.

**vim.pack**

```lua
vim.pack.add({ "https://github.com/nukkua/sepal.nvim" })
```

**lazy.nvim**

```lua
{ "nukkua/sepal.nvim", opts = {} }
```

Install the default Claude adapter with `npm i -g @agentclientprotocol/claude-agent-acp`.
Any other [ACP](https://agentclientprotocol.com) adapter (such as `pi-acp`, `codex-acp`, or
`agy acp`) works the same way. See `:help sepal-agents` for adapter and terminal setup. Run
`:checkhealth sepal` to verify your setup.

## Your first task

1. Save your files and optionally select the code you want to change.
   Run `:Sepal task` and press `f` for **feat**.
2. Describe the change and give sepal a shell command to check it:

   ```text
   Goal: Reject empty usernames and add a regression test.

   Done when: npm test
   ```

3. Press `<C-c><C-w>` to send the task for review. For automatic landing when
   the check passes and the changes merge cleanly, use `<C-c><C-c>` instead.
4. Open `:Sepal inbox`. When the task is `ready`, press `<CR>` to review the diff,
   then `q` to return and `L` to apply it. Use `r` to request changes or `U` to undo.
   Press `g?` for all keys.

If the check fails, the agent gets one retry by default. If no check is configured,
sepal skips verification. Declare `- Format files: \`...\`` and `- Tests: \`...\`` in the
repo's `AGENTS.md` to set defaults per repo.

If a task modifies or deletes existing test files, sepal also runs the check with those
tests as they were: if it fails, the task waits as `needs you` instead of landing. If a
task adds or edits tests, sepal runs the check with only those, without the rest of the
change: if it passes, the inbox says so, since the tests don't prove the change.

**Before landing:** save affected buffers. If your edits overlap, the agent
redoes its change once on your current files and sepal checks it again; if it still
overlaps, automatic landing pauses. When your files changed or another task landed since a task started, sepal
checks the combined changes in the task's worktree before landing (retrying if it
fails). Manual landing can leave conflict markers. A checked task that lands cleanly
on changes its check didn't see gets a combined check in the background.

`timeout` (minutes, off by default) limits each agent turn and each check, format and
`prepare` command; a check that runs past it counts as failed and is retried.

## Other tasks

In `:Sepal task`, choose `a` to ask a question (nothing changes your files) or `s`
to plan a swarm of separate tasks.

A swarm sent with `<C-c><C-w>` lands as a whole: its tasks build on each other's results
outside your work tree, the check runs on all of them together, and one `L` (or `U`) lands
(or undoes) everything. Press `S` on a feat that turns out too big to split it into a swarm.

Say it once: a line such as `Rule: no new dependencies` in a reply (`r`) or a review comment
(`gc`) also goes to every later task in the repo. `:Sepal rules` edits them.

`:Sepal inbox` lists what waits for you or just ended first, then what's in progress; older
tasks are folded.
`:Sepal panel` shows only the first two, with the same keys.

Ask how something works and `<CR>` in the inbox opens the answer with the code beside it
and, below, a quickfix list of the places to read, in order: `]q` and `[q` step through them.

When a tool already said what to fix, skip the draft and start a task with one key:

```lua
vim.keymap.set("n", "<leader>ad", "<cmd>Sepal diagnostics<cr>")
```

`:Sepal diagnostics` sends every LSP diagnostic of the current file — severity,
source, code, message, range and the numbered lines around each — to the default
agent as one feat: it runs your `check` (or the repo's Tests command) and lands. Save the file first; nothing
starts for an ignored file, one outside the repo, or a buffer with no diagnostics.
`:Sepal qf` is the same idea for the whole quickfix list, as a *planned* swarm
(one task per file) that waits in the inbox for `s`.

<details>
<summary>Inbox statuses and shortcuts</summary>

| Status | What to do |
| --- | --- |
| `queued`, `running`, `formatting`, `checking` | Track progress in `:Sepal panel`. Up to `max_running` coding tasks run at once (3 by default). |
| `ready`, `landed`, `undone`, `no changes` | Review the result with `<CR>` if there's a diff. |
| `needs you`, `check failed`, `failed` | `needs you` says why on its line (the old tests fail, it overlaps your edits…). Expand with `za` for the details and the keys that settle it. Press `a` for a permission request or `o` for the chat. |
| `stopped`, `interrupted` | Press `c` to continue. |
| `answered` | Press `<CR>` to read the answer and step through the code it lists (`]q`, `[q`). |
| `planned`, `swarmed` | Expand with `za` to see the plan. Press `s` to start a pending one. Once started, its tasks are under it; `L`, `U`, `B`, `x` and `dd` on it act on all of them. |
| `merged` | A task already in the result of a swarm that lands as a whole: `L` on the swarm. |

</details>

## Configuration

`setup()` is optional. See [the full reference](doc/sepal.txt) or run
`:help sepal-setup` and `:help sepal-commands` in Neovim.

**A worktree is not a sandbox.** By default, sepal links your repo's `.env`,
`node_modules`, `.venv` and `venv` into the worktree if present. Set `prepare` to
replace these links with your own setup command. `permissions` only controls
requests the agent actually sends.

<details>
<summary>Default options</summary>

```lua
require("sepal").setup({
  cmd = { "claude-agent-acp" },
  check = nil,
  format = nil,
  retries = 1,
  tournament = nil,
  escalate = nil,
  land = "auto",
  prepare = nil,
  worktrees = vim.fs.joinpath(vim.fn.stdpath("state"), "sepal"),
  task_sharpen = nil,
  max_running = 3,
  timeout = nil,
  budget = nil,
  models = { ask = "sonnet" },
  agents = nil,
  permissions = "worktree",
  panel_width = 46,
  sakura = true,
  diff_ribbons = true,
  highlights = {},
  icons = {},
  skills = {},
})
```

</details>

## License

[MIT](LICENSE)
