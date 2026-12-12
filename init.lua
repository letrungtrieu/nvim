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
