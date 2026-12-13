-- L1 / L2 context collectors (disk based, cached by (path, mtime)).
-- Shared by the benchmark generator and the plugin (GĐ3).  LSP is optional: callers supply
-- a `resolver(name) -> {rel_path,...}`; the default is a Treesitter-only name index.
local util = require("local_fim.util")
local ts = require("local_fim.treesitter")
local sk = require("local_fim.skeleton")

local uv = vim.uv or vim.loop
local M = {}

local function read_file(path)
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local s = f:read("*a")
  f:close()
  return s
end

local function mtime(path)
  local st = uv.fs_stat(path)
  return st and (st.mtime.sec * 1e9 + st.mtime.nsec) or nil
end

local function exists(path)
  return uv.fs_stat(path) ~= nil
end

------------------------------------------------------------------ parse cache
local parse_cache = {} -- abs path -> { mtime, ctx, skel, names }
local parse_cache_n = 0

local function file_ctx(abs)
  local mt = mtime(abs)
  if not mt then
    return nil
  end
  local e = parse_cache[abs]
  if e and e.mtime == mt then
    return e
  end
  local src = read_file(abs)
  if not src then
    return nil
  end
  local ctx = ts.new(src)
  if not ctx then
    return nil
  end
  e = { mtime = mt, ctx = ctx }
  parse_cache_n = parse_cache_n + 1
  if parse_cache_n > 400 then -- crude bound: drop everything, repopulate lazily
    parse_cache, parse_cache_n = {}, 1
  end
  parse_cache[abs] = e
  return e
end

function M.clear_cache()
  parse_cache, parse_cache_n = {}, 0
end

------------------------------------------------------------------ workspace
--- Discover crates: { name -> { dir = rel dir, src = rel src dir } } (depth <= 3 Cargo.toml).
function M.crate_map(root)
  local map = {}
  local function visit(dir, depth)
    if depth > 3 then
      return
    end
    local abs = root .. (dir ~= "" and ("/" .. dir) or "")
    local toml = read_file(abs .. "/Cargo.toml")
    if toml then
      local pkg = toml:match("%[package%].-\nname%s*=%s*\"([^\"]+)\"")
      if pkg then
        map[(pkg:gsub("-", "_"))] = { dir = dir, src = (dir ~= "" and (dir .. "/") or "") .. "src" }
      end
    end
    local h = uv.fs_scandir(abs)
    while h do
      local name, t = uv.fs_scandir_next(h)
      if not name then
        break
      end
      if t == "directory" and name ~= "target" and name ~= ".git" and name ~= "node_modules" and name:sub(1, 1) ~= "." then
        visit((dir ~= "" and (dir .. "/") or "") .. name, depth + 1)
      end
    end
  end
  visit("", 0)
  return map
end

local function crate_of(rel_path, crates)
  local best, best_len
  for _, c in pairs(crates) do
    local prefix = c.src .. "/"
    if rel_path:sub(1, #prefix) == prefix and (not best_len or #prefix > best_len) then
      best, best_len = c, #prefix
    end
  end
  return best
end

--- Module path (segments) of a file inside its crate src dir.
local function module_segments(rel_path, crate)
  local inner = rel_path:sub(#crate.src + 2)
  inner = inner:gsub("%.rs$", "")
  local segs = {}
  for s in inner:gmatch("[^/]+") do
    segs[#segs + 1] = s
  end
  if segs[#segs] == "mod" or ((segs[#segs] == "lib" or segs[#segs] == "main") and #segs == 1) then
    segs[#segs] = nil
  end
  return segs
end

local function split_top(s)
  local parts, depth, cur = {}, 0, {}
  for ch in s:gmatch(".") do
    if ch == "{" then
      depth = depth + 1
    elseif ch == "}" then
      depth = depth - 1
    end
    if ch == "," and depth == 0 then
      parts[#parts + 1] = table.concat(cur)
      cur = {}
    else
      cur[#cur + 1] = ch
    end
  end
  parts[#parts + 1] = table.concat(cur)
  return parts
end

local function expand_use(s, prefix, out)
  s = s:gsub("^%s+", ""):gsub("%s+$", "")
  if s == "" then
    return
  end
  local brace = s:find("{", 1, true)
  local function segs_of(str)
    local r = {}
    for p in str:gmatch("[^:%s]+") do
      r[#r + 1] = p
    end
    return r
  end
  if not brace then
    s = s:gsub("%s+as%s+[%w_]+$", "")
    local segs = vim.list_extend(vim.deepcopy(prefix), segs_of(s))
    if segs[#segs] == "self" then
      segs[#segs] = nil
    end
    if segs[#segs] == "*" then
      segs[#segs] = nil
    end
    out[#out + 1] = segs
    return
  end
  local base = vim.list_extend(vim.deepcopy(prefix), segs_of(s:sub(1, brace - 1)))
  local close = s:match(".*()}")
  local inner = s:sub(brace + 1, (close or #s + 1) - 1)
  for _, p in ipairs(split_top(inner)) do
    expand_use(p, base, out)
  end
end

local function try_module_file(root, dir, segs, n)
  local p = dir
  for i = 1, n do
    p = p .. "/" .. segs[i]
  end
  if exists(root .. "/" .. p .. ".rs") then
    return p .. ".rs"
  end
  if exists(root .. "/" .. p .. "/mod.rs") then
    return p .. "/mod.rs"
  end
  return nil
end

local function resolve_use(root, crates, rel_path, crate, segs)
  if #segs == 0 then
    return nil
  end
  local first = segs[1]
  local dir, rest, modsegs
  if first == "crate" then
    dir, rest = crate.src, { unpack(segs, 2) }
  elseif first == "super" or first == "self" then
    modsegs = module_segments(rel_path, crate)
    local i = 1
    local m = vim.deepcopy(modsegs)
    while segs[i] == "super" or segs[i] == "self" do
      if segs[i] == "super" and #m > 0 then
        m[#m] = nil
      end
      i = i + 1
    end
    dir = crate.src
    rest = vim.list_extend(m, { unpack(segs, i) })
  elseif crates[first] then
    dir, rest = crates[first].src, { unpack(segs, 2) }
    if #rest == 0 then
      return crates[first].src .. "/lib.rs"
    end
  else
    return nil
  end
  for n = #rest, 1, -1 do
    local f = try_module_file(root, dir, rest, n)
    if f then
      return f
    end
  end
  for _, root_file in ipairs({ "/lib.rs", "/main.rs" }) do
    if exists(root .. "/" .. dir .. root_file) then
      return dir .. root_file
    end
  end
  return nil
end

--- Up to `max` related files: direct `use crate::/super::/<workspace crate>::` imports, then
--- same-directory siblings.  Deterministic order of appearance, never includes `rel_path`.
function M.related_files(root, crates, rel_path, ctx, max)
  max = max or 5
  local crate = crate_of(rel_path, crates)
  if not crate then
    return {}
  end
  local out, seen = {}, { [rel_path] = true }
  for _, u in ipairs(ctx:use_lines()) do
    local body = u:gsub("^pub%b()%s*", ""):gsub("^pub%s+", ""):gsub("^use%s+", ""):gsub(";%s*$", "")
    local expanded = {}
    expand_use(body, {}, expanded)
    for _, segs in ipairs(expanded) do
      local f = resolve_use(root, crates, rel_path, crate, segs)
      if f and not seen[f] then
        seen[f] = true
        out[#out + 1] = f
        if #out >= max then
          return out
        end
      end
    end
  end
  -- fallback: same module directory
  local dir = rel_path:match("^(.*)/[^/]+$") or ""
  local names = {}
  local h = uv.fs_scandir(root .. "/" .. dir)
  while h do
    local name, t = uv.fs_scandir_next(h)
    if not name then
      break
    end
    if (t == "file" or t == nil) and name:match("%.rs$") and not name:match("tests?%.rs$") and not name:match("_tests?%.rs$") then
      names[#names + 1] = name
    end
  end
  table.sort(names)
  for _, n in ipairs(names) do
    local f = dir .. "/" .. n
    if not seen[f] and #out < math.min(max, 3) then
      seen[f] = true
      out[#out + 1] = f
    end
  end
  return out
end

------------------------------------------------------------------ L1
--- Build L1 items for `rel_paths` (priority order preserved).
function M.l1_items(root, rel_paths)
  local items = {}
  for _, rel in ipairs(rel_paths) do
    local e = file_ctx(root .. "/" .. rel)
    if e then
      if not e.skel then
        e.skel, e.skel_names = sk.skeleton(e.ctx)
      end
      if e.skel ~= "" then
        local keys = {}
        for _, n in ipairs(e.skel_names or {}) do
          keys[#keys + 1] = rel .. "::" .. n
        end
        items[#items + 1] = { path = rel, start_line = 0, text = e.skel, keys = keys }
      end
    end
  end
  return items
end

------------------------------------------------------------------ L2
--- Treesitter-only type index of a workspace: name -> { rel_path, ... } (sorted).
function M.type_index(root, crates, files)
  local idx = {}
  for _, rel in ipairs(files) do
    local e = file_ctx(root .. "/" .. rel)
    if e then
      e.type_names = e.type_names or sk.defined_types(e.ctx)
      for _, n in ipairs(e.type_names) do
        idx[n] = idx[n] or {}
        table.insert(idx[n], rel)
      end
    end
  end
  for _, v in pairs(idx) do
    table.sort(v)
  end
  return idx
end

local function common_prefix_len(a, b)
  local n = math.min(#a, #b)
  for i = 1, n do
    if a:sub(i, i) ~= b:sub(i, i) then
      return i - 1
    end
  end
  return n
end

--- Default resolver from a type index: nearest path (longest common prefix) wins.
function M.index_resolver(idx, cur_rel)
  return function(name)
    local c = idx[name]
    if not c then
      return {}
    end
    local best, bl
    for _, p in ipairs(c) do
      local l = common_prefix_len(p, cur_rel)
      if not bl or l > bl then
        best, bl = p, l
      end
    end
    return { best }
  end
end

--- Build L2 items for the function described by `info`.
--- @param ctx      current-file treesitter ctx
--- @param resolver function(name) -> { rel_path }
function M.l2_items(root, ctx, info, cur_rel, resolver, opts)
  local items = {}
  local cur_text = sk.current_file_context(ctx, info, nil, opts)
  if cur_text ~= "" then
    items[#items + 1] = { path = cur_rel, start_line = -1, text = cur_text, cur = true }
  end
  local names = ctx:signature_types(info.node, info.impl)
  -- types defined in the current file itself
  local local_defs = sk.type_defs(ctx, names, info.impl)
  for _, n in ipairs(util.sorted_keys(local_defs)) do
    items[#items + 1] = { path = cur_rel, start_line = local_defs[n].row, text = local_defs[n].text, cur = true }
  end
  -- everything else -> by file
  local by_file = {}
  for _, n in ipairs(names) do
    if not local_defs[n] then
      for _, p in ipairs(resolver(n) or {}) do
        if p ~= cur_rel then
          by_file[p] = by_file[p] or {}
          table.insert(by_file[p], n)
        end
      end
    end
  end
  for _, p in ipairs(util.sorted_keys(by_file)) do
    local e = file_ctx(root .. "/" .. p)
    if e then
      local defs = sk.type_defs(e.ctx, by_file[p])
      for _, n in ipairs(util.sorted_keys(defs)) do
        items[#items + 1] = { path = p, start_line = defs[n].row, key = p .. "::" .. n, text = defs[n].text }
      end
    end
  end
  return items
end

M.file_ctx = file_ctx
M.read_file = read_file
return M
