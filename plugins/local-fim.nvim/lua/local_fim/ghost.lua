-- Ghost text rendering with hand-written extmarks (virt_text inline + virt_lines).
local config = require("local_fim.config")

local M = {}

local ns = vim.api.nvim_create_namespace("local_fim_ghost")

--- state = { buf, row, col, text, tick, cursor = {row,col}, cursor_byte = integer|nil, replace_end = {row,col}|nil, fix_preview = boolean|nil, hidden, ids = {} }
local state = nil

local function expand_tabs(s)
  if s:find("\t", 1, true) then
    local sw = vim.bo.shiftwidth > 0 and vim.bo.shiftwidth or vim.bo.tabstop
    s = s:gsub("\t", string.rep(" ", sw))
  end
  return s
end

function M.setup_highlights()
  local hl = config.options.hl_group
  vim.api.nvim_set_hl(0, hl, { fg = "#6C7086", italic = true, default = true })
  vim.api.nvim_set_hl(0, "LocalFimReplaced", { fg = "#E06C75", strikethrough = true, default = true })
end

local function clear_marks()
  if state and vim.api.nvim_buf_is_valid(state.buf) then
    vim.api.nvim_buf_clear_namespace(state.buf, ns, 0, -1)
  end
end

local function render()
  if not state then
    return
  end
  clear_marks()
  if state.hidden or state.text == "" then
    return
  end
  local buf = state.buf
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local hl = config.options.hl_group
  local lines = vim.split(state.text, "\n", { plain = true })
  local opts = {}
  if lines[1] ~= "" then
    opts.virt_text = { { expand_tabs(lines[1]), hl } }
    opts.virt_text_pos = "inline"
  end
  if #lines > 1 then
    local vl = {}
    for i = 2, #lines do
      vl[#vl + 1] = { { expand_tabs(lines[i]), hl } }
    end
    opts.virt_lines = vl
  end
  opts.hl_mode = "combine"
  opts.undo_restore = false
  opts.priority = 4096
  local line_len = #(vim.api.nvim_buf_get_lines(buf, state.row, state.row + 1, false)[1] or "")
  local col = math.min(state.col, line_len)
  if state.fix_preview and state.replace_end then
    local er, ec = state.replace_end[1], state.replace_end[2]
    local start_line = vim.api.nvim_buf_get_lines(buf, state.row, state.row + 1, false)[1] or ""
    local end_line_len = #(vim.api.nvim_buf_get_lines(buf, er, er + 1, false)[1] or "")
    local end_col = math.min(ec, end_line_len)
    pcall(vim.api.nvim_buf_set_extmark, buf, ns, state.row, col, {
      end_row = er, end_col = end_col, hl_group = "LocalFimReplaced", priority = 4000,
    })
    local fix_opts = {
      hl_mode = "combine",
      undo_restore = false,
      priority = 4096,
    }
    if er == state.row and #lines == 1 then
      if lines[1] ~= "" then
        fix_opts.virt_text = { { "  → " .. expand_tabs(lines[1]), hl } }
        fix_opts.virt_text_pos = "inline"
      end
    else
      local indent = expand_tabs(start_line:sub(1, col))
      local vl = { { { indent .. "→ " .. expand_tabs(lines[1]), hl } } }
      for i = 2, #lines do
        vl[#vl + 1] = { { expand_tabs(lines[i]), hl } }
      end
      fix_opts.virt_lines = vl
    end
    pcall(vim.api.nvim_buf_set_extmark, buf, ns, er, end_col, fix_opts)
    return
  end
  pcall(vim.api.nvim_buf_set_extmark, buf, ns, state.row, col, opts)
  if state.replace_end then
    local er, ec = state.replace_end[1], state.replace_end[2]
    pcall(vim.api.nvim_buf_set_extmark, buf, ns, state.row, col, {
      end_row = er, end_col = ec, hl_group = "LocalFimReplaced", priority = 4000,
    })
  end
end

--- @param s table { buf, row, col, text, cursor = {r,c}, cursor_byte = integer|nil, replace_end = {r,c}|nil, fix_preview = boolean|nil }
function M.show(s)
  M.clear()
  if not s.text or s.text == "" then
    return
  end
  state = {
    buf = s.buf, row = s.row, col = s.col, text = s.text,
    cursor = s.cursor or { s.row, s.col }, cursor_byte = s.cursor_byte, replace_end = s.replace_end,
    fix_preview = s.fix_preview or false,
    tick = vim.api.nvim_buf_get_changedtick(s.buf), hidden = s.hidden or false,
  }
  render()
end

function M.clear()
  clear_marks()
  state = nil
end

function M.get()
  return state
end

function M.visible()
  return state ~= nil and not state.hidden and state.text ~= ""
end

function M.hide()
  if state then
    state.hidden = true
    clear_marks()
  end
end

--- Show again if nothing changed in the meantime.
function M.unhide()
  if not state or not state.hidden then
    return
  end
  local buf = state.buf
  if vim.api.nvim_get_current_buf() ~= buf or vim.api.nvim_buf_get_changedtick(buf) ~= state.tick then
    M.clear()
    return
  end
  local c = vim.api.nvim_win_get_cursor(0)
  if c[1] - 1 ~= state.cursor[1] or c[2] ~= state.cursor[2] then
    M.clear()
    return
  end
  state.hidden = false
  render()
end

--- User typed `n` bytes that equal the head of the ghost: consume them, keep the rest.
--- Returns true if the ghost survived.
function M.consume(n)
  if not state then
    return false
  end
  state.text = state.text:sub(n + 1)
  if state.text == "" then
    M.clear()
    return false
  end
  state.col = state.col + n
  state.cursor = { state.cursor[1], state.cursor[2] + n }
  if state.cursor_byte then
    state.cursor_byte = state.cursor_byte - n
    if state.cursor_byte <= 0 then
      state.cursor_byte = nil
    end
  end
  state.tick = vim.api.nvim_buf_get_changedtick(state.buf)
  render()
  return true
end

local function chunk_for(text, kind)
  if kind == "all" then
    return text
  elseif kind == "line" then
    local nl = text:find("\n", 1, true)
    if not nl then
      return text
    end
    if nl == 1 then -- leading newline: take it together with the next line
      local nl2 = text:find("\n", 2, true)
      return nl2 and text:sub(1, nl2 - 1) or text
    end
    return text:sub(1, nl - 1)
  elseif kind == "word" then
    local lead = text:match("^[ \t]*") or ""
    local rest = text:sub(#lead + 1)
    if rest:sub(1, 1) == "\n" then
      local ws = text:match("^%s*")
      local w = text:sub(#ws + 1):match("^[%w_]+") or text:sub(#ws + 1):match("^%p") or ""
      return ws .. w
    end
    local w = rest:match("^[%w_]+") or rest:match("^[^%w_%s]+") or ""
    return lead .. w
  end
  return text
end

local function pos_after(start_row, start_col, text)
  local lines = vim.split(text, "\n", { plain = true })
  local r = start_row + #lines - 1
  local c = (#lines == 1) and (start_col + #lines[1]) or #lines[#lines]
  return r, c
end

--- Accept (part of) the ghost text.  kind = "all" | "word" | "line".
function M.accept(kind)
  if not M.visible() then
    return false
  end
  local s = state
  local buf = s.buf
  if vim.api.nvim_get_current_buf() ~= buf then
    return false
  end
  local chunk = chunk_for(s.text, kind)
  if chunk == "" then
    chunk = s.text
  end
  local lines = vim.split(chunk, "\n", { plain = true })
  local er, ec = s.row, s.col
  if s.replace_end then
    er, ec = s.replace_end[1], s.replace_end[2]
  end
  clear_marks()
  vim.api.nvim_buf_set_text(buf, s.row, s.col, er, ec, lines)
  local new_row, new_col
  if kind == "all" and s.cursor_byte and s.cursor_byte >= 0 and s.cursor_byte <= #chunk then
    new_row, new_col = pos_after(s.row, s.col, chunk:sub(1, s.cursor_byte))
  else
    new_row, new_col = pos_after(s.row, s.col, chunk)
  end
  if vim.api.nvim_get_mode().mode:sub(1, 1) ~= "i" then
    local target_line = vim.api.nvim_buf_get_lines(buf, new_row, new_row + 1, false)[1] or ""
    new_col = math.max(0, math.min(new_col, #target_line - 1))
  end
  pcall(vim.api.nvim_win_set_cursor, 0, { new_row + 1, new_col })
  local remaining = s.text:sub(#chunk + 1)
  if remaining == "" or kind == "all" then
    state = nil
    return true
  end
  local rem_cursor = nil
  if s.cursor_byte and s.cursor_byte > #chunk then
    rem_cursor = s.cursor_byte - #chunk
  end
  state = {
    buf = buf, row = new_row, col = new_col, text = remaining, cursor = { new_row, new_col },
    cursor_byte = rem_cursor, tick = vim.api.nvim_buf_get_changedtick(buf), hidden = false,
  }
  render()
  return true
end

return M
