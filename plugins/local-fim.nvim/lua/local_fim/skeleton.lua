-- Skeleton / type-definition extraction with Treesitter (Rust).
--   * skeleton(ctx)            -> L1 file skeleton (public API only, bodies stripped, no cfg(test))
--   * type_defs(ctx, names)    -> L2 `struct/enum/trait` + ALL `impl <Type>` / `impl Trait for <Type>`
--                                 method signatures  (fixes rust-analyzer's definition gap)
--   * current_file_context()   -> use-lines + sibling method signatures of current impl
local util = require("local_fim.util")

local M = {}

local COMMENT = { line_comment = true, block_comment = true }

local function is_pub(node)
  for c in node:iter_children() do
    if c:type() == "visibility_modifier" then
      return true
    end
  end
  return false
end

--- Re-indent a (possibly multi-line) snippet whose first line started at `from_col`.
local function reindent(text, from_col, indent)
  local lines = {}
  local first = true
  for line in (text .. "\n"):gmatch("(.-)\n") do
    if first then
      lines[#lines + 1] = indent .. line
      first = false
    else
      local strip = math.min(from_col, #(line:match("^ *")))
      lines[#lines + 1] = indent .. line:sub(strip + 1)
    end
  end
  return table.concat(lines, "\n")
end

local function node_text_at(ctx, node, indent)
  local _, col = node:start()
  return reindent(ctx:text(node), col, indent)
end

--- Signature of a fn with body replaced by `{ ... }` (or kept `;` for bodyless).
local function fn_signature(ctx, fn, indent)
  local body = fn:field("body")[1]
  local _, col, fsb = fn:start()
  local text = ctx:text(fn)
  if body then
    local _, _, bsb = body:start()
    text = text:sub(1, bsb - fsb):gsub("%s+$", "") .. " { ... }"
  end
  return reindent(text, col, indent)
end

local function is_test_attr(text)
  return text:find("cfg%s*%(%s*test%s*%)") ~= nil
end

local function limit_lines(text, max_lines)
  local lines = {}
  for line in (text .. "\n"):gmatch("(.-)\n") do
    lines[#lines + 1] = line
  end
  if #lines <= max_lines then
    return text
  end
  local out = {}
  for i = 1, max_lines do
    out[i] = lines[i]
  end
  out[#out + 1] = "    // ..."
  out[#out + 1] = lines[#lines]:match("^%s*[})]") and lines[#lines] or "}"
  return table.concat(out, "\n")
end

local function impl_header(ctx, impl)
  local body = impl:field("body")[1]
  local _, _, isb = impl:start()
  local text = ctx:text(impl)
  if body then
    local _, _, bsb = body:start()
    text = text:sub(1, bsb - isb)
  end
  return (text:gsub("%s+", " "):gsub("^ ", ""):gsub(" $", ""))
end

--- Collect `fn` signature lines from an impl/trait declaration_list.
local function member_sigs(ctx, list, only_pub, indent)
  local out = {}
  if not list then
    return out
  end
  for c in list:iter_children() do
    local t = c:type()
    if t == "function_item" or t == "function_signature_item" then
      if not only_pub or is_pub(c) then
        out[#out + 1] = fn_signature(ctx, c, indent)
      end
    end
  end
  return out
end

local function render_impl(ctx, impl, only_pub)
  local header = impl_header(ctx, impl)
  local sigs = member_sigs(ctx, impl:field("body")[1], only_pub, "    ")
  if #sigs == 0 then
    return nil
  end
  return header .. " {\n" .. table.concat(sigs, "\n") .. "\n}"
end

local function render_trait(ctx, tr)
  local body = tr:field("body")[1]
  local _, _, tsb = tr:start()
  local header = ctx:text(tr)
  if body then
    local _, _, bsb = body:start()
    header = header:sub(1, bsb - tsb)
  end
  header = header:gsub("%s+", " "):gsub("^ ", ""):gsub(" $", "")
  local sigs = member_sigs(ctx, body, false, "    ")
  if #sigs == 0 then
    return header .. " {}"
  end
  return header .. " {\n" .. table.concat(sigs, "\n") .. "\n}"
end

local function name_of(ctx, node)
  local n = node:field("name")[1]
  return n and ctx:text(n) or nil
end

local TYPE_ITEMS = { struct_item = true, enum_item = true, union_item = true, type_item = true }

local function render_type_item(ctx, node, derive)
  local text = node_text_at(ctx, node, "")
  text = limit_lines(text, 24)
  if derive and #derive > 0 then
    text = table.concat(derive, "\n") .. "\n" .. text
  end
  return text
end

local function render_items(ctx, parent, indent, out, names, include_private)
  local derive, test = {}, false
  local function reset()
    derive, test = {}, false
  end
  for c in parent:iter_children() do
    local t = c:type()
    if t == "attribute_item" then
      local at = ctx:text(c)
      if is_test_attr(at) then
        test = true
      elseif at:match("^#%[%s*derive") then
        derive[#derive + 1] = at
      end
    elseif COMMENT[t] then
      -- skip
    elseif c:named() then
      if not test then
        local vis_ok = include_private or is_pub(c)
        local lines
        if TYPE_ITEMS[t] and vis_ok then
          lines = render_type_item(ctx, c, derive)
          names[#names + 1] = name_of(ctx, c)
        elseif t == "trait_item" and vis_ok then
          lines = render_trait(ctx, c)
          names[#names + 1] = name_of(ctx, c)
        elseif t == "function_item" and vis_ok then
          lines = fn_signature(ctx, c, "")
        elseif t == "const_item" and vis_ok then
          lines = node_text_at(ctx, c, "")
        elseif t == "impl_item" then
          if c:field("trait")[1] then
            lines = impl_header(ctx, c) .. " { ... }"
          else
            lines = render_impl(ctx, c, not include_private)
          end
        elseif t == "mod_item" then
          local nm = c:field("name")[1]
          local name = nm and ctx:text(nm) or ""
          local body = c:field("body")[1]
          if name ~= "tests" and name ~= "test" and vis_ok then
            if body then
              local inner = {}
              render_items(ctx, body, "    ", inner, names, include_private)
              if #inner > 0 then
                lines = "pub mod " .. name .. " {\n" .. table.concat(inner, "\n") .. "\n}"
              end
            else
              lines = (is_pub(c) and "pub " or "") .. "mod " .. name .. ";"
            end
          end
        end
        if lines then
          if indent ~= "" then
            lines = reindent(lines, 0, indent)
          end
          out[#out + 1] = lines
        end
      end
      reset()
    end
  end
end

--- L1: API skeleton of a Rust file (`opts.include_private = true` keeps private fns/types too).
function M.skeleton(ctx, opts)
  opts = opts or {}
  local out, names = {}, {}
  render_items(ctx, ctx.root, "", out, names, opts.include_private == true)
  return util.clean_block(table.concat(out, "\n")), names
end

--- Lightweight multi-language declaration skeleton extractor for non-Rust open buffers & siblings
--- (Go, Zig, TypeScript/JavaScript, Python, Lua, Swift, Kotlin).
function M.generic_skeleton(text, lang, max_items)
  if not text or text == "" then
    return ""
  end
  lang = (lang or ""):lower()
  max_items = max_items or 40
  local lines = util.split_lines(text)
  local out = {}
  local i, n = 1, #lines

  local function is_decl(line)
    local t = line:match("^%s*(.-)%s*$")
    if t == "" or t:sub(1, 2) == "//" or t:sub(1, 1) == "#" or t:sub(1, 2) == "--" then
      return false
    end
    local col0 = not line:match("^%s")
    if lang == "go" then
      return col0 and (t:match("^func%s") or t:match("^type%s") or t:match("^const%s") or t:match("^var%s"))
    elseif lang == "zig" then
      return col0 and (t:match("^pub%s+fn%s") or t:match("^fn%s") or t:match("^pub%s+const%s") or t:match("^const%s+[%w_]+%s*=%s*struct") or t:match("^const%s+[%w_]+%s*=%s*enum") or t:match("^const%s+[%w_]+%s*=%s*union"))
    elseif lang == "python" then
      return t:match("^async%s+def%s") or t:match("^def%s") or t:match("^class%s")
    elseif lang == "lua" then
      return col0 and (t:match("^local%s+function%s") or t:match("^function%s"))
    elseif lang == "typescript" or lang == "javascript" or lang == "tsx" or lang == "jsx" or lang == "typescriptreact" or lang == "javascriptreact" then
      return col0 and (t:match("^export%s") or t:match("^async%s+function%s") or t:match("^function%s") or t:match("^interface%s") or t:match("^type%s+[%w_]") or t:match("^class%s") or t:match("^enum%s"))
    elseif lang == "swift" then
      return col0 and (t:match("^public%s") or t:match("^internal%s") or t:match("^open%s") or t:match("^func%s") or t:match("^struct%s") or t:match("^class%s") or t:match("^enum%s") or t:match("^protocol%s"))
    elseif lang == "kotlin" then
      return col0 and (t:match("^fun%s") or t:match("^suspend%s+fun%s") or t:match("^data%s+class%s") or t:match("^class%s") or t:match("^interface%s") or t:match("^object%s") or t:match("^sealed%s") or t:match("^enum%s+class%s"))
    end
    return col0 and (t:match("^pub%s+fn%s") or t:match("^fn%s") or t:match("^func%s") or t:match("^function%s") or t:match("^def%s") or t:match("^class%s") or t:match("^struct%s") or t:match("^type%s"))
  end

  while i <= n and #out < max_items do
    local line = lines[i]
    if is_decl(line) then
      local t = line:match("^%s*(.-)%s*$")
      -- Struct / interface / type blocks (up to 12 lines) keep fields; functions keep signature only
      local is_type_block = (t:match("struct%s*{%s*$") or t:match("interface%s*{%s*$") or t:match("enum%s*{%s*$"))
      if is_type_block then
        local blk = { line }
        local depth = 1
        local j = i + 1
        while j <= n and depth > 0 and #blk < 12 do
          blk[#blk + 1] = lines[j]
          for ch in lines[j]:gmatch("[{}]") do
            depth = depth + (ch == "{" and 1 or -1)
          end
          j = j + 1
        end
        if depth > 0 then
          blk[#blk + 1] = "    // ..."
          blk[#blk + 1] = "}"
        end
        out[#out + 1] = table.concat(blk, "\n")
        i = j
      else
        -- Collapse multi-line signature until `{` or `:` (Python) or `)` (Lua)
        local sig = { line }
        local j = i + 1
        local open_p = select(2, line:gsub("%(", "")) - select(2, line:gsub("%)", ""))
        while j <= n and open_p > 0 and #sig < 6 do
          sig[#sig + 1] = lines[j]
          open_p = open_p + select(2, lines[j]:gsub("%(", "")) - select(2, lines[j]:gsub("%)", ""))
          j = j + 1
        end
        local joined = table.concat(sig, "\n")
        if joined:match("{%s*$") then
          joined = joined:gsub("{%s*$", "{ ... }")
        end
        out[#out + 1] = joined
        i = j
      end
    else
      i = i + 1
    end
  end
  return util.clean_block(table.concat(out, "\n"))
end

--- Identify the (first) type name referred to by an impl's `type` field.
local function impl_type_name(ctx, impl)
  local t = impl:field("type")[1]
  local found
  local function walk(n)
    if found or not n then
      return
    end
    if n:type() == "type_identifier" then
      found = ctx:text(n)
      return
    end
    for c in n:iter_children() do
      walk(c)
    end
  end
  walk(t)
  return found
end

--- L2 extraction.  Returns { [name] = { row = number, text = string } } for each
--- requested name that is *defined* in this file (struct/enum/union/trait/type alias).
--- Text = definition + every `impl Name` / `impl Trait for Name` block (signatures only).
function M.type_defs(ctx, names, skip_impl)
  local want = {}
  for _, n in ipairs(names) do
    want[n] = true
  end
  local defs, impls = {}, {}
  local function scan(parent)
    local derive = {}
    for c in parent:iter_children() do
      local t = c:type()
      if t == "attribute_item" then
        local at = ctx:text(c)
        if at:match("^#%[%s*derive") then
          derive[#derive + 1] = at
        end
      elseif c:named() and not COMMENT[t] then
        if TYPE_ITEMS[t] or t == "trait_item" then
          local nm = name_of(ctx, c)
          if nm and want[nm] and not defs[nm] then
            local text = t == "trait_item" and render_trait(ctx, c) or render_type_item(ctx, c, derive)
            defs[nm] = { row = c:start(), text = text }
          end
        elseif t == "impl_item" then
          local nm = impl_type_name(ctx, c)
          if nm and want[nm] and not (skip_impl and c:id() == skip_impl:id()) then
            local r = render_impl(ctx, c, false)
            if r then
              impls[nm] = impls[nm] or {}
              table.insert(impls[nm], { row = c:start(), text = r })
            end
          end
        elseif t == "mod_item" then
          local nm = name_of(ctx, c)
          local body = c:field("body")[1]
          if body and nm ~= "tests" and nm ~= "test" then
            scan(body)
          end
        end
        derive = {}
      end
    end
  end
  scan(ctx.root)
  local out = {}
  for _, name in ipairs(util.sorted_keys(defs)) do
    local d = defs[name]
    local parts = { d.text }
    local list = impls[name] or {}
    table.sort(list, function(a, b)
      return a.row < b.row
    end)
    for _, im in ipairs(list) do
      parts[#parts + 1] = im.text
    end
    out[name] = { row = d.row, text = table.concat(parts, "\n\n") }
  end
  return out
end

--- All type names defined in a file (for building a name index).
function M.defined_types(ctx)
  local out = {}
  local function scan(parent)
    for c in parent:iter_children() do
      local t = c:type()
      if TYPE_ITEMS[t] or t == "trait_item" then
        local nm = name_of(ctx, c)
        if nm then
          out[#out + 1] = nm
        end
      elseif t == "mod_item" then
        local body = c:field("body")[1]
        if body then
          scan(body)
        end
      end
    end
  end
  scan(ctx.root)
  return out
end

--- Current-file context for L2: top-of-file `use` lines + sibling method signatures of the
--- enclosing impl + top-level function/type declarations outside the current L3 anchor window
--- (so functions declared far above `anchor_row` OR below the cursor are still visible).
function M.current_file_context(ctx, info, max_use, opts)
  max_use = max_use or 30
  opts = opts or {}
  local anchor_row = opts.anchor_row
  local cur_end_row = info and info.end_row or nil
  local parts = {}
  local uses = ctx:use_lines()
  if #uses > 0 and (anchor_row == nil or anchor_row > 0) then
    local keep = {}
    for i = 1, math.min(#uses, max_use) do
      keep[i] = uses[i]
    end
    parts[#parts + 1] = table.concat(keep, "\n")
  end
  if info and info.impl then
    local impl = info.impl
    local sigs = {}
    local list = impl:field("body")[1]
    if list then
      for c in list:iter_children() do
        local t = c:type()
        if (t == "function_item" or t == "function_signature_item") and (not info.node or c:id() ~= info.node:id()) then
          local sr = c:start()
          if anchor_row == nil or sr < anchor_row or (cur_end_row and sr > cur_end_row) then
            sigs[#sigs + 1] = fn_signature(ctx, c, "    ")
          end
        end
      end
    end
    if #sigs > 0 then
      local header = impl_header(ctx, impl)
      parts[#parts + 1] = header .. " {\n" .. table.concat(sigs, "\n") .. "\n}"
    end
  end
  -- Top-level functions/structs/consts in the same file outside [anchor_row, cur_end_row]
  if ctx.root and ctx.lang == "rust" then
    local top_decls = {}
    for c in ctx.root:iter_children() do
      local t = c:type()
      local sr = c:start()
      local outside = (anchor_row == nil) or (sr < anchor_row) or (cur_end_row ~= nil and sr > cur_end_row)
      if outside and (not info or not info.node or c:id() ~= info.node:id()) then
        if t == "function_item" then
          top_decls[#top_decls + 1] = fn_signature(ctx, c, "")
        elseif TYPE_ITEMS[t] and anchor_row ~= nil and anchor_row > 0 then
          top_decls[#top_decls + 1] = render_type_item(ctx, c, nil)
        elseif t == "const_item" and anchor_row ~= nil and anchor_row > 0 then
          top_decls[#top_decls + 1] = node_text_at(ctx, c, "")
        end
      end
      if #top_decls >= 25 then
        break
      end
    end
    if #top_decls > 0 then
      parts[#parts + 1] = table.concat(top_decls, "\n")
    end
  end
  return util.clean_block(table.concat(parts, "\n\n"))
end

M.fn_signature = fn_signature
M.impl_header = impl_header
M.reindent = reindent
return M
