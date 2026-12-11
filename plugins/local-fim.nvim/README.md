# local-fim.nvim

Local ghost-text autocomplete for Neovim (≥ 0.11, developed on 0.13) over `llama-server`
(`Qwen2.5-Coder-7B` **base**, raw FIM prompt → `POST /completion`).  Differences vs `llama.vim` /
`minuet-ai.nvim`:

1. **Structural context** (Treesitter + LSP) instead of a raw text window.
2. **Layered, byte-stable prompt (L0–L3)** → KV-cache hits, TTFT in the tens of ms.
3. **Empty function / `todo!()` bodies** are detected and filled (prefix indentation preserved,
   `todo!()` removed from the suffix, brace-balanced cut, accept *replaces* the placeholder).

## Prompt wire format (Qwen2.5-Coder repo-level FIM)

```
<|repo_name|>{repo}\n
<|file_sep|>{L1 file}\n{signatures}\n          ← L1  ≤ 1200 tok  (related files, BufWritePost refresh)
<|file_sep|>{L2 file}\n{types + impl sigs}\n    ← L2  ≤ 1200 tok  (frozen per scope_key)
<|file_sep|>{current file}\n
<|fim_prefix|>{anchored prefix}<|fim_suffix|>{short suffix}<|fim_middle|>
```

`fim_order = "spm"` swaps prefix/suffix.  Six invariants (see `lua/local_fim/builder.lua`):
upstream immutability, fixed per-tier caps (`ceil(len/3.2)`), deterministic ordering,
`scope_key` frozen L2, empty-fn handling, clean BPE boundaries + `debug_meta.tier_hashes`.

## Layout

| module | role |
|---|---|
| `treesitter.lua` | scope detect, empty/`todo!()` body detection, signature types (core API only) |
| `skeleton.lua` | L1 skeleton, L2 `struct/enum/trait` + **all** `impl` signatures (fixes the rust-analyzer `definition` gap) |
| `l3.lua` | anchored prefix (discrete 32-line jumps), short suffix, mode |
| `builder.lua` | **pure** assembler: snapshot → `prompt`, `params`, `debug_meta` |
| `context.lua` / `lsp_context.lua` | L1/L2 collectors; async `textDocument/definition` with a hard 150 ms budget, Treesitter-only fallback |
| `client.lua` | `vim.system({"curl", …})`, `job:kill(15)` cancellation |
| `postprocess.lua` | stop tokens, brace balancing (strings/comments aware), suffix-overlap dedupe |
| `ghost.lua` | extmark rendering (`virt_text` inline + `virt_lines`), accept all/word/line |
| `trigger.lua` | debounce, cancel on type/move/InsertLeave, stale-result drop, type-through |

## Usage

```lua
{ dir = "<config>/plugins/local-fim.nvim", event = "InsertEnter",
  config = function() require("local_fim").setup({ filetypes = { rust = true } }) end }
```

Keys (insert): `<Tab>` accept all · `<C-e>` dismiss (both only while ghost text is visible; otherwise nvim-cmp/LuaSnip behave as before) · `<M-l>` accept all · `<M-w>` word · `<M-j>` line · `<M-x>` dismiss · `<M-\>` trigger now.
Commands: `:LocalFimToggle`, `:LocalFimStatus`, `:LocalFimDebug` (prompt/raw/post-processed), `:LocalFimTrigger`.

Requires a Rust parser for `vim.treesitter` (`:TSInstall rust` or any `parser/rust.so` on `runtimepath`).

## Tests & benchmark

```
nvim --headless -u NONE -l tests/unit.lua                       # pure logic
python3 tests/fake_server.py 8099 &  nvim --headless -u NONE -S tests/plugin_spec.lua   # UI/async
python3 bench/suite_a.py        # typing replay (cache/TTFT)         → bench/results/suite_a.{md,json}
python3 bench/suite_b.py        # empty-fn fill, scored by cargo check → bench/results/suite_b.{md,json}
```

See `bench/README.md` and `bench/results/SUMMARY.md` for methodology and the chosen defaults.
