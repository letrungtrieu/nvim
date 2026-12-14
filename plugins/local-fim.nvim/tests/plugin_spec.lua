-- Headless integration test against tests/fake_server.py (port 8099).
--   python3 tests/fake_server.py 8099 &   then
--   nvim --headless -u NONE -S tests/plugin_spec.lua
local here = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(here)

local fails, passes = 0, 0

-- Cooperative wait: yields to the main loop so nvim_input()/timers/jobs are really processed.
local function wait(ms, cond, _)
  local co = coroutine.running()
  local t0 = vim.uv.now()
  while true do
    if cond and cond() then
      return true
    end
    if vim.uv.now() - t0 >= ms then
      return cond == nil
    end
    vim.defer_fn(function()
      coroutine.resume(co)
    end, 10)
    coroutine.yield()
  end
end

local function check(name, cond, extra)
  if cond then
    passes = passes + 1
    print("PASS " .. name)
  else
    fails = fails + 1
    print("FAIL " .. name .. (extra and (" :: " .. tostring(extra)) or ""))
  end
end

local function log_count()
  local f = io.open("/tmp/lf/fake_log.jsonl")
  if not f then
    return 0
  end
  local n = 0
  for _ in f:lines() do
    n = n + 1
  end
  f:close()
  return n
end
local function last_request()
  local last
  for l in io.lines("/tmp/lf/fake_log.jsonl") do
    last = l
  end
  return last and vim.json.decode(last).body
end
local function reply(s)
  local f = io.open("/tmp/lf/fake_reply.txt", "w")
  f:write(s)
  f:close()
end

local function main()
os.remove("/tmp/lf/fake_log.jsonl")
vim.fn.mkdir("/tmp/lf/proj/src", "p")
vim.fn.writefile({ '[package]', 'name = "proj"' }, "/tmp/lf/proj/Cargo.toml")
vim.fn.writefile({
  "struct Foo { a: i32 }",
  "",
  "impl Foo {",
  "    fn get(&self) -> i32 {",
  "        self.a",
  "    }",
  "",
  "    fn double(&self) -> i32 {",
  "        todo!()",
  "    }",
  "}",
  "",
  "fn main() {",
  "    let x = 1;",
  "    ",
  "}",
}, "/tmp/lf/proj/src/main.rs")

vim.o.swapfile = false
local fim = require("local_fim")
fim.setup({
  url = "http://127.0.0.1:8099/completion",
  debounce_ms = 30,
  cursor_debounce_ms = 60,
  use_l1 = false,
  use_l2 = false,
  balanced_max_lines = 4,
  filetypes = { rust = true, go = true, lua = true },
})
local ghost = require("local_fim.ghost")
local trigger = require("local_fim.trigger")

vim.cmd("edit /tmp/lf/proj/src/main.rs")
vim.bo.filetype = "rust"
vim.bo.commentstring = "// %s"
local buf = vim.api.nvim_get_current_buf()
local ns = vim.api.nvim_create_namespace("local_fim_ghost")
local function marks()
  return vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })
end

-- 1. Non-idea balanced_multiline streams SSE and early-stops at 1 line when balanced -------
reply("    let y = x + 1;\n    y")
vim.api.nvim_win_set_cursor(0, { 15, 4 })
vim.api.nvim_input("A")
wait(1500, function() return ghost.visible() end)
check("insert mode entered", vim.api.nvim_get_mode().mode:sub(1, 1) == "i", vim.api.nvim_get_mode().mode)
check("ghost visible after InsertEnter", ghost.visible())
local req = last_request()
check("request prompt has fim tokens", req and req.prompt:find("<|fim_prefix|>", 1, true) and req.prompt:find("<|fim_middle|>", 1, true) ~= nil)
check("request uses cache_prompt + id_slot", req and req.cache_prompt == true and req.id_slot == 0)
check("repeat_penalty 1.0", req and req.repeat_penalty == 1.0)
check("n_predict balanced (192)", req and req.n_predict == 192, req and req.n_predict)
check("balanced inline uses SSE stream", req and req.stream == true, req and req.stream)
check("balanced inline omits newline stop", req and req.stop and req.stop[1] ~= "\n", req and vim.inspect(req.stop))
check("balanced inline early-stopped on balanced_newline", trigger.state.last and trigger.state.last.stop == "balanced_newline", trigger.state.last and trigger.state.last.stop)
check("prompt starts with repo name", req and req.prompt:sub(1, 21) == "<|repo_name|>proj\n<|f", req and req.prompt:sub(1, 30))
check("blank inline line uses clean line-boundary FIM (no trailing spaces)", req and req.prompt:find("let x = 1;\n<|fim_suffix|>}\n", 1, true) ~= nil, req and req.prompt:sub(-80))
local ms = marks()
check("single-line extmark (virt_text only, no virt_lines)", #ms >= 1 and ms[1][4].virt_text ~= nil and ms[1][4].virt_lines == nil)

-- 2. typed-through consumes ghost without a new request ------------------------------------
local n0 = log_count()
local g = ghost.get()
check("ghost text trimmed to current line", g.text == "let y = x + 1;", g.text)
vim.api.nvim_input("le")
wait(300)
check("typed-through keeps ghost", ghost.visible() and ghost.get().text == "t y = x + 1;", ghost.get() and ghost.get().text)
check("typed-through sends no request", log_count() == n0, log_count() .. " vs " .. n0)

-- 3. typing something else cancels + re-requests -------------------------------------------
reply(" = 2;\n")
vim.api.nvim_input("zz")
wait(60, function() return false end)
check("ghost cleared on divergence", not ghost.visible())
wait(1000, function() return ghost.visible() end, 20)
check("new ghost after debounce", ghost.visible())

-- 4. //@ idea workflow: suppress on //@, //, /; fire multiline after deleting / ------------
reply("alpha beta\n    gamma")
vim.api.nvim_input("<Esc>")
wait(50, function() return false end)
check("InsertLeave clears ghost", not ghost.visible())
vim.api.nvim_buf_set_lines(buf, 14, 15, false, { "    //@ build alpha and gamma", "    // " })
local n_before = log_count()
vim.api.nvim_win_set_cursor(0, { 15, 29 })
vim.api.nvim_input("A")
wait(200)
check("no request while cursor on //@ line", log_count() == n_before, log_count() .. " vs " .. n_before)
vim.api.nvim_input("<Esc>")
wait(50)
vim.api.nvim_win_set_cursor(0, { 16, 7 })
vim.api.nvim_input("A")
wait(200)
check("no request on auto-inserted // line", log_count() == n_before, log_count() .. " vs " .. n_before)
-- delete trailing space and second slash -> line is `    /`
vim.api.nvim_input("<BS><BS>")
wait(200)
check("no request on partial / prefix", log_count() == n_before, log_count() .. " vs " .. n_before)
-- delete final slash -> line is `    ` -> triggers idea_comment!
vim.api.nvim_input("<BS>")
wait(1500, function() return ghost.visible() end)
check("idea ghost visible after clearing /", ghost.visible())
req = last_request()
check("idea request uses n_predict_idea 384", req and req.n_predict == 384, req and req.n_predict)
check("idea request allows multiline (no newline stop)", req and req.stop and req.stop[1] ~= "\n")
check("idea prompt rewrites //@ to // Implement:", req and req.prompt:find("// Implement: build alpha and gamma", 1, true) ~= nil)
ms = marks()
check("idea extmark renders multiline (virt_text + virt_lines)", #ms >= 1 and ms[1][4].virt_text ~= nil and ms[1][4].virt_lines ~= nil)
-- accept word / line / all on multiline idea ghost
ghost.accept("word")
local line = vim.api.nvim_buf_get_lines(buf, 15, 16, false)[1]
check("accept word inserts first word", line == "    alpha", line)
check("remaining ghost kept", ghost.visible() and ghost.get().text == " beta\n    gamma", ghost.get() and ghost.get().text)
ghost.accept("line")
line = vim.api.nvim_buf_get_lines(buf, 15, 16, false)[1]
check("accept line inserts rest of line", line == "    alpha beta", line)
ghost.accept("all")
local all = vim.api.nvim_buf_get_lines(buf, 15, 17, false)
check("accept all inserts remaining", all[2] == "    gamma", vim.inspect(all))

-- 5. todo!() body: prefix keeps indentation, suffix has no todo!, accept replaces placeholder
reply("self.a * 2")
vim.api.nvim_input("<Esc>")
wait(50)
vim.api.nvim_win_set_cursor(0, { 9, 10 })
vim.api.nvim_input("a")
wait(1500, function() return ghost.visible() end)
req = last_request()
check("todo: ghost visible", ghost.visible())
check("todo: prefix ends with indentation (no trim)", req and req.prompt:find("fn double(&self) -> i32 {\n        <|fim_suffix|>", 1, true) ~= nil, req and req.prompt:sub(-120))
check("todo: suffix has no todo!()", req and not req.prompt:find("todo!", 1, true))
check("todo: anchored at impl start", req and req.prompt:find("impl Foo {\n    fn get", 1, true) ~= nil)
ghost.accept("all")
local l9 = vim.api.nvim_buf_get_lines(buf, 8, 9, false)[1]
check("todo: accept replaces placeholder", l9 == "        self.a * 2", l9)
vim.api.nvim_input("<Esc>")
wait(50)

-- 6. Balanced multiline expands Go `func` through closing `}` and stops before next func ---
vim.fn.writefile({
  "package math",
  "",
  "func ",
}, "/tmp/lf/proj/main.go")
vim.cmd("edit /tmp/lf/proj/main.go")
vim.bo.filetype = "go"
vim.bo.commentstring = "// %s"
vim.bo.expandtab = false
vim.bo.tabstop = 4
vim.bo.shiftwidth = 4
local gobuf = vim.api.nvim_get_current_buf()
reply("Add(a, b int) int {\n\treturn a + b\n}\n\nfunc Sub(a, b int) int {\n\treturn a - b\n}")
vim.api.nvim_win_set_cursor(0, { 3, 5 })
vim.api.nvim_input("A")
wait(1500, function() return ghost.visible() end)
check("go func ghost visible", ghost.visible())
check("go func includes closing brace and drops second func", ghost.get() and ghost.get().text == "Add(a, b int) int {\n\treturn a + b\n}", ghost.get() and ghost.get().text)
check("go func early-stopped cleanly", trigger.state.last and trigger.state.last.stop == "balanced_newline", trigger.state.last and trigger.state.last.stop)
ghost.accept("all")
local go_lines = vim.api.nvim_buf_get_lines(gobuf, 2, 5, false)
check("go func accept inserts full balanced fn", vim.deep_equal(go_lines, { "func Add(a, b int) int {", "\treturn a + b", "}" }), vim.inspect(go_lines))
vim.api.nvim_input("<Esc>")
wait(50)

-- 7. Unclosed long block hits balanced_max_lines -> Option 1 auto_close + smart cursor -----
vim.api.nvim_buf_set_lines(gobuf, 0, -1, false, { "package math", "", "func " })
reply("Big(x int) int {\n\ta := x + 1\n\tb := a * 2\n\tc := b + 3\n\td := c + 4\n\treturn d\n}")
vim.api.nvim_win_set_cursor(0, { 3, 5 })
vim.api.nvim_input("A")
wait(1500, function() return ghost.visible() end)
check("long unclosed func falls back to auto_close scaffold", ghost.get() and ghost.get().text == "Big(x int) int {\n\t\n}", ghost.get() and ghost.get().text)
check("long unclosed func stopped at max_lines", trigger.state.last and trigger.state.last.stop == "max_lines", trigger.state.last and trigger.state.last.stop)
ghost.accept("all")
local ac_lines = vim.api.nvim_buf_get_lines(gobuf, 2, 5, false)
local ac_cur = vim.api.nvim_win_get_cursor(0)
check("auto_close inserted 3-line block", vim.deep_equal(ac_lines, { "func Big(x int) int {", "\t", "}" }), vim.inspect(ac_lines))
check("auto_close placed cursor inside indented body", ac_cur[1] == 4 and ac_cur[2] == 1, vim.inspect(ac_cur))
vim.api.nvim_input("<Esc>")
wait(50)

-- 8. Normal-mode `<M-f>` / fix_now() detects TS syntax error, previews diff, accepts fix ---
vim.cmd("buffer " .. buf)
vim.api.nvim_buf_set_lines(buf, 12, 16, false, {
  "fn main() {",
  "    let x = 1;",
  "    let y = foo(1, 2;",
  "}",
})
reply("let y = foo(1, 2);")
vim.api.nvim_win_set_cursor(0, { 15, 10 })
trigger.fix_now()
wait(1500, function() return ghost.visible() end)
check("normal-mode fix_now shows ghost", ghost.visible())
req = last_request()
check("fix_now uses Mask-and-Infill comment hint", req and req.prompt:find("// Fix error (missing `)`): let y = foo(1, 2;", 1, true) ~= nil, req and req.prompt:sub(-140))
check("fix_now uses non-streaming single-line stop", req and req.stream ~= true and req.stop and req.stop[1] == "\n")
local fms = marks()
local has_strike, has_arrow = false, false
for _, m in ipairs(fms) do
  if m[4].hl_group == "LocalFimReplaced" then has_strike = true end
  if m[4].virt_text and m[4].virt_text[1][1]:find("→ let y = foo(1, 2);", 1, true) then has_arrow = true end
end
check("fix_now renders strikethrough + arrow preview", has_strike and has_arrow, vim.inspect(fms))
ghost.accept("all")
local fixed_line = vim.api.nvim_buf_get_lines(buf, 14, 15, false)[1]
check("normal-mode accept replaces broken line", fixed_line == "    let y = foo(1, 2);", fixed_line)

-- 9. Normal-mode CursorMoved dismisses fix ghost cleanly -----------------------------------
vim.api.nvim_buf_set_lines(buf, 14, 15, false, { "    let y = foo(1, 2;" })
reply("let y = foo(1, 2);")
vim.api.nvim_win_set_cursor(0, { 15, 10 })
trigger.fix_now()
wait(1500, function() return ghost.visible() end)
check("fix ghost visible before normal move", ghost.visible())
vim.api.nvim_input("k")
wait(100)
check("normal CursorMoved dismisses fix ghost", not ghost.visible())

-- 10. Visual-range multiline fix renders virt_lines diff preview and replaces all lines ----
vim.api.nvim_buf_set_lines(buf, 12, 16, false, {
  "fn main() {",
  "    let x = compute(",
  "        1,",
  "        2;",
  "}",
})
reply("let x = compute(\n        1,\n        2,\n    );")
vim.api.nvim_win_set_cursor(0, { 14, 4 })
trigger.fix_now(13, 15)
wait(1500, function() return ghost.visible() end)
check("multiline fix_now shows ghost", ghost.visible())
req = last_request()
check("multiline fix uses /* */ block comment hint", req and req.prompt:find("/* Fix error", 1, true) ~= nil, req and req.prompt:sub(-160))
check("multiline fix omits newline stop", req and req.stop and req.stop[1] ~= "\n")
local mms = marks()
local m_strike, m_vlines = false, false
for _, m in ipairs(mms) do
  if m[4].hl_group == "LocalFimReplaced" and m[4].end_row == 15 then m_strike = true end
  if m[4].virt_lines and m[4].virt_lines[1][1][1]:find("→ let x = compute(", 1, true) then m_vlines = true end
end
check("multiline fix renders multiline strikethrough + virt_lines preview", m_strike and m_vlines, vim.inspect(mms))
ghost.accept("all")
local m_fixed = vim.api.nvim_buf_get_lines(buf, 13, 17, false)
check("multiline fix accept replaces entire selection", vim.deep_equal(m_fixed, {
  "    let x = compute(",
  "        1,",
  "        2,",
  "    );",
}), vim.inspect(m_fixed))

-- 11. Normal FIM Treesitter micro-repair adds missing `;` in Rust --------------------------
vim.api.nvim_buf_set_lines(buf, 12, 18, false, {
  "fn main() {",
  "    let x = 1;",
  "    ",
  "}",
})
reply("    let z = x + 1\n    z")
vim.api.nvim_win_set_cursor(0, { 15, 4 })
vim.api.nvim_input("A")
wait(1500, function() return ghost.visible() end)
check("micro-repair fixed missing ; in rust completion", ghost.get() and ghost.get().text == "let z = x + 1;", ghost.get() and ghost.get().text)
check("micro-repair recorded repaired token", trigger.state.last and trigger.state.last.syntax_validation and trigger.state.last.syntax_validation.repaired == ";")
vim.api.nvim_input("<Esc>")
wait(50)

-- 12. Open-buffer L1 includes declarations from another open buffer (cross-file context) ----
vim.fn.writefile({
  "pub fn add_pair(a: u32, b: u32) -> u32 {",
  "    a + b",
  "}",
}, "/tmp/lf/proj/src/math.rs")
vim.cmd("edit /tmp/lf/proj/src/math.rs")
vim.bo.filetype = "rust"
vim.cmd("buffer " .. buf)
require("local_fim.config").options.use_l1 = true
require("local_fim.lsp_context").invalidate_l1()
vim.api.nvim_buf_set_lines(buf, 12, 16, false, {
  "fn main() {",
  "    let x = add_pair(",
  "}",
})
reply("1, 2);")
vim.api.nvim_win_set_cursor(0, { 14, 21 })
vim.api.nvim_input("A")
wait(1500, function() return ghost.visible() end)
req = last_request()
check("open-buffer L1 includes add_pair from math.rs", req and req.prompt:find("pub fn add_pair(a: u32, b: u32) -> u32 { ... }", 1, true) ~= nil, req and req.prompt:sub(1, 200))
vim.api.nvim_input("<Esc>")
wait(50)
require("local_fim.config").options.use_l1 = false

-- 13. Clean line-boundary FIM: model dedenting to close block stops stream immediately -----
vim.api.nvim_buf_set_lines(buf, 12, 16, false, {
  "fn main() {",
  "    assert_eq!(meta.width, 100);",
  "    assert_eq!(meta.height, 100);",
  "    ",
  "}",
})
reply("}\n\nfn next_fn() {\n    1\n}\n")
trigger.state.last = nil
vim.api.nvim_win_set_cursor(0, { 16, 4 })
vim.api.nvim_input("A")
wait(1500, function() return trigger.state.last ~= nil end)
check("dedented block-close shows no ghost", not ghost.visible())
check("dedented block-close early-stopped SSE stream", trigger.state.last and trigger.state.last.stop == "dedented_stop", trigger.state.last and trigger.state.last.stop)
vim.api.nvim_input("<Esc>")
wait(50)

-- 14. Qwen4 thinking mode (/v1/chat/completions): filter reasoning before ghost & apply ----
local cfg_opts = require("local_fim.config").options
cfg_opts.prompt_format = "qwen_chat"
cfg_opts.enable_thinking = true
cfg_opts.reasoning_effort = "low"

-- 14a. Native separated reasoning_content (with newlines/braces inside thought) + balanced SSE cut
vim.cmd("buffer " .. buf)
vim.api.nvim_buf_set_lines(buf, 12, 17, false, {
  "fn main() {",
  "    let s = calc_",
  "    println!(\"{}\", s);",
  "}",
})
reply("REASON:::Step 1: check suffix }\nStep 2: call calc_score\n:::CONTENT:::score(uid, w, true);\nlet extra = 1;\n")
trigger.state.last = nil
vim.api.nvim_win_set_cursor(0, { 14, 17 })
vim.api.nvim_input("A")
wait(1500, function() return ghost.visible() end)
check("thinking separated: ghost visible", ghost.visible())
check("thinking separated: ghost has only filtered code", ghost.get() and ghost.get().text == "score(uid, w, true);", ghost.get() and ghost.get().text)
check("thinking separated: reasoning recorded for debug", trigger.state.last and trigger.state.last.post_info and trigger.state.last.post_info.thinking:find("Step 1", 1, true) ~= nil)
local chat_log = vim.fn.readfile("/tmp/lf/fake_log.jsonl")
local last_chat_entry = vim.json.decode(chat_log[#chat_log])
check("thinking separated: hits /v1/chat/completions", last_chat_entry.path == "/v1/chat/completions", last_chat_entry.path)
check("thinking separated: sends reasoning_effort=low", last_chat_entry.body.reasoning_effort == "low", last_chat_entry.body.reasoning_effort)
vim.api.nvim_input("<Tab>")
wait(80)
check("thinking separated: accepted buffer contains no thinking", vim.api.nvim_buf_get_lines(buf, 13, 14, false)[1] == "    let s = calc_score(uid, w, true);", vim.api.nvim_buf_get_lines(buf, 13, 14, false)[1])
vim.api.nvim_input("<Esc>")
wait(50)

-- 14b. Defense-in-depth: inline <think>...</think> inside delta.content is stripped cleanly
vim.api.nvim_buf_set_lines(buf, 13, 14, false, { "    let s = calc_" })
reply("<think>\nnewline inside think\n}\n</think>\nscore(uid, w, false);\nlet unused = 2;\n")
vim.api.nvim_win_set_cursor(0, { 14, 17 })
vim.api.nvim_input("A")
wait(1500, function() return ghost.visible() end)
check("thinking inline tag: ghost has only code", ghost.get() and ghost.get().text == "score(uid, w, false);", ghost.get() and ghost.get().text)
vim.api.nvim_input("<Esc>")
wait(50)

-- 14c. Unclosed / truncated thinking never leaks into ghost text or buffer
vim.api.nvim_buf_set_lines(buf, 13, 14, false, { "    let s = calc_" })
reply("REASON:::still thinking when max_tokens ran out...")
trigger.state.last = nil
vim.api.nvim_win_set_cursor(0, { 14, 17 })
vim.api.nvim_input("A")
wait(1500, function() return trigger.state.last ~= nil end)
check("thinking truncated: no ghost leaked", not ghost.visible())
check("thinking truncated: marked unclosed", trigger.state.last and trigger.state.last.post_info and trigger.state.last.post_info.thinking_unclosed == true)
vim.api.nvim_input("<Esc>")
wait(50)

-- 14d. Single-line <M-f> fix with thinking ON streams SSE and stops on first content newline
vim.api.nvim_buf_set_lines(buf, 12, 16, false, {
  "fn main() {",
  "    let status = 1;",
  "    status = 2;",
  "}",
})
reply("REASON:::Error E0384\nMake status mutable.\n:::CONTENT:::let mut status = 1;\nextra_line();")
trigger.state.last = nil
vim.api.nvim_win_set_cursor(0, { 14, 4 })
vim.api.nvim_input("<M-f>")
wait(1500, function() return ghost.visible() end)
check("thinking fix: ghost visible", ghost.visible())
check("thinking fix: single-line filtered code", ghost.get() and ghost.get().text == "let mut status = 1;", ghost.get() and ghost.get().text)
vim.api.nvim_input("<Tab>")
wait(80)
check("thinking fix: applied cleanly without reasoning", vim.api.nvim_buf_get_lines(buf, 13, 14, false)[1] == "    let mut status = 1;", vim.api.nvim_buf_get_lines(buf, 13, 14, false)[1])

cfg_opts.prompt_format = "qwen_fim"
cfg_opts.enable_thinking = false

-- 15. cancellation: leaving insert mode kills the in-flight curl, response is dropped ------
vim.cmd("buffer " .. buf)
vim.api.nvim_buf_set_lines(buf, 14, 17, false, { "    " })
vim.api.nvim_win_set_cursor(0, { 15, 4 })
vim.api.nvim_input("A")
wait(150) -- request fired (debounce 60ms) and is inside the fake server delay
vim.api.nvim_input("<Esc>")
wait(400)
check("no ghost after InsertLeave during request", not ghost.visible())
check("request handle killed", trigger.state.req == nil)

vim.print(fails == 0 and "ALL OK" or ("FAILURES: " .. fails))
print(("passes=%d fails=%d"):format(passes, fails))
vim.cmd("qa!")
end

local co = coroutine.create(function()
  local ok, err = pcall(main)
  if not ok then
    print('SPEC ERROR: ' .. tostring(err))
    vim.cmd('cq')
  end
end)
vim.schedule(function()
  coroutine.resume(co)
end)
