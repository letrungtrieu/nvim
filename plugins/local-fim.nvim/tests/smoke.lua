-- nvim --headless -u NONE -l tests/smoke.lua <root> <rel_path> <row0> <col>
local here = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(here)
local root, rel, row, col = arg[1], arg[2], tonumber(arg[3]), tonumber(arg[4])

local ts = require("local_fim.treesitter")
local l3 = require("local_fim.l3")
local builder = require("local_fim.builder")
local context = require("local_fim.context")
local cfg = require("local_fim.config").defaults

local src = context.read_file(root .. "/" .. rel)
local t0 = vim.uv.hrtime()
local ctx = ts.new(src)
print("parse ms", (vim.uv.hrtime() - t0) / 1e6, "has_error", ctx:has_error())

t0 = vim.uv.hrtime()
local r = l3.collect(ctx, row, col, rel, cfg.budgets)
print("collect ms", (vim.uv.hrtime() - t0) / 1e6, "mode", r.mode, "anchor", r.anchor_row, r.anchor_kind)
if r.info then
  print("scope_key", r.info.scope_key, "body_kind", r.info.body_kind)
  print("types", table.concat(ctx:signature_types(r.info.node, r.info.impl), ","))
end

local crates = context.crate_map(root)
print("crates", table.concat(vim.tbl_keys(crates), ","))
local rel_files = context.related_files(root, crates, rel, ctx, 5)
print("related", vim.inspect(rel_files))
local l1 = context.l1_items(root, rel_files)

-- all rs files for type index
local files = vim.fn.systemlist({ "git", "-C", root, "ls-files", "*.rs" })
local idx = context.type_index(root, crates, vim.tbl_filter(function(f) return f:match("^crates/") end, files))
local l2 = {}
if r.info then
  l2 = context.l2_items(root, ctx, r.info, rel, context.index_resolver(idx, rel))
end

cfg = vim.tbl_deep_extend("force", cfg, { use_l1 = true, use_l2 = true })
t0 = vim.uv.hrtime()
local out = builder.build({ repo_name = "dragonball", current_path = rel, l1 = l1, l2 = l2, prefix = r.prefix, suffix = r.suffix, mode = r.mode }, cfg)
print("build ms", (vim.uv.hrtime() - t0) / 1e6)
print(vim.inspect(out.debug_meta))
print("=========== PROMPT ===========")
io.write(out.prompt, "\n")
