local config = require("local_fim.config")
local client = require("local_fim.client")
local ghost = require("local_fim.ghost")
local trigger = require("local_fim.trigger")

local M = {}

local cmp_hooked = false

local function hook_cmp()
  if cmp_hooked then
    return
  end
  local ok, cmp = pcall(require, "cmp")
  if not ok then
    return
  end
  cmp_hooked = true
  cmp.event:on("menu_opened", function()
    ghost.hide()
  end)
  cmp.event:on("menu_closed", function()
    vim.schedule(ghost.unhide)
  end)
  -- <Tab> accepts / <C-e> dismisses ONLY while our ghost text is showing; otherwise the
  -- original nvim-cmp (NvChad) mapping runs untouched.
  local k = config.options.keymaps
  local okm, mapping = pcall(function()
    return cmp.get_config().mapping or {}
  end)
  mapping = okm and mapping or {}
  local function wrap(key, action)
    if not key or key == "" then
      return
    end
    local orig = mapping[key] or mapping[vim.fn.keytrans(vim.keycode(key))] -- cmp normalizes <C-e> -> <C-E>
    local function run(mode, fallback)
      local o = orig and orig[mode]
      if o then
        o(fallback)
      else
        fallback()
      end
    end
    cmp.setup({
      mapping = {
        [key] = {
          i = function(fallback)
            if ghost.visible() and not cmp.visible() then
              action()
            else
              run("i", fallback)
            end
          end,
          s = function(fallback)
            run("s", fallback)
          end,
        },
      },
    })
  end
  wrap(k.accept_tab, function()
    ghost.accept("all")
  end)
  wrap(k.dismiss_ctrl_e, function()
    trigger.cancel()
    ghost.clear()
  end)
  cmp.__local_fim_wrapped = true
  -- nvim-cmp's own ghost text would draw over ours
  local okc, c = pcall(cmp.get_config)
  if okc and c.experimental and c.experimental.ghost_text then
    vim.notify("local-fim: nvim-cmp `experimental.ghost_text` is enabled and will overlap; disable it.", vim.log.levels.WARN)
  end
end

local function set_keymaps()
  local k = config.options.keymaps
  local function map(lhs, fn, desc)
    if lhs and lhs ~= "" then
      vim.keymap.set("i", lhs, fn, { silent = true, desc = "local-fim: " .. desc })
    end
  end
  map(k.accept, function()
    ghost.accept("all")
  end, "accept all")
  map(k.accept_word, function()
    ghost.accept("word")
  end, "accept word")
  map(k.accept_line, function()
    ghost.accept("line")
  end, "accept line")
  map(k.dismiss, function()
    trigger.cancel()
    ghost.clear()
  end, "dismiss")
  if not pcall(require, "cmp") then
    local function expr_map(lhs, action)
      if lhs and lhs ~= "" then
        vim.keymap.set("i", lhs, function()
          if ghost.visible() then
            vim.schedule(action)
            return ""
          end
          return vim.keycode(lhs)
        end, { expr = true, silent = true, desc = "local-fim" })
      end
    end
    expr_map(k.accept_tab, function()
      ghost.accept("all")
    end)
    expr_map(k.dismiss_ctrl_e, function()
      trigger.cancel()
      ghost.clear()
    end)
  end
  map(k.trigger, function()
    trigger.trigger_now()
  end, "trigger")
  if k.fix and k.fix ~= "" then
    vim.keymap.set({ "n", "i" }, k.fix, function()
      trigger.fix_now()
    end, { silent = true, desc = "local-fim: fix syntax error" })
    vim.keymap.set("x", k.fix, function()
      trigger.fix_visual()
    end, { silent = true, desc = "local-fim: fix selected syntax error" })
  end
  -- Normal-mode accept / dismiss ONLY while a fix ghost preview is visible; pass through otherwise.
  local function normal_expr_map(lhs, action, desc)
    if lhs and lhs ~= "" then
      vim.keymap.set("n", lhs, function()
        if ghost.visible() then
          vim.schedule(action)
          return ""
        end
        return vim.keycode(lhs)
      end, { expr = true, silent = true, desc = "local-fim: " .. desc })
    end
  end
  normal_expr_map(k.accept_tab, function()
    ghost.accept("all")
  end, "accept fix")
  normal_expr_map(k.accept, function()
    ghost.accept("all")
  end, "accept fix")
  normal_expr_map(k.dismiss_ctrl_e, function()
    trigger.cancel()
    ghost.clear()
  end, "dismiss fix")
  normal_expr_map(k.dismiss, function()
    trigger.cancel()
    ghost.clear()
  end, "dismiss fix")
end

local function fmt_status()
  local S = trigger.state
  local o = config.options
  local is_chat = (o.prompt_format == "qwen_chat" and o.enable_thinking == true)
  local think_str = is_chat and tostring(o.reasoning_effort or "low") or "false"
  local eff_url = client.resolve_url(o.url, is_chat)
  local lines = {
    ("local-fim: %s | url=%s | fmt=%s | thinking=%s | fim_order=%s | L1=%s L2=%s | single_line=%s balanced=%s validate=%s | idea=%s | cache_reuse=%s"):format(
      o.enabled and "ON" or "OFF", eff_url, tostring(o.prompt_format), think_str, o.fim_order, tostring(o.use_l1), tostring(o.use_l2),
      tostring(o.single_line_non_idea), tostring(o.balanced_multiline), tostring(o.syntax_validate),
      tostring(o.idea_marker), tostring(o.cache_reuse)),
  }
  if S.last_suppressed then
    local s = S.last_suppressed
    lines[#lines + 1] = ("last suppressed (%s): reason=%s at (%d,%d)"):format(s.time, s.reason, s.row, s.col)
  end
  local l = S.last
  if not l then
    lines[#lines + 1] = "no request yet"
    return lines
  end
  if l.error then
    lines[#lines + 1] = ("last request (%s) ERROR: %s"):format(l.time or "?", l.error)
    return lines
  end
  local t, m = l.timings or {}, l.debug_meta or {}
  local est = m.est_tokens or {}
  local hashes = m.tier_hashes or {}
  local pi = l.post_info or {}
  local sv = l.syntax_validation or {}
  lines[#lines + 1] = ("last (%s): mode=%s single_line=%s balanced=%s auto_closed=%s repaired=%s stop=%s stale_dropped=%s round-trip=%.0fms"):format(
    l.time, l.mode, tostring(m.single_line), tostring(m.balanced_multiline), tostring(pi.auto_closed == true),
    tostring(sv.repaired or false), tostring(l.stop), tostring(l.dropped_stale), l.took_ms or 0)
  lines[#lines + 1] = ("  cache_n=%s prompt_n=%s prompt_ms=%.1f predicted_n=%s tok/s=%.1f"):format(
    tostring(t.cache_n), tostring(t.prompt_n), t.prompt_ms or 0, tostring(t.predicted_n), t.predicted_per_second or 0)
  lines[#lines + 1] = ("  est_tokens: L0=%s L1=%s L2=%s L3pre=%s L3suf=%s total=%s"):format(
    est.l0, est.l1, est.l2, est.l3_prefix, est.l3_suffix, est.total)
  lines[#lines + 1] = ("  tier_hashes: l0=%s l0_l1=%s l0_l1_l2=%s"):format(hashes.l0, hashes.l0_l1, hashes.l0_l1_l2)
  lines[#lines + 1] = ("  anchor=%s@%s scope=%s"):format(tostring(l.anchor_kind), tostring(l.anchor_row), tostring(l.scope_key))
  if l.ctx then
    lines[#lines + 1] = ("  ctx: l1_files=%s l2_items=%s l2_complete=%s"):format(l.ctx.l1_files, l.ctx.l2_items, tostring(l.ctx.l2_complete))
  end
  return lines
end

function M.status()
  return fmt_status()
end

local function open_debug()
  local l = trigger.state.last
  if not l or not l.prompt then
    vim.notify("local-fim: nothing to show yet", vim.log.levels.INFO)
    return
  end
  vim.cmd("botright new")
  local b = vim.api.nvim_get_current_buf()
  vim.bo[b].buftype, vim.bo[b].bufhidden, vim.bo[b].swapfile = "nofile", "wipe", false
  local out = {}
  vim.list_extend(out, fmt_status())
  if l.post_info and type(l.post_info.thinking) == "string" and l.post_info.thinking ~= "" then
    local th_hdr = l.post_info.thinking_unclosed and "=== THINKING (UNCLOSED / FILTERED) ===" or "=== THINKING (FILTERED) ==="
    vim.list_extend(out, { "", th_hdr })
    vim.list_extend(out, vim.split(l.post_info.thinking, "\n", { plain = true }))
  end
  vim.list_extend(out, { "", "=== RAW COMPLETION ===" })
  vim.list_extend(out, vim.split(l.raw or "", "\n", { plain = true }))
  vim.list_extend(out, { "", "=== POST-PROCESSED ===" })
  vim.list_extend(out, vim.split(l.text or "", "\n", { plain = true }))
  vim.list_extend(out, { "", "=== PROMPT ===" })
  vim.list_extend(out, vim.split(l.prompt, "\n", { plain = true }))
  vim.api.nvim_buf_set_lines(b, 0, -1, false, out)
  vim.bo[b].modifiable = false
end

function M.toggle()
  local o = config.options
  o.enabled = not o.enabled
  if not o.enabled then
    trigger.cancel()
    ghost.clear()
  end
  vim.notify("local-fim " .. (o.enabled and "enabled" or "disabled"))
end

function M.fix(range_start, range_end)
  local mp = vim.api.nvim_get_mode().mode:sub(1, 1)
  if range_start == nil and (mp == "v" or mp == "V" or mp == "\22") then
    trigger.fix_visual()
  else
    trigger.fix_now(range_start, range_end)
  end
end

function M.setup(opts)
  config.setup(opts)
  ghost.setup_highlights()
  vim.api.nvim_create_autocmd("ColorScheme", { callback = ghost.setup_highlights })
  trigger.attach()
  set_keymaps()
  hook_cmp()
  vim.api.nvim_create_autocmd("User", { pattern = "LazyDone", callback = hook_cmp })
  vim.api.nvim_create_autocmd("InsertEnter", { once = true, callback = hook_cmp })

  pcall(vim.api.nvim_del_user_command, "LocalFimToggle")
  vim.api.nvim_create_user_command("LocalFimToggle", M.toggle, {})
  vim.api.nvim_create_user_command("LocalFimStatus", function()
    vim.notify(table.concat(fmt_status(), "\n"))
  end, {})
  vim.api.nvim_create_user_command("LocalFimDebug", open_debug, {})
  vim.api.nvim_create_user_command("LocalFimTrigger", function()
    trigger.trigger_now()
  end, {})
  pcall(vim.api.nvim_del_user_command, "LocalFimFix")
  vim.api.nvim_create_user_command("LocalFimFix", function(cmd)
    if cmd.range == 2 then
      trigger.fix_now(cmd.line1 - 1, cmd.line2 - 1)
    else
      trigger.fix_now()
    end
  end, { range = true })
end

return M
