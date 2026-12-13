-- Syntax error detection (LSP diagnostics + Treesitter AST + delimiter check)
-- and Treesitter post-validation / micro-repair for FIM completions.
local ts = require("local_fim.treesitter")
local delim = require("local_fim.delim")

local M = {}

local SAFE_MISSING_TOKENS = {
  [";"] = true,
  [")"] = true,
  ["}"] = true,
  ["]"] = true,
  [":"] = true,
}

local MAX_FULL_PARSE_LINES = 400

local function clean_msg(s, max_len)
  max_len = max_len or 160
  s = (s or ""):gsub("%s+", " "):gsub("^ ", ""):gsub(" $", "")
  if #s > max_len then
    s = s:sub(1, max_len - 3) .. "..."
  end
  return s
end

local function is_noise_diag_line(s)
  local low = s:lower()
  return low == "" or low == "original diagnostic" or low:match("^original diagnostic%s*%[") ~= nil
end

local function add_diag_msg(list, msg, max_total_chars)
  msg = clean_msg(msg, 160)
  if is_noise_diag_line(msg) then
    return
  end
  -- Skip duplicates or substrings already contained in an existing message
  for i, existing in ipairs(list) do
    if existing == msg or existing:find(msg, 1, true) then
      return
    end
    if msg:find(existing, 1, true) then
      list[i] = msg
      return
    end
  end
  local used = 0
  for _, existing in ipairs(list) do
    used = used + #existing + 2
  end
  if #list >= 4 or (used > 0 and used + #msg > (max_total_chars or 280)) then
    return
  end
  list[#list + 1] = msg
end

--- Fast AST error count using Tree-sitter's precomputed `has_error()` bit to prune clean subtrees.
function M.count_errors(root)
  if not root or not root:has_error() then
    return 0
  end
  local count = 0
  local function walk(n)
    if not n:has_error() then
      return
    end
    if n:type() == "ERROR" or n:missing() then
      count = count + 1
      return
    end
    for c in n:iter_children() do
      walk(c)
    end
  end
  walk(root)
  return count
end

--- Collect Treesitter `ERROR` / `MISSING` nodes overlapping `row` (or ±1 line fallback).
function M.find_ts_errors(ctx, row)
  local out = { on_row = {}, nearby = {}, total = 0 }
  if not ctx or not ctx.root or not ctx.root:has_error() then
    return out
  end
  local function walk(n)
    if not n:has_error() then
      return
    end
    local is_missing = n:missing()
    if n:type() == "ERROR" or is_missing then
      out.total = out.total + 1
      local sr, sc, er, ec = n:range()
      local item = {
        missing = is_missing,
        type = n:type(),
        sr = sr, sc = sc, er = er, ec = ec,
      }
      if is_missing then
        item.message = "missing `" .. n:type() .. "`"
      else
        local snippet = clean_msg(ctx:text(n))
        if #snippet > 40 then
          snippet = snippet:sub(1, 37) .. "..."
        end
        item.message = snippet ~= "" and ("syntax error near `" .. snippet .. "`") or "syntax error"
      end
      if sr <= row and row <= er then
        out.on_row[#out.on_row + 1] = item
      elseif math.abs(sr - row) <= 1 or math.abs(er - row) <= 1 then
        out.nearby[#out.nearby + 1] = item
      end
      return
    end
    for c in n:iter_children() do
      walk(c)
    end
  end
  walk(ctx.root)
  return out
end

--- Read LSP diagnostics covering `row` on `buf`, preserving ERROR messages PLUS
--- multi-line help text, `relatedInformation`, and secondary HINT/INFO diagnostics
--- (e.g. rust-analyzer's `a function with a similar name exists: ...`).
function M.lsp_diagnostics(buf, row)
  if type(buf) ~= "number" or not vim.api.nvim_buf_is_valid(buf) then
    return {}
  end
  local ok, diags = pcall(vim.diagnostic.get, buf)
  if not ok or type(diags) ~= "table" then
    return {}
  end
  local matching = {}
  for _, d in ipairs(diags) do
    local srow = d.lnum or 0
    local erow = d.end_lnum or srow
    if srow <= row and row <= erow then
      matching[#matching + 1] = d
    end
  end
  if #matching == 0 then
    return {}
  end
  -- Sort by severity (ERROR=1, WARN=2, INFO=3, HINT=4) so primary errors come first,
  -- while keeping INFO/HINT suggestions right behind them.
  table.sort(matching, function(a, b)
    local sa = a.severity or 9
    local sb = b.severity or 9
    if sa ~= sb then
      return sa < sb
    end
    return (a.col or 0) < (b.col or 0)
  end)

  local out = {}
  for _, d in ipairs(matching) do
    if type(d.message) == "string" then
      for line in (d.message .. "\n"):gmatch("(.-)\n") do
        add_diag_msg(out, line, 280)
      end
    end
    local related = d.user_data and d.user_data.lsp and d.user_data.lsp.relatedInformation
    if type(related) == "table" then
      for _, rel in ipairs(related) do
        if type(rel) == "table" and type(rel.message) == "string" then
          add_diag_msg(out, rel.message, 280)
        end
      end
    end
  end
  return out
end

local function add_unique(list, seen, msg, limit)
  if not msg or msg == "" or seen[msg] or #list >= limit then
    return
  end
  seen[msg] = true
  list[#list + 1] = msg
end

--- Inspect `row` for syntax/diagnostic errors from LSP, Treesitter, and delimiter balance.
function M.inspect(buf, ctx, row, lang)
  local line = ctx:line(row)
  local indent = line:match("^[ \t]*") or ""
  local broken = line:sub(#indent + 1)

  local messages, seen = {}, {}
  local lsp_msgs = M.lsp_diagnostics(buf, row)
  for _, m in ipairs(lsp_msgs) do
    add_unique(messages, seen, m, 4)
  end

  local ts_info = M.find_ts_errors(ctx, row)
  for _, it in ipairs(ts_info.on_row) do
    add_unique(messages, seen, it.message, 4)
  end
  if #messages == 0 then
    for _, it in ipairs(ts_info.nearby) do
      add_unique(messages, seen, it.message, 4)
    end
  end

  local delim_err = false
  if #messages == 0 and broken:match("%S") then
    local st = delim.scan(line, lang)
    if not st.balanced and #st.stack > 0 then
      local top = st.stack[#st.stack]
      if top ~= "${}" then
        -- Check whether the enclosing buffer actually lacks this closing delimiter
        local full = (ctx:line_count() <= 5000) and table.concat(ctx:get_lines(0, ctx:line_count()), "\n") or line
        local tot = delim.scan(full, lang)
        if (tot.opens[top] or 0) > (tot.closes[top] or 0) then
          delim_err = true
          add_unique(messages, seen, "unclosed `" .. top .. "`", 2)
        end
      end
    elseif #st.unmatched_closes > 0 then
      delim_err = true
      add_unique(messages, seen, "unexpected `" .. st.unmatched_closes[1] .. "`", 2)
    end
  end

  local has_error = (#lsp_msgs > 0) or (#ts_info.on_row > 0) or delim_err
  return {
    has_error = has_error,
    messages = messages,
    ts_errors = ts_info.total,
    row = row,
    indent = indent,
    broken = broken,
    replace_start_col = #indent,
    replace_end_col = #line,
  }
end

--- Inspect an inclusive line range `[start_row, end_row]` (for Visual-mode `<M-f>` fix).
function M.inspect_range(buf, ctx, start_row, end_row, lang)
  if end_row < start_row then
    start_row, end_row = end_row, start_row
  end
  if start_row == end_row then
    return M.inspect(buf, ctx, start_row, lang)
  end
  local messages, seen = {}, {}
  local has_error = false
  local ts_errors = 0
  for r = start_row, end_row do
    local d = M.inspect(buf, ctx, r, lang)
    if d.has_error then
      has_error = true
    end
    ts_errors = math.max(ts_errors, d.ts_errors or 0)
    for _, m in ipairs(d.messages) do
      add_unique(messages, seen, m, 3)
    end
  end
  local first_line = ctx:line(start_row)
  local last_line = ctx:line(end_row)
  local indent = first_line:match("^[ \t]*") or ""
  local raw = ctx:get_lines(start_row, end_row + 1)
  local parts = { first_line:sub(#indent + 1) }
  for i = 2, #raw do
    parts[#parts + 1] = raw[i]
  end
  return {
    has_error = has_error,
    messages = messages,
    ts_errors = ts_errors,
    row = start_row,
    end_row = end_row,
    indent = indent,
    broken = table.concat(parts, "\n"),
    replace_start_col = #indent,
    replace_end_col = #last_line,
  }
end

--- Choose a self-contained line slice for fast Treesitter validation.
--- Uses full buffer if <= 400 lines, otherwise the enclosing top-level TS node if <= 400 lines.
local function validation_slice(ctx, row, col)
  local nlines = ctx:line_count()
  if nlines <= MAX_FULL_PARSE_LINES then
    return ctx:get_lines(0, nlines), 0
  end
  if not ctx.root then
    return nil
  end
  local n = ctx.root:named_descendant_for_range(row, col, row, col)
  local top
  while n and n ~= ctx.root do
    top = n
    n = n:parent()
  end
  if not top then
    return nil
  end
  local sr, _, er = top:range()
  if (er - sr + 1) > MAX_FULL_PARSE_LINES then
    return nil
  end
  return ctx:get_lines(sr, math.min(nlines, er + 1)), sr
end

local function apply_patch(lines, base_row, sr, sc, er, ec, replacement)
  local s_idx = sr - base_row + 1
  local e_idx = er - base_row + 1
  if s_idx < 1 or e_idx > #lines or s_idx > e_idx then
    return nil
  end
  local head = lines[s_idx]:sub(1, sc)
  local tail = lines[e_idx]:sub(ec + 1)
  local rep_lines = vim.split(replacement, "\n", { plain = true })
  local out = {}
  for i = 1, s_idx - 1 do
    out[#out + 1] = lines[i]
  end
  if #rep_lines == 1 then
    out[#out + 1] = head .. rep_lines[1] .. tail
  else
    out[#out + 1] = head .. rep_lines[1]
    for i = 2, #rep_lines - 1 do
      out[#out + 1] = rep_lines[i]
    end
    out[#out + 1] = rep_lines[#rep_lines] .. tail
  end
  for i = e_idx + 1, #lines do
    out[#out + 1] = lines[i]
  end
  return table.concat(out, "\n"), s_idx - 1, s_idx - 1 + #rep_lines - 1
end

local function parse_root(src, lang)
  local ok, parser = pcall(vim.treesitter.get_string_parser, src, lang)
  if not ok or not parser then
    return nil
  end
  local trees = parser:parse()
  return trees and trees[1] and trees[1]:root() or nil
end

local function find_missing_in_range(root, r_start, r_end)
  if not root or not root:has_error() then
    return {}
  end
  local out = {}
  local function walk(n)
    if not n:has_error() then
      return
    end
    if n:missing() then
      local sr, sc = n:range()
      if sr >= r_start and sr <= r_end then
        out[#out + 1] = { token = n:type(), row = sr, col = sc }
      end
      return
    end
    if n:type() == "ERROR" then
      return
    end
    for c in n:iter_children() do
      walk(c)
    end
  end
  walk(root)
  return out
end

--- Compare Treesitter AST error count before vs after patching `replacement` into `(cut..rest)`.
function M.validate_patch(ctx, lang, cut_row, cut_col, rest_row, rest_col, replacement)
  if not ctx or not ctx.root or not lang or lang == "" or lang == "text" then
    return { available = false }
  end
  if not ts.available(lang) then
    return { available = false }
  end
  local lines, base_row = validation_slice(ctx, cut_row, cut_col)
  if not lines then
    return { available = false }
  end

  local before_src = table.concat(lines, "\n")
  local before_root = parse_root(before_src, lang)
  if not before_root then
    return { available = false }
  end
  local before_errs = M.count_errors(before_root)

  local after_src, p_start, p_end = apply_patch(lines, base_row, cut_row, cut_col, rest_row, rest_col, replacement)
  if not after_src then
    return { available = false }
  end
  local after_root = parse_root(after_src, lang)
  if not after_root then
    return { available = false }
  end
  local after_errs = M.count_errors(after_root)
  local missing = find_missing_in_range(after_root, p_start, p_end + 1)

  return {
    available = true,
    before_errs = before_errs,
    after_errs = after_errs,
    missing = missing,
    lines = lines,
    base_row = base_row,
    patched_start = p_start,
    patched_end = p_end,
  }
end

local function is_python_block_header(lang, text)
  return (lang == "python") and (text:gsub("%s+$", ""):sub(-1) == ":")
end

--- Insert `tok` at the column reported by Treesitter `MISSING` if inside single-line `text`,
--- otherwise append at the end of `text`.
local function try_insert_missing(text, tok, miss, cut_col, p_start, p_end, lang)
  if not SAFE_MISSING_TOKENS[tok] then
    return nil
  end
  -- Exact column insertion inside single-line completion (e.g. `let x = foo(1, 2;` -> insert `)` before `;`)
  if p_start == p_end and miss.row == p_start then
    local rel = miss.col - cut_col
    if rel >= 1 and rel < #text then
      return text:sub(1, rel) .. tok .. text:sub(rel + 1)
    end
  end
  -- Do not blindly append at the end of a trailing line comment
  if delim.scan(text, lang).mode == "line_comment" then
    return nil
  end
  if text:sub(-#tok) == tok then
    return nil
  end
  return text .. tok
end

--- Validate a normal FIM completion with Treesitter and apply safe deterministic micro-repairs
--- (e.g. appending a grammatically required `MISSING ";"` in Rust/Zig/TS).
--- @param opts table|nil { auto_closed = boolean, drop_invalid = boolean }
function M.post_validate(ctx, lang, cut_row, cut_col, rest_row, rest_col, text, opts)
  opts = opts or {}
  if not text or text == "" then
    return text, { available = false }
  end
  local v = M.validate_patch(ctx, lang, cut_row, cut_col, rest_row, rest_col, text)
  if not v.available then
    return text, { available = false }
  end

  local info = {
    available = true,
    before_errs = v.before_errs,
    after_errs = v.after_errs,
    valid = (v.after_errs <= v.before_errs),
  }

  -- Deterministic micro-repair when completion introduced a single MISSING token (`;`, `)`, `}`, `]`, `:`)
  if v.after_errs > v.before_errs and not opts.auto_closed and #v.missing > 0 then
    local tried = {}
    for _, miss in ipairs(v.missing) do
      local cand = try_insert_missing(text, miss.token, miss, cut_col, v.patched_start, v.patched_end, lang)
      if cand and not tried[cand] then
        tried[cand] = true
        local patched = apply_patch(v.lines, v.base_row, cut_row, cut_col, rest_row, rest_col, cand)
        local root = patched and parse_root(patched, lang) or nil
        if root then
          local errs = M.count_errors(root)
          if errs < v.after_errs and errs <= v.before_errs then
            info.repaired = miss.token
            info.after_errs = errs
            info.valid = true
            return cand, info
          end
        end
      end
    end
  end

  if opts.drop_invalid and not info.valid and not opts.auto_closed and not is_python_block_header(lang, text) then
    info.dropped = true
    return "", info
  end

  return text, info
end

return M
