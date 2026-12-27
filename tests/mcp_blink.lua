-- Second repo for tests/mcp_agents.lua: set SEPAL_AGENTS_TASKS=tests/mcp_blink.lua and SEPAL_BLINK_REPO to a blink.cmp clone.
return { repo = assert(vim.env.SEPAL_BLINK_REPO), commit = "78336bc89ee5365633bcf754d93df01678b5c08f", tasks = {
  { name = "cache", q = "In the Rust implementation which functions call reload_cache directly? Only their names, comma-separated.",
    has = { "new", "put" }, hasnt = { "access", "get_score" } },
  { name = "boundary", q = "Which function calls is_valid_word_boundary in Lua and Rust? Reply only with the common function name.",
    has = { "guess_keyword_range" } },
  { name = "cursor", q = "Who calls compensate_for_cursor_movement? Reply only with the call sites as filename:line, one per line.",
    has = { "list%.lua:334", "text_edits%.lua:160" }, hasnt = { "text_edits%.lua:180" } },
  { name = "case", q = "What do the Rust calls swap_case(\"a\", 0) and swap_case(\"7\", 0) return? Reply only with the two decimal byte values.",
    has = { "65", "55" } },
  { name = "range", q = "In fuzzy/init.lua what string value of range makes get_keyword_range pass true as the third argument to the implementation? Only the string.",
    has = { "%f[%w]full%f[%W]" }, hasnt = { "^%W*prefix" } },
  { name = "needle", edit = "Goal: rename group_by_needle to collect_by_needle in the Rust code and update every use, nothing else.",
    check = "! git grep -wq group_by_needle && test $(git grep -wo collect_by_needle -- '*.rs' | wc -l) -eq 3 && test $(git diff --numstat | cut -f1) = 3" },
  { name = "undo", edit = "Goal: in the Lua code rename get_undo_range to compute_undo_range and update all its uses, nothing else.",
    check = "! git grep -wq get_undo_range && test $(git grep -wo compute_undo_range -- '*.lua' | wc -l) -eq 2 && test $(git diff --numstat | cut -f1) = 2" },
} }
