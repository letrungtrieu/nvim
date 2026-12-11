-- L1 / L2 collectors for the live plugin (GĐ3).
--   L1: related-file skeletons, cached; refreshed only on BufWritePost.
--   L2: type definitions + impl signatures of the current fn; `textDocument/definition`
--       (parallel, hard 150 ms budget) -> Treesitter extracts struct/enum/trait + ALL impl
--       blocks from the target file; frozen per scope_key.  Falls back to Treesitter-only.
local config = require("local_fim.config")
local context = require("local_fim.context")

local M = {}

local roots = {} -- root -> { crates = ... }
local per_buf = {} -- buf -> { l1 = items, l2 = { scope_key, items, complete, waiters } }

function M.root_of(buf)
  local name = vim.api.nvim_buf_get_name(buf)
  if name == "" then
    return nil
  end
  return vim.fs.root(buf, { { ".git" }, { "Cargo.lock", "Cargo.toml" } })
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
  end
end

function M.forget(buf)
  per_buf[buf] = nil
end

function M.l1(buf, ctx, rel, root)
  local s = st(buf)
  if s.l1 then
    return s.l1
  end
  local ok, items = pcall(function()
    local related = context.related_files(root, crates_of(root), rel, ctx, 5)
    return context.l1_items(root, related)
  end)
  s.l1 = ok and items or {}
  return s.l1
end

------------------------------------------------------------------ L2
local function lsp_client(buf)
  local clients = vim.lsp.get_clients({ bufnr = buf, method = "textDocument/definition" })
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

local function build_items(root, ctx, info, rel, resolved)
  return context.l2_items(root, ctx, info, rel, function(name)
    return resolved[name] or {}
  end)
end

--- Async L2.  `cb(items, complete)` is called exactly once per call: immediately when the
--- frozen snapshot matches, or when LSP finished / the 150 ms budget ran out.
function M.l2(buf, ctx, info, rel, root, cb)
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
  local ts_items = build_items(root, ctx, info, rel, {})
  job.items = ts_items
  job.items_partial = ts_items

  local function flush(complete)
    local items = job.items_partial
    if complete then
      local ok, built = pcall(build_items, root, ctx, info, rel, job.resolved)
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

  local client = lsp_client(buf)
  local nodes = client and ctx:signature_type_nodes(info.node, info.impl) or {}
  if not client or #nodes == 0 then
    return flush(true)
  end

  -- types defined in this very file need no LSP round trip
  local pending = #nodes
  local timer = vim.uv.new_timer()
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
        local ok, built = pcall(build_items, root, ctx, info, rel, job.resolved)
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
      local ok, built = pcall(build_items, root, ctx, info, rel, job.resolved)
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
