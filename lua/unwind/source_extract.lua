-- lua/unwind/source_extract.lua
-- Source method extraction using Tree-sitter AST and fallback excerpts
-- Reads from loaded Neovim buffers (including unsaved edits) or directly from disk

local path_util = require('unwind.path')
local location = require('unwind.location')

local M = {}

--- Detect markdown code fence language identifier from file extension or path
---@param fpath string
---@return string
function M.detect_fence_lang(fpath)
  if not fpath then
    return ''
  end
  local ext = fpath:match('%.([%w_]+)$')
  if not ext then
    return ''
  end
  ext = ext:lower()
  local map = {
    lua = 'lua',
    py = 'python',
    rb = 'ruby',
    js = 'javascript',
    ts = 'typescript',
    jsx = 'javascript',
    tsx = 'typescript',
    rs = 'rust',
    go = 'go',
    c = 'c',
    h = 'c',
    cpp = 'cpp',
    hpp = 'cpp',
    cc = 'cpp',
    java = 'java',
    cs = 'csharp',
    sh = 'bash',
    json = 'json',
    yml = 'yaml',
    yaml = 'yaml',
  }
  return map[ext] or ext
end

function M.detect_parser_lang(path, buf)
  local fallback = M.detect_fence_lang(path)
  local ok, filetype = pcall(vim.filetype.match, { filename = path, buf = buf })
  local lang = ok and filetype and filetype ~= '' and filetype or fallback
  local parser_lang = vim.treesitter.language.get_lang(lang)
  if parser_lang == lang and (lang == 'cs' or lang == 'csharp') then
    return 'c_sharp'
  end
  return parser_lang or lang
end

local function index_loaded_buffers()
  local buffers = {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) then
      local name = vim.api.nvim_buf_get_name(buf)
      if name ~= '' then
        local path = path_util.real_path(name)
        if not buffers[path] then
          buffers[path] = buf
        end
      end
    end
  end
  return buffers
end

--- Read source lines and metadata without modifying editor window/buffer state.
--- Uses loaded Neovim buffer (including unsaved modifications) if one exists for the canonical path;
--- otherwise reads cleanly from disk.
---@param abs_path string
---@param disk_only? boolean
---@param ctx? table Extraction context
---@return { lines: string[], source_type: string, is_modified: boolean, bufnr?: integer }?
function M.read_source(abs_path, disk_only, ctx)
  if not abs_path or abs_path == '' then
    return nil
  end

  local norm_path = vim.fs.normalize(abs_path, { expand_env = false })
  local real_path = path_util.real_path(norm_path)

  local target_bufnr
  if not disk_only then
    local buffers = ctx and ctx.buffers or index_loaded_buffers()
    if ctx then
      ctx.buffers = buffers
    end
    target_bufnr = buffers[real_path]
  end

  if target_bufnr and vim.api.nvim_buf_is_loaded(target_bufnr) then
    if ctx and ctx.track_buffer then
      ctx.track_buffer(target_bufnr)
    end
    local is_mod = vim.bo[target_bufnr].modified
    local lines = vim.api.nvim_buf_get_lines(target_bufnr, 0, -1, false)
    return {
      lines = lines,
      source_type = is_mod and 'buffer (unsaved)' or 'buffer',
      is_modified = is_mod,
      bufnr = target_bufnr,
    }
  end

  -- Fallback to reading file directly from disk
  if not path_util.is_file(norm_path) and not path_util.is_file(abs_path) then
    return nil
  end

  local f = io.open(norm_path, 'r') or io.open(abs_path, 'r')
  if not f then
    return nil
  end
  local content = f:read('*a')
  f:close()

  if not content then
    return nil
  end

  local lines = vim.split(content:gsub('\r\n', '\n'), '\n', { plain = true })
  if content == '' or content:sub(-1) == '\n' then
    -- A final line terminator does not create another source line.
    table.remove(lines)
  end
  return {
    lines = lines,
    source_type = 'disk',
    is_modified = false,
  }
end

--- Check if method name in trace and extracted method clearly disagree
---@param trace_method? string
---@param extracted_name? string
---@return boolean disagree
function M.methods_disagree(trace_method, extracted_name)
  -- Older path-only frames used "file" as their method label.
  if not trace_method or trace_method == '' or trace_method == 'file' or not extracted_name or extracted_name == '' then
    return false
  end

  local tm = trace_method:lower()
  local em = extracted_name:lower()

  -- Remove common prefixes/qualifiers like Class#method or Mod::Class.method
  local bare_tm = tm:match('[#:%.]([^#:%.]+)$') or tm
  local bare_em = em:match('[#:%.]([^#:%.]+)$') or em

  -- Strip trailing parentheses or args
  bare_tm = bare_tm:match('^([%w_]+)') or bare_tm
  bare_em = bare_em:match('^([%w_]+)') or bare_em

  if bare_tm == bare_em or bare_tm:find(bare_em, 1, true) or bare_em:find(bare_tm, 1, true) then
    return false
  end

  -- Special case: block or anonymous in trace is not a mismatch against enclosing method
  if bare_tm == 'block' or bare_tm:match('^block') or bare_tm == 'eval' or bare_tm == '<top>' or bare_tm == 'main' then
    return false
  end

  return true
end

--- Create a scoped extraction context to reuse parsed files and methods within a single export
---@return table context
function M.create_context()
  local ctx = {
    sources = {}, -- abs_path -> source record or false
    methods = {}, -- "abs_path:start_row:end_row" -> method record
    temp_buffers = {}, -- scratch buffers allocated by this context
  }

  function ctx:dispose()
    for _, bufnr in ipairs(self.temp_buffers) do
      if bufnr and vim.api.nvim_buf_is_valid(bufnr) then
        pcall(vim.api.nvim_buf_delete, bufnr, { force = true })
      end
    end
    self.sources = {}
    self.methods = {}
    self.temp_buffers = {}
  end

  return ctx
end

-- Stop at the syntax node that begins the body. Some grammars expose the
-- declaration boundary more directly, including for empty or one-line methods.
local function extract_signature(node, lang, buf)
  local start_row, start_col = node:range()
  local end_row, end_col
  if lang == 'lua' or lang == 'ruby' then
    local header_end = node:field('parameters')[1]
    if lang == 'ruby' then
      header_end = header_end or node:field('name')[1]
    end
    if header_end then
      local _, _, row, col = header_end:range()
      end_row, end_col = row, col
    end
  elseif lang == 'python' then
    for child in node:iter_children() do
      if child:type() == ':' then
        local _, _, row, col = child:range()
        end_row, end_col = row, col
        break
      end
    end
  else
    local body = node:field('body')[1]
    if body then
      end_row, end_col = body:range()
    end
  end

  if not end_row or (start_row == end_row and start_col >= end_col) then
    return nil
  end
  local lines = vim.api.nvim_buf_get_text(buf, start_row, start_col, end_row, end_col, {})
  return vim.trim(table.concat(lines, '\n'))
end

---@class UnwindSourceExtractOptions
---@field column? number
---@field col? number
---@field method_hint? string
---@field fallback_context_lines? number
---@field signature_only? boolean
---@field disk_only? boolean

---@class UnwindSourceExtract
---@field kind "method"|"signature"|"excerpt"
---@field name string
---@field code string
---@field lang string
---@field start_line number
---@field end_line number
---@field trace_line number
---@field source_type string
---@field incomplete? boolean
---@field warning? string
---@field source_id? string

--- Extract enclosing method, signature, or context excerpt for a frame
---@param abs_path string
---@param target_line number
---@param opts? UnwindSourceExtractOptions
---@param ctx? table Optional per-export extraction context for caching
---@return UnwindSourceExtract?
---@return {kind: string, message: string}? failure
function M.extract(abs_path, target_line, opts, ctx)
  opts = opts or {}
  local method_hint = opts.method_hint
  local fallback_lines_count = math.floor(opts.fallback_context_lines or 10)
  local cache_key = opts.disk_only and (abs_path .. '\0disk') or abs_path

  local file_entry = nil
  if ctx and ctx.sources then
    file_entry = ctx.sources[cache_key]
  end

  if file_entry == false then
    return nil, { kind = 'source', message = 'Source could not be read.' }
  end

  if not file_entry then
    local src = M.read_source(abs_path, opts.disk_only, ctx)
    if not src then
      if ctx and ctx.sources then
        ctx.sources[cache_key] = false
      end
      return nil, { kind = 'source', message = 'Source could not be read.' }
    end

    local fence_lang = M.detect_fence_lang(abs_path)
    local scratch_buf = nil
    local owns_scratch = false

    if vim.treesitter and vim.treesitter.get_parser then
      if src.bufnr then
        scratch_buf = src.bufnr
      else
        scratch_buf = vim.api.nvim_create_buf(false, true)
        owns_scratch = true
        if ctx and ctx.temp_buffers then
          table.insert(ctx.temp_buffers, scratch_buf)
        end
        pcall(vim.api.nvim_buf_set_lines, scratch_buf, 0, -1, false, src.lines)
      end
    end

    local lang_to_use = M.detect_parser_lang(abs_path, scratch_buf)
    local ts_parser = nil
    if scratch_buf then
      local ok_p, p = pcall(vim.treesitter.get_parser, scratch_buf, lang_to_use)
      if ok_p and p then
        local ok_parse, trees = pcall(p.parse, p)
        if ok_parse and trees and trees[1] then
          ts_parser = p
        end
      end
    end

    file_entry = {
      lines = src.lines,
      total_lines = #src.lines,
      source_type = src.source_type,
      fence_lang = fence_lang,
      lang_to_use = lang_to_use,
      scratch_buf = scratch_buf,
      owns_scratch = owns_scratch,
      ts_parser = ts_parser,
    }

    if ctx and ctx.sources then
      ctx.sources[cache_key] = file_entry
    end
  end

  local lines = file_entry.lines
  local total_lines = file_entry.total_lines
  local fence_lang = file_entry.fence_lang
  local lang_to_use = file_entry.lang_to_use
  local scratch_buf = file_entry.scratch_buf
  local ts_parser = file_entry.ts_parser

  local extracted = nil
  local enclosing_method_found = false
  local line_out_of_range = target_line and (target_line < 1 or target_line > total_lines)

  -- Attempt Tree-sitter extraction
  if scratch_buf and ts_parser and not line_out_of_range then
    local ts_row = math.max(0, (target_line or 1) - 1)
    local target_line_text = lines[ts_row + 1] or ''
    local line_len = #target_line_text

    -- Compute candidate 0-indexed byte columns
    local first_non_ws_byte = target_line_text:find('%S')
    local fallback_col = first_non_ws_byte and (first_non_ws_byte - 1) or 0

    local raw_col = opts.column or opts.col
    local primary_col = nil
    if type(raw_col) == 'number' and raw_col >= 1 then
      primary_col = math.floor(raw_col) - 1
      if primary_col < 0 or primary_col >= line_len then
        primary_col = nil
      end
    end

    local function find_enclosing_function_at(col)
      local ok_node, n = pcall(ts_parser.named_node_for_range, ts_parser, { ts_row, col, ts_row, col })
      if not ok_node or not n then
        return nil
      end
      ---@type TSNode?
      local cur = n
      while cur do
        if location.is_function_node(lang_to_use, cur) then
          return cur
        end
        cur = cur:parent()
      end
      return nil
    end

    local func_node = nil
    if primary_col then
      func_node = find_enclosing_function_at(primary_col)
    end
    if not func_node then
      func_node = find_enclosing_function_at(fallback_col)
    end
    if not func_node and primary_col ~= 0 and fallback_col ~= 0 and line_len > 0 then
      func_node = find_enclosing_function_at(0)
    end

    if func_node then
      enclosing_method_found = true
      local s_row, s_col, e_row, e_col = func_node:range()
      local method_cache_key = string.format(
        '%s:%d:%d:%d:%d:%s',
        cache_key,
        s_row,
        s_col,
        e_row,
        e_col,
        opts.signature_only and 'signature' or 'method'
      )
      if ctx and ctx.methods and ctx.methods[method_cache_key] then
        extracted = ctx.methods[method_cache_key]
      else
        local end_exclusive = (e_col == 0 and e_row > s_row) and e_row or (e_row + 1)
        local code
        if opts.signature_only then
          code = extract_signature(func_node, lang_to_use, scratch_buf)
        else
          local last_row, last_col = e_row, e_col
          if e_col == 0 and e_row > s_row then
            last_row, last_col = e_row - 1, #lines[e_row]
          end
          code = table.concat(vim.api.nvim_buf_get_text(scratch_buf, s_row, s_col, last_row, last_col, {}), '\n')
        end
        if code and code ~= '' then
          extracted = {
            kind = opts.signature_only and 'signature' or 'method',
            name = location.get_function_name(lang_to_use, func_node, scratch_buf),
            code = code,
            lang = fence_lang,
            start_line = s_row + 1,
            end_line = end_exclusive,
            source_type = file_entry.source_type,
            incomplete = false,
            source_id = method_cache_key,
          }
          if ctx and ctx.methods then
            ctx.methods[method_cache_key] = extracted
          end
        end
      end
    end
  end

  if not ctx and file_entry.owns_scratch and scratch_buf then
    pcall(vim.api.nvim_buf_delete, scratch_buf, { force = true })
  end

  if extracted then
    local result = vim.tbl_extend('force', {}, extracted, {
      name = extracted.name or method_hint or 'anonymous',
      trace_line = target_line,
    })
    if M.methods_disagree(method_hint, result.name) then
      result.warning = string.format("Extracted method '%s' differs from trace method '%s'", result.name, method_hint)
    end
    return result
  end

  local failure
  if line_out_of_range then
    failure = {
      kind = 'out_of_range',
      message = string.format(
        'Recorded line %d is outside the current source (%d %s).',
        target_line,
        total_lines,
        total_lines == 1 and 'line' or 'lines'
      ),
    }
  elseif not ts_parser then
    local message = lang_to_use == '' and 'Could not determine the Tree-sitter language for this source.'
      or string.format(
        "Tree-sitter parser for '%s' is unavailable or could not parse the source."
          .. ' Install or update the parser in Neovim.',
        lang_to_use
      )
    failure = { kind = 'parser', message = message }
  else
    local message = enclosing_method_found and 'The parser did not expose a supported signature boundary.'
      or 'No enclosing method declaration at the recorded source location.'
    failure = { kind = 'location', message = message }
  end
  if opts.signature_only or line_out_of_range then
    return nil, failure
  end

  -- Fallback: extract context lines around target_line
  if target_line and total_lines > 0 then
    local half = math.floor(fallback_lines_count / 2)
    local s_idx = math.max(1, target_line - half)
    local e_idx = math.min(total_lines, s_idx + fallback_lines_count - 1)
    if e_idx - s_idx + 1 < fallback_lines_count then
      s_idx = math.max(1, e_idx - fallback_lines_count + 1)
    end

    local snippet_lines = {}
    for i = s_idx, e_idx do
      table.insert(snippet_lines, lines[i])
    end

    return {
      kind = 'excerpt',
      name = method_hint or string.format('line %d', target_line),
      code = table.concat(snippet_lines, '\n'),
      lang = fence_lang,
      start_line = s_idx,
      end_line = e_idx,
      trace_line = target_line,
      source_type = file_entry.source_type,
      incomplete = true,
      warning = failure.message .. ' Exported a context excerpt.',
    },
      failure
  end

  return nil
end

return M
