# sepal.nvim

Delegate coding tasks to an AI agent from Neovim without stopping your work. Each task
runs alone in a separate Git worktree; sepal formats its edits, runs your check command,
and lands the result in your working tree as **unstaged changes** (or waits for review)
so you inspect it with `git diff`, gitsigns, or sepal's built-in diff view.

[![Demo: run two tasks in parallel and review the changes](doc/demo.gif)](doc/demo.mp4)

Try it with a simulated agent: `nvim -u tests/demo.lua` from this repo.

## Features

- **Isolated worktrees & safe landing** — Snapshots your working tree (including
  uncommitted and untracked files) without touching your Git index or branches. Clean
  results merge back as unstaged changes via three-way merge; overlapping local edits
  trigger one automatic redo, `U` undoes a landed task, and `B` exports it as a branch
  (`sepal/<id>`).
- **Automated checks & quality guards** — Runs your `Done when:` check (or repo default)
  with retries, optional formatting (`format`), stronger-model fallback (`escalate`), and
  best-of-n runs (`<C-c><C-n>` / `tournament`). When a task edits or adds test files,
  sepal also checks against the original tests (pausing as `needs you` if they fail) and
  runs new tests alone to flag ones that already pass without the fix. Concurrent tasks
  and local edits get combined checks automatically.
- **Three task kinds (`:Sepal task`)** — **feat** (`f`) implements a change; **ask** (`a`)
  answers read-only questions with an ordered quickfix code tour (`]q`/`[q`); **swarm**
  (`s`) plans and runs multi-task work with dependencies, parallel execution, atomic or
  per-task landing, verification (`v`), and `S` to split an oversized feat.
- **One-key fixes (`:Sepal diagnostics`, `:Sepal qf`)** — Send all LSP diagnostics in the
  current file as a feat, or turn the quickfix list into a planned swarm (one task per
  file) without writing a draft.
- **Inbox, live panel & diff review (`:Sepal inbox`, `:Sepal panel`)** — Track running
  tasks, context usage, cost, and plan quota in the right-hand panel or oil-style inbox.
  Press `<CR>` to review diffs side by side with inline comments (`gc`/`gC`), optional
  `diff-ribbons.nvim` connectors, and `:Sepal weigh` (`gW`) to fade hunks the check
  passes without; use `r` to reply, `c` to continue, or `o` to watch the live chat.
- **Multi-agent, skills & repo rules** — Works with any
  [ACP](https://agentclientprotocol.com) adapter (`claude-agent-acp`, `pi-acp`,
  `codex-acp`, `agy acp`) or CLI in a hidden terminal (`transport = "term"`). Supports
  per-kind models and difficulty routing (`models.delegate`), `/skill` completion,
  persistent repo `Rule:`s (`:Sepal rules`), prompt sharpening (`<C-c><C-s>`), clipboard
  images (`<C-c><C-p>`), and `timeout`/`budget` limits.

## Quick start

1. Save your files (optionally select code in Visual mode), run `:Sepal task`, and press
   `f` for **feat**.
2. Describe the change and give sepal a shell check command:

   ```text
   Goal: Reject empty usernames and add a regression test.

   Done when: npm test
   ```

3. Press `<C-c><C-w>` to wait for review, `<C-c><C-c>` to auto-land when the check passes,
   or `<C-c><C-n>` for a best-of-n tournament.
4. Open `:Sepal inbox` or `:Sepal panel`. Press `<CR>` to review the diff, `L` to land,
   `U` to undo, `r` to reply, or `g?` for all keys.

> Save affected buffers before landing. Adding a line like `Rule: no new dependencies` in
> a reply (`r`) or review comment (`gc`) persists it for future tasks in that repo
> (`:Sepal rules`).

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

## Install & configure

**Requirements:** Neovim 0.12+, `sh`, Git with `git cat-file --batch -Z` support, and an
agent adapter — install the default Claude adapter with
`npm i -g @agentclientprotocol/claude-agent-acp` (any other ACP adapter or CLI works; see
`:help sepal-agents`). Run `:checkhealth sepal` to verify your setup.

### Install

**lazy.nvim** (`setup()` is optional; map a few keys for daily use)

```lua
{
  "nukkua/sepal.nvim",
  cmd = "Sepal",
  opts = {},
  keys = {
    { "<leader>as", ":Sepal task<cr>", mode = { "n", "x" }, desc = "Sepal task" },
    { "<leader>ai", "<cmd>Sepal inbox<cr>", desc = "Sepal inbox" },
    { "<leader>ap", "<cmd>Sepal panel<cr>", desc = "Sepal panel" },
    { "<leader>ad", "<cmd>Sepal diagnostics<cr>", desc = "Sepal diagnostics" },
    { "<leader>aq", "<cmd>Sepal qf<cr>", desc = "Sepal quickfix swarm" },
  },
}
```

**vim.pack**

```lua
vim.pack.add({ "https://github.com/nukkua/sepal.nvim" })
vim.keymap.set({ "n", "x" }, "<leader>as", ":Sepal task<cr>")
vim.keymap.set("n", "<leader>ai", "<cmd>Sepal inbox<cr>")
vim.keymap.set("n", "<leader>ap", "<cmd>Sepal panel<cr>")
vim.keymap.set("n", "<leader>ad", "<cmd>Sepal diagnostics<cr>")
vim.keymap.set("n", "<leader>aq", "<cmd>Sepal qf<cr>")
```

### Configuration

`setup()` is optional. Pass only what you want to override in `opts` (or
`require("sepal").setup(...)`). See [doc/sepal.txt](doc/sepal.txt) or `:help sepal-setup`
and `:help sepal-commands` for the full reference.

**Multiple agents, models & limits**

```lua
-- Pass in lazy.nvim's `opts` or `require("sepal").setup(...)`
{
  agents = {
    { cmd = { "claude-agent-acp" }, model = "opus", key = "c",
      mode = "acceptEdits", readonly_mode = "plan" },
    { cmd = { "claude-agent-acp" }, model = "sonnet", key = "s",
      mode = "acceptEdits", readonly_mode = "plan" },
    { cmd = { "codex-acp" }, key = "x" },
  },
  models = {
    ask = "sonnet",
    verify = "opus", -- auto-verify finished swarms
    delegate = { easy = "s", medium = "s", hard = "c" },
  },
  escalate = "opus", -- retry once on a stronger model if checks still fail
  timeout = 15,      -- minutes per turn/check/format/prepare
  budget = 2,        -- USD per turn (when reported by the adapter)
}
```

**Statusline** — `require("sepal").status()` returns compact counts (`✻2 ●1 ▲1`) for the
current repo and fires `User SepalChanged`:

```lua
-- lualine.nvim
sections = { lualine_x = { require("sepal").status } }
-- built-in 'statusline'
vim.o.statusline = "%f %= %{v:lua.require'sepal'.status()}"
```

**Per-repo defaults** — Declare `` - Tests: `...` `` and `` - Format files: `auto` `` (or a
formatter command) in your repo's `AGENTS.md` (or `CLAUDE.md`) to set the default check
and formatter per repo. Previously unformatted files are left untouched.

**Optional plugins & tools** — `fff.nvim` (file picker for `<C-c><C-f>`), `fidget.nvim`
(progress spinners), `diff-ribbons.nvim` (diff connectors, per-hunk apply/revert,
`:Sepal weigh`), `blink.cmp` (add `sepal = { name = "sepal", module = "sepal.blink" }` to
providers for `/skill` completion), `which-key.nvim`, `wl-paste`/`pngpaste`/`xclip`
(clipboard images), and `notify-send`/`osascript` (desktop alerts when unfocused).

> **A worktree is not a sandbox.** By default, sepal links your repo's `.env`,
> `node_modules`, `.venv` and `venv` into the worktree if present. Set `prepare` to
> replace these links with your own setup command. `permissions` only controls requests
> the agent actually sends.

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
