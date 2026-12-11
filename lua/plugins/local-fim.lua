-- Local FIM ghost-text autocomplete (llama-server + Qwen2.5-Coder base).
-- Plugin source lives in <config>/plugins/local-fim.nvim
return {
  {
    dir = vim.fn.stdpath "config" .. "/plugins/local-fim.nvim",
    name = "local-fim.nvim",
    event = "InsertEnter",
    cmd = { "LocalFimToggle", "LocalFimStatus", "LocalFimDebug", "LocalFimTrigger" },
    config = function()
      require("local_fim").setup {
        url = "http://127.0.0.1:8012/completion",
        filetypes = { rust = true },
      }
    end,
  },
}
