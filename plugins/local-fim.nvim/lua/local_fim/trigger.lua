-- Trigger orchestration: debounce, hard cancellation, comment suppression, staleness checks.
local config = require("local_fim.config")
local comment = require("local_fim.comment")
local ts = require("local_fim.treesitter")
local l3 = require("local_fim.l3")
local builder = require("local_fim.builder")
local post = require("local_fim.postprocess")
local delim = require("local_fim.delim")
local syntax = require("local_fim.syntax")
local client = require("local_fim.client")
local ghost = require("local_fim.ghost")
local lsp_context = require("local_fim.lsp_context")

local M = {}

local S = {
  timer = nil,
  req = nil,
  req_ctx = nil,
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

local function mode_prefix()
  return vim.api.nvim_get_mode().mode:sub(1, 1)
end

local function in_insert()
  return mode_prefix() == "i"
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

local function eligible_fix(buf)
  local o = opts()
  if not o.enabled or vim.b[buf].local_fim_disable then
    return false
  end
  if vim.bo[buf].buftype ~= "" then
    return false
  end
  local mp = mode_prefix()
  return mp == "n" or mp == "i"
end

local function comment_spec(buf, o)
  return comment.spec(vim.bo[buf].commentstring, vim.bo[buf].filetype, o.idea_marker)
end

local function buf_lang(buf)
  local ft = vim.bo[buf].filetype
  local ok, lang = pcall(vim.treesitter.language.get_lang, ft)
  return (ok and lang) or ft
end

local function buf_indent_step(buf)
  if not vim.bo[buf].expandtab then
    return "\t"
  end
  local sw = vim.bo[buf].shiftwidth
  if sw <= 0 then
    sw = vim.bo[buf].tabstop
  end
  return string.rep(" ", sw > 0 and sw or 4)
end

local function compute_delim_meta(buf, ctx, r, lang)
  local cut_line = ctx:line(r.cut[1])
  local line_prefix = cut_line:sub(1, r.cut[2])
  local rest_line = ctx:line(r.rest[1])
  local suffix_line = rest_line:sub(r.rest[2] + 1)

  -- Fast path: avoid scanning the buffer unless the current line itself has unclosed delimiters.
  local initial_stack = {}
  if line_prefix ~= "" and #delim.scan(line_prefix, lang).stack > 0 then
    local buf_text = nil
    if ctx:line_count() <= 5000 then
      buf_text = table.concat(ctx:get_lines(0, ctx:line_count()), "\n")
    end
    initial_stack = delim.initial_stack({
      lang = lang,
      line_prefix = line_prefix,
      suffix_line = suffix_line,
      buf_text = buf_text,
      prefix = r.prefix,
      suffix = r.suffix,
    })
  end

  return {
    lang = lang,
    line_prefix = line_prefix,
    suffix_line = suffix_line,
    initial_stack = initial_stack,
    indent_step = buf_indent_step(buf),
  }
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
  S.req_ctx = nil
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

local function send(buf, my_seq, tick, row, col, r, out, snapshot_info, delim_meta, ctx, req_opts)
  local o = opts()
  req_opts = req_opts or {}
  local is_fix = (req_opts.fix_mode == true)
  local start_mode = req_opts.start_mode or "i"
  local t0 = vim.uv.hrtime()
  local is_chat = (out.endpoint == "chat")
  local thinking = out.debug_meta and out.debug_meta.thinking == true
  local balanced = out.debug_meta and out.debug_meta.balanced_multiline == true
  local single_line = out.debug_meta and out.debug_meta.single_line == true
  local stream_opts = nil
  if balanced then
    local lang = delim_meta and delim_meta.lang or ""
    local init_stack = delim_meta and delim_meta.initial_stack or {}
    local max_lines = o.balanced_max_lines or 16
    local blank_indent = r.blank_line_indent
    stream_opts = {
      stream = true,
      endpoint = out.endpoint,
      messages = out.messages,
      on_text = function(acc, delta)
        local eval_acc = acc
        if thinking then
          local stripped, _, unclosed = post.strip_thinking(acc, false)
          if unclosed then
            return false
          end
          eval_acc = stripped
        end
        local clean, stopped = post.cut_stops(eval_acc)
        if stopped then
          return true, clean, "stop_token"
        end
        if blank_indent then
          local first = clean:match("^([^\n]*)") or ""
          if first:match("%S") then
            local _, dedented = post.align_blank_indent(first, blank_indent)
            if dedented then
              return true, "", "dedented_stop"
            end
          end
        end
        local has_nl = delta:find("\n", 1, true) ~= nil
        local check_underflow = (not has_nl) and (clean:find("\n", 1, true) ~= nil)
          and (delta:find("[}%)%]]") ~= nil or lang == "lua")
        if has_nl or check_underflow then
          local bc = delim.check_balanced_cut(clean, {
            lang = lang,
            initial_stack = init_stack,
            max_lines = max_lines,
            streaming = true,
          })
          if bc.stop then
            return true, clean:sub(1, bc.cut), bc.reason
          end
        end
        return false
      end,
    }
  elseif thinking and single_line then
    stream_opts = {
      stream = true,
      endpoint = out.endpoint,
      messages = out.messages,
      on_text = function(acc, delta)
        local stripped, _, unclosed = post.strip_thinking(acc, false)
        if unclosed then
          return false
        end
        local clean, stopped = post.cut_stops(stripped)
        if stopped then
          return true, clean, "stop_token"
        end
        if delta:find("\n", 1, true) then
          local nl = clean:find("\n", 1, true)
          if nl then
            return true, clean:sub(1, nl - 1), "line_cut"
          end
        end
        return false
      end,
    }
  elseif is_chat then
    stream_opts = {
      stream = false,
      endpoint = out.endpoint,
      messages = out.messages,
    }
  end

  S.req_ctx = { buf = buf, tick = tick, row = row, col = col }
  S.req = client.complete(out.prompt, out.params, function(err, res)
    S.req = nil
    S.req_ctx = nil
    local took = (vim.uv.hrtime() - t0) / 1e6
    if err then
      S.last = { error = err, mode = r.mode, time = os.date("%H:%M:%S") }
      if is_fix then
        vim.notify("local-fim fix error: " .. tostring(err), vim.log.levels.WARN)
      end
      return
    end
    local lang = delim_meta and delim_meta.lang or ""
    local text, post_info = post.run(res.content or "", {
      mode = r.mode,
      multiline_fix = r.multiline_fix,
      prompt_format = o.prompt_format,
      thinking = thinking,
      thinking_separated = is_chat,
      reasoning = res.reasoning,
      stop_type = res.stop_type,
      prefix = r.prefix,
      suffix = r.suffix,
      single_line = out.debug_meta and out.debug_meta.single_line,
      balanced_multiline = balanced,
      balanced_max_lines = o.balanced_max_lines,
      balanced_auto_close = o.balanced_auto_close,
      lang = lang,
      initial_stack = delim_meta and delim_meta.initial_stack,
      line_prefix = delim_meta and delim_meta.line_prefix,
      indent_step = delim_meta and delim_meta.indent_step,
      inside_fn = r.inside_fn,
      line_indent = r.line_indent,
      blank_line_indent = r.blank_line_indent,
    })

    local sv = nil
    local fix_rejected_msg = nil
    if is_fix then
      local broken_trim = (r.broken or ""):gsub("%s+$", "")
      if text == "" or text:gsub("%s+$", "") == broken_trim then
        fix_rejected_msg = (r.diag and r.diag.has_error)
          and "local-fim: could not generate a fix for this error"
          or "local-fim: no fix needed"
        text = ""
      elseif ctx then
        sv = syntax.validate_patch(ctx, lang, r.cut[1], r.cut[2], r.rest[1], r.rest[2], text)
        if sv.available and sv.before_errs > 0 and sv.after_errs > sv.before_errs then
          fix_rejected_msg = "local-fim: suggested fix did not resolve syntax error"
          text = ""
        end
      end
    elseif o.syntax_validate and ctx and text ~= "" then
      text, sv = syntax.post_validate(ctx, lang, r.cut[1], r.cut[2], r.rest[1], r.rest[2], text, {
        auto_closed = post_info and post_info.auto_closed == true,
        drop_invalid = o.validate_drop_invalid == true,
      })
    end

    S.last = {
      mode = r.mode, debug_meta = out.debug_meta, timings = res.timings or {}, took_ms = took,
      raw = res.content, text = text, prompt = out.prompt, scope_key = r.info and r.info.scope_key,
      anchor_kind = r.anchor_kind, anchor_row = r.anchor_row, time = os.date("%H:%M:%S"), stop = res.stop_type,
      dropped_stale = false, ctx = snapshot_info, post_info = post_info, syntax_validation = sv,
    }
    -- staleness: anything moved/typed since the request started?
    local c = vim.api.nvim_win_get_cursor(0)
    local mode_ok = is_fix and (mode_prefix() == start_mode) or in_insert()
    if my_seq ~= S.seq or not vim.api.nvim_buf_is_valid(buf) or vim.api.nvim_get_current_buf() ~= buf
        or vim.api.nvim_buf_get_changedtick(buf) ~= tick or c[1] - 1 ~= row or c[2] ~= col or not mode_ok then
      S.last.dropped_stale = true
      return
    end
    if text == "" then
      if fix_rejected_msg then
        vim.notify(fix_rejected_msg, vim.log.levels.INFO)
      end
      return
    end
    local replace_end
    local fix_preview = false
    if is_fix then
      replace_end = { r.rest[1], r.rest[2] }
      fix_preview = true
    elseif r.info and r.info.body_kind == "todo" and r.info.placeholder then
      replace_end = { r.rest[1], r.rest[2] }
    end
    ghost.show({
      buf = buf, row = r.cut[1], col = r.cut[2], text = text, cursor = { row, col },
      cursor_byte = post_info and post_info.cursor_byte or nil,
      replace_end = replace_end, fix_preview = fix_preview,
      hidden = in_insert() and cmp_visible() or false,
    })
  end, stream_opts)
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
    anchor = (ctx.root and ctx.lang == "rust") and "ts" or "discrete",
    comment_spec = spec,
    keep_blank_indent = (o.prompt_format == "qwen_chat" and o.enable_thinking == true),
  })
  local snap = {
    repo_name = o.repo_name or (root and vim.fs.basename(root)) or "repo",
    current_path = rel, prefix = r.prefix, suffix = r.suffix, mode = r.mode, l1 = {}, l2 = {},
  }
  if o.use_l1 then
    snap.l1 = lsp_context.l1(buf, ctx, rel, root)
  end

  local delim_meta = compute_delim_meta(buf, ctx, r, lang)
  local want_l2 = o.use_l2 or (r.mode == "idea_comment")
  local build_cfg = (want_l2 and not o.use_l2) and vim.tbl_extend("force", o, { use_l2 = true }) or o

  local function go(l2_items, l2_complete)
    if my_seq ~= S.seq or vim.api.nvim_buf_get_changedtick(buf) ~= tick then
      return
    end
    snap.l2 = l2_items or {}
    local out = builder.build(snap, build_cfg)
    send(buf, my_seq, tick, row, col, r, out, { l2_complete = l2_complete, l1_files = #snap.l1, l2_items = #snap.l2 }, delim_meta, ctx)
  end

  if want_l2 then
    local l2_base, l2_hover = {}, {}
    local l2_ok = true
    local need_rust_l2 = (root ~= nil and ctx.root ~= nil and ctx.lang == "rust" and r.info ~= nil)
    local pending = need_rust_l2 and 2 or 1
    local function done_part()
      pending = pending - 1
      if pending == 0 then
        local merged = {}
        for _, it in ipairs(l2_base) do
          merged[#merged + 1] = it
        end
        for _, it in ipairs(l2_hover) do
          merged[#merged + 1] = it
        end
        go(merged, l2_ok)
      end
    end
    if need_rust_l2 then
      lsp_context.l2(buf, ctx, r.info, rel, root, function(items, complete)
        l2_base, l2_ok = items or {}, complete
        done_part()
      end, { anchor_row = r.anchor_row })
    end
    lsp_context.l2_call_target(buf, r.cut[1], delim_meta.line_prefix, rel, function(items)
      l2_hover = items or {}
      done_part()
    end)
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

local function fire_fix(buf, my_seq, tick, row, col, start_mode, range_start, range_end)
  if my_seq ~= S.seq or not vim.api.nvim_buf_is_valid(buf) or not eligible_fix(buf) then
    return
  end
  if vim.api.nvim_buf_get_changedtick(buf) ~= tick then
    return
  end
  local o = opts()
  local spec = comment_spec(buf, o)
  local lang = buf_lang(buf)
  local ctx = ts.new(buf, lang) or ts.plain(buf)

  local fix_start = range_start or row
  local fix_end = range_end or fix_start
  if fix_end < fix_start then
    fix_start, fix_end = fix_end, fix_start
  end
  local diag = syntax.inspect_range(buf, ctx, fix_start, fix_end, lang)
  if not diag.broken:match("%S") then
    if fix_start == fix_end then
      -- If triggered on a blank line, check immediately adjacent line with an error
      local found = nil
      for _, cand_row in ipairs({ row - 1, row + 1 }) do
        if cand_row >= 0 and cand_row < ctx:line_count() then
          local d2 = syntax.inspect(buf, ctx, cand_row, lang)
          if d2.broken:match("%S") and d2.has_error then
            found, diag = cand_row, d2
            break
          end
        end
      end
      if not found then
        vim.notify("local-fim: current line is empty", vim.log.levels.INFO)
        return
      end
      fix_start, fix_end = found, found
    else
      vim.notify("local-fim: selection is empty", vim.log.levels.INFO)
      return
    end
  end

  local root = lsp_context.root_of(buf)
  local rel = relpath(buf, root)
  local r = l3.collect_fix(ctx, fix_start, col, rel, o.budgets, {
    anchor = (ctx.root and ctx.lang == "rust") and "ts" or "discrete",
    end_row = fix_end,
    lang = lang,
    comment_spec = spec,
    diag = diag,
  })
  if not r then
    return
  end
  local fix_before_lines = ctx:get_lines(r.anchor_row or 0, fix_start)
  local fix_meta = {
    broken = r.broken,
    messages = diag and diag.messages or {},
    before = table.concat(fix_before_lines, "\n"),
    after = r.suffix or "",
  }
  local snap = {
    repo_name = o.repo_name or (root and vim.fs.basename(root)) or "repo",
    current_path = rel, prefix = r.prefix, suffix = r.suffix, mode = r.mode,
    multiline_fix = r.multiline_fix, fix_meta = fix_meta, l1 = {}, l2 = {},
  }
  if o.use_l1 then
    snap.l1 = lsp_context.l1(buf, ctx, rel, root)
  end
  local delim_meta = {
    lang = lang,
    line_prefix = r.line_indent or "",
    suffix_line = "",
    initial_stack = {},
    indent_step = buf_indent_step(buf),
  }

  local function go(l2_items, l2_complete)
    if my_seq ~= S.seq or vim.api.nvim_buf_get_changedtick(buf) ~= tick then
      return
    end
    snap.l2 = l2_items or {}
    local out = builder.build(snap, o)
    send(buf, my_seq, tick, row, col, r, out,
      { l2_complete = l2_complete, l1_files = #snap.l1, l2_items = #snap.l2 },
      delim_meta, ctx, { fix_mode = true, start_mode = start_mode })
  end

  if o.use_l2 and root and ctx.root and ctx.lang == "rust" and r.info then
    lsp_context.l2(buf, ctx, r.info, rel, root, go, { anchor_row = r.anchor_row })
  else
    go({}, true)
  end
end

--- Explicit syntax-fix request (`<M-f>` / `:LocalFimFix`), works in Normal, Insert, and Visual ranges.
--- @param range_start integer|nil  0-based inclusive start row
--- @param range_end integer|nil    0-based inclusive end row
function M.fix_now(range_start, range_end)
  local buf = vim.api.nvim_get_current_buf()
  if not eligible_fix(buf) then
    return
  end
  M.cancel()
  ghost.clear()
  local tick = vim.api.nvim_buf_get_changedtick(buf)
  local c = vim.api.nvim_win_get_cursor(0)
  local row, col = c[1] - 1, c[2]
  local start_mode = mode_prefix()
  local my_seq = S.seq
  local ok, err = pcall(fire_fix, buf, my_seq, tick, row, col, start_mode, range_start, range_end)
  if not ok then
    S.last = { error = "fix: " .. tostring(err), time = os.date("%H:%M:%S") }
    vim.notify("local-fim fix error: " .. tostring(err), vim.log.levels.WARN)
  end
end

--- Visual-mode syntax fix (`x` mode `<M-f>`): captures selection, returns to Normal mode, runs fix_now(sr, er).
function M.fix_visual()
  local v_line = vim.fn.line("v")
  local cur_line = vim.fn.line(".")
  local sr = math.min(v_line, cur_line) - 1
  local er = math.max(v_line, cur_line) - 1
  vim.api.nvim_feedkeys(vim.keycode("<Esc>"), "nx", false)
  M.fix_now(sr, er)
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
  vim.api.nvim_create_autocmd({ "CursorMoved", "TextChanged" }, {
    group = g,
    callback = function()
      if in_insert() then
        return
      end
      local gh = ghost.get()
      if not gh and not S.req then
        return
      end
      local buf = vim.api.nvim_get_current_buf()
      local tick = vim.api.nvim_buf_get_changedtick(buf)
      local c = vim.api.nvim_win_get_cursor(0)
      local ref = gh and { buf = gh.buf, tick = gh.tick, row = gh.cursor[1], col = gh.cursor[2] } or S.req_ctx
      if ref and ref.buf == buf and ref.tick == tick and ref.row == c[1] - 1 and ref.col == c[2] then
        return
      end
      M.cancel()
      ghost.clear()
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
  vim.api.nvim_create_autocmd("BufEnter", {
    group = g,
    callback = function(a)
      lsp_context.invalidate_buf_l1(a.buf)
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
