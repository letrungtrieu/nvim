-- Post-processing of raw completions:
--   1. cut at Qwen stop tokens
--   2. single-line cap (for non-idea completions when `single_line = true`)
--   3. empty_fn_body / idea_comment inside fn: brace balancing -> cut before the closing `}`
--   4. suffix-overlap de-duplication
local builder = require("local_fim.builder")

local M = {}

function M.cut_stops(text)
  local cut
  for _, s in ipairs(builder.STOP) do
    local i = text:find(s, 1, true)
    if i and (not cut or i < cut) then
      cut = i
    end
  end
  if cut then
    return text:sub(1, cut - 1), true
  end
  return text, false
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

--- Remove overlap between the end of `text` and the start of `suffix`.
function M.dedupe_suffix(text, suffix)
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
      return rtrim(table.concat(keep, "\n"))
    end
  end
  -- char-wise: trailing chars equal to head of suffix (e.g. completion ends with `)` and suffix starts with `)`)
  local head = suffix:match("^[^\n]*")
  local max = math.min(#text, #head)
  for len = max, 1, -1 do
    if text:sub(-len) == head:sub(1, len) and head:sub(1, len):match("%S") then
      return text:sub(1, #text - len)
    end
  end
  return text
end

--- @param raw string
--- @param ctx table { mode = "inline"|"empty_fn_body"|"idea_comment", suffix = string, single_line = boolean|nil, inside_fn = boolean|nil, line_indent = string|nil }
function M.run(raw, ctx)
  local text, stopped = M.cut_stops(raw or "")
  local info = { stopped = stopped }

  if ctx.single_line then
    local nl = text:find("\n", 1, true)
    if nl then
      text = text:sub(1, nl - 1)
      info.line_cut = true
    end
    text = M.dedupe_suffix(text, ctx.suffix or "")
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
