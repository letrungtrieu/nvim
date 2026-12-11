-- Benchmark prompt generator. Runs headless:  nvim --headless -u NONE -l bench/lua/gen.lua job.json
-- Reuses the EXACT plugin modules (treesitter/l3/builder/context/postprocess), so GĐ1 numbers
-- describe what the plugin will really send.
local here = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h:h")
vim.opt.rtp:prepend(here)

local util = require("local_fim.util")
local ts = require("local_fim.treesitter")
local l3 = require("local_fim.l3")
local builder = require("local_fim.builder")
local context = require("local_fim.context")
local post = require("local_fim.postprocess")
local defaults = require("local_fim.config").defaults

local job_path = arg[1]
local job = vim.json.decode(table.concat(vim.fn.readfile(job_path), "\n"))
local root = job.root
local repo_name = job.repo_name or "repo"

------------------------------------------------------------------ config profiles
local CEILINGS = {
  ["4k"] = { l1 = 700, l1_file = 300, l2 = 700, l3_prefix = 2000, l3_suffix = 300 },
  ["6k"] = { l1 = 1200, l1_file = 400, l2 = 1200, l3_prefix = 2200, l3_suffix = 400 },
  ["8k"] = { l1 = 1700, l1_file = 500, l2 = 1700, l3_prefix = 3300, l3_suffix = 500 },
}

local function make_cfg(c)
  c = c or {}
  local cfg = vim.deepcopy(defaults)
  cfg.fim_order = c.fim_order or "psm"
  cfg.use_l1 = c.use_l1 or false
  cfg.use_l2 = c.use_l2 or false
  cfg.cache_reuse = c.cache_reuse
  if c.n_predict_inline then
    cfg.n_predict_inline = c.n_predict_inline
  end
  if c.n_predict_empty then
    cfg.n_predict_empty = c.n_predict_empty
  end
  local prof = CEILINGS[c.ceiling or "6k"]
  for k, v in pairs(prof) do
    cfg.budgets[k] = v
  end
  if c.anchor_step then
    cfg.budgets.anchor_step = c.anchor_step
  end
  return cfg
end

local function read(path)
  return context.read_file(path)
end

local function write_json(path, obj)
  vim.fn.writefile({ vim.json.encode(obj) }, path)
end

------------------------------------------------------------------ type index (cached)
local type_index
local function get_type_index(crates)
  if type_index then
    return type_index
  end
  local cache_file = job.index_cache
  if cache_file and vim.uv.fs_stat(cache_file) then
    type_index = vim.json.decode(table.concat(vim.fn.readfile(cache_file), "\n"))
    return type_index
  end
  local found = vim.fn.systemlist({ "find", root .. "/crates", "-name", "*.rs", "-not", "-path", "*/target/*" })
  local files = {}
  for _, f in ipairs(found) do
    files[#files + 1] = f:sub(#root + 2)
  end
  table.sort(files)
  type_index = context.type_index(root, crates, files)
  if cache_file then
    write_json(cache_file, type_index)
  end
  return type_index
end

------------------------------------------------------------------ function picking
local function is_test_node(ctx, fn)
  local prev = fn:prev_sibling()
  while prev and (prev:type() == "attribute_item" or prev:type():match("comment")) do
    if prev:type() == "attribute_item" and ctx:text(prev):match("test") then
      return true
    end
    prev = prev:prev_sibling()
  end
  local p = fn:parent()
  while p do
    if p:type() == "mod_item" then
      local nm = p:field("name")[1]
      if nm and ctx:text(nm):match("tests?") then
        return true
      end
      local pp = p:prev_sibling()
      if pp and pp:type() == "attribute_item" and ctx:text(pp):match("cfg%(test%)") then
        return true
      end
    end
    p = p:parent()
  end
  return false
end

--- All non-test, non-nested function bodies in a file.
local function list_functions(rel, src)
  local ctx = ts.new(src)
  if not ctx or ctx:has_error() then
    return {}, ctx
  end
  local out = {}
  local function walk(n, in_fn)
    if n:type() == "function_item" then
      local body = n:field("body")[1]
      if body and not in_fn and not is_test_node(ctx, n) then
        local sr, sc, sb = n:start()
        local bsr, bsc, bsb = body:start()
        local _, _, beb = body:end_()
        local er = select(1, n:end_())
        local fsb = sb
        local _, _, feb = n:end_()
        local params = n:field("parameters")[1]
        local ret = n:field("return_type")[1]
        local ptext = params and ctx:text(params) or ""
        local rtext = ret and ctx:text(ret) or ""
        local btext = ctx:text(body)
        out[#out + 1] = {
          rel = rel,
          name = (n:field("name")[1] and ctx:text(n:field("name")[1])) or "?",
          row = sr,
          col = sc,
          fn_sb = fsb,
          fn_eb = feb,
          body_sb = bsb, -- byte offset (0-based) of `{`
          body_eb = beb, -- byte offset (0-based, exclusive) after `}`
          end_row = er,
          nlines = er - sr + 1,
          has_self = ptext:match("self") ~= nil,
          ret = rtext,
          params = ptext,
          body = btext,
        }
      end
      in_fn = true
    end
    for c in n:iter_children() do
      walk(c, in_fn)
    end
  end
  walk(ctx.root, false)
  return out, ctx
end

local function row_col_of(text, byte0)
  -- byte0: 0-based offset; returns row, col (0-based)
  local row, last = 0, 0
  local pos = 1
  while true do
    local nl = text:find("\n", pos, true)
    if not nl or nl > byte0 then
      break
    end
    row = row + 1
    last = nl
    pos = nl + 1
  end
  return row, byte0 - last
end

------------------------------------------------------------------ shared prompt build
local env = {}
local function env_for(rel, ctx)
  env.crates = env.crates or context.crate_map(root)
  local crates = env.crates
  local idx = get_type_index(crates)
  return crates, idx
end

local function build_l1(rel, ctx)
  local crates = env_for(rel, ctx)
  local related = context.related_files(root, crates, rel, ctx, 5)
  return context.l1_items(root, related), related
end

------------------------------------------------------------------ cmd: trace (Suite A)
local function cmd_trace()
  local cfg = make_cfg(job.config)
  local anchor_opts = { anchor = job.config.anchor or "ts", window_before = job.config.window_before, window_after = job.config.window_after }
  local events = {}
  local chunk = job.chunk or 60
  for _, f in ipairs(job.files) do
    local rel = f.rel
    local src = read(root .. "/" .. rel)
    local fns = list_functions(rel, src)
    -- candidate bodies 400..2500 bytes, deterministic spread
    local cands = {}
    for _, fn in ipairs(fns) do
      if #fn.body >= chunk * 3 and #fn.body <= 3000 then
        cands[#cands + 1] = fn
      end
    end
    local picks = {}
    local want = job.fns_per_file or 3
    if #cands <= want then
      picks = cands
    else
      for i = 1, want do
        picks[i] = cands[math.floor((i - 0.5) * #cands / want) + 1]
      end
    end
    if #picks >= 2 then
      local ctx0 = ts.new(src)
      local l1 = {}
      if cfg.use_l1 then
        l1 = build_l1(rel, ctx0)
      end
      -- visits: A0 B0 A1 C0 B1 A2 ... (each visit types one `chunk`)
      local prog = {}
      for i = 1, #picks do
        prog[i] = 0
      end
      -- interleave: 1,2,1,3,2,1,3,2,3 -> deterministic zig-zag
      local zig = {}
      local n = #picks
      for r = 1, 3 do
        for i = 1, n do
          local k = ((i + r * 2 - 2) % n) + 1
          zig[#zig + 1] = k
        end
      end
      local l2_cache = {}
      for _, fi in ipairs(zig) do
        local fn = picks[fi]
        local inner_len = #fn.body - 2
        for _ = 1, chunk do
          if prog[fi] >= inner_len then
            break
          end
          prog[fi] = prog[fi] + 1
          -- build text with every touched fn truncated to its progress
          local order_idx = {}
          for i = 1, n do
            if prog[i] > 0 then
              order_idx[#order_idx + 1] = i
            end
          end
          table.sort(order_idx, function(a, b)
            return picks[a].body_sb < picks[b].body_sb
          end)
          local parts, last, cursor_b = {}, 0, nil
          for _, i in ipairs(order_idx) do
            local p = picks[i]
            parts[#parts + 1] = src:sub(last + 1, p.body_sb + 1)
            parts[#parts + 1] = p.body:sub(2, 1 + prog[i])
            if i == fi then
              cursor_b = #table.concat(parts)
            end
            parts[#parts + 1] = "\n" .. string.rep(" ", p.col) .. "}"
            last = p.body_eb
          end
          parts[#parts + 1] = src:sub(last + 1)
          local text = table.concat(parts)
          local crow, ccol = row_col_of(text, cursor_b)
          local ctx = ts.new(text)
          local t0 = vim.uv.hrtime()
          local r = l3.collect(ctx, crow, ccol, rel, cfg.budgets, anchor_opts)
          local l2 = {}
          if cfg.use_l2 and r.info then
            l2 = l2_cache[r.info.scope_key]
            if not l2 and not r.info.node then
              l2 = {}
            elseif not l2 then
              local crates, idx = env_for(rel, ctx)
              l2 = context.l2_items(root, ctx, r.info, rel, context.index_resolver(idx, rel))
              l2_cache[r.info.scope_key] = l2
            end
          end
          local out = builder.build({
            repo_name = repo_name, current_path = rel, l1 = l1, l2 = l2,
            prefix = r.prefix, suffix = r.suffix, mode = "inline",
          }, cfg)
          local build_ms = (vim.uv.hrtime() - t0) / 1e6
          out.params.n_predict = job.n_predict or 16
          events[#events + 1] = {
            i = #events + 1, file = rel, fn = fn.name, fn_idx = fi, row = crow, col = ccol,
            prompt = out.prompt, params = out.params, meta = out.debug_meta,
            anchor_row = r.anchor_row, anchor_kind = r.anchor_kind, fn_found = r.info ~= nil,
            scope_key = r.info and r.info.scope_key or "", build_ms = build_ms,
          }
        end
      end
    end
  end
  write_json(job.out, events)
end

------------------------------------------------------------------ cmd: fill_cases (Suite B)
local GROUPS = {
  { name = "helper", test = function(f) return not f.has_self and f.nlines <= 14 and #f.body >= 40 end },
  { name = "method_call", test = function(f) return f.has_self and (f.body:match("self%.[%w_]+%(") or f.body:match("Self::")) and f.nlines <= 45 and not f.ret:match("Result") end },
  { name = "error_borrow", test = function(f) return (f.ret:match("Result") or f.params:match("&mut")) and f.nlines <= 45 and #f.body >= 80 end },
}

local function cmd_fill_cases()
  local per_group = job.per_group or 7
  local by_group = { helper = {}, method_call = {}, error_borrow = {} }
  local cache = {}
  for _, rel in ipairs(job.files) do
    local src = read(root .. "/" .. rel)
    local fns = list_functions(rel, src)
    for _, fn in ipairs(fns) do
      for _, g in ipairs(GROUPS) do
        if g.test(fn) and not fn.body:match("todo!") and not fn.body:match("unimplemented!") then
          table.insert(by_group[g.name], fn)
          break
        end
      end
    end
  end
  local picked = {}
  for _, g in ipairs(GROUPS) do
    local c = by_group[g.name]
    table.sort(c, function(a, b)
      if a.rel ~= b.rel then return a.rel < b.rel end
      return a.row < b.row
    end)
    -- spread over files: at most 3 per file
    local per_file, n = {}, 0
    local step = math.max(1, math.floor(#c / (per_group * 2)))
    local i = 1
    local pass = 0
    while n < per_group and pass < 3 do
      i = 1 + pass
      while i <= #c and n < per_group do
        local fn = c[i]
        if (per_file[fn.rel] or 0) < 3 then
          per_file[fn.rel] = (per_file[fn.rel] or 0) + 1
          picked[#picked + 1] = { group = g.name, fn = fn }
          n = n + 1
        end
        i = i + step * 2 + 1
      end
      pass = pass + 1
    end
  end

  local levels = {
    l3 = make_cfg({ ceiling = job.config.ceiling, use_l1 = false, use_l2 = false, fim_order = job.config.fim_order, cache_reuse = job.config.cache_reuse }),
    l3_l2 = make_cfg({ ceiling = job.config.ceiling, use_l1 = false, use_l2 = true, fim_order = job.config.fim_order, cache_reuse = job.config.cache_reuse }),
    l3_l2_l1 = make_cfg({ ceiling = job.config.ceiling, use_l1 = true, use_l2 = true, fim_order = job.config.fim_order, cache_reuse = job.config.cache_reuse }),
  }
  local cases = {}
  for ci, p in ipairs(picked) do
    local fn = p.fn
    local rel = fn.rel
    local src = read(root .. "/" .. rel)
    local variant = (ci % 2 == 0) and "todo" or "empty"
    local indent = string.rep(" ", fn.col + 4)
    local close_indent = string.rep(" ", fn.col)
    local inner
    if variant == "todo" then
      inner = "\n" .. indent .. "todo!()\n" .. close_indent
    else
      inner = "\n" .. indent .. "\n" .. close_indent
    end
    local emptied = src:sub(1, fn.body_sb + 1) .. inner .. "}" .. src:sub(fn.body_eb + 1)
    -- cursor: end of the indentation on the middle line
    local cursor_b = fn.body_sb + 1 + 1 + #indent
    local crow, ccol = row_col_of(emptied, cursor_b)
    local ctx = ts.new(emptied)
    local case = {
      id = ci, group = p.group, rel = rel, name = fn.name, variant = variant, row = fn.row, col = fn.col,
      emptied = emptied, original_body = fn.body, fn_sb = fn.fn_sb, fn_eb_emptied = fn.fn_sb + (fn.fn_eb - fn.fn_sb) - (fn.body_eb - fn.body_sb) + (#inner + 2),
      prompts = {},
    }
    local l1_items, related = {}, {}
    l1_items, related = build_l1(rel, ctx)
    local crates, idx = env_for(rel, ctx)
    local r0 = l3.collect(ctx, crow, ccol, rel, levels.l3.budgets)
    case.mode = r0.mode
    case.fn_found = r0.info ~= nil
    -- byte offsets of the fill region in `emptied`
    local cut_row, cut_col = r0.cut[1], r0.cut[2]
    local lines_before = 0
    do
      local row = 0
      local pos = 1
      while row < cut_row do
        local nl = emptied:find("\n", pos, true)
        pos = nl + 1
        row = row + 1
      end
      case.cut_b = pos - 1 + cut_col -- 0-based offset
    end
    local rest_b = case.cut_b
    if r0.info and r0.info.body_kind == "todo" and r0.info.placeholder then
      local _, _, sb = r0.info.placeholder:start()
      local _, _, eb = r0.info.placeholder:end_()
      case.cut_b, rest_b = sb, eb
    end
    case.rest_b = rest_b
    case.related = related
    for name, cfg in pairs(levels) do
      local r = l3.collect(ctx, crow, ccol, rel, cfg.budgets)
      local l2 = {}
      if cfg.use_l2 and r.info then
        l2 = context.l2_items(root, ctx, r.info, rel, context.index_resolver(idx, rel))
      end
      local out = builder.build({
        repo_name = repo_name, current_path = rel, l1 = cfg.use_l1 and l1_items or {}, l2 = l2,
        prefix = r.prefix, suffix = r.suffix, mode = r.mode,
      }, cfg)
      out.params.n_predict = job.n_predict or 320
      case.prompts[name] = { prompt = out.prompt, params = out.params, meta = out.debug_meta, suffix = r.suffix, mode = r.mode }
    end
    cases[#cases + 1] = case
  end
  write_json(job.out, cases)
end

------------------------------------------------------------------ cmd: assemble (Suite B)
local function count_nl(s)
  local _, n = s:gsub("\n", "")
  return n
end

local function cmd_assemble()
  local results = {}
  for _, c in ipairs(job.cases) do
    local patched_by_level = {}
    for level, raw in pairs(c.raws) do
      local pr = c.prompts[level]
      local text = post.run(raw, { mode = pr.mode, suffix = pr.suffix })
      local patched = c.emptied:sub(1, c.cut_b) .. text .. c.emptied:sub(c.rest_b + 1)
      local ctx = ts.new(patched)
      local fn_eb_new = c.fn_eb_emptied + (#text - (c.rest_b - c.cut_b))
      local fn_text = patched:sub(c.fn_sb + 1, fn_eb_new)
      patched_by_level[level] = {
        text = text,
        patched = patched,
        syntax_valid = ctx ~= nil and not ctx:has_error(),
        start_line = c.row + 1,
        end_line = c.row + 1 + count_nl(fn_text),
      }
    end
    results[#results + 1] = { id = c.id, levels = patched_by_level }
  end
  write_json(job.out, results)
end

local cmds = { trace = cmd_trace, fill_cases = cmd_fill_cases, assemble = cmd_assemble }
local ok, err = pcall(cmds[job.cmd])
if not ok then
  io.stderr:write("gen.lua error: " .. tostring(err) .. "\n")
  os.exit(1)
end
