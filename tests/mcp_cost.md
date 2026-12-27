# Does sepal's MCP halve the cost?

No. I'd keep it for questions about unfamiliar code. I wouldn't count on it saving money on a small edit where the agent already knows what to replace.

## Saved Claude Code runs, Haiku 5.5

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

`now` is always added. The harness now rotates the starting arm, leaves delegation off for ordinary edits and reports the 50% test separately for questions, edits and the whole workload. Check both accuracy and tokens before trusting a price win. Repeat with `SEPAL_AGENTS_TASKS` on the languages and task mix you actually use.

For free coverage, `nvim -l tests/mcp_bench.lua <repo> 500` distinguishes a first lookup from one needing an exact line range. Across sepal, the Go MCP SDK, x/tools, Python's standard library, npm and dependencies, and Rust's aho-corasick, 6,485 calls produced no Lua errors or oversized answers. Of 2,918 sampled function locations, 113 needed the line-range retry. This checks locations, not whether the returned code answers a question.

Recognizing Go receivers raised first-lookup hits from 591 to 615 of 648 on the SDK sample and 380 to 427 of 464 on x/tools. Larger correct answers can cost more bytes while avoiding another request.
