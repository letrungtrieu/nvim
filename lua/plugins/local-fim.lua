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
        use_l2 = true,
        idea_marker = "@",
        suppress_in_comments = true,
        single_line_non_idea = true,
        filetypes = {
          rust = true,
          lua = true,
          python = true,
          go = true,
          zig = true,
          typescript = true,
          javascript = true,
          swift = true,
          kotlin = true,
        },
      }
    end,
  },
}
