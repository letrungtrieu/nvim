-- Comment detection and `//@` (or `<comment>@`) idea-comment parsing.
-- Pure helpers (no direct editor mutations) so unit tests and multi-language buffers share logic.
local M = {}

local FT_TOKEN = {
  rust = "//",
  go = "//",
  zig = "//",
  c = "//",
  cpp = "//",
  javascript = "//",
  typescript = "//",
  javascriptreact = "//",
  typescriptreact = "//",
  swift = "//",
  kotlin = "//",
  java = "//",
  cs = "//",
  dart = "//",
  scala = "//",
  php = "//",
  python = "#",
  sh = "#",
  bash = "#",
  zsh = "#",
  fish = "#",
  ruby = "#",
  yaml = "#",
  toml = "#",
  nix = "#",
  perl = "#",
  r = "#",
  dockerfile = "#",
  make = "#",
  cmake = "#",
  lua = "--",
  haskell = "--",
  sql = "--",
  elm = "--",
  vim = '"',
  lisp = ";",
  clojure = ";",
  scheme = ";",
  asm = ";",
}

local function trim(s)
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function esc(s)
  return (s:gsub("([%(%)%.%%%+%-%*%?%[%]%^%$])", "%%%1"))
end

--- Derive comment syntax spec from buffer `commentstring` and `filetype`.
--- @param commentstring string|nil
--- @param filetype string|nil
--- @param idea_marker string|nil  default "@"
function M.spec(commentstring, filetype, idea_marker)
  local token
  if commentstring and commentstring ~= "" then
    local left, right = commentstring:match("^(.-)%%s(.*)$")
    if left then
      local l, r = trim(left), trim(right or "")
      if l ~= "" and r == "" then
        token = l
      end
    end
  end
  if not token and filetype and filetype ~= "" then
    token = FT_TOKEN[filetype]
  end
  token = token or "//"
  local marker = idea_marker or "@"
  return {
    token = token,
    lead = token:sub(1, 1),
    marker = marker,
    idea_prefix = token .. marker,
  }
end

--- Check whether `line` is an idea-start comment (e.g. `//@ ...`, `#@ ...`, `--@ ...`).
--- Protects doc comments (`///@`, `---@`) and directives (`//@ts-ignore`, `//@{`) by
--- requiring exact `token .. marker` followed by whitespace or end-of-line.
function M.is_idea_start(line, spec)
  if not line or not spec then
    return false, nil
  end
  local trimmed = line:match("^%s*(.*)$") or ""
  local p = spec.idea_prefix
  if trimmed:sub(1, #p) ~= p then
    return false, nil
  end
  local after = trimmed:sub(#p + 1, #p + 1)
  if after ~= "" and not after:match("%s") then
    return false, nil
  end
  local body = trim(trimmed:sub(#p + 1))
  return true, body
end

--- Check whether `line` is a line-comment starting with `spec.token`.
function M.is_comment_line(line, spec)
  if not line or not spec then
    return false, nil
  end
  local trimmed = line:match("^%s*(.*)$") or ""
  local t = spec.token
  if trimmed:sub(1, #t) ~= t then
    return false, nil
  end
  return true, trim(trimmed:sub(#t + 1))
end

--- Does `s` (text before cursor on the current line) contain an unquoted `token`?
local function has_inline_comment(s, token)
  local i, n, tlen = 1, #s, #token
  local quote = nil
  while i <= n do
    local c = s:sub(i, i)
    if quote then
      if c == "\\" then
        i = i + 2
      elseif c == quote then
        quote = nil
        i = i + 1
      else
        i = i + 1
      end
    else
      if s:sub(i, i + tlen - 1) == token then
        return true
      end
      if c == '"' or c == "'" then
        quote = c
      end
      i = i + 1
    end
  end
  return false
end

--- Check whether `trimmed` starts with a comment token or a partial comment lead char
--- (e.g. `/` while typing or deleting `//`, `#` in Python, `-` while deleting `--`).
function M.starts_like_comment(trimmed, spec)
  if not trimmed or trimmed == "" or not spec then
    return false, nil
  end
  if trimmed:sub(1, #spec.idea_prefix) == spec.idea_prefix then
    return true, "idea_comment_line"
  end
  if trimmed:sub(1, #spec.token) == spec.token then
    return true, "comment_line"
  end
  if spec.lead == "/" and trimmed:sub(1, 1) == "/" then
    return true, "comment_lead_char"
  end
  if spec.lead == "#" and trimmed:sub(1, 1) == "#" then
    return true, "comment_lead_char"
  end
  if #spec.token > 1 and trimmed:match("^" .. esc(spec.lead) .. "+%s*$") then
    return true, "comment_lead_char"
  end
  return false, nil
end

--- Fast line-level suppression check (safe to run inside `on_event` before debounce).
--- Suppresses when cursor is on a comment line, on a partial comment prefix (`/` after
--- backspacing `//`), inside an inline trailing comment, or sitting before a comment prefix.
function M.should_suppress_line(line, col, spec)
  if not line or not spec then
    return false, nil
  end
  local before = line:sub(1, col)
  local trimmed_before = before:match("^%s*(.*)$") or ""
  local ok, reason = M.starts_like_comment(trimmed_before, spec)
  if ok then
    return true, reason
  end
  -- If cursor is still in leading whitespace and the line itself starts with a comment prefix
  -- (e.g. cursor moved left of auto-inserted `//`), do not fire until the prefix is removed.
  if trimmed_before == "" then
    local trimmed_line = line:match("^%s*(.*)$") or ""
    local ok2, reason2 = M.starts_like_comment(trimmed_line, spec)
    if ok2 then
      return true, reason2
    end
  end
  if has_inline_comment(before, spec.token) then
    return true, "inline_comment"
  end
  return false, nil
end

--- Full suppression check (line check + Treesitter comment node check for block comments).
function M.should_suppress(ctx, row, col, spec)
  local line = ctx:line(row)
  local sup, reason = M.should_suppress_line(line, col, spec)
  if sup then
    return true, reason
  end
  if ctx.in_comment and ctx:in_comment(row, col) then
    return true, "ts_comment"
  end
  return false, nil
end

--- Scan upward from `row - 1` for a contiguous comment block that begins with an idea
--- start line (`//@ ...`). Returns nil if the line immediately above is not part of an
--- idea comment block or if the collected idea text is empty.
function M.find_idea_block(ctx, row, spec)
  if not ctx or not spec or row <= 0 then
    return nil
  end
  local collected = {}
  local r = row - 1
  while r >= 0 do
    local line = ctx:line(r)
    local is_idea, idea_body = M.is_idea_start(line, spec)
    if is_idea then
      collected[#collected + 1] = { row = r, is_idea = true, body = idea_body, raw = line }
      r = r - 1
    else
      local is_com, com_body = M.is_comment_line(line, spec)
      if is_com then
        collected[#collected + 1] = { row = r, is_idea = false, body = com_body, raw = line }
        r = r - 1
      else
        break
      end
    end
  end
  if #collected == 0 then
    return nil
  end
  -- `collected` is ordered bottom-up: collected[1] is row - 1.
  -- Find the nearest idea_start walking up, then keep any immediately adjacent idea_start lines above it,
  -- ignoring older unrelated plain comments above the idea block.
  local first_idea_idx
  for i = 1, #collected do
    if collected[i].is_idea then
      first_idea_idx = i
      break
    end
  end
  if not first_idea_idx then
    return nil
  end
  local top_idx = first_idea_idx
  while top_idx < #collected and collected[top_idx + 1].is_idea do
    top_idx = top_idx + 1
  end

  local lines, parts = {}, {}
  for i = top_idx, 1, -1 do
    local item = collected[i]
    lines[#lines + 1] = item
    if item.body and item.body ~= "" then
      parts[#parts + 1] = item.body
    end
  end
  local text = table.concat(parts, "\n")
  if trim(text) == "" then
    return nil
  end
  return {
    start_row = collected[top_idx].row,
    end_row = collected[1].row,
    lines = lines,
    text = text,
  }
end

--- Rewrite idea-start lines inside a prompt line array (in-memory only, never edits buffer)
--- so Qwen2.5-Coder Base sees clean `<token> Implement: <idea>` instead of `//@`.
function M.rewrite_prefix_lines(pre_lines, start_row, idea, spec)
  if not idea or not spec then
    return pre_lines
  end
  local first = true
  for _, item in ipairs(idea.lines) do
    local idx = item.row - start_row + 1
    if idx >= 1 and idx <= #pre_lines and item.is_idea then
      local indent = pre_lines[idx]:match("^(%s*)") or ""
      if first then
        pre_lines[idx] = indent .. spec.token .. " Implement: " .. (item.body or "")
        first = false
      else
        pre_lines[idx] = indent .. spec.token .. " " .. (item.body or "")
      end
    end
  end
  return pre_lines
end

return M
