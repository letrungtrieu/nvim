# Benchmark harness (GĐ1)

Everything runs against a live `llama-server` (`/completion`, raw prompts) and reuses the **same Lua
modules as the plugin** (`bench/lua/gen.lua` is a headless `nvim -l` driver), so the numbers
describe the prompts the plugin really sends.

```
python3 bench/suite_a.py [--only name,name] [--limit N] [--files rel.rs ...]
python3 bench/suite_b.py [--per-group 7] [--fim-order psm|spm] [--ceiling 4k|6k|8k]
```

## Project under test

`~/Desktop/Workspaces/Bevy/DragonBall` (stand-in for the missing `orangescanner`; Rust 2024
workspace, ~90 kLoC).  Suite B never touches it: it patches a **disposable snapshot**
(`~/.cache/local-fim-bench/dragonball`, built with `git archive` + the `agents` submodule) with its own
`CARGO_TARGET_DIR`, restoring each edit in a `finally` (+ signal/atexit handlers + an on-disk journal).

## Suite A — Typing Replay

3 real files (`prediction.rs`, `coordination/mod.rs`, `network/connection.rs`), 3 functions each.
Each function's body is re-typed **character by character** (60-char chunks, indentation/newlines
included) and the cursor *jumps* between functions in a zig-zag (`A B C B C A …`) — 540 requests per
file, 1620 per configuration, `n_predict = 8`, `cache_prompt = true`, slot flushed between configs.

| group | configs |
|---|---|
| 1 anchor | `sliding64` (last 64 lines / next 20, no L1/L2) vs `ts` (TS-anchored, no L1/L2) |
| 2 order/reuse | `PSM + cache_prompt` (`n_cache_reuse=0`) · `PSM + reuse 64` · `PSM + reuse 128` · `SPM + reuse 64` (all TS+L1+L2) |
| 3 ceiling | `4k` · `6k` · `8k` prompt-budget profiles (TS+L1+L2, PSM, reuse 64) |

Metrics: `cache_hit_rate = cache_n / (cache_n + prompt_n)` (typing = same scope as previous request;
jump = scope change), `prompt_ms` p50/p95 (TTFT), `total_ms` (wall), `predicted_per_second`, and
**tier-hash cross-check**: `L0+L1 stable%` / `L0..L2 stable%` (consecutive prompts share the hash) and
`slips` = requests whose tier hash was unchanged yet the server re-evaluated > 50 % of the prompt.

## Suite B — Empty Function Fill

21 functions (7 each: *helper*, *method_call*, *error_borrow*), body replaced by `{}` / `todo!()`
(alternating).  Context levels `L3` · `L3+L2` · `L3+L2+L1`.  Completion is post-processed with the
plugin's `postprocess.lua`, patched into the snapshot and scored by
`cargo check -p <crate> --message-format=json`:

* **Syntax Valid %** – Treesitter parse of the patched file has no `ERROR`.
* **Compile Pass %** – syntax valid and 0 compiler errors whose primary span is inside the function.
* **Hallucinated Symbol Rate** – `E0599`, `E0609`, `E0425` inside the function (% of functions with ≥ 1, and errors per function).

L2 in the benchmark is resolved with the Treesitter name index (nearest definition by path) instead of
live `rust-analyzer`, which keeps runs deterministic; the plugin uses LSP `definition` + the same
Treesitter extraction of `struct/enum/trait` + all `impl` blocks.
