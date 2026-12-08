---@module "unwind.method_anchor"
--- Verify same-file coordinate shifts using exact, named Tree-sitter methods.
local git = require('unwind.git')
local location = require('unwind.location')
local source_extract = require('unwind.source_extract')

local M = {}
local max_bytes = 256 * 1024
local scopes = {
  class = true,
  singleton_class = true,
  module = true,
  class_definition = true,
  class_declaration = true,
  namespace_definition = true,
  impl_item = true,
  mod_item = true,
}
local declaration_wrappers = { decorated_definition = true, export_statement = true }

local function identity(lang, node, text)
  local name = location.get_function_name(lang, node, text)
  if not name or name == '' then
    return
  end
  local parts = { name }
  local parent = node:parent()
  while parent do
    if location.is_function_node(lang, parent) or scopes[parent:type()] then
      local scope = location.get_function_name(lang, parent, text)
      local target = parent:field('type')[1] or parent:field('value')[1]
      scope = scope or (target and vim.treesitter.get_node_text(target, text))
      if not scope or scope == '' then
        return
      end
      parts[#parts + 1] = parent:type() .. ':' .. scope
    end
    parent = parent:parent()
  end
  return table.concat(parts, '\n')
end

local function short_name(name)
  local declaration = name:match('^[^\n]+') or ''
  local leaf = declaration:match('[^.:#+]+$')
  return leaf and leaf:match('^[%a_][%w_]*$')
end

local function source_index(file, ctx, from_buffer)
  local buf = from_buffer and ctx.buffers[file]
  local key = file .. '\0' .. (buf or 'disk')
  ctx.method_indexes = ctx.method_indexes or {}
  if ctx.method_indexes[key] ~= nil then
    return ctx.method_indexes[key] or nil
  end
  ctx.method_indexes[key] = false

  local lang = source_extract.detect_parser_lang(file, buf or nil)
  if not location.adapters[lang] then
    return
  end
  local lines
  if buf then
    if vim.api.nvim_buf_get_offset(buf, vim.api.nvim_buf_line_count(buf)) > max_bytes then
      return
    end
    lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  else
    local stat = git.source_stat(file, ctx)
    if not stat or stat.size > max_bytes then
      return
    end
    lines = git.disk_lines(file, ctx)
  end
  if not lines then
    return
  end
  local text = table.concat(lines, '\n')
  if #text > max_bytes then
    return
  end
  local ok, root = pcall(function()
    return vim.treesitter.get_string_parser(text, lang):parse()[1]:root()
  end)
  if not ok or not root or root:has_error() then
    return
  end

  local methods, pending = {}, { root }
  while #pending > 0 do
    local node = table.remove(pending)
    if location.is_function_node(lang, node) then
      local name = identity(lang, node, text)
      if name and name ~= '' then
        local row, col, last, end_col = node:range()
        methods[#methods + 1] = {
          name = name,
          node = node,
          row = row,
          col = col,
          last = last,
          end_col = end_col,
        }
      end
    end
    for child in node:iter_children() do
      if child:named() then
        pending[#pending + 1] = child
      end
    end
  end
  local by_name, by_short_name = {}, {}
  for _, method in ipairs(methods) do
    if by_name[method.name] == nil then
      by_name[method.name] = method
    else
      by_name[method.name] = false
    end
    local name = short_name(method.name)
    if name then
      by_short_name[name] = by_short_name[name] == nil and method or false
    end
  end
  local index = { methods = methods, by_name = by_name, by_short_name = by_short_name, text = text }
  ctx.method_indexes[key] = index
  return index
end

local function contains(method, row, col)
  return row >= method.row
    and row <= method.last
    and (row ~= method.last or method.end_col > 0)
    and (not col or row > method.row or col >= method.col)
    and (not col or row < method.last or col < method.end_col)
end

function M.trace_name(frame)
  if frame.origin ~= 'stacktrace' then
    return
  end
  local name = vim.trim((frame.method or ''):gsub('^async%s+', ''):gsub('%b()$', ''))
  if name:match('^[%a_][%w_.$:#+]*$') then
    return short_name(name)
  end
end

-- A plain trace has no source snapshot. A unique declaration elsewhere in the
-- same file can still show that its recorded coordinate needs review.
function M.suggest_location(file, frame, ctx, from_buffer)
  local name = M.trace_name(frame)
  if not name then
    return
  end
  local index = source_index(file, ctx, from_buffer)
  local candidate = index and index.by_short_name[name]
  if candidate and not contains(candidate, (frame.line or 1) - 1) then
    return { line = candidate.row + 1, col = candidate.col + 1, end_line = candidate.last + 1 }
  end
end

function M.trace_mismatch(file, frame, ctx, from_buffer)
  if frame.method_anchor and short_name(frame.method_anchor.name) == M.trace_name(frame) then
    return false
  end
  return M.suggest_location(file, frame, ctx, from_buffer) ~= nil
end

local function fingerprint(index, method)
  if not method.digest then
    local node = method.node
    while node:parent() and declaration_wrappers[node:parent():type()] do
      node = node:parent()
    end
    method.digest = vim.fn.sha256(vim.treesitter.get_node_text(node, index.text))
  end
  return method.digest
end

function M.capture(file, frame, ctx, from_buffer)
  local index = source_index(file, ctx, from_buffer)
  if not index then
    return
  end
  local row = (frame.line or 1) - 1
  local col = (frame.col or 1) > 1 and frame.col - 1 or nil
  local selected
  for _, method in ipairs(index.methods) do
    if contains(method, row, col) then
      if selected then
        return
      end
      selected = method
    end
  end
  if selected and index.by_name[selected.name] then
    return {
      path = file,
      name = selected.name,
      digest = fingerprint(index, selected),
      offset = row - selected.row,
    }
  end
end

function M.find(file, frame, ctx, from_buffer)
  local index = source_index(file, ctx, from_buffer)
  if not index then
    return
  end
  local anchor = frame.method_anchor
  local candidate = index.by_name[anchor.name]
  if candidate == false then
    return nil, 'Several methods match the recorded method name.'
  end
  if candidate and fingerprint(index, candidate) == anchor.digest then
    local line = candidate.row + anchor.offset + 1
    if contains(candidate, line - 1) and git.anchor(file, line, ctx, from_buffer) == frame.source_anchor then
      return line
    end
  end
  return nil, 'The recorded method changed or could not be matched uniquely.'
end

return M
