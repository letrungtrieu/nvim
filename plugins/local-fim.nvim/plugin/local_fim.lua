-- Intentionally empty: call require("local_fim").setup({...}) from your plugin spec.
-- User commands (:LocalFimToggle, :LocalFimStatus, :LocalFimDebug, :LocalFimTrigger) are
-- registered by setup().
if vim.g.loaded_local_fim then
  return
end
vim.g.loaded_local_fim = true
