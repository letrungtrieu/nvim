local M = {}

M.defaults = {
  enabled = true,
  url = "http://127.0.0.1:8012/completion",
  debounce_ms = 100,
  cursor_debounce_ms = 250, -- cursor-only moves / InsertEnter
  filetypes = { rust = true },
  fim_order = "psm", -- "psm" | "spm"
  repo_name = nil, -- default: basename of the project root
  use_l1 = false, -- GĐ3 (LSP/Treesitter file skeletons)
  use_l2 = false, -- GĐ3 (type defs + impl signatures; always on for idea_comment)
  cache_reuse = 64, -- sent per request as n_cache_reuse (0 = disabled)
  lsp_timeout_ms = 150,
  idea_marker = "@", -- idea start prefix = <comment_token> .. idea_marker (e.g. `//@`, `#@`, `--@`)
  suppress_in_comments = true, -- never request completions while inside comments or partial comment prefix (`/`, `#`)
  single_line_non_idea = true, -- outside `idea_comment`, suggest only on the current cursor line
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
