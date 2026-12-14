-- Post-processing of raw completions:
--   1. cut at Qwen stop tokens
--   2. balanced_multiline (Option 2): cut at first balanced `\n` / outer closer, fallback to auto_close (Option 1)
--   3. single-line cap (for strict non-idea single-line when `single_line = true`)
--   4. empty_fn_body / idea_comment inside fn: brace balancing -> cut before the closing `}`
--   5. balance-safe suffix-overlap de-duplication
local builder = require("local_fim.builder")
local delim = require("local_fim.delim")

local M = {}

function M.cut_stops(text)
  local cut
  for _, list in ipairs({ builder.STOP, builder.CHAT_STOP }) do
    for _, s in ipairs(list) do
      local i = text:find(s, 1, true)
      if i and (not cut or i < cut) then
        cut = i
      end
    end
  end
  if cut then
    return text:sub(1, cut - 1), true
  end
  return text, false
end

local function strip_fences(text)
  local body = text:match("^%s*```[%w_%-]*\n(.-)\n?```%s*$")
  if body then
    return body
  end
  return text
end

local function trim_nl_edges(s)
  return (s:gsub("^[\r\n]+", ""):gsub("[\r\n]+$", ""))
end

--- Strip `<think>...</think>` reasoning blocks (and orphan `...</think>` or unclosed `<think>...`)
--- from raw model output so thinking text never leaks into ghost text or the buffer.
--- Returns `code_text, thinking_text, unclosed`.
function M.strip_thinking(text, expecting_thinking)
  text = text or ""
  local thoughts = {}
  local saw_close = false
  local out = text

  -- 1. Handle orphan closing `</think>` before any `<think>` (e.g. prompt opened `<think>`,
  --    or server emitted reasoning followed by `</think>` without an opening tag).
  local first_open = out:find("<think>", 1, true)
  local first_close, first_close_end = out:find("</think>", 1, true)
  if first_close and (not first_open or first_close < first_open) then
    local t = trim_nl_edges(out:sub(1, first_close - 1))
    if t ~= "" then
      thoughts[#thoughts + 1] = t
    end
    out = out:sub(first_close_end + 1):gsub("^\r?\n+", "", 1)
    saw_close = true
  end

  -- 2. Strip any complete `<think>...</think>` blocks (and guard unclosed `<think>`).
  while true do
    local os, oe = out:find("<think>", 1, true)
    if not os then
      break
    end
    local cs, ce = out:find("</think>", oe + 1, true)
    if not cs then
      local t = trim_nl_edges(out:sub(oe + 1))
      if t ~= "" then
        thoughts[#thoughts + 1] = t
      end
      local before = out:sub(1, os - 1)
      if not before:match("%S") then
        before = ""
      end
      return before, table.concat(thoughts, "\n"), true
    end
    local t = trim_nl_edges(out:sub(oe + 1, cs - 1))
    if t ~= "" then
      thoughts[#thoughts + 1] = t
    end
    local before = out:sub(1, os - 1)
    local after = out:sub(ce + 1):gsub("^\r?\n+", "", 1)
    if before == "" or not before:match("%S") then
      out = after
    else
      out = before .. after
    end
    saw_close = true
  end

  -- 3. Drop any remaining stray `</think>`.
  while true do
    local cs, ce = out:find("</think>", 1, true)
    if not cs then
      break
    end
    local t = trim_nl_edges(out:sub(1, cs - 1))
    if t ~= "" then
      thoughts[#thoughts + 1] = t
    end
    out = out:sub(ce + 1):gsub("^\r?\n+", "", 1)
    saw_close = true
  end

  -- 4. If the prompt opened `<think>` itself and no `</think>` ever arrived, suppress everything.
  if expecting_thinking and not saw_close then
    local t = trim_nl_edges(out)
    if t ~= "" then
      thoughts[#thoughts + 1] = t
    end
    return "", table.concat(thoughts, "\n"), true
  end

  return out, table.concat(thoughts, "\n"), false
end

--- Scan Rust-ish source starting at depth `depth` (inside an already-open `{`).
--- Returns the byte index (1-based) of the `}` that closes depth 0, or nil.
function M.find_closing_brace(text, depth)
  depth = depth or 1
  local i, n = 1, #text
  while i <= n do
    local c = text:sub(i, i)
    local c2 = text:sub(i, i + 1)
    if c2 == "//" then
      local e = text:find("\n", i, true)
      if not e then
        return nil
      end
      i = e + 1
    elseif c2 == "/*" then
      local lvl = 1
      i = i + 2
      while i <= n and lvl > 0 do
        local t = text:sub(i, i + 1)
        if t == "/*" then
          lvl = lvl + 1
          i = i + 2
        elseif t == "*/" then
          lvl = lvl - 1
          i = i + 2
        else
          i = i + 1
        end
      end
    elseif c == "r" and text:match('^r#*"', i) then
      local hashes = text:match('^r(#*)"', i)
      local close = '"' .. hashes
      local e = text:find(close, i + 2 + #hashes, true)
      if not e then
        return nil
      end
      i = e + #close
    elseif c == '"' then
      i = i + 1
      while i <= n do
        local d = text:sub(i, i)
        if d == "\\" then
          i = i + 2
        elseif d == '"' then
          i = i + 1
          break
        else
          i = i + 1
        end
      end
    elseif c == "'" then
      -- char literal vs lifetime
      if text:match("^'\\.-'", i) and text:match("^'\\[^']*'", i) then
        i = i + #text:match("^'\\[^']*'", i)
      elseif text:match("^'[^'\\\n]'", i) then
        i = i + 3
      else
        i = i + 1 -- lifetime
      end
    elseif c == "{" then
      depth = depth + 1
      i = i + 1
    elseif c == "}" then
      depth = depth - 1
      if depth == 0 then
        return i
      end
      i = i + 1
    else
      i = i + 1
    end
  end
  return nil
end

local function rtrim(s)
  return (s:gsub("%s+$", ""))
end

local function split(s)
  local out = {}
  for line in (s .. "\n"):gmatch("(.-)\n") do
    out[#out + 1] = line
  end
  return out
end

local function indent_cols(ws, tabstop)
  tabstop = tabstop or 4
  local n = 0
  for i = 1, #ws do
    n = n + (ws:sub(i, i) == "\t" and tabstop or 1)
  end
  return n
end

--- Align a clean line-boundary completion with the blank line's existing `blank_line_indent`.
--- Returns `aligned_text, dedented` where `dedented == true` means the model chose to exit
--- the current indentation level (e.g. closing `}` or outer-scope item), so nothing should
--- be inserted on this indented line.
function M.align_blank_indent(text, blank_indent)
  if not blank_indent or blank_indent == "" or not text or text == "" then
    return text, false
  end
  local first_line = text:match("^([^\n]*)") or ""
  if not first_line:match("%S") then
    return "", false
  end
  local lead = first_line:match("^[ \t]*") or ""
  if indent_cols(lead) < indent_cols(blank_indent) then
    return "", true
  end
  if text:sub(1, #blank_indent) == blank_indent then
    return text:sub(#blank_indent + 1), false
  end
  -- Same/deeper visual indentation using mixed tabs/spaces: strip the leading indent on line 1
  -- so it does not double-indent after the buffer's existing `blank_indent`.
  if indent_cols(lead) == indent_cols(blank_indent) then
    return text:sub(#lead + 1), false
  end
  return text:sub(#blank_indent + 1), false
end

local function keeps_balance(orig, cand, opts)
  if not opts or not opts.check_balance then
    return true
  end
  if delim.is_balanced(orig, opts.lang, opts.initial_stack)
      and not delim.is_balanced(cand, opts.lang, opts.initial_stack) then
    return false
  end
  return true
end

--- Remove overlap between the end of `text` and the start of `suffix`.
--- When `opts.check_balance` is true, refuses removals that break delimiter balance.
function M.dedupe_suffix(text, suffix, opts)
  if suffix == "" or text == "" then
    return text
  end
  -- line-wise: last 1-2 lines of the completion vs the first non-blank lines of the suffix
  local tl = split(text)
  local sl = {}
  for _, l in ipairs(split(suffix)) do
    if l:match("%S") then
      sl[#sl + 1] = rtrim(l)
    end
    if #sl >= 2 then
      break
    end
  end
  for k = math.min(2, #tl, #sl), 1, -1 do
    local ok = true
    for j = 1, k do
      if rtrim(tl[#tl - k + j]) ~= sl[j] then
        ok = false
        break
      end
    end
    if ok and table.concat(tl, "\n", #tl - k + 1):match("%S") then
      local keep = {}
      for j = 1, #tl - k do
        keep[j] = tl[j]
      end
      local cand = rtrim(table.concat(keep, "\n"))
      if keeps_balance(text, cand, opts) then
        return cand
      end
    end
  end
  -- char-wise: trailing chars equal to head of suffix (e.g. completion ends with `)` and suffix starts with `)`)
  local head = suffix:match("^[^\n]*")
  local max = math.min(#text, #head)
  for len = max, 1, -1 do
    if text:sub(-len) == head:sub(1, len) and head:sub(1, len):match("%S") then
      local cand = text:sub(1, #text - len)
      if keeps_balance(text, cand, opts) then
        return cand
      end
    end
  end
  return text
end

--- @param raw string
--- @param ctx table { mode, suffix, single_line, balanced_multiline, balanced_max_lines, balanced_auto_close, lang, initial_stack, line_prefix, indent_step, inside_fn, line_indent, thinking, thinking_separated, reasoning, stop_type }
function M.run(raw, ctx)
  local info = {}
  local src = raw or ""
  if ctx.thinking or ctx.prompt_format == "qwen_chat"
      or src:find("<think>", 1, true) or src:find("</think>", 1, true) then
    local expecting = (ctx.thinking == true) and not (ctx.thinking_separated == true)
    local stripped, inline_thought, unclosed = M.strip_thinking(src, expecting)
    src = stripped
    local parts = {}
    if type(ctx.reasoning) == "string" and ctx.reasoning ~= "" then
      parts[#parts + 1] = ctx.reasoning
    end
    if inline_thought ~= "" then
      parts[#parts + 1] = inline_thought
    end
    if #parts > 0 then
      info.thinking = table.concat(parts, "\n")
    end
    if unclosed or (ctx.thinking == true and src == "" and info.thinking and ctx.stop_type == "length") then
      info.thinking_unclosed = true
    end
  end

  local text, stopped = M.cut_stops(src)
  if ctx.prompt_format == "qwen_chat" then
    text = strip_fences(text)
  end
  info.stopped = stopped

  if ctx.mode == "syntax_fix" then
    if ctx.multiline_fix then
      if ctx.line_indent ~= nil then
        local lead = "\n" .. ctx.line_indent
        if text:sub(1, #lead) == lead then
          text = text:sub(#lead + 1)
        elseif ctx.line_indent == "" and text:sub(1, 1) == "\n" then
          text = text:sub(2)
        elseif ctx.line_indent ~= "" and text:sub(1, #ctx.line_indent) == ctx.line_indent then
          text = text:sub(#ctx.line_indent + 1)
        end
      end
      text = M.dedupe_suffix(text, ctx.suffix or "", {
        check_balance = true,
        lang = ctx.lang,
        initial_stack = {},
      })
      text = rtrim(text)
      return text, info
    end
    local nl = text:find("\n", 1, true)
    if nl then
      text = text:sub(1, nl - 1)
      info.line_cut = true
    end
    if ctx.line_indent and ctx.line_indent ~= "" and text:sub(1, #ctx.line_indent) == ctx.line_indent then
      text = text:sub(#ctx.line_indent + 1)
    end
    text = rtrim(text)
    text = M.dedupe_suffix(text, ctx.suffix or "", {
      check_balance = true,
      lang = ctx.lang,
      initial_stack = {},
    })
    return text, info
  end

  if ctx.balanced_multiline then
    local bc = delim.check_balanced_cut(text, {
      lang = ctx.lang,
      initial_stack = ctx.initial_stack,
      max_lines = ctx.balanced_max_lines,
    })
    if bc.stop and bc.balanced and bc.cut ~= nil then
      text = text:sub(1, bc.cut)
      info.balanced_cut = bc.reason
    end
    if ctx.blank_line_indent then
      local aligned, dedented = M.align_blank_indent(text, ctx.blank_line_indent)
      if dedented then
        info.dedented_stop = true
        return "", info
      end
      text = aligned
    end
    if bc.balanced then
      text = M.dedupe_suffix(text, ctx.suffix or "", {
        check_balance = true,
        lang = ctx.lang,
        initial_stack = ctx.initial_stack,
      })
    end
    -- Option 1 fallback: if still unbalanced (exceeded max_lines, hit n_predict, or EOS mid-block)
    if text:match("%S") and not delim.is_balanced(text, ctx.lang, ctx.initial_stack) then
      if ctx.balanced_auto_close ~= false then
        local closed, cbyte = delim.auto_close(text, {
          lang = ctx.lang,
          initial_stack = ctx.initial_stack,
          line_prefix = ctx.line_prefix,
          indent_step = ctx.indent_step,
        })
        text = closed
        info.cursor_byte = cbyte
        info.auto_closed = true
      end
    end
    if not info.auto_closed then
      if (ctx.suffix or ""):match("^%s*\n") or (ctx.suffix or ""):match("^%s*$") then
        text = rtrim(text)
      end
    end
    return text, info
  end

  if ctx.single_line then
    local nl = text:find("\n", 1, true)
    if nl then
      text = text:sub(1, nl - 1)
      info.line_cut = true
    end
    if ctx.blank_line_indent then
      local aligned, dedented = M.align_blank_indent(text, ctx.blank_line_indent)
      if dedented then
        info.dedented_stop = true
        return "", info
      end
      text = aligned
    end
    text = M.dedupe_suffix(text, ctx.suffix or "", {
      check_balance = ctx.balanced_auto_close == true,
      lang = ctx.lang,
      initial_stack = ctx.initial_stack,
    })
    if ctx.balanced_auto_close == true and text:match("%S")
        and not delim.is_balanced(text, ctx.lang, ctx.initial_stack) then
      local closed, cbyte = delim.auto_close(text, {
        lang = ctx.lang,
        initial_stack = ctx.initial_stack,
        line_prefix = ctx.line_prefix,
        indent_step = ctx.indent_step,
      })
      text = closed
      info.cursor_byte = cbyte
      info.auto_closed = true
      return text, info
    end
    if (ctx.suffix or ""):match("^%s*\n") or (ctx.suffix or ""):match("^%s*$") then
      text = rtrim(text)
    end
    return text, info
  end

  if ctx.mode == "idea_comment" and ctx.line_indent ~= nil then
    local lead = "\n" .. ctx.line_indent
    if text:sub(1, #lead) == lead then
      text = text:sub(#lead + 1)
    elseif ctx.line_indent == "" and text:sub(1, 1) == "\n" then
      text = text:sub(2)
    end
  end

  if ctx.mode == "empty_fn_body" or (ctx.mode == "idea_comment" and ctx.inside_fn) then
    local idx = M.find_closing_brace(text, 1)
    if idx then
      text = text:sub(1, idx - 1)
      info.brace_cut = true
    end
  end
  text = M.dedupe_suffix(text, ctx.suffix or "")
  -- the fim_suffix usually starts with "\n}" etc: don't leave a dangling blank line
  if (ctx.suffix or ""):match("^%s*\n") or (ctx.suffix or ""):match("^%s*$")
      or ctx.mode == "empty_fn_body" or ctx.mode == "idea_comment" then
    text = rtrim(text)
  end
  return text, info
end

return M
