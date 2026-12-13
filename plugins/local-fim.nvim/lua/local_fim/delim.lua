-- Pure, language-aware delimiter & block tracker for Option 2 (balanced streaming)
-- and Option 1 fallback (auto-close with smart cursor placement).
-- Zero editor/I/O dependencies so unit tests and streaming callbacks share exact logic.
local M = {}

local OPEN_TO_CLOSE = {
  ["{"] = "}",
  ["("] = ")",
  ["["] = "]",
}

local CLOSE_SET = {
  ["}"] = true,
  [")"] = true,
  ["]"] = true,
}

local LUA_OPEN_KW = {
  ["function"] = "end",
  ["if"] = "end",
  ["for"] = "end",
  ["while"] = "end",
  ["repeat"] = "until",
}

local LUA_CLOSE_KW = {
  ["end"] = true,
  ["until"] = true,
}

local HASH_COMMENT_LANGS = {
  python = true, sh = true, bash = true, zsh = true, fish = true,
  ruby = true, yaml = true, toml = true, nix = true, perl = true,
  r = true, dockerfile = true, make = true, cmake = true,
}

local DASH_COMMENT_LANGS = {
  lua = true, haskell = true, sql = true, elm = true,
}

local NESTED_BLOCK_COMMENT_LANGS = {
  rust = true, swift = true, kotlin = true,
}

local NO_C_BLOCK_COMMENT_LANGS = {
  python = true, sh = true, bash = true, zsh = true, fish = true,
  ruby = true, yaml = true, toml = true, nix = true, perl = true,
  lua = true, zig = true,
}

local SINGLE_QUOTE_STR_LANGS = {
  python = true, javascript = true, typescript = true,
  javascriptreact = true, typescriptreact = true, tsx = true, jsx = true,
  lua = true, ruby = true, php = true, sh = true, bash = true, zsh = true, sql = true,
}

local TEMPLATE_BACKTICK_LANGS = {
  javascript = true, typescript = true,
  javascriptreact = true, typescriptreact = true, tsx = true, jsx = true,
}

local TRIPLE_QUOTE_LANGS = {
  python = true, swift = true, kotlin = true,
}

--- Lexical profile for a language/filetype.
function M.profile(lang)
  lang = (lang or ""):lower()
  local line_comment = "//"
  if HASH_COMMENT_LANGS[lang] then
    line_comment = "#"
  elseif DASH_COMMENT_LANGS[lang] then
    line_comment = "--"
  end

  local single_quote = "char"
  if lang == "rust" then
    single_quote = "rust_char"
  elseif SINGLE_QUOTE_STR_LANGS[lang] then
    single_quote = "string"
  end

  local backtick = nil
  if lang == "go" then
    backtick = "raw"
  elseif TEMPLATE_BACKTICK_LANGS[lang] then
    backtick = "template"
  end

  return {
    lang = lang,
    line_comment = line_comment,
    c_block_comment = not NO_C_BLOCK_COMMENT_LANGS[lang],
    nested_block_comment = NESTED_BLOCK_COMMENT_LANGS[lang] == true,
    single_quote = single_quote,
    backtick = backtick,
    triple_quote = TRIPLE_QUOTE_LANGS[lang] == true,
    triple_single_quote = (lang == "python"),
    rust_raw_str = (lang == "rust"),
    lua_long = (lang == "lua"),
    lua_keywords = (lang == "lua"),
  }
end

local function is_ident_char(c)
  return c ~= "" and c:match("[%w_]") ~= nil
end

--- Check Lua long bracket `[===[` starting at byte `i`. Returns eq_count, header_len or nil.
local function match_lua_long_open(text, i)
  if text:sub(i, i) ~= "[" then
    return nil
  end
  local j = i + 1
  local n = #text
  while j <= n and text:sub(j, j) == "=" do
    j = j + 1
  end
  if j <= n and text:sub(j, j) == "[" then
    return j - i - 1, j - i + 1
  end
  return nil
end

--- Check Rust raw string `r#"..."#` / `br#"..."#` / `cr#"..."#` at byte `i`.
--- Returns close_delim, prefix_len or nil.
local function match_rust_raw_open(text, i)
  local prev = i > 1 and text:sub(i - 1, i - 1) or ""
  if is_ident_char(prev) then
    return nil
  end
  local pfx, hashes = text:match('^([bc]?r)(#*)"', i)
  if not pfx then
    return nil
  end
  return '"' .. hashes, #pfx + #hashes + 1
end

local function copy_list(xs)
  local out = {}
  if xs then
    for i = 1, #xs do
      out[i] = xs[i]
    end
  end
  return out
end

local function pop_matching(stack, closer)
  if #stack == 0 then
    return false
  end
  if stack[#stack] == closer then
    stack[#stack] = nil
    return true
  end
  -- Tolerate a skipped mismatched inner delimiter if an outer frame matches
  for k = #stack - 1, 1, -1 do
    if stack[k] == closer then
      for j = #stack, k, -1 do
        stack[j] = nil
      end
      return true
    end
  end
  return false
end

--- Core lexical + delimiter scanner.
--- If `on_event` is supplied, invokes `on_event(kind, idx, state)` on:
---   - "newline": at each `\n` outside single-line contexts (line comment resets before callback)
---   - "underflow": when a closing delimiter appears while `stack` has no matching opener
--- Returning a non-nil table from `on_event` immediately aborts the scan and returns it.
local function run_scan(text, lang, initial_stack, on_event, streaming)
  local prof = M.profile(lang)
  local stack = copy_list(initial_stack)
  local unmatched_closes = {}
  local opens = {}
  local closes = {}

  -- Mode state:
  --   mode = "code" | "line_comment" | "block_comment" | "lua_long_comment"
  --        | "str_dq" | "str_sq" | "str_triple_dq" | "str_triple_sq"
  --        | "str_raw_bt" | "str_tpl" | "str_rust_raw" | "str_lua_long"
  local mode = "code"
  local block_depth = 0
  local close_delim = nil
  local lua_expect_do = 0 -- tracks `for`/`while` awaiting its `do` so `do` isn't double-counted
  local line_num = 1

  local function is_balanced()
    return #stack == 0 and (mode == "code" or mode == "line_comment")
  end

  local function state_view()
    return {
      stack = stack,
      unmatched_closes = unmatched_closes,
      opens = opens,
      closes = closes,
      mode = mode,
      line_num = line_num,
      balanced = is_balanced(),
    }
  end

  local i, n = 1, #text
  local lc = prof.line_comment
  local lclen = #lc

  while i <= n do
    local c = text:sub(i, i)

    if mode == "line_comment" then
      if c == "\n" then
        mode = "code"
        if on_event then
          local ret = on_event("newline", i, state_view())
          if ret then
            return ret
          end
        end
        line_num = line_num + 1
      end
      i = i + 1

    elseif mode == "block_comment" then
      if c == "\n" then
        if on_event then
          local ret = on_event("newline", i, state_view())
          if ret then
            return ret
          end
        end
        line_num = line_num + 1
        i = i + 1
      elseif prof.nested_block_comment and text:sub(i, i + 1) == "/*" then
        block_depth = block_depth + 1
        i = i + 2
      elseif text:sub(i, i + 1) == "*/" then
        block_depth = block_depth - 1
        if block_depth <= 0 then
          block_depth = 0
          mode = "code"
        end
        i = i + 2
      else
        i = i + 1
      end

    elseif mode == "lua_long_comment" or mode == "str_lua_long" or mode == "str_rust_raw" then
      if close_delim and text:sub(i, i + #close_delim - 1) == close_delim then
        i = i + #close_delim
        close_delim = nil
        mode = "code"
      else
        if c == "\n" then
          if on_event then
            local ret = on_event("newline", i, state_view())
            if ret then
              return ret
            end
          end
          line_num = line_num + 1
        end
        i = i + 1
      end

    elseif mode == "str_triple_dq" or mode == "str_triple_sq" then
      local q3 = (mode == "str_triple_dq") and '"""' or "'''"
      if c == "\\" then
        if i + 1 <= n and text:sub(i + 1, i + 1) == "\n" then
          if on_event then
            local ret = on_event("newline", i + 1, state_view())
            if ret then
              return ret
            end
          end
          line_num = line_num + 1
        end
        i = i + 2
      elseif text:sub(i, i + 2) == q3 then
        mode = "code"
        i = i + 3
      else
        if c == "\n" then
          if on_event then
            local ret = on_event("newline", i, state_view())
            if ret then
              return ret
            end
          end
          line_num = line_num + 1
        end
        i = i + 1
      end

    elseif mode == "str_dq" or mode == "str_sq" then
      local q = (mode == "str_dq") and '"' or "'"
      if c == "\\" then
        if i + 1 <= n and text:sub(i + 1, i + 1) == "\n" then
          if on_event then
            local ret = on_event("newline", i + 1, state_view())
            if ret then
              return ret
            end
          end
          line_num = line_num + 1
        end
        i = i + 2
      elseif c == q then
        mode = "code"
        i = i + 1
      elseif c == "\n" then
        -- Unterminated single-line string hits newline; keep mode so caller knows it's unclosed
        if on_event then
          local ret = on_event("newline", i, state_view())
          if ret then
            return ret
          end
        end
        line_num = line_num + 1
        i = i + 1
      else
        i = i + 1
      end

    elseif mode == "str_raw_bt" then
      if c == "`" then
        mode = "code"
      elseif c == "\n" then
        if on_event then
          local ret = on_event("newline", i, state_view())
          if ret then
            return ret
          end
        end
        line_num = line_num + 1
      end
      i = i + 1

    elseif mode == "str_tpl" then
      if c == "\\" then
        if i + 1 <= n and text:sub(i + 1, i + 1) == "\n" then
          if on_event then
            local ret = on_event("newline", i + 1, state_view())
            if ret then
              return ret
            end
          end
          line_num = line_num + 1
        end
        i = i + 2
      elseif c == "`" then
        mode = "code"
        i = i + 1
      elseif text:sub(i, i + 1) == "${" then
        stack[#stack + 1] = "${}"
        mode = "code"
        i = i + 2
      else
        if c == "\n" then
          if on_event then
            local ret = on_event("newline", i, state_view())
            if ret then
              return ret
            end
          end
          line_num = line_num + 1
        end
        i = i + 1
      end

    else
      -- mode == "code"
      if c == "\n" then
        if on_event then
          local ret = on_event("newline", i, state_view())
          if ret then
            return ret
          end
        end
        line_num = line_num + 1
        i = i + 1

      -- Lua long comment `--[=[...]=]` before normal `--`
      elseif prof.lua_long and text:sub(i, i + 1) == "--" then
        local eqs, hlen = match_lua_long_open(text, i + 2)
        if eqs then
          mode = "lua_long_comment"
          close_delim = "]" .. string.rep("=", eqs) .. "]"
          i = i + 2 + hlen
        else
          mode = "line_comment"
          i = i + 2
        end

      -- Line comment
      elseif text:sub(i, i + lclen - 1) == lc then
        mode = "line_comment"
        i = i + lclen

      -- C-style block comment
      elseif prof.c_block_comment and text:sub(i, i + 1) == "/*" then
        mode = "block_comment"
        block_depth = 1
        i = i + 2

      -- Triple-quoted strings
      elseif prof.triple_quote and text:sub(i, i + 2) == '"""' then
        mode = "str_triple_dq"
        i = i + 3
      elseif prof.triple_single_quote and text:sub(i, i + 2) == "'''" then
        mode = "str_triple_sq"
        i = i + 3

      -- Rust raw strings `r#"..."#`
      elseif prof.rust_raw_str and (c == "r" or c == "b" or c == "c") then
        local rclose, rlen = match_rust_raw_open(text, i)
        if rclose then
          mode = "str_rust_raw"
          close_delim = rclose
          i = i + rlen
        else
          i = i + 1
        end

      -- Double-quoted string
      elseif c == '"' then
        mode = "str_dq"
        i = i + 1

      -- Single-quoted literal / lifetime
      elseif c == "'" then
        if prof.single_quote == "string" then
          mode = "str_sq"
          i = i + 1
        elseif prof.single_quote == "rust_char" then
          local esc_char = text:match("^'\\.[^'\n]*'", i)
          if esc_char then
            i = i + #esc_char
          elseif text:match("^'[^'\\\n]'", i) then
            i = i + 3
          else
            -- Rust lifetime `'a`, `'static`
            i = i + 1
          end
        else
          -- C/Go/Zig/Kotlin/Swift char literal
          local esc_char = text:match("^'\\.[^'\n]*'", i)
          if esc_char then
            i = i + #esc_char
          elseif text:match("^'[^'\\\n]'", i) then
            i = i + 3
          else
            i = i + 1
          end
        end

      -- Backtick string / JS template literal
      elseif c == "`" and prof.backtick then
        mode = (prof.backtick == "template") and "str_tpl" or "str_raw_bt"
        i = i + 1

      -- Lua long string `[[...]]` / `[=[...]=]`
      elseif prof.lua_long and c == "[" then
        local eqs, hlen = match_lua_long_open(text, i)
        if eqs then
          mode = "str_lua_long"
          close_delim = "]" .. string.rep("=", eqs) .. "]"
          i = i + hlen
        else
          stack[#stack + 1] = "]"
          opens["]"] = (opens["]"] or 0) + 1
          i = i + 1
        end

      -- Paired open brackets
      elseif OPEN_TO_CLOSE[c] then
        local closer = OPEN_TO_CLOSE[c]
        stack[#stack + 1] = closer
        opens[closer] = (opens[closer] or 0) + 1
        i = i + 1

      -- Paired close brackets
      elseif CLOSE_SET[c] then
        -- Closing `${...}` inside JS/TS template literal returns to template string mode
        if c == "}" and #stack > 0 and stack[#stack] == "${}" then
          stack[#stack] = nil
          mode = "str_tpl"
          i = i + 1
        else
          closes[c] = (closes[c] or 0) + 1
          local matched = pop_matching(stack, c)
          if not matched then
            unmatched_closes[#unmatched_closes + 1] = c
            if on_event then
              local ret = on_event("underflow", i, state_view())
              if ret then
                return ret
              end
            end
          end
          i = i + 1
        end

      -- Lua keyword blocks (`function`/`if`/`for`/`while`/`do`/`repeat` <-> `end`/`until`)
      elseif prof.lua_keywords and c:match("[%a_]") then
        local prev = i > 1 and text:sub(i - 1, i - 1) or ""
        local word = text:match("^[%a_][%w_]*", i)
        local is_field = (prev == "." or prev == ":")
        if not is_field then
          if LUA_OPEN_KW[word] then
            local closer = LUA_OPEN_KW[word]
            stack[#stack + 1] = closer
            opens[closer] = (opens[closer] or 0) + 1
            if word == "for" or word == "while" then
              lua_expect_do = lua_expect_do + 1
            end
          elseif word == "do" then
            if lua_expect_do > 0 then
              lua_expect_do = lua_expect_do - 1
            else
              stack[#stack + 1] = "end"
              opens["end"] = (opens["end"] or 0) + 1
            end
          elseif LUA_CLOSE_KW[word] then
            if not (streaming and i + #word > n) then
              closes[word] = (closes[word] or 0) + 1
              local matched = pop_matching(stack, word)
              if not matched then
                unmatched_closes[#unmatched_closes + 1] = word
                if on_event then
                  local ret = on_event("underflow", i, state_view())
                  if ret then
                    return ret
                  end
                end
              end
            end
          end
        end
        i = i + #word

      else
        i = i + 1
      end
    end
  end

  return state_view()
end

--- Scan `text` and return its final balance state.
function M.scan(text, lang, initial_stack)
  return run_scan(text or "", lang, initial_stack, nil)
end

--- Quick check whether `text` (starting from `initial_stack`) ends balanced.
function M.is_balanced(text, lang, initial_stack)
  return run_scan(text or "", lang, initial_stack, nil).balanced
end

--- Compute the initial unclosed delimiter stack from the current line before cursor,
--- canceling delimiters already closed on `suffix_line` or balanced in the surrounding buffer.
--- @param opts table { lang, line_prefix, suffix_line, buf_text, prefix, suffix }
function M.initial_stack(opts)
  opts = opts or {}
  local lang = opts.lang
  local line_prefix = opts.line_prefix or ""
  if line_prefix == "" then
    return {}
  end

  local lp = M.scan(line_prefix, lang)
  local stack = copy_list(lp.stack)
  if #stack == 0 then
    return {}
  end

  -- 1. Cancel against unmatched closers on the same line after cursor (e.g. `foo(|)`, `f() {|}`)
  local suffix_line = opts.suffix_line or ""
  if suffix_line ~= "" then
    local sl = M.scan(suffix_line, lang)
    for _, closer in ipairs(sl.unmatched_closes) do
      if #stack == 0 then
        break
      end
      pop_matching(stack, closer)
    end
  end
  if #stack == 0 then
    return {}
  end

  -- 2. Cap remaining opens by net unclosed excess in the full buffer (or prefix..suffix)
  --    so editing an existing `func add() {|` whose `}` already exists below yields `{}`.
  local full = opts.buf_text
  if not full or #full > 200000 then
    full = (opts.prefix or line_prefix) .. (opts.suffix or suffix_line)
  end
  local tot = M.scan(full, lang)
  local excess = {}
  for closer, open_n in pairs(tot.opens) do
    local d = open_n - (tot.closes[closer] or 0)
    if d > 0 then
      excess[closer] = d
    end
  end

  -- Walk innermost -> outermost so the most recently opened delimiter gets priority
  local kept_rev = {}
  for k = #stack, 1, -1 do
    local c = stack[k]
    if c == "${}" then
      kept_rev[#kept_rev + 1] = c
    elseif (excess[c] or 0) > 0 then
      excess[c] = excess[c] - 1
      kept_rev[#kept_rev + 1] = c
    end
  end
  local out = {}
  for k = #kept_rev, 1, -1 do
    out[#out + 1] = kept_rev[k]
  end
  return out
end

--- Check whether `text` should stop/cut in Option 2 balanced multi-line mode.
--- Stops at:
---   1. First `\n` where delimiters/strings/block-comments are balanced (`reason = "balanced_newline"`).
---   2. Unmatched closer on line > 1 (`reason = "unmatched_closer"`), preventing spill into outer scope.
---   3. `max_lines` newlines while still unbalanced (`reason = "max_lines"`).
--- @param text string
--- @param opts table|nil { lang, initial_stack, max_lines }
function M.check_balanced_cut(text, opts)
  opts = opts or {}
  local max_lines = opts.max_lines or 16
  local result = run_scan(text or "", opts.lang, opts.initial_stack, function(kind, idx, st)
    if kind == "newline" then
      if st.balanced then
        return {
          stop = true,
          cut = idx - 1,
          reason = "balanced_newline",
          balanced = true,
          stack = st.stack,
          mode = st.mode,
          lines = st.line_num,
        }
      elseif st.line_num >= max_lines then
        return {
          stop = true,
          cut = idx - 1,
          reason = "max_lines",
          balanced = false,
          stack = st.stack,
          mode = st.mode,
          lines = st.line_num,
        }
      end
    elseif kind == "underflow" and st.line_num > 1 then
      return {
        stop = true,
        cut = idx - 1,
        reason = "unmatched_closer",
        balanced = true,
        stack = st.stack,
        mode = st.mode,
        lines = st.line_num,
      }
    end
    return nil
  end, opts.streaming == true)

  if result.stop then
    return result
  end
  return {
    stop = false,
    cut = nil,
    reason = nil,
    balanced = result.balanced,
    stack = result.stack,
    mode = result.mode,
    lines = result.line_num,
  }
end

local function rtrim(s)
  return (s:gsub("[ \t]+$", ""))
end

local function closer_text_for_mode(mode)
  if mode == "str_dq" then
    return '"'
  elseif mode == "str_sq" then
    return "'"
  elseif mode == "str_raw_bt" or mode == "str_tpl" then
    return "`"
  elseif mode == "str_triple_dq" then
    return '"""'
  elseif mode == "str_triple_sq" then
    return "'''"
  elseif mode == "block_comment" then
    return "*/"
  end
  return nil
end

--- Option 1 fallback: when a completion is still unbalanced (hit max_lines / n_predict / single_line),
--- take line 1 and append clean closing delimiters + compute ideal `cursor_byte` (0-based byte offset).
--- Returns `text, cursor_byte` (or `text, nil` if already balanced).
--- @param text string
--- @param opts table|nil { lang, initial_stack, line_prefix, indent_step }
function M.auto_close(text, opts)
  opts = opts or {}
  text = text or ""
  local first_line = text:match("^([^\n]*)") or ""
  local st = M.scan(first_line, opts.lang, opts.initial_stack)
  if st.balanced then
    return first_line, nil
  end

  local base_indent = (opts.line_prefix or ""):match("^[ \t]*") or ""
  local indent_step = opts.indent_step or "    "
  local stack = copy_list(st.stack)

  -- Close any unclosed string/comment on line 1 first
  local str_close = closer_text_for_mode(st.mode)
  if str_close and #stack == 0 then
    return first_line .. str_close, #first_line
  end

  local body_line = first_line
  local close_prefix = ""
  if str_close then
    close_prefix = str_close
  end

  if #stack == 0 then
    return body_line .. close_prefix, #body_line
  end

  -- Map `${}` template-expr frame back to `}` + `` ` ``
  local closers = {}
  for k = #stack, 1, -1 do
    if stack[k] == "${}" then
      closers[#closers + 1] = "}`"
    else
      closers[#closers + 1] = stack[k]
    end
  end

  local top = closers[1]
  local rest = table.concat(closers, "", 2)
  local trimmed = rtrim(body_line)
  local in_line_comment = (st.mode == "line_comment")

  -- Multiline block scaffold for `{ ... }` / Lua `end` / `until`
  if top == "}" or top == "end" or top == "until" then
    local looks_block = (trimmed == "")
      or trimmed:sub(-1) == "{"
      or trimmed:sub(-1) == ","
      or top == "end"
      or top == "until"
      or in_line_comment
    if looks_block then
      local before = trimmed .. close_prefix .. "\n" .. base_indent .. indent_step
      local after = "\n" .. base_indent .. top .. rest
      return before .. after, #before
    end
    local before = body_line
    local after = close_prefix .. top .. rest
    return before .. after, #before
  end

  -- For `)` / `]`: expand multiline if ending with `,` or inside line comment, else inline `(|)`
  local all_closers = close_prefix .. table.concat(closers, "")
  if trimmed:sub(-1) == "," or in_line_comment then
    local before = trimmed .. close_prefix .. "\n" .. base_indent .. indent_step
    local after = "\n" .. base_indent .. table.concat(closers, "")
    return before .. after, #before
  end
  return body_line .. all_closers, #body_line
end

return M
