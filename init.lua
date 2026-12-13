vim.opt.clipboard = "unnamedplus"
vim.uv = vim.uv or vim.loop
vim.fs = vim.fs or {}
vim.fs.joinpath = vim.fs.joinpath or function(...)
  return table.concat({...}, "/"):gsub("//+", "/")
end
-- Newer nvim-treesitter revisions require vim.list.unique which is native only in Nvim 0.12+.
-- We polyfill it here to preserve parser normalization and installation in Nvim 0.11.
vim.list = vim.list or {}
vim.list.unique = vim.list.unique or function(target_element_list)
  -- Sort elements first because vim.fn.uniq only removes adjacent identical items
  table.sort(target_element_list)
  return vim.fn.uniq(target_element_list)
end

-- Neovim 0.11 LSP floating windows call vim.treesitter.start() directly without pcall.
-- If a treesitter grammar (such as markdown) is missing, assert() crashes the UI thread.
-- Wrapping start with pcall ensures graceful degradation to standard syntax highlighting.
if vim.treesitter and vim.treesitter.start then
  local standard_treesitter_start = vim.treesitter.start
  ---@diagnostic disable-next-line: duplicate-set-field
  vim.treesitter.start = function(target_buffer_identifier, target_language_name)
    local buf = target_buffer_identifier or vim.api.nvim_get_current_buf()
    local lang = target_language_name or vim.treesitter.language.get_lang(vim.bo[buf].filetype)
    if not lang then
      return false
    end

    local ok, query = pcall(vim.treesitter.query.get, lang, "highlights")
    if not ok or not query then
      return false
    end

    local start_call_successful = pcall(
      standard_treesitter_start,
      target_buffer_identifier,
      target_language_name
    )
    return start_call_successful
  end
end

-- Neovim 0.13 deprecated vim.lsp.util.stylize_markdown (scheduled for removal in 0.14),
-- but nvim-cmp's docs_view still calls it. Replace it with Neovim 0.13's native
-- _normalize_markdown + Treesitter markdown rendering so nvim-cmp stays compatible.
if vim.lsp and vim.lsp.util then
  ---@diagnostic disable-next-line: duplicate-set-field
  vim.lsp.util.stylize_markdown = function(bufnr, contents, opts)
    opts = opts or {}
    local lines = type(contents) == "string" and vim.split(contents, "\n", { plain = true }) or (contents or {})

    if vim.lsp.util._normalize_markdown and vim.lsp.util._make_floating_popup_size then
      local width = vim.lsp.util._make_floating_popup_size(lines, opts)
      lines = vim.lsp.util._normalize_markdown(lines, { width = width })
    else
      lines = vim.split(table.concat(lines, "\n"), "\n", { trimempty = true })
    end

    vim.bo[bufnr].modifiable = true
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
    vim.bo[bufnr].filetype = "markdown"
    vim.treesitter.start(bufnr, "markdown")

    return lines
  end
end

vim.g.base46_cache = vim.fn.stdpath "data" .. "/base46/"


vim.g.mapleader = " "

-- bootstrap lazy and all plugins
local lazypath = vim.fn.stdpath "data" .. "/lazy/lazy.nvim"

if not vim.uv.fs_stat(lazypath) then
  local repo = "https://github.com/folke/lazy.nvim.git"
  vim.fn.system { "git", "clone", "--filter=blob:none", repo, "--branch=stable", lazypath }
end

vim.opt.rtp:prepend(lazypath)

local lazy_config = require "configs.lazy"

-- load plugins
require("lazy").setup({
  {
    "NvChad/NvChad",
    lazy = false,
    branch = "v2.5",
    import = "nvchad.plugins",
  },

  { import = "plugins" },
}, lazy_config)

-- load theme
dofile(vim.g.base46_cache .. "defaults")
dofile(vim.g.base46_cache .. "statusline")

require "options"
require "autocmds"

vim.schedule(function()
  require "mappings"
end)
