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
fim.setup({ url = "http://127.0.0.1:8099/completion", debounce_ms = 30, cursor_debounce_ms = 60, use_l1 = false, use_l2 = false })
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

-- 1. Non-idea InsertEnter requests single-line completion only -----------------------------
reply("let y = x + 1;\n    y")
vim.api.nvim_win_set_cursor(0, { 15, 4 })
vim.api.nvim_input("A")
wait(1500, function() return ghost.visible() end)
check("insert mode entered", vim.api.nvim_get_mode().mode:sub(1, 1) == "i", vim.api.nvim_get_mode().mode)
check("ghost visible after InsertEnter", ghost.visible())
local req = last_request()
check("request prompt has fim tokens", req and req.prompt:find("<|fim_prefix|>", 1, true) and req.prompt:find("<|fim_middle|>", 1, true) ~= nil)
check("request uses cache_prompt + id_slot", req and req.cache_prompt == true and req.id_slot == 0)
check("repeat_penalty 1.0", req and req.repeat_penalty == 1.0)
check("n_predict inline (single-line)", req and req.n_predict == 64, req and req.n_predict)
check("inline stop includes newline", req and req.stop and req.stop[1] == "\n", req and vim.inspect(req.stop))
check("prompt starts with repo name", req and req.prompt:sub(1, 21) == "<|repo_name|>proj\n<|f", req and req.prompt:sub(1, 30))
check("indentation kept at end of prefix", req and req.prompt:find("let x = 1;\n    <|fim_suffix|>", 1, true) ~= nil)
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

-- 6. cancellation: leaving insert mode kills the in-flight curl, response is dropped -------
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
