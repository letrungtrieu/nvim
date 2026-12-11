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

local function render_items(ctx, parent, indent, out, names)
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
        local lines
        if TYPE_ITEMS[t] and is_pub(c) then
          lines = render_type_item(ctx, c, derive)
          names[#names + 1] = name_of(ctx, c)
        elseif t == "trait_item" and is_pub(c) then
          lines = render_trait(ctx, c)
          names[#names + 1] = name_of(ctx, c)
        elseif t == "function_item" and is_pub(c) then
          lines = fn_signature(ctx, c, "")
        elseif t == "impl_item" then
          if c:field("trait")[1] then
            lines = impl_header(ctx, c) .. " { ... }"
          else
            lines = render_impl(ctx, c, true)
          end
        elseif t == "mod_item" then
          local nm = c:field("name")[1]
          local name = nm and ctx:text(nm) or ""
          local body = c:field("body")[1]
          if name ~= "tests" and name ~= "test" and is_pub(c) then
            if body then
              local inner = {}
              render_items(ctx, body, "    ", inner, names)
              if #inner > 0 then
                lines = "pub mod " .. name .. " {\n" .. table.concat(inner, "\n") .. "\n}"
              end
            else
              lines = "pub mod " .. name .. ";"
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

--- L1: public-API skeleton of a file.
function M.skeleton(ctx)
  local out, names = {}, {}
  render_items(ctx, ctx.root, "", out, names)
  return util.clean_block(table.concat(out, "\n")), names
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
--- enclosing impl (current function excluded).
function M.current_file_context(ctx, info, max_use)
  max_use = max_use or 30
  local parts = {}
  local uses = ctx:use_lines()
  if #uses > 0 then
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
        if (t == "function_item" or t == "function_signature_item") and c:id() ~= info.node:id() then
          sigs[#sigs + 1] = fn_signature(ctx, c, "    ")
        end
      end
    end
    if #sigs > 0 then
      local header = impl_header(ctx, impl)
      parts[#parts + 1] = header .. " {\n" .. table.concat(sigs, "\n") .. "\n}"
    end
  end
  return util.clean_block(table.concat(parts, "\n\n"))
end

M.fn_signature = fn_signature
M.impl_header = impl_header
M.reindent = reindent
return M
