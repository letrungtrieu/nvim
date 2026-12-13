-- Local FIM ghost-text autocomplete (llama-server + Qwen2.5-Coder base).
-- Plugin source lives in <config>/plugins/local-fim.nvim
return {
  {
    dir = vim.fn.stdpath "config" .. "/plugins/local-fim.nvim",
    name = "local-fim.nvim",
    event = "InsertEnter",
    cmd = { "LocalFimToggle", "LocalFimStatus", "LocalFimDebug", "LocalFimTrigger", "LocalFimFix" },
    keys = {
      {
        "<M-f>",
        function()
          require("local_fim").fix()
        end,
        mode = { "n", "i", "x" },
        desc = "local-fim: fix syntax error",
      },
    },
    config = function()
      require("local_fim").setup {
        url = "http://127.0.0.1:8012/completion",
        use_l1 = true,
        use_l2 = true,
        idea_marker = "@",
        suppress_in_comments = true,
        single_line_non_idea = true,
        balanced_multiline = true,
        balanced_max_lines = 16,
        balanced_auto_close = true,
        syntax_validate = true,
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
