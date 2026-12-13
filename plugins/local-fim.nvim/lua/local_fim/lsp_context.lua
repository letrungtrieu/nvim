-- L1 / L2 collectors for the live plugin.
--   L1: open buffers of same filetype (live in-memory) + Rust `use` related files / sibling files.
--       Cached per buffer; refreshed on BufWritePost / buffer switch -> KV-cache stable while typing.
--   L2: (a) Rust type definitions + impl signatures via `textDocument/definition` (frozen per scope_key),
--       (b) Same-file top-level declarations outside the L3 window,
--       (c) Universal LSP call-target signature lookup via `textDocument/hover` (`Add(|`, `obj.fn(|`),
--           cached per symbol with a hard 100 ms budget.
local config = require("local_fim.config")
local context = require("local_fim.context")
local ts = require("local_fim.treesitter")
local sk = require("local_fim.skeleton")

local uv = vim.uv or vim.loop
local M = {}

local roots = {} -- root -> { crates = ... }
local per_buf = {} -- buf -> { l1 = items, l2 = {...}, hover = { [key] = sig|false }, hover_order = {} }

local CALL_SKIP_KW = {
  ["if"] = true, ["while"] = true, ["for"] = true, ["match"] = true, ["switch"] = true,
  ["return"] = true, ["fn"] = true, ["func"] = true, ["function"] = true, ["def"] = true,
  ["class"] = true, ["struct"] = true, ["enum"] = true, ["catch"] = true, ["elif"] = true,
  ["sizeof"] = true, ["typeof"] = true, ["assert"] = true, ["Some"] = true, ["Ok"] = true,
  ["Err"] = true, ["vec"] = true, ["println"] = true, ["format"] = true,
}

function M.root_of(buf)
  local name = vim.api.nvim_buf_get_name(buf)
  if name == "" then
    return nil
  end
  return vim.fs.root(buf, {
    { ".git" },
    { "Cargo.lock", "Cargo.toml", "go.mod", "build.zig", "package.json", "pyproject.toml", "Package.swift", "build.gradle.kts", "build.gradle" },
  })
end

local function crates_of(root)
  roots[root] = roots[root] or { crates = context.crate_map(root) }
  return roots[root].crates
end

local function st(buf)
  per_buf[buf] = per_buf[buf] or {}
  return per_buf[buf]
end

function M.invalidate_l1()
  for _, s in pairs(per_buf) do
    s.l1 = nil
    s.hover = nil
    s.hover_order = nil
  end
end

function M.invalidate_buf_l1(buf)
  local s = per_buf[buf]
  if s then
    s.l1 = nil
  end
end

function M.forget(buf)
  per_buf[buf] = nil
end

local function rel_of(path, root)
  if root and path:sub(1, #root + 1) == root .. "/" then
    return path:sub(#root + 2)
  end
  return vim.fn.fnamemodify(path, ":t")
end

local function buf_skeleton(b, ft, lang)
  if lang == "rust" then
    local bctx = ts.new(b, "rust")
    if bctx and bctx.root then
      return sk.skeleton(bctx, { include_private = true })
    end
  end
  local lines = vim.api.nvim_buf_get_lines(b, 0, -1, false)
  return sk.generic_skeleton(table.concat(lines, "\n"), lang or ft), {}
end

local function open_buffer_l1(cur_buf, cur_rel, root, ft, lang, max_bufs)
  max_bufs = max_bufs or 4
  local cands = {}
  for _, info in ipairs(vim.fn.getbufinfo({ bufloaded = 1 })) do
    local b = info.bufnr
    if b ~= cur_buf and vim.api.nvim_buf_is_valid(b)
        and vim.bo[b].buftype == "" and vim.bo[b].filetype == ft then
      local name = vim.api.nvim_buf_get_name(b)
      if name ~= "" then
        cands[#cands + 1] = { buf = b, name = name, lastused = info.lastused or 0 }
      end
    end
  end
  table.sort(cands, function(a, b)
    if a.lastused ~= b.lastused then
      return a.lastused > b.lastused
    end
    return a.name < b.name
  end)

  local items, seen = {}, { [cur_rel] = true }
  for _, c in ipairs(cands) do
    if #items >= max_bufs then
      break
    end
    local r = rel_of(c.name, root)
    if not seen[r] then
      seen[r] = true
      local ok, text, names = pcall(buf_skeleton, c.buf, ft, lang)
      if ok and text and text ~= "" then
        local keys = {}
        for _, nm in ipairs(names or {}) do
          keys[#keys + 1] = r .. "::" .. nm
        end
        items[#items + 1] = { path = r, start_line = 0, text = text, keys = keys }
      end
    end
  end
  return items, seen
end

local function sibling_files_l1(cur_buf, cur_rel, root, lang, seen, max_add)
  if max_add <= 0 then
    return {}
  end
  local cur_name = vim.api.nvim_buf_get_name(cur_buf)
  if cur_name == "" then
    return {}
  end
  local dir = vim.fn.fnamemodify(cur_name, ":h")
  local ext = cur_name:match("(%.[^./]+)$")
  if not dir or dir == "" or not ext then
    return {}
  end
  local names = {}
  local h = uv.fs_scandir(dir)
  while h do
    local name, t = uv.fs_scandir_next(h)
    if not name then
      break
    end
    if (t == "file" or t == nil) and name:sub(-#ext) == ext
        and not name:match("_test%" .. ext .. "$") and not name:match("%.test%" .. ext .. "$")
        and not name:match("%.spec%" .. ext .. "$") then
      names[#names + 1] = name
    end
  end
  table.sort(names)

  local items = {}
  for _, name in ipairs(names) do
    if #items >= max_add then
      break
    end
    local abs = dir .. "/" .. name
    local r = rel_of(abs, root)
    if not seen[r] then
      seen[r] = true
      local src = context.read_file(abs)
      if src and #src <= 200000 then
        local text = sk.generic_skeleton(src, lang)
        if text ~= "" then
          items[#items + 1] = { path = r, start_line = 0, text = text, keys = {} }
        end
      end
    end
  end
  return items
end

--- Multi-language L1 collector: open buffers (live in-memory) + Rust related files / sibling files.
function M.l1(buf, ctx, rel, root)
  local s = st(buf)
  if s.l1 then
    return s.l1
  end
  local ft = vim.bo[buf].filetype
  local lang = (ctx and ctx.lang) or ft
  local items, seen = open_buffer_l1(buf, rel, root, ft, lang, 4)

  if root and ctx and ctx.root and ctx.lang == "rust" then
    local ok, disk_items = pcall(function()
      local related = context.related_files(root, crates_of(root), rel, ctx, 5)
      return context.l1_items(root, related)
    end)
    if ok and disk_items then
      for _, it in ipairs(disk_items) do
        if not seen[it.path] then
          seen[it.path] = true
          items[#items + 1] = it
        end
      end
    end
  elseif #items < 3 then
    local sibs = sibling_files_l1(buf, rel, root, lang, seen, 3 - #items)
    for _, it in ipairs(sibs) do
      items[#items + 1] = it
    end
  end

  s.l1 = items
  return s.l1
end

------------------------------------------------------------------ LSP helpers
local function lsp_client(buf, method)
  local clients = vim.lsp.get_clients({ bufnr = buf, method = method })
  return clients[1]
end

local function position_param(buf, client, row, col)
  local line = vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
  local ch = col
  local enc = client.offset_encoding or "utf-16"
  local ok, idx = pcall(vim.str_utfindex, line, enc, col)
  if ok and type(idx) == "number" then
    ch = idx
  end
  return { textDocument = { uri = vim.uri_from_bufnr(buf) }, position = { line = row, character = ch } }
end

local function location_path(result)
  if not result then
    return nil
  end
  local loc = result
  if #result > 0 then
    loc = result[1]
  end
  local uri = loc.uri or loc.targetUri
  if not uri then
    return nil
  end
  return vim.uri_to_fname(uri)
end

------------------------------------------------------------------ Call-target hover (all languages)
--- Pure helper: find the innermost unclosed call identifier on `line_prefix`.
--- Example: `    let x = Add(1, ` -> returns `"Add", 12` (0-based col of `Add`).
function M.find_call_target(line_prefix)
  if not line_prefix or line_prefix == "" then
    return nil
  end
  -- Walk backwards skipping balanced (...) and [...] and quoted strings
  local i = #line_prefix
  local depth_p, depth_b = 0, 0
  local open_paren_idx = nil
  while i >= 1 do
    local c = line_prefix:sub(i, i)
    if c == '"' or c == "'" then
      local q = c
      i = i - 1
      while i >= 1 do
        if line_prefix:sub(i, i) == q and line_prefix:sub(i - 1, i - 1) ~= "\\" then
          break
        end
        i = i - 1
      end
      i = i - 1
    elseif c == ")" then
      depth_p = depth_p + 1
      i = i - 1
    elseif c == "]" then
      depth_b = depth_b + 1
      i = i - 1
    elseif c == "(" then
      if depth_p == 0 and depth_b == 0 then
        open_paren_idx = i
        break
      end
      depth_p = math.max(0, depth_p - 1)
      i = i - 1
    elseif c == "[" then
      depth_b = math.max(0, depth_b - 1)
      i = i - 1
    else
      i = i - 1
    end
  end
  if not open_paren_idx or open_paren_idx <= 1 then
    return nil
  end
  local before = line_prefix:sub(1, open_paren_idx - 1):gsub("%s+$", "")
  -- Skip optional Rust turbofish `::<...>` or generic `<...>`
  if before:sub(-1) == ">" then
    local d, j = 0, #before
    while j >= 1 do
      local ch = before:sub(j, j)
      if ch == ">" then
        d = d + 1
      elseif ch == "<" then
        d = d - 1
        if d == 0 then
          before = before:sub(1, j - 1):gsub("::$", ""):gsub("%s+$", "")
          break
        end
      end
      j = j - 1
    end
  end
  -- Strip optional Rust macro `!`
  before = before:gsub("!$", "")
  local s_idx, _, ident = before:find("([%a_][%w_]*)$")
  if not ident or CALL_SKIP_KW[ident] then
    return nil
  end
  -- Build a short cache key including immediate qualifier (`foo.bar` / `Mod::fn`) if present
  local qual = before:match("([%a_][%w_%.%:]*[%a_][%w_]*)$") or ident
  return ident, s_idx - 1, qual
end

--- Extract a concise signature code block from an LSP `textDocument/hover` response.
function M.extract_hover_sig(result)
  if type(result) ~= "table" or not result.contents then
    return nil
  end
  local contents = result.contents
  local text = nil
  if type(contents) == "string" then
    text = contents
  elseif type(contents) == "table" then
    if type(contents.value) == "string" then
      text = contents.value
    elseif #contents > 0 then
      local parts = {}
      for _, item in ipairs(contents) do
        if type(item) == "string" then
          parts[#parts + 1] = item
        elseif type(item) == "table" and type(item.value) == "string" then
          parts[#parts + 1] = item.value
        end
      end
      text = table.concat(parts, "\n")
    end
  end
  if not text or text == "" then
    return nil
  end
  -- Prefer fenced code blocks (rust-analyzer, gopls, vtsls, zls, lua_ls all put signature in ```lang ... ```)
  local code_blocks = {}
  for blk in text:gmatch("```[^\n]*\n(.-)```") do
    local cleaned = blk:gsub("^%s+", ""):gsub("%s+$", "")
    if cleaned ~= "" then
      code_blocks[#code_blocks + 1] = cleaned
    end
  end
  local sig
  if #code_blocks > 0 then
    -- rust-analyzer often puts module path in block 1 (`crate::foo`) and fn signature in block 2
    if #code_blocks >= 2 and not code_blocks[1]:find("[(%{]") and code_blocks[2]:find("[(%{]") then
      sig = code_blocks[2]
    else
      sig = code_blocks[1]
    end
  else
    sig = text:gsub("^%s+", ""):gsub("%s+$", "")
  end
  if not sig or sig == "" then
    return nil
  end
  local out = {}
  for line in (sig .. "\n"):gmatch("(.-)\n") do
    if #out >= 8 then
      break
    end
    out[#out + 1] = (line:gsub("%s+$", ""))
  end
  local res = table.concat(out, "\n")
  if #res > 480 then
    res = res:sub(1, 477) .. "..."
  end
  return res
end

local function hover_items_of(s, rel)
  if not s.hover_order or #s.hover_order == 0 then
    return {}
  end
  local sigs = {}
  for _, key in ipairs(s.hover_order) do
    local sig = s.hover and s.hover[key]
    if type(sig) == "string" and sig ~= "" then
      sigs[#sigs + 1] = sig
    end
  end
  if #sigs == 0 then
    return {}
  end
  table.sort(sigs)
  return {
    {
      path = (rel or "symbols") .. " (lsp)",
      start_line = 0,
      key = "lsp::hover",
      text = table.concat(sigs, "\n\n"),
    },
  }
end

local function remember_hover(s, key, sig)
  s.hover = s.hover or {}
  s.hover_order = s.hover_order or {}
  if s.hover[key] == nil then
    s.hover_order[#s.hover_order + 1] = key
    if #s.hover_order > 6 then
      local oldest = table.remove(s.hover_order, 1)
      s.hover[oldest] = nil
    end
  end
  s.hover[key] = sig or false
end

--- Resolve the signature of the function/method currently being called on `line_prefix` via
--- LSP `textDocument/hover` (works for Rust, Go, Zig, TS/JS, Lua, Python, Swift, Kotlin).
function M.l2_call_target(buf, row, line_prefix, rel, cb)
  local s = st(buf)
  local ident, col0, qual = M.find_call_target(line_prefix)
  if not ident then
    return cb(hover_items_of(s, rel))
  end
  if s.hover and s.hover[qual] ~= nil then
    return cb(hover_items_of(s, rel))
  end
  local client = lsp_client(buf, "textDocument/hover")
  if not client then
    return cb(hover_items_of(s, rel))
  end

  local done = false
  local timer = uv.new_timer()
  local function finish()
    if done then
      return
    end
    done = true
    if timer then
      timer:stop()
      if not timer:is_closing() then
        timer:close()
      end
      timer = nil
    end
    cb(hover_items_of(s, rel))
  end

  local params = position_param(buf, client, row, col0)
  local ok = pcall(function()
    client:request("textDocument/hover", params, function(err, result)
      local sig = (not err) and M.extract_hover_sig(result) or nil
      vim.schedule(function()
        remember_hover(s, qual, sig)
        finish()
      end)
    end, buf)
  end)
  if not ok then
    return finish()
  end
  timer:start(math.min(config.options.lsp_timeout_ms or 150, 100), 0, function()
    vim.schedule(finish)
  end)
end

------------------------------------------------------------------ L2 (Rust defs + impls)
local function build_items(root, ctx, info, rel, resolved, opts)
  return context.l2_items(root, ctx, info, rel, function(name)
    return resolved[name] or {}
  end, opts)
end

--- Async L2. `cb(items, complete)` is called exactly once per call: immediately when the
--- frozen snapshot matches, or when LSP finished / the 150 ms budget ran out.
function M.l2(buf, ctx, info, rel, root, cb, opts)
  local s = st(buf)
  local cur = s.l2
  if cur and cur.scope_key == info.scope_key then
    if cur.complete then
      return cb(cur.items, true)
    end
    if cur.waiting then -- first resolution in flight: wait (bounded by its own 150 ms timer)
      cur.waiters[#cur.waiters + 1] = cb
      return
    end
    return cb(cur.items, false) -- timed out earlier: partial snapshot, refreshed by late replies
  end
  if not info.node then
    -- fallback (broken tree): reuse previous snapshot for this scope or nothing
    return cb((cur and cur.scope_key == info.scope_key) and cur.items or {}, false)
  end

  local job = { scope_key = info.scope_key, complete = false, waiting = true, waiters = { cb }, resolved = {} }
  s.l2 = job
  local ts_items = build_items(root, ctx, info, rel, {}, opts)
  job.items = ts_items
  job.items_partial = ts_items

  local function flush(complete)
    local items = job.items_partial
    if complete then
      local ok, built = pcall(build_items, root, ctx, info, rel, job.resolved, opts)
      items = ok and built or ts_items
      job.items, job.complete = items, true
    end
    job.waiting = false
    local waiters = job.waiters
    job.waiters = {}
    for _, w in ipairs(waiters) do
      w(items, complete)
    end
  end

  local client = lsp_client(buf, "textDocument/definition")
  local nodes = client and ctx:signature_type_nodes(info.node, info.impl) or {}
  if not client or #nodes == 0 then
    return flush(true)
  end

  -- types defined in this very file need no LSP round trip
  local pending = #nodes
  local timer = uv.new_timer()
  local finished = false
  local function done_one()
    pending = pending - 1
    if pending == 0 and not finished then
      finished = true
      if timer then
        timer:stop()
        timer:close()
        timer = nil
      end
      vim.schedule(function()
        flush(true)
      end)
    elseif pending == 0 and finished then
      -- late completion after timeout: refresh frozen snapshot (next request sees it)
      vim.schedule(function()
        local ok, built = pcall(build_items, root, ctx, info, rel, job.resolved, opts)
        if ok and s.l2 == job then
          job.items, job.complete = built, true
        end
      end)
    end
  end

  for _, n in ipairs(nodes) do
    local params = position_param(buf, client, n.row, n.col)
    local ok = pcall(function()
      client:request("textDocument/definition", params, function(err, result)
        if not err then
          local path = location_path(result)
          if path and path:sub(1, #root + 1) == root .. "/" then
            job.resolved[n.name] = { path:sub(#root + 2) }
          end
        end
        done_one()
      end, buf)
    end)
    if not ok then
      done_one()
    end
  end

  timer:start(config.options.lsp_timeout_ms, 0, function()
    if finished then
      return
    end
    finished = true
    if timer then
      timer:stop()
      timer:close()
      timer = nil
    end
    vim.schedule(function()
      -- partial: use whatever resolved so far, do NOT freeze (late replies refresh it)
      local ok, built = pcall(build_items, root, ctx, info, rel, job.resolved, opts)
      job.items_partial = ok and built or ts_items
      job.complete = false
      job.waiting = false
      local waiters = job.waiters
      job.waiters = {}
      for _, w in ipairs(waiters) do
        w(job.items_partial, false)
      end
      job.items = job.items_partial
    end)
  end)
end

return M
