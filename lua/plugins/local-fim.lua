-- Local FIM ghost-text autocomplete (llama-server + Qwen4-35B-A3B).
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
        -- Defaults to $LLAMA_SERVER_URL if set, otherwise http://127.0.0.1:8012/completion
        url = vim.env.LLAMA_SERVER_URL,
        prompt_format = "qwen_chat",
        enable_thinking = true,
        reasoning_effort = "low", -- "low" (fast) | "high" | "xhigh"
        thinking_budget = 512,
        request_timeout_s = 60,
        use_l1 = true,
        use_l2 = true,
        idea_marker = "@",
        suppress_in_comments = true,
        single_line_non_idea = true,
        balanced_multiline = true,
        balanced_max_lines = 16,
        balanced_auto_close = true,
        syntax_validate = true,
        budgets = {
          l1 = 600,
          l2 = 600,
          l3_prefix = 1200,
          l3_suffix = 250,
        },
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
