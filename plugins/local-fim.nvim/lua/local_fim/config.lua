local M = {}

M.defaults = {
  enabled = true,
  url = "http://127.0.0.1:8012/completion",
  debounce_ms = 100,
  cursor_debounce_ms = 250, -- cursor-only moves / InsertEnter
  filetypes = { rust = true },
  fim_order = "psm", -- "psm" | "spm"
  repo_name = nil, -- default: basename of the project root
  use_l1 = true, -- cross-file skeletons (open buffers + related/sibling files)
  use_l2 = true, -- type defs + impl sigs + same-file decls + LSP call-target hover
  cache_reuse = 64, -- sent per request as n_cache_reuse (0 = disabled)
  lsp_timeout_ms = 150,
  idea_marker = "@", -- idea start prefix = <comment_token> .. idea_marker (e.g. `//@`, `#@`, `--@`)
  suppress_in_comments = true, -- never request completions while inside comments or partial comment prefix (`/`, `#`)
  single_line_non_idea = true, -- outside `idea_comment`, stay single-line when balanced
  balanced_multiline = true, -- stream non-idea: stop at first `\n` when balanced, continue until closing `}`, `)`, `]` (or `end` in Lua)
  balanced_max_lines = 16, -- hard line cap when expanding an unbalanced block/call
  balanced_auto_close = true, -- fallback: if still unbalanced after cap/n_predict, truncate to line 1 + auto-close with smart cursor
  syntax_validate = true, -- validate normal FIM completions with Treesitter & micro-repair missing tokens (e.g. `;`)
  validate_drop_invalid = false, -- if true, suppress completions that still introduce new Treesitter errors after micro-repair
  budgets = {
    l0 = 20,
    l1 = 1200,
    l1_file = 400, -- per-file cap inside L1
    l2 = 1200,
    l3_prefix = 2200,
    l3_suffix = 400,
    anchor_step = 32, -- discrete anchor jump (lines)
    impl_anchor = 600, -- anchor at `impl` start if impl_start..fn_start <= this many tokens
    suffix_max_lines = 40,
  },
  n_predict_inline = 64,
  n_predict_balanced = 192,
  n_predict_fix = 128,
  n_predict_fix_multi = 256,
  n_predict_empty = 320,
  n_predict_idea = 384,
  request_timeout_s = 20,
  keymaps = {
    accept = "<M-l>",
    accept_word = "<M-w>",
    accept_line = "<M-j>",
    dismiss = "<M-x>",
    accept_tab = "<Tab>", -- only while ghost text is visible (cmp/LuaSnip keep Tab otherwise)
    dismiss_ctrl_e = "<C-e>", -- only while ghost text is visible
    trigger = "<M-\\>",
    fix = "<M-f>", -- Normal & Insert: detect syntax error on current line and suggest Mask-and-Infill fix
  },
  hl_group = "LocalFimGhost",
  debug_log = false,
}

M.options = vim.deepcopy(M.defaults)

function M.setup(opts)
  M.options = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults), opts or {})
  return M.options
end

return M
