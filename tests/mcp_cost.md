# Does sepal's MCP halve the cost?

Not on edits — every model measured (Claude, Pi DeepSeek/Astra, Antigravity Helium) edits on fewer tokens with its own tools, so search tools are now read-only by default (`btw`, `guide`, `orchestrate`). On reading, trimming tool schemas, dropping `review_changes` on read-only runs, giving Antigravity inline parameter signatures so it skips its lazy schema-reading turn, and appending a single short definition body in `context.lua` cut tokens across every configured agent.

## All configured agents (Dec 29)

Ten reading tasks on sepal `28a8eac` (the nine questions from `tests/mcp_agents.lua` plus a multi-file `land` trace `flow`; `helium-high` and `neon-high` on the five non-trivial ones `message,error,agy,behavior,callers`). Claude ran `claude -p --effort medium`, Pi ran `pi/pi --mode json --thinking high --exclude-tools edit,write` (with `ffgrep`/`fffind` available in both arms), Antigravity ran `agy acp` (cumulative context across turns, since ACP reports context per turn).

| Agent | Tasks | Right (none / mcp / rule) | Tokens, none | Tokens, mcp | Tokens, rule | mcp vs none | rule vs none |
|---|---:|---|---:|---:|---:|---:|---:|
| Sonnet 5.6 (`claude`) | 10 | 10 / 10 / 10 | 247,631 | 257,597 | 179,343 | +4.0% | −27.6% |
| Opus 5.6 (`claude`) | 10 | 10 / 10 / 10 | 247,371 | 226,154 | 173,984 | −8.6% | −29.7% |
| DeepSeek (`pi`) | 10 | 10 / 10 / 10 | 248,498 | 205,591 | 193,418 | −17.3% | −22.2% |
| GPT Astra (`pi`) | 10 | 10 / 10 / 10 | 197,582 | 143,055 | 122,202 | −27.6% | −38.2% |
| Helium Low (`agy`) | 10 | 10 / 10 / 9 | 684,096 | 393,583 | 289,700 | −42.5% | −57.7% |
| Neon Med (`agy`) | 10 | 10 / 10 / 10 | 1,004,960* | 462,145 | 468,277 | −54.0% | −53.4% |
| Helium High (`agy`) | 5 | 4 / 5 / 5 | 401,810 | 212,886 | 192,618 | −47.0% | −52.1% |
| Neon High (`agy`) | 5 | 5 / 5 / 5 | 450,416 | 261,507 | 192,446 | −41.9% | −57.3% |

\*Excludes one `sites` outlier on `neon-med` `none` (1.51M tokens when sandboxed `rg` fell back to reading 41 files); including it, `none` was 2.21M.

First-turn schema overhead fell from +1,207 to +909 tokens/turn on Claude Sonnet (−25%), +825 to +586 on Pi DeepSeek (−29%), and +559 to +356 on Pi Astra (−36%). On Antigravity, inline parameter signatures in `contract.lua` eliminated the entire ~15k-token lazy `.json` schema-reading turn (dropping 5-task `mcp` totals from 212k→164k on Helium Low and 270k→203k on Neon Med).

On edits (`default`, `rename`), every agent spent more tokens with MCP search tools: Sonnet +36.6% (89.5k vs 65.5k), DeepSeek +18.4% (79.8k vs 67.4k), Astra +9.6% (53.3k vs 48.7k), Helium Low +50.7% (235.7k vs 156.4k). Search tools are therefore skipped on edits by default unless `$SEPAL_MCP_TOOLS` overrides.

## Callers with a read, a lookup without docs (Dec 29)

Two later changes, for questions only. A range of lines that holds one or two whole functions says who uses them (agents read a function, then searched for its callers). The lookup put in the prompt leaves out docs when only they make it too long (`max_running`: 2,709 bytes with docs, 1,586 without). In this repo only 1 of 148 identifiers used four times or more gains from the second, so expect it on documented options, not everywhere.

`queue` plus two new questions on `28a8eac` (`unquote`, `better`), two repetitions, 6 runs per arm, tokens per run. All answers right. `full`: the new server, no lookup.

| Model | none | HEAD (`300592a`) | full | now | now vs HEAD |
|---|---:|---:|---:|---:|---:|
| Sonnet | 30,983 | 30,799 | 28,138 | 20,892 | −32.2% |
| Opus | 29,263 | 28,126 | 28,193 | 24,627 | −12.4% |
| Haiku | 43,905 | 41,846 | 36,320 | 32,452 | −22.4% |

Most of it is `queue`, which now gets its lookup (Sonnet 36.8k → 17.9k). The callers line replaced a search in the one `queue` run where it could (Sonnet, 36.9k → 27.0k). `unquote` and `better` vary more by chance than by these changes. On Pi, one run each of six questions (`queue,error,message,agy,unquote,better`): DeepSeek 193,382 none, 132,018 HEAD, 120,340 now; Astra 106,590, 85,742, 91,256: `queue` fell (16.8k → 11.9k), `better` rose (11.7k → 26.4k, one run that read more).

Repeated on the same six questions (`queue,error,message,agy,unquote,better`) against `d1d7132` (`before`, prior to both changes) with rotated arm order — 3 repetitions on Pi Astra (`openai-codex/gpt-6.3-astra`, `--thinking high`, 18 runs/arm) and 2 repetitions on Antigravity (`agy acp`, 12 runs/arm per model; `gemini-helium` for Helium, `gemini-4-neon` for Neon):

| Model | Reps | Right (none / before / now) | none (reqs) | before (reqs) | now (reqs) | now vs before | now vs none |
|---|---:|---|---:|---:|---:|---:|---:|
| GPT Astra (`pi`) | 3 | 18/18 / 18/18 / 18/18 | 314,160 (52) | 245,963 (42) | 243,998 (42) | −0.8% | −22.3% |
| Helium Low (`agy`) | 2 | 12/12 / 10/12 / 11/12 | 824,474 (38) | 457,935 (30) | 585,182 (34) | +27.8% | −29.0% |
| Helium High (`agy`) | 2 | 10/12 / 11/12 / 12/12 | 1,407,485 (44) | 649,492 (40) | 805,025 (41) | +23.9% | −42.8% |
| Neon Med (`agy`) | 2 | 12/12 / 12/12 / 12/12 | 1,077,327 (41) | 660,294 (40) | 718,834 (39) | +8.9% | −33.3% |
| Neon High (`agy`) | 2 | 12/12 / 12/12 / 12/12 | 1,842,524 (48) | 900,241 (50) | 913,060 (46) | +1.4% | −50.4% |

On Astra, the single-run `better` spike was chance: across 3 runs `better` was lower in `now` (34,837 vs 37,497) and `queue` fell 19.1% (42,006 vs 51,929, 7 vs 9 reqs), offset by run-to-run search variance on `message` (48,446 vs 35,278). Neither Astra (0 `outline_file` calls) nor `agy` (its 3 range calls in rep 2 were 160–200 lines with >2 functions) triggered `callers_of`, so it added 0 bytes there; all six `agy` misses were Helium answering `notify, escalate` on `message` across all three arms.

On `agy`, `now` **lost on all four models** (+13.3% combined: 3,022,101 vs 2,667,962) because `queue` lost on 7 of 8 runs (+60.7%: 741,035 vs 461,028 tokens, 28 vs 29 reqs). Dropping the MCP server when the without-docs lookup hit forced `agy` to follow up on `full` with its built-in `File` tool (800-line chunks, ~21k tokens/turn on `session.lua`). Because `agy`'s lazy MCP schemas cost only ~500 tokens/turn, keeping the MCP server attached on `agy` lookups (`acp.keep_mcp`) reversed the regression across all four models (2 repetitions of `queue`, 8 runs total, 8/8 right):

| Model (`agy`, `queue` × 2) | none (reqs) | before (reqs) | now, no MCP (reqs) | now + MCP (reqs) | vs before | vs no MCP |
|---|---:|---:|---:|---:|---:|---:|
| Helium Low | 205,010 (8) | 93,413 (6) | 187,319 (8) | 78,849 (5) | −15.6% | −57.9% |
| Helium High | 472,396 (10) | 109,398 (7) | 228,674 (8) | 96,173 (6) | −12.1% | −57.9% |
| Neon Med | 235,618 (8) | 110,460 (7) | 157,889 (6) | 63,692 (4) | −42.3% | −59.7% |
| Neon High | 593,566 (11) | 147,757 (9) | 167,153 (6) | 80,852 (5) | −45.3% | −51.6% |
| **Total (8 runs)** | 1,506,590 (37) | 461,028 (29) | 741,035 (28) | 319,566 (20) | **−30.7%** | **−56.9%** |

On the five single-turn lookup questions (`callers,sites,behavior,writers,facts`, 1 repetition, 5/5 right in both arms), keeping MCP attached on `agy` cost only +4.0% on Helium Low (76,258 vs 73,360, still 1 req / 0 calls each) and +2.5% on Neon Med (142,935 vs 139,409, 9 vs 9 reqs, cutting `sites` from 45.9k to 30.6k).

## DeepSeek and Helium edits (earlier)

One pair per ordinary edit from `tests/mcp_agents.lua` on `28a8eac`, fresh clones, solo, without vs with the five search tools and their prompt. Pi ran `mistral/deepseek-v4-1-flash-1017` in JSON mode, `agy acp` ran `helium:low`. Same checks in both arms. Time is elapsed seconds, excluding the check.

| Model | Checks, without → with | Seconds | Tokens, without → with | Edits using MCP |
|---|---:|---:|---:|---:|
| DeepSeek | 4/4 → 4/4 | 43.7 → 75.8 | 162,968 → 327,500 total | 2/4 |
| Helium | 3/4 → 4/4 | 135.4 → 94.7 | 97,972 → 83,149 final context | 3/4 |

Pi counts all requests including cached input. DeepSeek used MCP on `rename` and `signature`. On `default` it tried the unqualified `search_code` and fell back to shell commands. On `fix` it never called MCP but spent 264,474 tokens with the tools offered vs 90,763 without. Excluding that pair reverses the result (−12.7% tokens), so the case for excluding DeepSeek is weak.

Helium missed the prose default in README.md without MCP and found it with `search_code`. It also used MCP on `rename` and `signature`. ACP reported final context occupancy, **not total tokens or price**. Promising, but four edits on one repo aren't enough to predict savings.

## Four-way test, Claude Code Haiku 5.5

Four repetitions of 13 sepal tasks (`28a8eac`) and seven blink.cmp tasks (`78336bc`), rotating arm order. Same model, built-in tools, task and checkout within each set. No delegation. These 320 runs compare **strategies**, not four versions of the plugin.

| Strategy | Right | Total USD | Tokens | Requests | Mean model run |
|---|---:|---:|---:|---:|---:|
| A. No MCP | 80/80 | 0.12810 | 2,581,245 | 267 | 4.8 s |
| B. Full MCP | 80/80 | 0.09136 | 2,206,426 | 214 | 3.9 s |
| C. Context only | 80/80 | 0.09302 | 1,878,270 | 198 | 4.2 s |
| D. Context + adaptive MCP | 79/80 | 0.08647 | 1,796,611 | 176 | 3.7 s |

C and D use the first code-like identifier in the task, never the expected answer. A `find_symbol` result of at most 2,400 bytes goes into the prompt. With a hit D offers `search_code` and `get_definition`, plus `review_changes` on edits. Without one C falls back to A, D to B. Times are Claude's `duration_ms`, not editor latency. The harness also reports elapsed time including the lookup.

D saved 32.5% in dollars and 30.4% in tokens vs A, but once answered with the callee instead of the caller (`boundary`). We rescored all blink.cmp answers after fixing a check that rejected a correct `full` if its explanation mentioned `prefix`. On the 24 edits B/C/D cost 13.5%/5.4%/10.3% **more** than A. No change to edit sessions.

## By kind, on four models

Dec 27, this repo's nine questions and four ordinary edits (`default,fix,rename,signature`), solo. Every arm was right each time but for one `message` by Opus without MCP. At the time, questions kept the tools and edits didn't, whatever the model.

Questions, no MCP vs today's rule (a short lookup or the full MCP):

| Model | Repetitions | Tokens, no MCP | Tokens, rule | Token change | Cost change |
|---|---:|---:|---:|---:|---:|
| Haiku | 5 | 32,062 | 16,780 | −47.7% | −58.3% |
| Sonnet | 2 | 24,446 | 16,997 | −30.5% | −35.7% |
| Opus | 2 | 21,668 | 15,008 | −30.7% | −42.6% |
| Fable | 1 | 26,482 | 16,916 | −36.1% | −34.7% |

Edits, what the tools add to no MCP:

| Model | Tools | Repetitions | Tokens, no MCP | Tokens, tools | Token change | Cost change |
|---|---|---:|---:|---:|---:|---:|
| Opus | all | 5 | 41,113 | 47,757 | +16.2% | +6.3% |
| Fable | all | 1 | 40,364 | 45,242 | +12.1% | +23.9% |
| Haiku | `get_definition` | 8 | 37,671 | 43,636 | +15.8% | +15.3% |
| Sonnet | `get_definition` | 4 | 54,295 | 58,666 | +8.1% | +15.5% |
| Opus | `get_definition` | 4 | 40,666 | 41,693 | +2.5% | −0.7% |

`fix` varies most and makes most of the difference. `signature` was cheaper with a tool on Haiku, Sonnet and Opus, not enough to pay for the others. Small samples, one repo: Fable's edits without MCP, run twice in that batch, were 14.2% apart by chance alone. Only Claude models were measured in this batch.

To compare the tools' share of Opus edits again use `none,83feb2c`: that ref predates model exclusions.

### Each tool alone, Opus edits

Dec 27, Opus 5.6, one tool per arm and a prompt naming only it. The four edits above plus two harder ones: `order` (swap a function's parameters, 17 matches in 5 files) and `tries` (a behavior described without saying where). 13 complete sets of six arms: `default` three times, the others twice. All 78 runs were right.

| Tool | Runs that used it | Tokens vs no MCP | 95% interval | Cost change |
|---|---:|---:|---:|---:|
| `review_changes` | 4/13 | −0.8% | −9 to +9 | +1.5% |
| `outline_file` | 2/13 | +6.5% | −4 to +16 | +1.5% |
| `get_definition` | 5/13 | +7.5% | −4 to +19 | +2.4% |
| `search_code` | 13/13 | +12.5% | +2 to +24 | +7.6% |
| `find_symbol` | 11/13 | +17.3% | +11 to +24 | +11.1% |

**None pays for Opus edits.** Opus already finds and changes every use in 3 or 4 requests with `git grep` and `sed`; `find_symbol` and `search_code` add to that rather than replace it. `review_changes` ties: it was used in both `order` runs (−8.0% tokens) but not in either `tries` run (+19.9%, so chance). It's the one to measure again, on signature changes. Intervals resample the 13 sets. The plan's limit cut the batch short of four repetitions; one Lua repo.

```sh
nvim -l tests/mcp_agents.lua opus 4 none,review_changes signature,order,rename
```

## Confirmation: the rule kept for btw

Use C only when a short lookup succeeds, otherwise B. Three fresh repetitions of the same 14 questions (not 42 independent tasks), comparing the rule to both baselines. This tests prompt/tool choices through the CLI; the fake ACP tests cover the actual worktree and transport.

| Questions | Right | Total USD | Tokens | Requests | Mean model run |
|---|---:|---:|---:|---:|---:|
| No MCP | 42/42 | 0.04305 | 1,120,193 | 127 | 4.2 s |
| Previous MCP (`cad013d`) | 42/42 | 0.03013 | 950,839 | 97 | 2.9 s |
| Short lookup or full MCP | 42/42 | 0.02488 | 696,239 | 73 | 2.6 s |

That's 26.8% fewer tokens and 17.4% lower estimated cost than the previous MCP; 37.8% fewer tokens and 42.2% lower cost than no MCP. **Only the 27 questions that got context** cleared the half-cost target vs no MCP (−59.7% cost, −58.6% tokens). The new rule used fewer tokens than the previous MCP on both repos. Repeated prompts benefit from caching; these rates aren't a forecast for another model or workload.

## Earlier Claude Code runs, Haiku 5.5

Each pair is the same task and repetition on sepal `28a8eac`, `none` vs that run's `now`. These are **historical** `tests/mcp_agents.lua` results, not a fresh model run on this patch. Both arms passed the benchmark checks on every pair below. The checks aren't human review.

| Batch | Pairs | No MCP | MCP | Cost change | Token change |
|---|---:|---:|---:|---:|---:|
| Dec 21, questions | 45 | $0.06188 | $0.03923 | −36.6% | −29.0% |
| Dec 21, edits | 20 | $0.05579 | $0.06144 | +10.1% | +9.4% |
| Dec 21, all | 65 | $0.11767 | $0.10067 | −14.4% | −13.9% |
| Dec 27, questions | 27 | $0.04664 | $0.02658 | −43.0% | −27.2% |
| Dec 27, edits | 17 | $0.10659 | $0.11113 | +4.3% | +22.4% |
| Dec 27, all | 44 | $0.15323 | $0.13772 | −10.1% | +5.8% |

Totals use Claude's `total_cost_usd` (list-price estimate, not a subscription bill) and `usage` input, cache creation, cache reads and output. Compare totals, not an average of percentages. Cache hits move dollars independently of tokens. The batches use different server versions and task mixes. Dec 21 repeated 13 tasks five times. Dec 27 added two tasks and stopped early: 14 tasks ran three times, `parts` twice. No delegated runs in these pairs. Count runs that didn't use the offered tools, too.

Only 20 of 109 pairs hit half cost, all questions. Finding writers of `roots_version` saved over 60% in both batches. Changing a default didn't save money in either. The two `parts` pairs alone accounted for 44% of the newer baseline spend and made no MCP calls.

## What to optimize

**Fewer model requests, not just shorter replies.** In the newer batch, questions took 86 model requests without MCP and 61 with it. Edits went from 84 to 93. The average first edit prompt grew from 8,074 to 10,085 tokens. The old harness offered delegation on every MCP edit, unlike normal feat tasks.

Even pricing only the first input, cached copies of that original prompt on later requests, and generated output gives **$0.0854** with MCP, above the **$0.0766** target. This optimistic bound holds request counts and outputs fixed. It charges nothing for subsequent new input, even tool results. Count distinct assistant message IDs per run, not tool calls; the logged rates per million were $0.10 input, $0.20 cache write, $0.01 cache read and $0.50 output.

Replaying all 156 recorded MCP calls on the same source with the current server returned 363,175 text bytes vs 381,880 recorded, without tool errors. This tests responses, not what the model would do next. **Don't convert that reduction to dollar savings.**

## Rerun

For a paid comparison of the same nine questions and four ordinary edits, from the repo root:

```sh
export SEPAL_AGENTS_LOG=$(mktemp -d)
nvim -l tests/mcp_agents.lua haiku 6 none,HEAD callers,sites,message,behavior,error,queue,writers,agy,facts,default,fix,rename,signature
```

Normally `now` is added. To repeat the four-way experiment use `haiku 4 none,context,adaptive` with the same task list: `full` replaces `now` so the baseline stays free of prefilled context. For confirmation use `haiku 3 none,full` (or `none,cad013d` if you have the original snapshot) with just the nine questions (through `facts`). For blink.cmp set `SEPAL_AGENTS_TASKS=tests/mcp_blink.lua` and `SEPAL_BLINK_REPO` to its clone; omit the task list for the experiment, use `cache,boundary,cursor,case,range` for confirmation. Use a fresh log directory each time. Check accuracy and tokens before trusting a price win.

For free coverage, `nvim -l tests/mcp_bench.lua <repo> 500` distinguishes a first lookup from one needing an exact line range. Across sepal, the Go MCP SDK, x/tools, Python's standard library, npm and dependencies, and Rust's aho-corasick, 6,485 calls produced no Lua errors or oversized answers. Of 2,918 sampled function locations, 113 needed the line-range retry. This checks locations, not whether the returned code answers a question.

Recognizing Go receivers raised first-lookup hits from 591 to 615 of 648 on the SDK sample and 380 to 427 of 464 on x/tools. Larger correct answers can cost more bytes while avoiding another request.
