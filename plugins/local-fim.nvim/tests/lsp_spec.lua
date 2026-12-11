-- LSP integration (GĐ3) against a tiny cargo project with a real rust-analyzer.
--   nvim --headless -u NONE -S tests/lsp_spec.lua
local here = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(here)
vim.o.swapfile = false

local fails, passes = 0, 0
local function check(name, cond, extra)
  if cond then
    passes = passes + 1
    print("PASS " .. name)
  else
    fails = fails + 1
    print("FAIL " .. name .. (extra and (" :: " .. tostring(extra)) or ""))
  end
end
local function wait(ms, cond)
  local co = coroutine.running()
  local t0 = vim.uv.now()
  while true do
    if cond and cond() then
      return true
    end
    if vim.uv.now() - t0 >= ms then
      return cond == nil
    end
    vim.defer_fn(function()
      coroutine.resume(co)
    end, 20)
    coroutine.yield()
  end
end

local function main()
  local root = "/tmp/lf/lspproj"
  local ts = require("local_fim.treesitter")
  local l3 = require("local_fim.l3")
  local builder = require("local_fim.builder")
  local lsp_context = require("local_fim.lsp_context")
  local config = require("local_fim.config")
  config.setup({ use_l1 = true, use_l2 = true })

  vim.cmd("edit " .. root .. "/src/main.rs")
  vim.bo.filetype = "rust"
  local buf = vim.api.nvim_get_current_buf()
  vim.lsp.start({
    name = "rust-analyzer", cmd = { "rust-analyzer" }, root_dir = root,
    settings = { ["rust-analyzer"] = { checkOnSave = false, cargo = { buildScripts = { enable = false } }, procMacro = { enable = false } } },
  })
  local ok = wait(60000, function()
    return #vim.lsp.get_clients({ bufnr = buf }) > 0
  end)
  check("rust-analyzer attached", ok)
  wait(8000) -- let it index

  local ctx = ts.new(buf)
  local r = l3.collect(ctx, 12, 8, "src/main.rs", config.options.budgets) -- inside `todo!()` body of Runner::run
  check("empty_fn_body detected", r.mode == "empty_fn_body", r.mode)
  check("scope_key has impl", r.info and r.info.scope_key:find("impl Runner", 1, true) ~= nil, r.info and r.info.scope_key)

  local t0 = vim.uv.hrtime()
  local got_items, got_complete
  lsp_context.l2(buf, ctx, r.info, "src/main.rs", root, function(items, complete)
    got_items, got_complete = items, complete
  end)
  wait(2000, function() return got_items ~= nil end)
  local ms = (vim.uv.hrtime() - t0) / 1e6
  check("L2 callback within budget (<= 250ms)", got_items ~= nil and ms <= 250, ms)
  local paths = {}
  for _, it in ipairs(got_items or {}) do
    paths[#paths + 1] = it.path
  end
  print("L2 items:", vim.inspect(paths), "complete=", got_complete, ("%.0fms"):format(ms))
  local text = {}
  for _, it in ipairs(got_items or {}) do
    text[#text + 1] = it.text
  end
  local all = table.concat(text, "\n")
  check("L2 has struct Order", all:find("pub struct Order", 1, true) ~= nil)
  check("L2 has impl Order signatures (the definition gap)", all:find("pub fn new(id: u32) -> Self { ... }", 1, true) ~= nil and all:find("pub fn is_paid(&self) -> bool { ... }", 1, true) ~= nil)
  check("L2 has trait impl Display for Order", all:find("impl std::fmt::Display for Order", 1, true) ~= nil or all:find("Display for Order", 1, true) ~= nil)
  check("L2 has enum Status + impl Status", all:find("pub enum Status", 1, true) ~= nil and all:find("pub fn label(&self)", 1, true) ~= nil)
  check("L2 has no bodies", all:find("self.total_cents > 0", 1, true) == nil)

  -- frozen: second call is immediate and identical
  local second
  local t1 = vim.uv.hrtime()
  lsp_context.l2(buf, ctx, r.info, "src/main.rs", root, function(items)
    second = items
  end)
  check("second L2 call frozen & instant", second == got_items or (second and #second == #got_items and (vim.uv.hrtime() - t1) / 1e6 < 5))

  local l1 = lsp_context.l1(buf, ctx, "src/main.rs", root)
  local l1p = {}
  for _, it in ipairs(l1) do
    l1p[#l1p + 1] = it.path
  end
  print("L1 files:", vim.inspect(l1p))
  check("L1 resolves `use crate::model` + `crate::util`", vim.tbl_contains(l1p, "src/model.rs") and vim.tbl_contains(l1p, "src/util.rs"))

  local out = builder.build({
    repo_name = "lspproj", current_path = "src/main.rs", prefix = r.prefix, suffix = r.suffix, mode = r.mode, l1 = l1, l2 = got_items,
  }, vim.tbl_extend("force", config.options, { use_l1 = true, use_l2 = true }))
  check("dedupe: Order defined once (L1 wins)", select(2, out.prompt:gsub("pub struct Order", "")) == 1)
  print(out.prompt:sub(1, 1800))

  -- fallback: LSP absent => Treesitter-only L2 (no error, immediate)
  vim.lsp.stop_client(vim.lsp.get_clients({ bufnr = buf }))
  wait(1500)
  local fb
  lsp_context.forget(buf)
  lsp_context.l2(buf, ctx, r.info, "src/main.rs", root, function(items, complete)
    fb = { items = items, complete = complete }
  end)
  wait(500, function() return fb ~= nil end)
  check("fallback without LSP is immediate + complete", fb ~= nil and fb.complete == true)
  local has_cur = false
  for _, it in ipairs(fb and fb.items or {}) do
    if it.cur then
      has_cur = true
    end
  end
  check("fallback still has current-file context", has_cur)

  print(("passes=%d fails=%d"):format(passes, fails))
  vim.cmd(fails == 0 and "qa!" or "cq")
end

local co = coroutine.create(function()
  local ok, err = pcall(main)
  if not ok then
    print("SPEC ERROR: " .. tostring(err))
    vim.cmd("cq")
  end
end)
vim.schedule(function()
  coroutine.resume(co)
end)
