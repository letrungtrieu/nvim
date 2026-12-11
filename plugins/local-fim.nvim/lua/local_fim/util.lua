-- Small shared helpers (pure; no editor state).
local M = {}

--- Fast token estimate: ceil(len / 3.2) (dense Rust/Go/Zig code).
function M.est_tokens(s)
  if not s or s == "" then
    return 0
  end
  return math.ceil(#s / 3.2)
end

function M.sha(s, n)
  local h = vim.fn.sha256(s or "")
  return h:sub(1, n or 12)
end

--- Normalize line endings.
function M.norm_nl(s)
  return (s:gsub("\r\n", "\n"):gsub("\r", "\n"))
end

function M.split_lines(s)
  local out = {}
  s = M.norm_nl(s)
  for line in (s .. "\n"):gmatch("(.-)\n") do
    out[#out + 1] = line
  end
  -- trailing "\n" produces one extra empty element; drop it to mirror file semantics
  if #out > 0 and out[#out] == "" and s:sub(-1) == "\n" then
    out[#out] = nil
  end
  if #out == 0 then
    out[1] = ""
  end
  return out
end

--- Strip trailing whitespace on each line + leading/trailing blank lines.
--- Result has NO trailing newline (callers add exactly one).
function M.clean_block(s)
  s = M.norm_nl(s)
  local lines = {}
  for line in (s .. "\n"):gmatch("(.-)\n") do
    lines[#lines + 1] = (line:gsub("%s+$", ""))
  end
  while #lines > 0 and lines[#lines] == "" do
    lines[#lines] = nil
  end
  while #lines > 0 and lines[1] == "" do
    table.remove(lines, 1)
  end
  return table.concat(lines, "\n")
end

--- Drop trailing lines until the estimate fits `cap` tokens. Returns text, dropped_any.
function M.truncate_lines(s, cap)
  if M.est_tokens(s) <= cap then
    return s, false
  end
  local lines = {}
  for line in (s .. "\n"):gmatch("(.-)\n") do
    lines[#lines + 1] = line
  end
  while #lines > 1 and M.est_tokens(table.concat(lines, "\n")) > cap do
    lines[#lines] = nil
  end
  return table.concat(lines, "\n"), true
end

--- Truncate on top-level item boundaries (col-0 lines start an item; `#[..]`/`///` glue to the
--- following item) so a skeleton never ends in the middle of a struct/impl.
function M.truncate_items(s, cap)
  if M.est_tokens(s) <= cap then
    return s, false
  end
  local items, cur, glue = {}, {}, false
  for line in (s .. "\n"):gmatch("(.-)\n") do
    local top = line:match("^[^%s}%])]") ~= nil
    if top and not glue and #cur > 0 then
      items[#items + 1] = table.concat(cur, "\n")
      cur = {}
    end
    cur[#cur + 1] = line
    if top then
      glue = line:match("^#%[") ~= nil or line:match("^///") ~= nil
    end
  end
  if #cur > 0 then
    items[#items + 1] = table.concat(cur, "\n")
  end
  local kept, used = {}, 0
  for _, it in ipairs(items) do
    local t = M.est_tokens(it) + 1
    if used + t > cap then
      break
    end
    kept[#kept + 1] = it
    used = used + t
  end
  if #kept == 0 then
    return M.truncate_lines(s, cap)
  end
  return table.concat(kept, "\n"), true
end

function M.sorted_keys(t)
  local ks = {}
  for k in pairs(t) do
    ks[#ks + 1] = k
  end
  table.sort(ks)
  return ks
end

return M
