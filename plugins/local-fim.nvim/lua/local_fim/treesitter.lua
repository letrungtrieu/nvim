-- Treesitter helpers (Rust structural analysis + generic multi-language comment detection).
-- Works on a buffer number OR a plain string, so the exact same code serves the Neovim plugin
-- and the headless benchmark generator. Uses only core vim.treesitter API.
local util = require("local_fim.util")

local Ctx = {}
Ctx.__index = Ctx

local M = {}

local COMMENT = { line_comment = true, block_comment = true, comment = true, comment_content = true }

function M.available(lang)
  lang = lang or "rust"
  local ok = pcall(vim.treesitter.language.add, lang)
  return ok
end

--- @param source integer|string bufnr or text
function M.new(source, lang)
  lang = lang or "rust"
  local ok, parser
  if type(source) == "number" then
    ok, parser = pcall(vim.treesitter.get_parser, source, lang)
  else
    ok, parser = pcall(vim.treesitter.get_string_parser, source, lang)
  end
  if not ok or not parser then
    return nil
  end
  local trees = parser:parse()
  if not trees or not trees[1] then
    return nil
  end
  local self = setmetatable({ source = source, lang = lang, root = trees[1]:root() }, Ctx)
  if type(source) ~= "number" then
    self._lines = util.split_lines(source)
  end
  return self
end

--- Context without a parser (sliding-window fallback only).
function M.plain(source)
  local self = setmetatable({ source = source, lang = "text", root = nil }, Ctx)
  if type(source) ~= "number" then
    self._lines = util.split_lines(source)
  end
  return self
end

function Ctx:text(node)
  return vim.treesitter.get_node_text(node, self.source)
end

function Ctx:line_count()
  if self._lines then
    return #self._lines
  end
  return vim.api.nvim_buf_line_count(self.source)
end

--- 0-based [s, e) range of lines.
function Ctx:get_lines(s, e)
  if self._lines then
    local out = {}
    for i = s + 1, math.min(e, #self._lines) do
      out[#out + 1] = self._lines[i]
    end
    return out
  end
  return vim.api.nvim_buf_get_lines(self.source, s, e, false)
end

function Ctx:line(row)
  return self:get_lines(row, row + 1)[1] or ""
end

local function pos_le(r1, c1, r2, c2)
  return r1 < r2 or (r1 == r2 and c1 <= c2)
end

--- Is (row, col) inside a comment node? Works for any Treesitter language.
function Ctx:in_comment(row, col)
  if not self.root then
    return false
  end
  local c = col > 0 and (col - 1) or 0
  local n = self.root:named_descendant_for_range(row, c, row, c)
  while n do
    local t = n:type()
    if COMMENT[t] then
      local sr, _, er = n:range()
      if t == "line_comment" then
        return sr == row
      end
      return sr <= row and row <= er
    end
    n = n:parent()
  end
  return false
end

--- Is (row, col) strictly inside the braces of a fn body?
function Ctx:in_body(fn, row, col)
  local body = fn:field("body")[1]
  if not body then
    return false
  end
  local sr, sc, er, ec = body:range()
  return pos_le(sr, sc + 1, row, col) and pos_le(row, col, er, ec - 1)
end

--- Find the innermost function whose body contains the cursor, plus its enclosing
--- impl/trait and mod (any may be nil). Rust-specific AST.
function Ctx:enclosing(row, col)
  if not self.root or self.lang ~= "rust" then
    return nil
  end
  local n = self.root:named_descendant_for_range(row, col, row, col)
  local fn, impl, mod
  while n do
    local t = n:type()
    if not fn and t == "function_item" and self:in_body(n, row, col) then
      fn = n
    elseif fn and not impl and (t == "impl_item" or t == "trait_item") then
      impl = n
    elseif fn and not mod and t == "mod_item" then
      mod = n
    end
    n = n:parent()
  end
  return fn, impl, mod
end

--- Top-level (direct child of source_file / nearest container item) containing the position.
function Ctx:top_item(row, col)
  if not self.root or self.lang ~= "rust" then
    return nil
  end
  local n = self.root:named_descendant_for_range(row, col, row, col)
  local last
  while n and n ~= self.root do
    last = n
    n = n:parent()
  end
  return last
end

--- Row where the node *really* starts: includes adjacent attribute/doc-comment siblings.
function Ctx:leading_start(node)
  local start_row = node:start()
  local prev = node:prev_sibling()
  while prev do
    local t = prev:type()
    if (t == "attribute_item" or COMMENT[t]) and prev:end_() >= start_row - 1 then
      -- doc comments / attributes glued to the item
      local pr = prev:start()
      if t == "attribute_item" or self:text(prev):match("^///") or self:text(prev):match("^/%*%*") then
        start_row = pr
        prev = prev:prev_sibling()
      else
        break
      end
    else
      break
    end
  end
  return start_row
end

local function last_segment(s)
  return (s:match("([%w_]+)%s*$")) or s
end

local TODO_MACROS = { todo = true, unimplemented = true }

--- Classify a fn body: "empty" | "todo" | nil.  Second result: the placeholder node.
function Ctx:body_kind(body)
  if not body then
    return nil
  end
  local kids = {}
  for c in body:iter_children() do
    if c:named() and not COMMENT[c:type()] then
      kids[#kids + 1] = c
    end
  end
  if #kids == 0 then
    return "empty"
  end
  if #kids == 1 then
    local c = kids[1]
    local e = c
    if c:type() == "expression_statement" then
      e = c:named_child(0)
    end
    if e and e:type() == "macro_invocation" then
      local m = e:field("macro")[1]
      local name = m and last_segment(self:text(m)) or ""
      if TODO_MACROS[name] then
        return "todo", c
      end
      if name == "panic" then
        local txt = self:text(e):lower()
        if txt:match("^panic!%s*[%(%[{]%s*[%)%]}]$") or txt:find("todo", 1, true) or txt:find("not implemented", 1, true) then
          return "todo", c
        end
      end
    end
  end
  return nil
end

local function collapse(s)
  return (s:gsub("%s+", " "):gsub("^ ", ""):gsub(" $", ""))
end

--- Describe the scope of a function.
function Ctx:fn_info(fn, impl, mod, rel_path)
  local body = fn:field("body")[1]
  local name_node = fn:field("name")[1]
  local fsr, _, fsb = fn:start()
  local sig = ""
  if body then
    local _, _, bsb = body:start()
    sig = collapse(self:text(fn):sub(1, bsb - fsb))
  else
    sig = collapse(self:text(fn))
  end
  local impl_desc = ""
  if impl then
    local _, _, isb = impl:start()
    local ibody = impl:field("body")[1]
    local itext = self:text(impl)
    if ibody then
      local _, _, ibb = ibody:start()
      itext = itext:sub(1, ibb - isb)
    end
    impl_desc = collapse(itext)
  elseif mod then
    local mn = mod:field("name")[1]
    impl_desc = "mod " .. (mn and self:text(mn) or "")
  end
  local kind, placeholder = self:body_kind(body)
  local info = {
    name = name_node and self:text(name_node) or "",
    signature = sig,
    impl_desc = impl_desc,
    start_row = self:leading_start(fn),
    fn_row = fsr,
    fn_col = select(2, fn:start()),
    end_row = select(1, fn:end_()),
    body_kind = kind, -- "empty" | "todo" | nil
    placeholder = placeholder,
    impl = impl,
    node = fn,
  }
  if impl then
    info.impl_start_row = self:leading_start(impl)
  end
  info.scope_key = string.format("%s::%s::%s", rel_path or "", impl_desc, util.sha(sig, 10))
  return info
end

local PRIMITIVES = {
  Self = true, Vec = true, Option = true, Result = true, String = true, Box = true, Arc = true, Rc = true,
  HashMap = true, HashSet = true, BTreeMap = true, BTreeSet = true, VecDeque = true, Cow = true, RefCell = true,
  Cell = true, Mutex = true, RwLock = true, PhantomData = true, Duration = true, Path = true, PathBuf = true,
  Ordering = true, Pin = true, Error = true, Infallible = true, Instant = true, Weak = true,
}

--- Type identifiers (deterministic, de-duplicated, sorted) used in a function signature,
--- plus the impl target type / trait when inside an impl.
function Ctx:signature_types(fn, impl)
  local found = {}
  local function walk(n)
    if not n then
      return
    end
    if n:type() == "type_identifier" then
      local t = self:text(n)
      if not PRIMITIVES[t] then
        found[t] = true
      end
    end
    for c in n:iter_children() do
      walk(c)
    end
  end
  walk(fn:field("parameters")[1])
  walk(fn:field("return_type")[1])
  walk(fn:field("type_parameters")[1])
  if impl then
    walk(impl:field("type")[1])
    walk(impl:field("trait")[1])
  end
  return util.sorted_keys(found)
end

--- Like signature_types but with the position of the first occurrence of each name
--- (for `textDocument/definition`).  Sorted by name.
function Ctx:signature_type_nodes(fn, impl)
  local found = {}
  local function walk(n)
    if not n then
      return
    end
    if n:type() == "type_identifier" then
      local t = self:text(n)
      if not PRIMITIVES[t] and not found[t] then
        local r, c = n:start()
        found[t] = { name = t, row = r, col = c }
      end
    end
    for c in n:iter_children() do
      walk(c)
    end
  end
  walk(fn:field("parameters")[1])
  walk(fn:field("return_type")[1])
  walk(fn:field("type_parameters")[1])
  if impl then
    walk(impl:field("type")[1])
    walk(impl:field("trait")[1])
  end
  local out = {}
  for _, k in ipairs(util.sorted_keys(found)) do
    out[#out + 1] = found[k]
  end
  return out
end

--- Does the tree contain any ERROR / MISSING node?
function Ctx:has_error()
  return self.root ~= nil and self.root:has_error()
end

--- `use ...;` lines at the top level (document order).
function Ctx:use_lines()
  local out = {}
  if not self.root or self.lang ~= "rust" then
    return out
  end
  for c in self.root:iter_children() do
    if c:type() == "use_declaration" then
      out[#out + 1] = (self:text(c):gsub("%s+$", ""))
    end
  end
  return out
end

M.Ctx = Ctx
M.collapse = collapse
return M
