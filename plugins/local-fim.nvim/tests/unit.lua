-- nvim --headless -u NONE -l tests/unit.lua
local here = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(here)
local post = require("local_fim.postprocess")
local delim = require("local_fim.delim")
local syntax = require("local_fim.syntax")
local builder = require("local_fim.builder")
local comment = require("local_fim.comment")
local ts = require("local_fim.treesitter")
local l3 = require("local_fim.l3")
local sk = require("local_fim.skeleton")
local lsp_context = require("local_fim.lsp_context")
local defaults = require("local_fim.config").defaults

local fails, passes = 0, 0
local function eq(name, got, want)
  if vim.deep_equal(got, want) then
    passes = passes + 1
  else
    fails = fails + 1
    print(("FAIL %s\n  got : %s\n  want: %s"):format(name, vim.inspect(got), vim.inspect(want)))
  end
end

-- postprocess ------------------------------------------------------------------------------
eq("stop token", post.cut_stops("abc<|endoftext|>def"), "abc")
eq("stop token file_sep", post.cut_stops("x\n<|file_sep|>y"), "x\n")
eq("brace cut", post.run("let a = 1;\n    a\n}\n\nfn other() {}", { mode = "empty_fn_body", suffix = "\n}\n" }), "let a = 1;\n    a")
eq("brace in string", post.run('let s = "}";\n    s\n}', { mode = "empty_fn_body", suffix = "\n}\n" }), 'let s = "}";\n    s')
eq("brace in comment", post.run("// }\n    /* } */ 1\n}", { mode = "empty_fn_body", suffix = "\n}\n" }), "// }\n    /* } */ 1")
eq("nested blocks", post.run("if x {\n        y\n    }\n    z\n}", { mode = "empty_fn_body", suffix = "\n}\n" }), "if x {\n        y\n    }\n    z")
eq("char literal brace", post.run("let c = '}';\n    c\n}", { mode = "empty_fn_body", suffix = "\n}\n" }), "let c = '}';\n    c")
eq("lifetime not char", post.run("fn f<'a>(x: &'a str) {}\n    1\n}", { mode = "empty_fn_body", suffix = "\n}\n" }), "fn f<'a>(x: &'a str) {}\n    1")
eq("raw string", post.run('let s = r#"}"#;\n    s\n}', { mode = "empty_fn_body", suffix = "\n}\n" }), 'let s = r#"}"#;\n    s')
eq("no closing brace kept", post.run("a;\n    b;", { mode = "empty_fn_body", suffix = "\n}\n" }), "a;\n    b;")
eq("single line cut", post.run("let a = 1;\n    let b = 2;", { mode = "inline", suffix = "\n}\n", single_line = true }), "let a = 1;")
eq("idea strips duplicate leading indent newline", post.run("\n    let a = 1;\n    a\n}", { mode = "idea_comment", suffix = "\n}\n", inside_fn = true, line_indent = "    " }), "let a = 1;\n    a")
eq("dedupe last line", post.dedupe_suffix("foo();\n}", "\n}\n"), "foo();")
eq("dedupe two lines", post.dedupe_suffix("a;\n    }\n}", "    }\n}\n"), "a;")
eq("dedupe chars", post.dedupe_suffix("x + 1)", ")\n"), "x + 1")
eq("no false dedupe", post.dedupe_suffix("foo(a)", "\n}"), "foo(a)")

-- delim & balanced_multiline (Option 2 + Option 1 fallback) ---------------------------------
eq("delim balanced single line", delim.check_balanced_cut("let a = 1;\nlet b = 2;", { lang = "rust" }).cut, 10)
eq("delim balanced single line reason", delim.check_balanced_cut("let a = 1;\nlet b = 2;", { lang = "rust" }).reason, "balanced_newline")

local go_fn = "Add(a, b int) int {\n\treturn a + b\n}\n\nfunc Sub(a, b int) int {\n\treturn a - b\n}"
local go_bc = delim.check_balanced_cut(go_fn, { lang = "go" })
eq("go func expands through closing brace", go_bc.stop and go_bc.balanced, true)
eq("go func cuts before next func", go_fn:sub(1, go_bc.cut), "Add(a, b int) int {\n\treturn a + b\n}")

local go_if_else = "if err != nil {\n\treturn err\n} else {\n\tlog(v)\n}\nnext()"
local go_ie = delim.check_balanced_cut(go_if_else, { lang = "go" })
eq("go if-else keeps else branch", go_if_else:sub(1, go_ie.cut), "if err != nil {\n\treturn err\n} else {\n\tlog(v)\n}")

local go_call = "fmt.Printf(\n\t\"%s\",\n\tname,\n)\nnext()"
local go_cb = delim.check_balanced_cut(go_call, { lang = "go" })
eq("go multiline call stops after )", go_call:sub(1, go_cb.cut), "fmt.Printf(\n\t\"%s\",\n\tname,\n)")

local rust_fn = "fn f<'a>(s: &'a str) -> &'a str {\n    let c = '}';\n    let q = '\\'';\n    let r = r#\"}\"#;\n    s\n}\nfn g() {}"
local rust_bc = delim.check_balanced_cut(rust_fn, { lang = "rust" })
eq("rust lifetime/char/raw-str ignored", rust_fn:sub(1, rust_bc.cut), "fn f<'a>(s: &'a str) -> &'a str {\n    let c = '}';\n    let q = '\\'';\n    let r = r#\"}\"#;\n    s\n}")

local ts_tpl = "const s = `hi ${foo(\n  1\n)}\nbye`;\nnext()"
local ts_bc = delim.check_balanced_cut(ts_tpl, { lang = "typescript" })
eq("ts template literal with nested ${}", ts_tpl:sub(1, ts_bc.cut), "const s = `hi ${foo(\n  1\n)}\nbye`;")

local lua_fn = "main()\n  print(\"end\")\n  local x = t.end\nend\n\nmain()"
local lua_bc = delim.check_balanced_cut(lua_fn, { lang = "lua", initial_stack = { "end" } })
eq("lua function..end stops before next stmt", lua_fn:sub(1, lua_bc.cut), "main()\n  print(\"end\")\n  local x = t.end\nend")

local lua_for = "for i = 1, 3 do\n  print(i)\nend\nnext()"
local lua_fbc = delim.check_balanced_cut(lua_for, { lang = "lua" })
eq("lua for..do..end not double-counted", lua_for:sub(1, lua_fbc.cut), "for i = 1, 3 do\n  print(i)\nend")

local lua_stream_ident = "if a then\n  local end"
local lua_sbc = delim.check_balanced_cut(lua_stream_ident, { lang = "lua", streaming = true })
eq("lua streaming does not early-stop on partial end_time", lua_sbc.stop, false)

local py_dict = "{\n    \"a\": 1, # }\n    \"b\": [1, 2],\n}\nx = 1"
local py_bc = delim.check_balanced_cut(py_dict, { lang = "python" })
eq("python dict ignores # comment brace", py_dict:sub(1, py_bc.cut), "{\n    \"a\": 1, # }\n    \"b\": [1, 2],\n}")

local underflow_fn = "if x {\n    return 1;\n}}"
local uf_bc = delim.check_balanced_cut(underflow_fn, { lang = "rust" })
eq("underflow on line > 1 cuts extra outer }", underflow_fn:sub(1, uf_bc.cut), "if x {\n    return 1;\n}")
eq("underflow reason", uf_bc.reason, "unmatched_closer")

-- delim.initial_stack: suffix & buffer balance cancellation
eq("initial_stack empty when line balanced", delim.initial_stack({ lang = "go", line_prefix = "func ", suffix_line = "", buf_text = "func \n" }), {})
eq("initial_stack open brace at EOF", delim.initial_stack({ lang = "go", line_prefix = "func Add() {", suffix_line = "", buf_text = "func Add() {\n" }), { "}" })
eq("initial_stack canceled by autopairs on same line", delim.initial_stack({ lang = "go", line_prefix = "foo(", suffix_line = ")", buf_text = "foo()\n" }), {})
eq("initial_stack canceled when editing existing fn", delim.initial_stack({
  lang = "go",
  line_prefix = "func Add() {",
  suffix_line = "",
  buf_text = "func Add() {\n\treturn\n}\n",
}), {})
eq("initial_stack kept for nested unclosed if inside fn", delim.initial_stack({
  lang = "go",
  line_prefix = "\tif cond {",
  suffix_line = "",
  buf_text = "func main() {\n\tif cond {\n}\n",
}), { "}" })
eq("initial_stack keeps inner open when only outer closed on line", delim.initial_stack({
  lang = "go",
  line_prefix = "foo(bar(",
  suffix_line = ")",
  buf_text = "foo(bar()\n",
}), { ")" })

-- delim.auto_close (Option 1 fallback) + postprocess balanced_multiline
local ac_text, ac_cur = delim.auto_close("Add(a, b int) int {\n\tstep1()\n\tstep2()", {
  lang = "go", line_prefix = "\tfunc ", indent_step = "\t",
})
eq("auto_close block scaffold", ac_text, "Add(a, b int) int {\n\t\t\n\t}")
eq("auto_close cursor inside body", ac_cur, #"Add(a, b int) int {\n\t\t")

local ac_call, ac_call_cur = delim.auto_close("foo(a, b", { lang = "rust", line_prefix = "    ", indent_step = "    " })
eq("auto_close inline paren", ac_call, "foo(a, b)")
eq("auto_close inline paren cursor before )", ac_call_cur, #"foo(a, b")

local ac_nested, ac_nested_cur = delim.auto_close("foo(bar({", { lang = "typescript", line_prefix = "  ", indent_step = "  " })
eq("auto_close nested parens + brace", ac_nested, "foo(bar({\n    \n  }))")
eq("auto_close nested cursor inside brace", ac_nested_cur, #"foo(bar({\n    ")

local ac_lua, ac_lua_cur = delim.auto_close("function big(x)\n  local a = 1", { lang = "lua", line_prefix = "  local ", indent_step = "  " })
eq("auto_close lua function..end", ac_lua, "function big(x)\n    \n  end")
eq("auto_close lua cursor inside body", ac_lua_cur, #"function big(x)\n    ")

-- postprocess.run balanced_multiline & balance-safe dedupe_suffix
local bm_out, bm_info = post.run(go_fn, {
  mode = "inline", suffix = "\n", balanced_multiline = true, lang = "go", initial_stack = {},
})
eq("post balanced_multiline keeps complete go func", bm_out, "Add(a, b int) int {\n\treturn a + b\n}")
eq("post balanced_multiline not auto_closed", bm_info.auto_closed, nil)

local bm_open, _ = post.run("\n\treturn a + b\n}\n\nfunc Other() {}", {
  mode = "inline", suffix = "\n", balanced_multiline = true, lang = "go", initial_stack = { "}" }, line_prefix = "func Add(a, b int) int {",
})
eq("post balanced_multiline completes from open brace", bm_open, "\n\treturn a + b\n}")

local bm_long, bm_long_info = post.run("Big() {\n\ta()\n\tb()\n\tc()\n\td()\n", {
  mode = "inline", suffix = "\n", balanced_multiline = true, balanced_max_lines = 3, balanced_auto_close = true,
  lang = "go", initial_stack = {}, line_prefix = "func ", indent_step = "\t",
})
eq("post balanced_multiline max_lines triggers auto_close", bm_long, "Big() {\n\t\n}")
eq("post balanced_multiline auto_closed flag", bm_long_info.auto_closed, true)
eq("post balanced_multiline auto_close cursor_byte", bm_long_info.cursor_byte, #"Big() {\n\t")

local bm_dedupe_safe, _ = post.run("if x {\n    a()\n}", {
  mode = "inline", suffix = "\n}\n", balanced_multiline = true, lang = "go", initial_stack = {},
})
eq("balance-safe dedupe keeps closing } of self-opened block", bm_dedupe_safe, "if x {\n    a()\n}")

local bm_dedupe_nested_paren, _ = post.run("1, 2)", {
  mode = "inline", suffix = ")\n", balanced_multiline = true, lang = "go", initial_stack = { ")" },
})
eq("balance-safe dedupe keeps needed ) in foo(bar(|)", bm_dedupe_nested_paren, "1, 2)")

local bm_dedupe_surplus_paren, _ = post.run("1, 2))", {
  mode = "inline", suffix = "))\n", balanced_multiline = true, lang = "go", initial_stack = { ")" },
})
eq("balance-safe dedupe strips only surplus ) in foo(bar(|))", bm_dedupe_surplus_paren, "1, 2)")

-- syntax detection, Mask-and-Infill collect_fix & Treesitter post_validate ------------------
local broken_rs = [[
fn foo(a: i32, b: i32) -> i32 { a + b }
fn main() {
    let x = foo(1, 2;
}
]]
local b_rs_ctx = ts.new(broken_rs, "rust")
if b_rs_ctx then
  local insp = syntax.inspect(nil, b_rs_ctx, 2, "rust")
  eq("syntax.inspect detects TS error on broken rust line", insp.has_error, true)
  eq("syntax.inspect captures missing ) message", insp.messages[1], "missing `)`")

  local fix_r = l3.collect_fix(b_rs_ctx, 2, 10, "src/main.rs", defaults.budgets, { comment_spec = comment.spec("// %s", "rust", "@"), diag = insp })
  eq("collect_fix mode", fix_r.mode, "syntax_fix")
  eq("collect_fix cut after indent", fix_r.cut, { 2, 4 })
  eq("collect_fix rest at end of line", fix_r.rest, { 2, 21 })
  eq("collect_fix masks broken line with comment hint", fix_r.prefix:find("// Fix error (missing `)`): let x = foo(1, 2;\n    ", 1, true) ~= nil, true)

  local fix_out = builder.build({ repo_name = "r", current_path = "src/main.rs", prefix = fix_r.prefix, suffix = fix_r.suffix, mode = "syntax_fix", l1 = {}, l2 = {} }, defaults)
  eq("builder syntax_fix stops at newline", fix_out.params.stop[1], "\n")
  eq("builder syntax_fix n_predict_fix", fix_out.params.n_predict, 128)
  eq("builder syntax_fix balanced_multiline false", fix_out.debug_meta.balanced_multiline, false)

  local fix_post = post.run("    let x = foo(1, 2);\n    let y = 1;", { mode = "syntax_fix", suffix = fix_r.suffix, line_indent = "    ", lang = "rust" })
  eq("post syntax_fix strips dup indent and extra lines", fix_post, "let x = foo(1, 2);")

  local vp = syntax.validate_patch(b_rs_ctx, "rust", 2, 4, 2, 21, "let x = foo(1, 2);")
  eq("validate_patch sees error resolved (1 -> 0)", vp.before_errs == 1 and vp.after_errs == 0, true)

  -- Treesitter post_validate micro-repair on normal FIM completions
  local clean_rs = "fn main() {\n    let a = 1;\n    \n}\n"
  local c_rs_ctx = ts.new(clean_rs, "rust")
  local rep_text, rep_info = syntax.post_validate(c_rs_ctx, "rust", 2, 4, 2, 4, "let b = a + 1", {})
  eq("post_validate micro-repairs missing ; in rust", rep_text, "let b = a + 1;")
  eq("post_validate records repaired token", rep_info.repaired, ";")

  local tail_rs = "fn add(a: i32, b: i32) -> i32 {\n    \n}\n"
  local t_rs_ctx = ts.new(tail_rs, "rust")
  local tail_text, tail_info = syntax.post_validate(t_rs_ctx, "rust", 1, 4, 1, 4, "a + b", {})
  eq("post_validate preserves rust tail expression without ;", tail_text, "a + b")
  eq("post_validate tail expression valid", tail_info.valid and tail_info.repaired == nil, true)

  local mid_text, mid_info = syntax.post_validate(c_rs_ctx, "rust", 2, 4, 2, 4, "let b = foo(1, 2;", {})
  eq("post_validate inserts missing ) before ; inside line", mid_text, "let b = foo(1, 2);")
  eq("post_validate records repaired )", mid_info.repaired, ")")

  -- Multi-line visual syntax_fix (C-style block comment hint + multiline builder/postprocess)
  local multi_rs = "fn compute(a: i32, b: i32) -> i32 { a + b }\nfn main() {\n    let x = compute(\n        1,\n        2;\n    println!(\"{}\", x);\n}\n"
  local m_ctx = ts.new(multi_rs, "rust")
  local m_diag = syntax.inspect_range(nil, m_ctx, 2, 4, "rust")
  eq("inspect_range detects multiline error", m_diag.has_error, true)
  local m_fix = l3.collect_fix(m_ctx, 2, 4, "src/main.rs", defaults.budgets, {
    end_row = 4, lang = "rust", comment_spec = comment.spec("// %s", "rust", "@"), diag = m_diag,
  })
  eq("multiline collect_fix flag", m_fix.multiline_fix, true)
  eq("multiline collect_fix cut/rest span", { m_fix.cut, m_fix.rest }, { { 2, 4 }, { 4, 10 } })
  eq("multiline collect_fix uses /* */ block hint", m_fix.prefix:find("/* Fix error", 1, true) ~= nil and m_fix.prefix:find("*/\n    ", 1, true) ~= nil, true)
  local m_out = builder.build({ repo_name = "r", current_path = "src/main.rs", prefix = m_fix.prefix, suffix = m_fix.suffix, mode = "syntax_fix", multiline_fix = true, l1 = {}, l2 = {} }, defaults)
  eq("multiline syntax_fix allows multiline (no newline stop)", m_out.params.stop[1] ~= "\n", true)
  eq("multiline syntax_fix n_predict_fix_multi", m_out.params.n_predict, 256)
  local m_post = post.run("let x = compute(\n        1,\n        2,\n    );", { mode = "syntax_fix", multiline_fix = true, suffix = m_fix.suffix, line_indent = "    ", lang = "rust" })
  eq("multiline syntax_fix postprocess preserves all lines", m_post, "let x = compute(\n        1,\n        2,\n    );")
end

-- discrete anchor for non-Rust languages (KV-cache stability)
local big_go = { "package main", "" }
for i = 1, 350 do
  big_go[#big_go + 1] = "var value_" .. i .. " = compute(" .. i .. ", another_long_argument_name)"
end
local go_pctx = ts.plain(table.concat(big_go, "\n"))
local go_anchors = {}
for row = 260, 300 do
  local rr = l3.collect(go_pctx, row, 0, "main.go", defaults.budgets, { anchor = "discrete" })
  go_anchors[rr.anchor_row] = true
  eq("discrete anchor kind", rr.anchor_kind, "discrete")
  eq("discrete anchor multiple of 32", rr.anchor_row % 32, 0)
end
local go_an = 0
for _ in pairs(go_anchors) do
  go_an = go_an + 1
end
eq("discrete non-Rust anchors jump discretely (<=2 distinct across 41 lines)", go_an <= 2, true)

-- LSP diagnostics: preserve relatedInformation & secondary INFO/HINT diagnostics (E0425 case)
do
  local dbuf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(dbuf, 0, -1, false, {
    "pub fn oscan_validate_image_dimesions() {}",
    "#[cfg(test)]",
    "mod tests {",
    "    fn t() {",
    "        oscan_validate_image_dimensions(",
    "        )",
    "    }",
    "}",
  })
  local dns = vim.api.nvim_create_namespace("test_lsp_diag")
  vim.diagnostic.set(dns, dbuf, {
    {
      lnum = 4, col = 8, severity = vim.diagnostic.severity.ERROR,
      message = "cannot find function `oscan_validate_image_dimensions` in this scope\nnot found in this scope",
      user_data = {
        lsp = {
          relatedInformation = {
            { message = "similarly named function `oscan_validate_image_dimesions` defined here" },
          },
        },
      },
    },
    {
      lnum = 4, col = 8, severity = vim.diagnostic.severity.INFO,
      message = "a function with a similar name exists: `oscan_validate_image_dimesions`\noriginal diagnostic",
    },
  })
  local msgs = syntax.lsp_diagnostics(dbuf, 4)
  local joined = table.concat(msgs, " | ")
  eq("lsp_diagnostics keeps primary ERROR", joined:find("cannot find function `oscan_validate_image_dimensions`", 1, true) ~= nil, true)
  eq("lsp_diagnostics keeps related/INFO similar-name hint", joined:find("oscan_validate_image_dimesions", 1, true) ~= nil, true)
  eq("lsp_diagnostics strips original diagnostic noise", joined:find("original diagnostic", 1, true), nil)
  local dctx = ts.new(dbuf, "rust") or ts.plain(dbuf)
  local dinsp = syntax.inspect(dbuf, dctx, 4, "rust")
  local dfix = l3.collect_fix(dctx, 4, 8, "crates/core/src/lib.rs", defaults.budgets, {
    comment_spec = comment.spec("// %s", "rust", "@"), diag = dinsp,
  })
  eq("collect_fix includes top-level fn definition above mod tests", dfix.prefix:find("pub fn oscan_validate_image_dimesions", 1, true) ~= nil, true)
  eq("collect_fix includes similar-name hint in prompt", dfix.prefix:find("oscan_validate_image_dimesions", 1, true) ~= nil, true)
  vim.api.nvim_buf_delete(dbuf, { force = true })
end

-- Same-file preceding fn visibility + generic_skeleton + call-target hover helpers ----------
do
  local same_rs = [[
pub fn calc_score(user_id: u64, weight: f32, strict: bool) -> i32 {
    0
}

fn main() {
    let s = calc_score(
}
]]
  local sctx = ts.new(same_rs, "rust")
  local sr = l3.collect(sctx, 5, 23, "src/main.rs", defaults.budgets, { anchor = "ts" })
  eq("same-file rust prefix includes preceding pub fn", sr.prefix:find("pub fn calc_score(user_id: u64, weight: f32, strict: bool)", 1, true) ~= nil, true)
  eq("same-file rust anchor starts at file top", sr.anchor_row, 0)

  local go_src = "package math\n\ntype Vec2 struct {\n\tX float64\n\tY float64\n}\n\nfunc Add(a uint32, b uint32) uint32 {\n\treturn a + b\n}\n"
  local gsk = sk.generic_skeleton(go_src, "go")
  eq("generic_skeleton extracts go struct", gsk:find("type Vec2 struct", 1, true) ~= nil, true)
  eq("generic_skeleton extracts go func sig", gsk:find("func Add(a uint32, b uint32) uint32 { ... }", 1, true) ~= nil, true)

  local ts_src = "export interface User {\n  id: number;\n}\nexport function add(a: number, b: number): number {\n  return a + b;\n}\n"
  local tsk = sk.generic_skeleton(ts_src, "typescript")
  eq("generic_skeleton extracts ts interface & fn", tsk:find("export interface User", 1, true) ~= nil and tsk:find("export function add(a: number, b: number): number { ... }", 1, true) ~= nil, true)

  local id1, col1, q1 = lsp_context.find_call_target("    let x = Add(1, ")
  eq("find_call_target simple call", { id1, col1, q1 }, { "Add", 12, "Add" })
  local id2, col2, q2 = lsp_context.find_call_target("    let x = math::Add(foo(1), ")
  eq("find_call_target skips nested balanced call", { id2, col2, q2 }, { "Add", 18, "math::Add" })
  local id3, col3, q3 = lsp_context.find_call_target("    obj.calc_score::<i32>(")
  eq("find_call_target handles turbofish + method", { id3, col3, q3 }, { "calc_score", 8, "obj.calc_score" })
  eq("find_call_target ignores control keywords", (lsp_context.find_call_target("    if (x > 0")), nil)

  local h1 = lsp_context.extract_hover_sig({
    contents = { kind = "markdown", value = "```rust\ncrate::math\n```\n```rust\npub fn Add(a: u32, b: u32) -> u32\n```\n---\nAdds two numbers" },
  })
  eq("extract_hover_sig prefers fn sig block over module path", h1, "pub fn Add(a: u32, b: u32) -> u32")
end

-- Clean line-boundary FIM on blank indented lines (lets model stop naturally) ---------------
do
  local fin_src = table.concat({
    "fn test_ok() {",
    "    assert_eq!(meta.width, 100);",
    "    assert_eq!(meta.height, 100);",
    "    assert_eq!(meta.channels, 3);",
    "    ",
    "}",
  }, "\n")
  local fctx = ts.new(fin_src, "rust")
  local fr = l3.collect(fctx, 4, 4, "src/lib.rs", defaults.budgets, { anchor = "ts" })
  eq("blank inline line trims trailing indent from prefix", fr.prefix:sub(-1), "\n")
  eq("blank inline line prefix has no trailing spaces", fr.prefix:find("    $", 1) == nil, true)
  eq("blank inline line suffix skips empty newline", fr.suffix, "}\n")
  eq("blank inline line records blank_line_indent", fr.blank_line_indent, "    ")

  -- Model emits EOS -> empty completion
  local r_eos = post.run("", { mode = "inline", balanced_multiline = true, blank_line_indent = "    ", suffix = "}\n", lang = "rust" })
  eq("blank line EOS stays empty", r_eos, "")

  -- Model outputs dedented closing brace `}` or outer-scope item -> dedented_stop
  local r_close, r_close_info = post.run("    }\n\n    #[test]\n    fn next() {}", {
    mode = "inline", balanced_multiline = true, blank_line_indent = "        ", suffix = "    }\n", lang = "rust",
  })
  eq("blank line dedented closer stops cleanly", r_close, "")
  eq("blank line dedented_stop flag", r_close_info.dedented_stop, true)

  -- Model outputs real statement at cursor indent -> strips line 1 indent cleanly
  local r_code = post.run("        assert_eq!(meta.channels, 3);\n    }", {
    mode = "inline", balanced_multiline = true, blank_line_indent = "        ", suffix = "    }\n", lang = "rust",
  })
  eq("blank line strips cursor indent from real suggestion", r_code, "assert_eq!(meta.channels, 3);")

  -- Model outputs multiline block at cursor indent -> strips indent on line 1 only
  local r_ml = post.run("    if x > 0 {\n        foo();\n    }\n", {
    mode = "inline", balanced_multiline = true, blank_line_indent = "    ", suffix = "}\n", lang = "rust",
  })
  eq("blank line multiline preserves inner line indentation", r_ml, "if x > 0 {\n        foo();\n    }")
end

-- qwen_chat prompt format (for Qwen4-35B-A3B Instruct) --------------------------------------
do
  local ccfg = vim.tbl_deep_extend("force", vim.deepcopy(defaults), { prompt_format = "qwen_chat", use_l1 = false, use_l2 = false })
  local co = builder.build({
    repo_name = "r", current_path = "src/lib.rs", prefix = "let s = calc_", suffix = "\n}\n", mode = "inline", l1 = {}, l2 = {},
  }, ccfg)
  eq("qwen_chat uses <prefix>/<suffix> tags", co.prompt:find("<prefix>let s = calc_</prefix>", 1, true) ~= nil, true)
  eq("qwen_chat disables thinking via <think></think>", co.prompt:sub(-25), "assistant\n<think></think>")
  eq("qwen_chat stop includes <END>", co.params.stop[3], "<END>")
  eq("qwen_chat post cuts <END> and strips fences", post.run("```rust\nscore(uid, w, true);\n```<END>", {
    mode = "inline", balanced_multiline = true, prompt_format = "qwen_chat", suffix = "\n}\n", lang = "rust",
  }), "score(uid, w, true);")
  local cf = builder.build({
    repo_name = "r", current_path = "src/lib.rs", prefix = "", suffix = "", mode = "syntax_fix",
    fix_meta = { broken = "let x = foo(1, 2;", messages = { "missing `)`" }, before = "fn main() {", after = "}" },
    l1 = {}, l2 = {},
  }, ccfg)
  eq("qwen_chat syntax_fix prompt includes error & broken code", cf.prompt:find("Error: missing `)`", 1, true) ~= nil and cf.prompt:find("Broken code:\nlet x = foo(1, 2;", 1, true) ~= nil, true)
end

-- comment & idea detection -----------------------------------------------------------------
local rs_spec = comment.spec("// %s", "rust", "@")
local py_spec = comment.spec("# %s", "python", "@")
local lua_spec = comment.spec("-- %s", "lua", "@")
eq("rust spec", rs_spec.idea_prefix, "//@")
eq("python spec", py_spec.idea_prefix, "#@")
eq("lua spec", lua_spec.idea_prefix, "--@")

eq("suppress //@ line", (comment.should_suppress_line("    //@ tinh tong", 17, rs_spec)), true)
eq("suppress auto //", (comment.should_suppress_line("    // ", 7, rs_spec)), true)
eq("suppress partial /", (comment.should_suppress_line("    /", 5, rs_spec)), true)
eq("allow cleared indent", (comment.should_suppress_line("    ", 4, rs_spec)), false)
eq("allow division expr", (comment.should_suppress_line("    let x = a / b;", 18, rs_spec)), false)
eq("allow url in string", (comment.should_suppress_line('    let u = "https://a.b";', 26, rs_spec)), false)
eq("suppress trailing inline comment", (comment.should_suppress_line("    let x = 1; // note", 22, rs_spec)), true)
eq("suppress python #", (comment.should_suppress_line("    #", 5, py_spec)), true)
eq("suppress lua partial -", (comment.should_suppress_line("    -", 5, lua_spec)), true)
eq("ignore //@ts-ignore", (comment.is_idea_start("//@ts-ignore", rs_spec)), false)
eq("ignore ///@ doc", (comment.is_idea_start("///@ doc", rs_spec)), false)
eq("ignore ---@param", (comment.is_idea_start("---@param x number", lua_spec)), false)
eq("accept //@ idea", (comment.is_idea_start("    //@ filter items", rs_spec)), true)

local idea_src = [[
fn process(v: &[i32]) -> Vec<i32> {
    // regular comment above
    //@ filter positive numbers
    // and double them
    
}
]]
local ictx = ts.new(idea_src)
local ir = l3.collect(ictx, 4, 4, "src/p.rs", defaults.budgets, { comment_spec = rs_spec })
eq("idea mode detected", ir.mode, "idea_comment")
eq("idea prefix rewritten in prompt", ir.prefix:find("// Implement: filter positive numbers", 1, true) ~= nil, true)
eq("idea prefix drops //@ marker", ir.prefix:find("//@", 1, true), nil)
eq("idea line_indent captured", ir.line_indent, "    ")

local plain_comment_src = [[
fn f() {
    let a = 1;
    // just a normal comment
    
}
]]
local pctx = ts.new(plain_comment_src)
local pr = l3.collect(pctx, 3, 4, "src/p.rs", defaults.budgets, { comment_spec = rs_spec })
eq("regular comment stays inline", pr.mode, "inline")

-- treesitter / l3 --------------------------------------------------------------------------
local src = [[
use std::fmt;

pub struct Foo {
    a: i32,
}

impl Foo {
    pub fn empty(&self) -> i32 {}

    pub fn todo_fn(&self, x: Bar) -> Result<(), Baz> {
        todo!()
    }

    pub fn unimpl(&self) {
        unimplemented!();
    }

    pub fn panicky() {
        panic!("not implemented");
    }

    pub fn real(&self) -> i32 {
        self.a
    }
}
]]
local ctx = ts.new(src)
local function kind_at(row, col)
  local fn, impl, mod = ctx:enclosing(row, col)
  if not fn then
    return nil
  end
  return (ctx:fn_info(fn, impl, mod, "x.rs")).body_kind
end
eq("empty body", kind_at(7, 32), "empty")
eq("todo body", kind_at(10, 8), "todo")
eq("unimplemented body", kind_at(14, 8), "todo")
eq("panic body", kind_at(18, 8), "todo")
eq("real body", kind_at(22, 8), nil)
local r = l3.collect(ctx, 10, 8, "x.rs", defaults.budgets)
eq("todo mode", r.mode, "empty_fn_body")
eq("todo prefix keeps indent", r.prefix:sub(-15), "Baz> {\n        ")
eq("todo suffix drops todo!", r.suffix:find("todo!", 1, true), nil)
local fn, impl = ctx:enclosing(10, 8)
eq("signature types", ctx:signature_types(fn, impl), { "Bar", "Baz", "Foo" })
eq("skeleton keeps pub fn sigs only", (sk.skeleton(ctx)):find("{ ... }", 1, true) ~= nil, true)

-- anchor: discrete jumps -------------------------------------------------------------------
local big = { "fn big() {" }
for i = 1, 400 do
  big[#big + 1] = "    let value_" .. i .. " = compute(" .. i .. ", other_argument_name);"
end
big[#big + 1] = "}"
local bctx = ts.new(table.concat(big, "\n"))
local anchors = {}
for row = 300, 340 do
  local rr = l3.collect(bctx, row, 4, "b.rs", defaults.budgets)
  anchors[rr.anchor_row] = true
end
local n = 0
for _ in pairs(anchors) do
  n = n + 1
end
eq("anchor jumps are discrete (<=2 distinct anchors across 41 lines)", n <= 2, true)
for a in pairs(anchors) do
  eq("anchor multiple of step", a % 32, 0)
end

-- builder invariants -----------------------------------------------------------------------
local cfg = vim.tbl_deep_extend("force", vim.deepcopy(defaults), { use_l1 = true, use_l2 = true })
local snap = {
  repo_name = "r", current_path = "src/a.rs", prefix = "fn x() {\n    ", suffix = "\n}\n", mode = "inline",
  l1 = {
    { path = "src/z.rs", text = "pub struct Z;  \n\n", keys = { "src/z.rs::Z" } },
    { path = "src/b.rs", text = "pub fn b() { ... }", keys = { "src/b.rs::B" } },
  },
  l2 = {
    { path = "src/z.rs", start_line = 3, key = "src/z.rs::Z", text = "pub struct Z;\nimpl Z { fn f(); }" },
    { path = "src/y.rs", start_line = 9, key = "src/y.rs::Y", text = "struct Y;" },
    { path = "src/a.rs", cur = true, start_line = -1, text = "use foo;" },
  },
}
local o1 = builder.build(snap, cfg)
local o2 = builder.build(snap, cfg)
eq("deterministic prompt", o1.prompt, o2.prompt)
eq("L1 sorted by path", o1.prompt:find("src/b.rs", 1, true) < o1.prompt:find("src/z.rs", 1, true), true)
eq("no trailing whitespace in L1", o1.prompt:find("pub struct Z;  ", 1, true), nil)
local z_count = select(2, o1.prompt:gsub("pub struct Z;", ""))
eq("dedupe removes Z from L2 only (once in prompt)", z_count, 1)
eq("L2 keeps non-dup", o1.prompt:find("struct Y;", 1, true) ~= nil, true)
eq("PSM order", o1.prompt:find("<|fim_prefix|>", 1, true) < o1.prompt:find("<|fim_suffix|>", 1, true), true)
local spm = builder.build(snap, vim.tbl_deep_extend("force", cfg, { fim_order = "spm" }))
eq("SPM order", spm.prompt:find("<|fim_suffix|>", 1, true) < spm.prompt:find("<|fim_prefix|>", 1, true), true)
eq("tier hashes present", o1.debug_meta.tier_hashes.l0 ~= nil and o1.debug_meta.tier_hashes.l0_l1_l2 ~= nil, true)
eq("inline balanced_multiline omits newline stop", o1.params.stop[1] ~= "\n", true)
eq("inline balanced_multiline flag", o1.debug_meta.balanced_multiline, true)
eq("inline balanced_multiline n_predict", o1.params.n_predict, 192)
local strict_cfg = vim.tbl_deep_extend("force", cfg, { balanced_multiline = false })
local strict_o = builder.build(snap, strict_cfg)
eq("strict single_line stops on newline", strict_o.params.stop[1], "\n")
eq("strict single_line n_predict", strict_o.params.n_predict, 64)
eq("params stop list", o1.params.stop[#o1.params.stop], "<|file_sep|>")
eq("repeat_penalty", o1.params.repeat_penalty, 1.0)

local idea_out = builder.build(vim.tbl_extend("force", snap, { mode = "idea_comment" }), cfg)
eq("idea_comment allows multiline", idea_out.params.stop[1] ~= "\n", true)
eq("idea_comment n_predict", idea_out.params.n_predict, 384)
eq("idea_comment single_line false", idea_out.debug_meta.single_line, false)
eq("idea_comment balanced_multiline false", idea_out.debug_meta.balanced_multiline, false)

-- changing only L3 must not change L0/L1/L2 hashes
snap.prefix = "fn x() {\n    let a"
local o3 = builder.build(snap, cfg)
eq("tier hashes stable across L3 edits", o3.debug_meta.tier_hashes, o1.debug_meta.tier_hashes)
-- changing L2 must keep L0/L0_L1 hashes
snap.l2[2].text = "struct Y2;"
local o4 = builder.build(snap, cfg)
eq("L1 hash stable when L2 changes", o4.debug_meta.tier_hashes.l0_l1, o1.debug_meta.tier_hashes.l0_l1)
eq("L2 hash changes when L2 changes", o4.debug_meta.tier_hashes.l0_l1_l2 ~= o1.debug_meta.tier_hashes.l0_l1_l2, true)

-- fixed caps: huge L1 never exceeds 1200 tokens
local huge = {}
for i = 1, 20 do
  huge[#huge + 1] = { path = ("src/f%02d.rs"):format(i), text = string.rep("pub fn aaaaaaaaaa() { ... }\n", 60), keys = {} }
end
local o5 = builder.build({ repo_name = "r", current_path = "a.rs", prefix = "", suffix = "", mode = "inline", l1 = huge, l2 = {} }, cfg)
eq("L1 cap respected", o5.debug_meta.est_tokens.l1 <= 1200, true)

-- qwen_chat + enable_thinking builder & strip_thinking tests --------------------------------
local think_cfg = vim.tbl_deep_extend("force", vim.deepcopy(defaults), {
  prompt_format = "qwen_chat",
  enable_thinking = true,
  reasoning_effort = "low",
  thinking_budget = 512,
})
local to1 = builder.build(snap, think_cfg)
eq("thinking uses chat endpoint", to1.endpoint, "chat")
eq("thinking builds messages array", type(to1.messages) == "table" and #to1.messages, 2)
eq("thinking role system+user", to1.messages[1].role .. ":" .. to1.messages[2].role, "system:user")
eq("thinking passes reasoning_effort", to1.params.reasoning_effort, "low")
eq("thinking boosts max_tokens", to1.params.max_tokens, 192 + 512)
eq("thinking omits server-side stop", to1.params.stop, nil)
eq("thinking debug flag", to1.debug_meta.thinking, true)

local to_fix = builder.build({
  repo_name = "r", current_path = "src/lib.rs", prefix = "", suffix = "\n}", mode = "syntax_fix",
  fix_meta = { before = "fn t() {", after = "}", broken = "let status = 1;", messages = { "E0384" } },
  l1 = {}, l2 = {},
}, think_cfg)
eq("thinking fix uses chat endpoint", to_fix.endpoint, "chat")
eq("thinking fix omits newline stop on server", to_fix.params.stop, nil)
eq("thinking fix single_line debug flag", to_fix.debug_meta.single_line, true)
eq("thinking fix boosts max_tokens", to_fix.params.max_tokens, 128 + 512)

-- strip_thinking unit cases
local c1, t1, u1 = post.strip_thinking("<think>\nneed calc_score\n</think>\nscore(uid, w, true);", false)
eq("strip_thinking full tag code", c1, "score(uid, w, true);")
eq("strip_thinking full tag thought", t1, "need calc_score")
eq("strip_thinking full tag closed", u1, false)

local c2, t2, u2 = post.strip_thinking("<think>indent check</think>\n\n    let x = 1;", false)
eq("strip_thinking preserves leading spaces after newline", c2, "    let x = 1;")
eq("strip_thinking thought 2", t2, "indent check")
eq("strip_thinking closed 2", u2, false)

local c3, t3, u3 = post.strip_thinking("Thinking Process:\nstep 1\n</think>score(uid, w, true);", false)
eq("strip_thinking orphan close tag code", c3, "score(uid, w, true);")
eq("strip_thinking orphan close tag thought", t3, "Thinking Process:\nstep 1")
eq("strip_thinking orphan close closed", u3, false)

local c4, t4, u4 = post.strip_thinking("<think>still reasoning about args...", false)
eq("strip_thinking unclosed suppresses code", c4, "")
eq("strip_thinking unclosed captures thought", t4, "still reasoning about args...")
eq("strip_thinking unclosed flag", u4, true)

local c5, t5, u5 = post.strip_thinking("raw prompt-opened thought without close", true)
eq("strip_thinking expecting without close suppresses code", c5, "")
eq("strip_thinking expecting captures thought", t5, "raw prompt-opened thought without close")
eq("strip_thinking expecting unclosed flag", u5, true)

local c6, t6, u6 = post.strip_thinking("<think></think>ok()", false)
eq("strip_thinking empty think block", c6, "ok()")
eq("strip_thinking empty thought text", t6, "")
eq("strip_thinking empty closed", u6, false)

local pr1, pi1 = post.run("score(uid, w, true);", {
  mode = "inline", prompt_format = "qwen_chat", thinking = true, thinking_separated = true,
  reasoning = "call calc_score", stop_type = "stop", suffix = "\n}", balanced_multiline = true, lang = "rust",
})
eq("post.run separated thinking keeps clean code", pr1, "score(uid, w, true);")
eq("post.run separated thinking records reasoning", pi1.thinking, "call calc_score")
eq("post.run separated thinking not unclosed", pi1.thinking_unclosed, nil)

local pr2, pi2 = post.run("", {
  mode = "inline", prompt_format = "qwen_chat", thinking = true, thinking_separated = true,
  reasoning = "still thinking...", stop_type = "length", suffix = "\n}", balanced_multiline = true, lang = "rust",
})
eq("post.run truncated thinking outputs empty", pr2, "")
eq("post.run truncated thinking records reasoning", pi2.thinking, "still thinking...")
eq("post.run truncated thinking flags unclosed", pi2.thinking_unclosed, true)

-- LLAMA_SERVER_URL env var & URL normalization/resolution -----------------------------------
local config_mod = require("local_fim.config")
local client_mod = require("local_fim.client")
local saved_env_url = vim.env.LLAMA_SERVER_URL

vim.env.LLAMA_SERVER_URL = nil
eq("default_url fallback when unset", config_mod.setup({}).url, "http://127.0.0.1:8012/completion")
vim.env.LLAMA_SERVER_URL = "   "
eq("default_url fallback when blank", config_mod.setup({}).url, "http://127.0.0.1:8012/completion")
vim.env.LLAMA_SERVER_URL = "http://10.0.0.5:8012/"
eq("setup reads LLAMA_SERVER_URL", config_mod.setup({}).url, "http://10.0.0.5:8012")
eq("explicit url overrides LLAMA_SERVER_URL", config_mod.setup({ url = "http://127.0.0.1:8099/completion" }).url, "http://127.0.0.1:8099/completion")
vim.env.LLAMA_SERVER_URL = "192.168.1.20:8012"
eq("host:port without scheme gets http://", config_mod.setup({}).url, "http://192.168.1.20:8012")
vim.env.LLAMA_SERVER_URL = saved_env_url

eq("resolve base URL -> chat", client_mod.resolve_url("http://10.0.0.5:8012", true), "http://10.0.0.5:8012/v1/chat/completions")
eq("resolve base URL -> completion", client_mod.resolve_url("http://10.0.0.5:8012", false), "http://10.0.0.5:8012/completion")
eq("resolve /completion -> chat", client_mod.resolve_url("http://10.0.0.5:8012/completion", true), "http://10.0.0.5:8012/v1/chat/completions")
eq("resolve /v1/chat/completions -> completion", client_mod.resolve_url("http://10.0.0.5:8012/v1/chat/completions", false), "http://10.0.0.5:8012/completion")
eq("resolve /v1 -> chat without double /v1", client_mod.resolve_url("http://10.0.0.5:8012/v1", true), "http://10.0.0.5:8012/v1/chat/completions")
eq("resolve https subpath -> chat", client_mod.resolve_url("https://gpu.ts.net/llama/", true), "https://gpu.ts.net/llama/v1/chat/completions")
eq("resolve bare host:port -> chat", client_mod.resolve_url("192.168.1.20:8012", true), "http://192.168.1.20:8012/v1/chat/completions")

print(("passes=%d fails=%d"):format(passes, fails))
os.exit(fails == 0 and 0 or 1)
