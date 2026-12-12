-- L3 collector: anchored prefix / short suffix / mode detection (`inline`, `empty_fn_body`, `idea_comment`).
local util = require("local_fim.util")
local comment = require("local_fim.comment")

local M = {}

local function prefix_chars_from(ctx, s, row, col)
  local lines = ctx:get_lines(s, row)
  return lines, #(ctx:line(row):sub(1, col))
end

--- Pick the prefix start row.  `start_row` is the structural candidate (fn / impl head).
--- If [start_row, cursor] exceeds `cap` tokens the anchor jumps in DISCRETE steps of
--- `step` lines (never line-by-line) so the prompt prefix stays byte-stable between jumps.
function M.pick_anchor(ctx, start_row, row, col, cap, step)
  local lines, curlen = prefix_chars_from(ctx, start_row, row, col)
  local pre = { [0] = 0 }
  for i, l in ipairs(lines) do
    pre[i] = pre[i - 1] + #l + 1
  end
  local total = pre[#lines] + curlen
  local j = 0
  while j < #lines do
    if math.ceil((total - pre[j]) / 3.2) <= cap then
      break
    end
    j = j + step
  end
  if j > #lines then
    j = #lines
  end
  return start_row + j
end

--- Structural candidate for the prefix start.
function M.choose_start(ctx, info, row, col, b)
  if info then
    if info.impl_start_row then
      local lines = ctx:get_lines(info.impl_start_row, info.start_row)
      if util.est_tokens(table.concat(lines, "\n")) <= b.impl_anchor then
        return info.impl_start_row, "impl"
      end
    end
    return info.start_row, "fn"
  end
  local top = ctx:top_item(row, col)
  if top then
    return ctx:leading_start(top), "item"
  end
  return 0, "file"
end

local function is_todo_line(l)
  return l:match("^%s*todo!%b();?%s*$") or l:match("^%s*unimplemented!%b();?%s*$")
end

function M.pick_suffix(ctx, rest_row, rest_col, cap, max_lines)
  local nlines = ctx:line_count()
  local rest_line = ctx:line(rest_row):sub(rest_col + 1)
  if is_todo_line(rest_line) then
    rest_line = ""
  end
  local last = math.min(nlines, rest_row + 1 + max_lines)
  local following = ctx:get_lines(rest_row + 1, last)
  local lines = { rest_line }
  for _, l in ipairs(following) do
    if not is_todo_line(l) then
      lines[#lines + 1] = l
    end
  end
  local truncated = last < nlines
  while #lines > 1 and util.est_tokens(table.concat(lines, "\n")) > cap do
    lines[#lines] = nil
    truncated = true
  end
  if truncated then
    for i = #lines, 2, -1 do
      if lines[i]:match("^%s*}[%s%);,]*$") then
        for k = #lines, i + 1, -1 do
          lines[k] = nil
        end
        break
      end
    end
  end
  return table.concat(lines, "\n") .. "\n"
end

local MODS = { "const", "async", "unsafe", "default", "pub", "extern" }

local function parse_fn_line(line)
  local rest = line:match("^%s*(.*)$")
  local changed = true
  while changed do
    changed = false
    local r = rest:gsub("^pub%b()%s*", "", 1)
    if r ~= rest then
      rest, changed = r, true
    end
    for _, m in ipairs(MODS) do
      local r2 = rest:gsub("^" .. m .. "%s+", "", 1)
      if r2 ~= rest then
        rest, changed = r2, true
      end
    end
    local r3 = rest:gsub('^"[^"]*"%s*', "", 1)
    if r3 ~= rest and line:find("extern", 1, true) then
      rest, changed = r3, true
    end
  end
  return rest:match("^fn%s+([%w_]+)")
end

local function indent_of(line)
  return #(line:match("^%s*"))
end

--- Regex fallback when the tree is broken (half-typed code): nearest unclosed `fn` above the
--- cursor plus its `impl`.  No Treesitter node => no signature_types (L2 reuses frozen snapshot).
function M.fallback_info(ctx, row, rel_path)
  local lo = math.max(0, row - 600)
  local function closed_between(r0, r1, ind)
    local pad = string.rep(" ", ind)
    for r = r0 + 1, r1 - 1 do
      local l = ctx:line(r)
      if l == pad .. "}" or l:match("^" .. pad .. "}[%s;,]*$") then
        return true
      end
    end
    return false
  end
  local fn_row, fn_ind, fn_name
  for r = row, lo, -1 do
    local line = ctx:line(r)
    local name = parse_fn_line(line)
    if name then
      local ind = indent_of(line)
      if not line:match("}%s*$") and not closed_between(r, row, ind) then
        fn_row, fn_ind, fn_name = r, ind, name
        break
      end
    end
  end
  if not fn_row then
    return nil
  end
  local function with_attrs(r)
    while r > 0 do
      local prev = ctx:line(r - 1)
      if prev:match("^%s*#%[") or prev:match("^%s*///") then
        r = r - 1
      else
        break
      end
    end
    return r
  end
  local sig_parts = {}
  for r = fn_row, math.min(ctx:line_count() - 1, fn_row + 12) do
    local line = ctx:line(r)
    local brace = line:find("{", 1, true)
    sig_parts[#sig_parts + 1] = brace and line:sub(1, brace - 1) or line
    if brace or line:match(";%s*$") then
      break
    end
  end
  local sig = require("local_fim.treesitter").collapse(table.concat(sig_parts, " "))
  local impl_row, impl_desc
  for r = fn_row - 1, lo, -1 do
    local line = ctx:line(r)
    if line:match("^%s*impl[%s<]") and indent_of(line) < fn_ind and not closed_between(r, fn_row, indent_of(line)) then
      impl_row = r
      local parts = {}
      for k = r, math.min(fn_row - 1, r + 6) do
        local l = ctx:line(k)
        local br = l:find("{", 1, true)
        parts[#parts + 1] = br and l:sub(1, br - 1) or l
        if br then
          break
        end
      end
      impl_desc = require("local_fim.treesitter").collapse(table.concat(parts, " "))
      break
    end
  end
  local info = {
    name = fn_name,
    signature = sig,
    impl_desc = impl_desc or "",
    start_row = with_attrs(fn_row),
    fn_row = fn_row,
    fn_col = fn_ind,
    fallback = true,
  }
  if impl_row then
    info.impl_start_row = with_attrs(impl_row)
  end
  info.scope_key = string.format("%s::%s::%s", rel_path or "", info.impl_desc, util.sha(sig, 10))
  return info
end

--- @param opts table|nil { anchor = "ts"|"window", window_before = 64, window_after = 20, comment_spec = table|nil }
function M.collect(ctx, row, col, rel_path, b, opts)
  opts = opts or {}
  local res = { mode = "inline" }
  local fn, impl, mod = ctx:enclosing(row, col)
  local info
  local cut_row, cut_col = row, col
  local rest_row, rest_col = row, col
  if not fn and ctx.lang == "rust" and ctx:has_error() then
    info = M.fallback_info(ctx, row, rel_path)
    res.info = info
  end
  if fn then
    info = ctx:fn_info(fn, impl, mod, rel_path)
    res.info = info
    if info.body_kind then
      res.mode = "empty_fn_body"
      if info.body_kind == "todo" and info.placeholder then
        local sr, sc, er, ec = info.placeholder:range()
        cut_row, cut_col = sr, sc
        rest_row, rest_col = er, ec
      end
    end
  end
  res.inside_fn = (info ~= nil)

  -- Idea comment block immediately above cursor takes priority over inline / empty_fn_body.
  local idea = opts.comment_spec and comment.find_idea_block(ctx, cut_row, opts.comment_spec) or nil
  if idea then
    res.mode = "idea_comment"
    res.idea = idea
  end

  local start_row, kind
  if opts.anchor == "window" then
    if idea then
      -- Give idea_comment full file context up to l3_prefix budget even without a TS parser.
      start_row = M.pick_anchor(ctx, 0, cut_row, cut_col, b.l3_prefix, b.anchor_step)
      kind = "file"
    else
      start_row = math.max(0, cut_row - (opts.window_before or 64))
      kind = "window"
    end
  else
    start_row, kind = M.choose_start(ctx, info, cut_row, cut_col, b)
    start_row = M.pick_anchor(ctx, start_row, cut_row, cut_col, b.l3_prefix, b.anchor_step)
  end
  if idea and start_row > idea.start_row then
    start_row = idea.start_row
  end

  local pre_lines = ctx:get_lines(start_row, cut_row)
  if idea then
    comment.rewrite_prefix_lines(pre_lines, start_row, idea, opts.comment_spec)
  end
  local cur_before = ctx:line(cut_row):sub(1, cut_col) -- keeps indentation: NO trim
  pre_lines[#pre_lines + 1] = cur_before
  res.prefix = table.concat(pre_lines, "\n")
  if cur_before:match("^[ \t]*$") then
    res.line_indent = cur_before
  end

  if opts.anchor == "window" and not idea then
    res.suffix = M.pick_suffix(ctx, rest_row, rest_col, b.l3_suffix, opts.window_after or 20)
  else
    res.suffix = M.pick_suffix(ctx, rest_row, rest_col, b.l3_suffix, b.suffix_max_lines)
  end
  res.anchor_row = start_row
  res.anchor_kind = kind
  res.cut = { cut_row, cut_col }
  res.rest = { rest_row, rest_col }
  return res
end

return M
