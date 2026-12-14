-- Pure Prompt Assembler. No I/O, no editor state: snapshot in -> prompt/params/debug_meta out.
-- Six KV-cache invariants (see README):
--   1 upstream immutability (dedupe only removes from L2)   2 fixed per-tier caps
--   3 deterministic ordering                                4 L2 frozen per scope_key (caller)
--   5 empty-fn / todo!() / idea_comment handling            6 clean BPE boundaries + debug_meta
local util = require("local_fim.util")

local M = {}

M.STOP = {
  "<|endoftext|>",
  "<|im_end|>",
  "<|fim_prefix|>",
  "<|fim_middle|>",
  "<|fim_suffix|>",
  "<|fim_pad|>",
  "<|repo_name|>",
  "<|file_sep|>",
}

M.CHAT_STOP = {
  "<|im_end|>",
  "<|endoftext|>",
  "<END>",
  "</END>",
}

local CHAT_FIM_SYS = table.concat({
  "<|im_start|>system",
  "You are a Fill-in-the-Middle code completion engine.",
  "Rules:",
  "1. Output ONLY the exact text to insert between <prefix> and <suffix>, followed by <END>.",
  "2. NEVER repeat any text from <prefix> or <suffix>. NEVER output markdown or backticks.",
  "3. If nothing needs to be inserted (block is already complete), output only <END>.<|im_end|>",
}, "\n") .. "\n"

local CHAT_FIX_SYS_SINGLE = table.concat({
  "<|im_start|>system",
  "Rewrite the broken code line to fix the compiler/syntax error.",
  "Output ONLY the repaired single line of code (preserve valid keywords like `let`), no leading indentation, no markdown, no explanation.<|im_end|>",
}, "\n") .. "\n"

local CHAT_FIX_SYS_MULTI = table.concat({
  "<|im_start|>system",
  "Rewrite the broken code block to fix the compiler/syntax error.",
  "Output ONLY the repaired code block (no markdown fences, no explanation), followed by <END>.<|im_end|>",
}, "\n") .. "\n"

local CHAT_THINK_FIM_SYS = table.concat({
  "You are a Fill-in-the-Middle code completion engine.",
  "Rules:",
  "1. Output ONLY the exact characters to insert at the cursor between <prefix> and <suffix>, followed by <END>.",
  "2. Continue directly from the very last character of <prefix> — NEVER repeat any characters or words from <prefix> or <suffix>.",
  "3. NEVER output markdown fences, backticks, or explanations.",
  "4. If nothing needs to be inserted (the block is already complete), output ONLY <END>.",
}, "\n")

local CHAT_THINK_FIX_SYS_SINGLE = table.concat({
  "Rewrite the broken code line to fix the compiler/syntax error.",
  "Output ONLY the repaired single line of code (preserve valid keywords like `let`), no leading indentation, no markdown, no explanation.",
}, "\n")

local CHAT_THINK_FIX_SYS_MULTI = table.concat({
  "Rewrite the broken code block to fix the compiler/syntax error.",
  "Output ONLY the repaired code block (no markdown fences, no explanation), followed by <END>.",
}, "\n")

local function header(path)
  return "<|file_sep|>" .. path .. "\n"
end

local function block(path, text)
  return header(path) .. util.clean_block(text) .. "\n"
end

local function cmp_item(a, b)
  if a.path ~= b.path then
    return a.path < b.path
  end
  return (a.start_line or 0) < (b.start_line or 0)
end

--- Select items in priority order under a fixed cap, then sort deterministically.
local function select_tier(items, cap, per_item_cap)
  local selected, used, dropped = {}, 0, 0
  for _, it in ipairs(items) do
    local text = util.clean_block(it.text or "")
    if per_item_cap then
      text = util.truncate_items(text, per_item_cap)
    end
    local blk = block(it.path, text)
    local toks = util.est_tokens(blk)
    if used + toks <= cap then
      selected[#selected + 1] = { path = it.path, start_line = it.start_line, text = text, keys = it.keys, key = it.key, cur = it.cur }
      used = used + toks
    else
      local remaining = cap - used - util.est_tokens(header(it.path))
      if remaining >= 64 then
        local t2 = util.truncate_items(text, remaining)
        if t2 ~= "" then
          selected[#selected + 1] = { path = it.path, start_line = it.start_line, text = t2, keys = it.keys, key = it.key, cur = it.cur }
          used = used + util.est_tokens(block(it.path, t2))
        else
          dropped = dropped + 1
        end
      else
        dropped = dropped + 1
      end
    end
  end
  return selected, dropped
end

--- Merge consecutive same-path items into single file blocks.
local function render(items)
  local out, i = {}, 1
  while i <= #items do
    local path = items[i].path
    local texts = {}
    while i <= #items and items[i].path == path do
      texts[#texts + 1] = items[i].text
      i = i + 1
    end
    out[#out + 1] = block(path, table.concat(texts, "\n\n"))
  end
  return table.concat(out)
end

--- @param snap table { repo_name, current_path, l1 = {}, l2 = {}, prefix, suffix, mode }
--- @param cfg  table { fim_order, budgets, use_l1, use_l2, n_predict_inline, n_predict_balanced, n_predict_fix, n_predict_empty, n_predict_idea, single_line_non_idea, balanced_multiline, cache_reuse }
function M.build(snap, cfg)
  local b = cfg.budgets
  local debug = { dropped = {} }

  -- L0
  local l0 = "<|repo_name|>" .. (snap.repo_name or "repo") .. "\n"

  -- L1
  local l1, l1_keys = "", {}
  if cfg.use_l1 and snap.l1 and #snap.l1 > 0 then
    local sel, dropped = select_tier(snap.l1, b.l1, b.l1_file)
    table.sort(sel, cmp_item)
    for _, it in ipairs(sel) do
      for _, k in ipairs(it.keys or {}) do
        l1_keys[k] = true
      end
    end
    l1 = render(sel)
    debug.dropped.l1 = dropped
  end

  -- L2 (dedupe against L1 only here; L1 is never modified)
  local l2 = ""
  if cfg.use_l2 and snap.l2 and #snap.l2 > 0 then
    local cur, defs = {}, {}
    for _, it in ipairs(snap.l2) do
      if it.cur then
        cur[#cur + 1] = it
      elseif not (it.key and l1_keys[it.key]) then
        defs[#defs + 1] = it
      end
    end
    local ordered = {}
    for _, it in ipairs(cur) do
      ordered[#ordered + 1] = it
    end
    for _, it in ipairs(defs) do
      ordered[#ordered + 1] = it
    end
    local sel, dropped = select_tier(ordered, b.l2, nil)
    local cur_sel, def_sel = {}, {}
    for _, it in ipairs(sel) do
      if it.cur then
        cur_sel[#cur_sel + 1] = it
      else
        def_sel[#def_sel + 1] = it
      end
    end
    table.sort(def_sel, cmp_item)
    for _, it in ipairs(def_sel) do
      cur_sel[#cur_sel + 1] = it
    end
    l2 = render(cur_sel)
    debug.dropped.l2 = dropped
  end

  -- L3 (prefix/suffix are NOT trimmed: indentation at the end of prefix is significant)
  local prefix = util.norm_nl(snap.prefix or "")
  local suffix = util.norm_nl(snap.suffix or "")
  local prompt_format = cfg.prompt_format or "qwen_fim"
  local thinking = (prompt_format == "qwen_chat") and (cfg.enable_thinking == true)
  local endpoint = "completion"
  local prompt, messages

  if prompt_format == "qwen_chat" then
    local ctx_blocks = {}
    if l1 ~= "" then
      ctx_blocks[#ctx_blocks + 1] = l1
    end
    if l2 ~= "" then
      ctx_blocks[#ctx_blocks + 1] = l2
    end
    local ctx_str = (#ctx_blocks > 0) and ("<context>\n" .. table.concat(ctx_blocks, "\n") .. "</context>\n") or ""
    local user_body
    if snap.mode == "syntax_fix" and snap.fix_meta then
      local fm = snap.fix_meta
      local err_line = (fm.messages and #fm.messages > 0) and ("Error: " .. table.concat(fm.messages, "; ") .. "\n") or ""
      user_body = ctx_str
        .. "File: " .. (snap.current_path or "untitled") .. "\n"
        .. "<before>\n" .. util.norm_nl(fm.before or "") .. "\n</before>\n"
        .. "<after>\n" .. util.norm_nl(fm.after or "") .. "\n</after>\n"
        .. err_line
        .. "Broken code:\n" .. util.norm_nl(fm.broken or "")
    else
      user_body = ctx_str
        .. "File: " .. (snap.current_path or "untitled") .. "\n"
        .. "<prefix>" .. prefix .. "</prefix>\n"
        .. "<suffix>" .. suffix .. "</suffix>"
    end
    if thinking then
      endpoint = "chat"
      local sys_msg
      if snap.mode == "syntax_fix" and snap.fix_meta then
        sys_msg = (snap.multiline_fix == true) and CHAT_THINK_FIX_SYS_MULTI or CHAT_THINK_FIX_SYS_SINGLE
      else
        sys_msg = CHAT_THINK_FIM_SYS
      end
      messages = {
        { role = "system", content = sys_msg },
        { role = "user", content = user_body },
      }
      prompt = "[system]\n" .. sys_msg .. "\n\n[user]\n" .. user_body
    else
      local sys
      if snap.mode == "syntax_fix" and snap.fix_meta then
        sys = (snap.multiline_fix == true) and CHAT_FIX_SYS_MULTI or CHAT_FIX_SYS_SINGLE
      else
        sys = CHAT_FIM_SYS
      end
      prompt = sys .. "<|im_start|>user\n" .. user_body .. "<|im_end|>\n<|im_start|>assistant\n<think></think>"
    end
  else
    local fim
    if cfg.fim_order == "spm" then
      fim = "<|fim_suffix|>" .. suffix .. "<|fim_prefix|>" .. prefix .. "<|fim_middle|>"
    else
      fim = "<|fim_prefix|>" .. prefix .. "<|fim_suffix|>" .. suffix .. "<|fim_middle|>"
    end
    local l3 = header(snap.current_path or "untitled") .. fim
    prompt = l0 .. l1 .. l2 .. l3
  end

  local single_line, balanced_multiline
  if snap.mode == "syntax_fix" then
    single_line = not (snap.multiline_fix == true)
    balanced_multiline = false
  elseif snap.mode == "idea_comment" then
    single_line = false
    balanced_multiline = false
  else
    local non_idea_cap = (cfg.single_line_non_idea == true)
    balanced_multiline = non_idea_cap and (cfg.balanced_multiline == true)
    single_line = non_idea_cap and not balanced_multiline
  end

  local n_predict
  if snap.mode == "idea_comment" then
    n_predict = cfg.n_predict_idea or 384
  elseif snap.mode == "syntax_fix" then
    n_predict = (snap.multiline_fix == true) and (cfg.n_predict_fix_multi or 256) or (cfg.n_predict_fix or 128)
  elseif balanced_multiline then
    n_predict = cfg.n_predict_balanced or 192
  elseif not single_line and snap.mode == "empty_fn_body" then
    n_predict = cfg.n_predict_empty or 320
  else
    n_predict = cfg.n_predict_inline or 64
  end

  local params
  if thinking then
    -- Do NOT pass "\n" or "<END>" in server-side `stop` when thinking is enabled:
    -- llama-server checks stop sequences inside `<think>`, which would abort before `</think>`.
    -- Single-line / balanced early-stopping runs client-side on `delta.content` via SSE instead.
    params = {
      max_tokens = n_predict + (cfg.thinking_budget or 512),
      temperature = 0.0,
      top_p = 1.0,
      repeat_penalty = 1.0,
      cache_prompt = true,
      id_slot = 0,
      reasoning_effort = cfg.reasoning_effort or "low",
    }
  else
    local stop = vim.deepcopy(prompt_format == "qwen_chat" and M.CHAT_STOP or M.STOP)
    if single_line then
      table.insert(stop, 1, "\n")
    end
    params = {
      n_predict = n_predict,
      temperature = 0.0,
      top_p = 1.0,
      repeat_penalty = 1.0,
      cache_prompt = true,
      id_slot = 0,
      stop = stop,
    }
  end
  if cfg.cache_reuse ~= nil then
    params.n_cache_reuse = cfg.cache_reuse
  end

  local est = {
    l0 = util.est_tokens(l0),
    l1 = util.est_tokens(l1),
    l2 = util.est_tokens(l2),
    l3_prefix = util.est_tokens(prefix),
    l3_suffix = util.est_tokens(suffix),
  }
  est.total = util.est_tokens(prompt)
  debug.est_tokens = est
  debug.tier_hashes = {
    l0 = util.sha(l0),
    l0_l1 = util.sha(l0 .. l1),
    l0_l1_l2 = util.sha(l0 .. l1 .. l2),
  }
  debug.mode = snap.mode
  debug.single_line = single_line
  debug.balanced_multiline = balanced_multiline
  debug.fim_order = cfg.fim_order
  debug.prompt_format = prompt_format
  debug.thinking = thinking
  debug.reasoning_effort = thinking and (cfg.reasoning_effort or "low") or nil
  debug.bytes = #prompt
  debug.tier_bytes = { l0 = #l0, l1 = #l1, l2 = #l2 }
  return { prompt = prompt, messages = messages, endpoint = endpoint, params = params, debug_meta = debug }
end

return M
