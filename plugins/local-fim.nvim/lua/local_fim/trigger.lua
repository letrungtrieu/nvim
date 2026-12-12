-- Trigger orchestration: debounce, hard cancellation, comment suppression, staleness checks.
local config = require("local_fim.config")
local comment = require("local_fim.comment")
local ts = require("local_fim.treesitter")
local l3 = require("local_fim.l3")
local builder = require("local_fim.builder")
local post = require("local_fim.postprocess")
local client = require("local_fim.client")
local ghost = require("local_fim.ghost")
local lsp_context = require("local_fim.lsp_context")

local M = {}

local S = {
  timer = nil,
  req = nil,
  seq = 0, -- bumped on every cancel; async callbacks compare against it
  last_key = nil,
  last = nil, -- status of the most recent request
  last_suppressed = nil,
  augroup = nil,
}

M.state = S

local function opts()
  return config.options
end

local function in_insert()
  return vim.api.nvim_get_mode().mode:sub(1, 1) == "i"
end

local function eligible(buf)
  local o = opts()
  if not o.enabled or vim.b[buf].local_fim_disable then
    return false
  end
  if vim.bo[buf].buftype ~= "" then
    return false
  end
  local ft = vim.bo[buf].filetype
  if type(o.filetypes) == "table" and not o.filetypes["*"] and not o.filetypes[ft] then
    return false
  end
  return in_insert()
end

local function comment_spec(buf, o)
  return comment.spec(vim.bo[buf].commentstring, vim.bo[buf].filetype, o.idea_marker)
end

local function buf_lang(buf)
  local ft = vim.bo[buf].filetype
  local ok, lang = pcall(vim.treesitter.language.get_lang, ft)
  return (ok and lang) or ft
end

function M.cancel()
  S.seq = S.seq + 1
  if S.timer then
    S.timer:stop()
    S.timer:close()
    S.timer = nil
  end
  if S.req then
    S.req:kill()
    S.req = nil
  end
end

local function cmp_visible()
  local ok, cmp = pcall(require, "cmp")
  return ok and cmp.visible()
end

local function relpath(buf, root)
  local name = vim.api.nvim_buf_get_name(buf)
  if root and name:sub(1, #root + 1) == root .. "/" then
    return name:sub(#root + 2), root
  end
  return vim.fn.fnamemodify(name, ":t"), root
end

local function send(buf, my_seq, tick, row, col, r, out, snapshot_info)
  local t0 = vim.uv.hrtime()
  S.req = client.complete(out.prompt, out.params, function(err, res)
    S.req = nil
    local took = (vim.uv.hrtime() - t0) / 1e6
    if err then
      S.last = { error = err, mode = r.mode, time = os.date("%H:%M:%S") }
      return
    end
    local text = post.run(res.content or "", {
      mode = r.mode,
      suffix = r.suffix,
      single_line = out.debug_meta and out.debug_meta.single_line,
      inside_fn = r.inside_fn,
      line_indent = r.line_indent,
    })
    S.last = {
      mode = r.mode, debug_meta = out.debug_meta, timings = res.timings or {}, took_ms = took,
      raw = res.content, text = text, prompt = out.prompt, scope_key = r.info and r.info.scope_key,
      anchor_kind = r.anchor_kind, anchor_row = r.anchor_row, time = os.date("%H:%M:%S"), stop = res.stop_type,
      dropped_stale = false, ctx = snapshot_info,
    }
    -- staleness: anything moved/typed since the request started?
    local c = vim.api.nvim_win_get_cursor(0)
    if my_seq ~= S.seq or not vim.api.nvim_buf_is_valid(buf) or vim.api.nvim_get_current_buf() ~= buf
        or vim.api.nvim_buf_get_changedtick(buf) ~= tick or c[1] - 1 ~= row or c[2] ~= col or not in_insert() then
      S.last.dropped_stale = true
      return
    end
    if text == "" then
      return
    end
    local replace_end
    if r.info and r.info.body_kind == "todo" and r.info.placeholder then
      replace_end = { r.rest[1], r.rest[2] }
    end
    ghost.show({
      buf = buf, row = r.cut[1], col = r.cut[2], text = text, cursor = { row, col },
      replace_end = replace_end, hidden = cmp_visible(),
    })
  end)
end

local function fire(buf, my_seq, tick, row, col, force)
  if my_seq ~= S.seq or not vim.api.nvim_buf_is_valid(buf) or not eligible(buf) then
    return
  end
  if vim.api.nvim_buf_get_changedtick(buf) ~= tick then
    return
  end
  local o = opts()
  local spec = comment_spec(buf, o)
  local lang = buf_lang(buf)
  local ctx = ts.new(buf, lang) or ts.plain(buf)

  if o.suppress_in_comments and not force then
    local sup, reason = comment.should_suppress(ctx, row, col, spec)
    if sup then
      S.last_suppressed = { reason = reason, row = row, col = col, time = os.date("%H:%M:%S") }
      return
    end
  end

  local root = lsp_context.root_of(buf)
  local rel = relpath(buf, root)
  local r = l3.collect(ctx, row, col, rel, o.budgets, {
    anchor = (ctx.root and ctx.lang == "rust") and "ts" or "window",
    comment_spec = spec,
  })
  local snap = {
    repo_name = o.repo_name or (root and vim.fs.basename(root)) or "repo",
    current_path = rel, prefix = r.prefix, suffix = r.suffix, mode = r.mode, l1 = {}, l2 = {},
  }
  if o.use_l1 and root and ctx.root and ctx.lang == "rust" then
    snap.l1 = lsp_context.l1(buf, ctx, rel, root)
  end

  local want_l2 = o.use_l2 or (r.mode == "idea_comment")
  local build_cfg = (want_l2 and not o.use_l2) and vim.tbl_extend("force", o, { use_l2 = true }) or o

  local function go(l2_items, l2_complete)
    if my_seq ~= S.seq or vim.api.nvim_buf_get_changedtick(buf) ~= tick then
      return
    end
    snap.l2 = l2_items or {}
    local out = builder.build(snap, build_cfg)
    send(buf, my_seq, tick, row, col, r, out, { l2_complete = l2_complete, l1_files = #snap.l1, l2_items = #snap.l2 })
  end

  if want_l2 and root and ctx.root and ctx.lang == "rust" and r.info then
    lsp_context.l2(buf, ctx, r.info, rel, root, go)
  else
    go({}, true)
  end
end

local function schedule(delay, force)
  local buf = vim.api.nvim_get_current_buf()
  local tick = vim.api.nvim_buf_get_changedtick(buf)
  local c = vim.api.nvim_win_get_cursor(0)
  local row, col = c[1] - 1, c[2]
  local my_seq = S.seq
  local timer = vim.uv.new_timer()
  S.timer = timer
  timer:start(delay, 0, vim.schedule_wrap(function()
    if S.timer == timer then
      S.timer = nil
    end
    timer:stop()
    if not timer:is_closing() then
      timer:close()
    end
    local ok, err = pcall(fire, buf, my_seq, tick, row, col, force)
    if not ok then
      S.last = { error = "fire: " .. tostring(err), time = os.date("%H:%M:%S") }
    end
  end))
end

--- Shared handler for TextChangedI / CursorMovedI / InsertEnter.
function M.on_event(kind)
  local buf = vim.api.nvim_get_current_buf()
  if not eligible(buf) then
    if S.timer or S.req or ghost.get() then
      M.cancel()
      ghost.clear()
    end
    return
  end
  local tick = vim.api.nvim_buf_get_changedtick(buf)
  local c = vim.api.nvim_win_get_cursor(0)
  local row, col = c[1] - 1, c[2]
  local key = tick .. ":" .. row .. ":" .. col
  if key == S.last_key and kind ~= "InsertEnter" then
    return
  end
  S.last_key = key

  local o = opts()
  if o.suppress_in_comments then
    local line = vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
    local sup, reason = comment.should_suppress_line(line, col, comment_spec(buf, o))
    if sup then
      M.cancel()
      ghost.clear()
      S.prev_tick = tick
      S.last_suppressed = { reason = reason, row = row, col = col, time = os.date("%H:%M:%S") }
      return
    end
  end

  local g = ghost.get()
  if g and g.buf == buf then
    if g.tick == tick and g.cursor[1] == row and g.cursor[2] == col then
      return -- nothing new (ghost just shown / just accepted partially)
    end
    -- typed-through: the user typed exactly what the ghost predicted -> advance, no new request
    if tick ~= g.tick and not g.replace_end and g.row == g.cursor[1] and g.col == g.cursor[2]
        and row == g.cursor[1] and col > g.cursor[2] then
      local n = col - g.cursor[2]
      local line = vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
      if line:sub(g.cursor[2] + 1, col) == g.text:sub(1, n) then
        if ghost.consume(n) then
          return
        end
      end
    end
  end

  M.cancel()
  ghost.clear()
  local text_changed = kind ~= "InsertEnter" and S.prev_tick ~= tick
  S.prev_tick = tick
  schedule(text_changed and o.debounce_ms or o.cursor_debounce_ms, false)
end

--- Immediate request (user command / key).
function M.trigger_now()
  local buf = vim.api.nvim_get_current_buf()
  if not eligible(buf) then
    return
  end
  M.cancel()
  ghost.clear()
  schedule(0, true)
end

function M.attach()
  if S.augroup then
    return
  end
  S.augroup = vim.api.nvim_create_augroup("LocalFim", { clear = true })
  local g = S.augroup
  vim.api.nvim_create_autocmd({ "TextChangedI", "CursorMovedI", "InsertEnter" }, {
    group = g,
    callback = function(a)
      M.on_event(a.event)
    end,
  })
  vim.api.nvim_create_autocmd({ "InsertLeave", "BufLeave", "WinLeave" }, {
    group = g,
    callback = function()
      M.cancel()
      ghost.clear()
      S.last_key = nil
    end,
  })
  vim.api.nvim_create_autocmd("BufWritePost", {
    group = g,
    callback = function()
      lsp_context.invalidate_l1()
    end,
  })
  vim.api.nvim_create_autocmd({ "BufDelete", "BufWipeout" }, {
    group = g,
    callback = function(a)
      lsp_context.forget(a.buf)
    end,
  })
end

function M.detach()
  M.cancel()
  ghost.clear()
  if S.augroup then
    vim.api.nvim_del_augroup_by_id(S.augroup)
    S.augroup = nil
  end
end

return M
