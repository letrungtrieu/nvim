-- nvim --headless -u NONE -l tests/unit.lua
local here = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(here)
local post = require("local_fim.postprocess")
local builder = require("local_fim.builder")
local comment = require("local_fim.comment")
local ts = require("local_fim.treesitter")
local l3 = require("local_fim.l3")
local sk = require("local_fim.skeleton")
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
eq("inline stops on newline", o1.params.stop[1], "\n")
eq("inline n_predict", o1.params.n_predict, 64)
eq("params stop list", o1.params.stop[#o1.params.stop], "<|file_sep|>")
eq("repeat_penalty", o1.params.repeat_penalty, 1.0)

local idea_out = builder.build(vim.tbl_extend("force", snap, { mode = "idea_comment" }), cfg)
eq("idea_comment allows multiline", idea_out.params.stop[1] ~= "\n", true)
eq("idea_comment n_predict", idea_out.params.n_predict, 384)
eq("idea_comment single_line false", idea_out.debug_meta.single_line, false)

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

print(("passes=%d fails=%d"):format(passes, fails))
os.exit(fails == 0 and 0 or 1)
