---@module "unwind.export"
--- Markdown export for active Unwind debugging sessions.

local path_util = require('unwind.path')
local source_extract = require('unwind.source_extract')
local ui = require('unwind.ui')
local sidebar = require('unwind.sidebar')
local git = require('unwind.git')
local revisions = require('unwind.revisions')

local M = {}

--- Monotonic counter for unique export buffer identification
local export_seq = 0

--- Default export configuration options
M.defaults = {
  fallback_context_lines = 10,
}

--- Determine a safe markdown code fence string that exceeds any consecutive backticks in code
---@param code string
---@return string fence
local function get_safe_fence(code)
  local max_ticks = 2
  for ticks in code:gmatch('`+') do
    if #ticks > max_ticks then
      max_ticks = #ticks
    end
  end
  return string.rep('`', max_ticks + 1)
end

local function table_cell(text)
  return (
    text
      :gsub('&', '&amp;')
      :gsub('<', '&lt;')
      :gsub('>', '&gt;')
      :gsub('\\', '&#92;')
      :gsub('|', '&#124;')
      :gsub('[\r\n]+', '<br>')
  )
end

local function compact_path(path, root)
  local inside, relative = path_util.is_in_root(path, root)
  if inside then
    return relative
  end
  local parent = vim.fs.dirname(root)
  if parent and parent ~= root then
    inside, relative = path_util.is_in_root(path, parent)
    if inside then
      return '../' .. relative
    end
  end
  return path
end

local function append_session_note(lines, note)
  if type(note) == 'string' and vim.trim(note) ~= '' then
    -- Keep literal note text from changing the report's headings or fences.
    local fence = get_safe_fence(note)
    vim.list_extend(lines, { '## Session note', '', fence .. 'text' })
    vim.list_extend(lines, vim.split(note, '\n', { plain = true }))
    vim.list_extend(lines, { fence, '' })
  end
end

local function append_revisions(lines, session, ctx)
  local recorded, current, changed = revisions.primary_status(session, ctx)
  table.insert(lines, 'Primary checkout at capture: ' .. revisions.describe(recorded))
  if changed or (recorded and not current) then
    table.insert(lines, 'Current primary checkout: ' .. revisions.describe(current))
  end
  vim.list_extend(lines, { 'Runtime revision: ' .. (session.runtime_sha or 'unknown'), '' })
end

local function render_compact(manifest, session, ctx, frames, file_paths, rows, methods, frame_to_method)
  local lines = {
    '# Trace signatures',
    '',
    'Session: ' .. manifest.session_name .. ' · Project: ' .. manifest.project_name,
    string.format(
      'Filter: %s · %d/%d frames included',
      manifest.filter_enabled and 'project only' or 'all sources',
      manifest.included_frames,
      manifest.total_frames
    ),
    'Export scope: ' .. manifest.scope_label,
    'Source detail: declarations from local source',
    'Manual frames are investigation steps.',
    '',
  }
  append_revisions(lines, session, ctx)
  append_session_note(lines, session.note)
  vim.list_extend(lines, { '## Files', '', 'Relative paths start at the project root.', '' })
  for id, path in ipairs(file_paths) do
    table.insert(lines, string.format('- F%d: %s', id, table_cell(path)))
  end
  vim.list_extend(lines, {
    '',
    '## Frames',
    '',
    '| # | Location | Signature or status | Origin |',
    '| ---: | --- | --- | --- |',
  })
  local matched = 0
  for idx, frame in ipairs(frames) do
    local row = rows[idx]
    local location = string.format('F%d:%d', row.file_id, frame.line or 1)
    local col = frame.col or frame.column
    if col and col > 1 then
      location = location .. ':' .. col
    end
    local method = methods[frame_to_method[idx]]
    local status = row.issue or 'Signature unavailable'
    if method then
      matched = matched + 1
      status = 'S' .. method.id
      if row.issue then
        status = status .. '. ' .. row.issue
      end
    elseif frame.method and frame.method ~= '' and frame.method ~= 'file' then
      status = status .. ' Trace method: ' .. frame.method
    end
    if frame.note and frame.note ~= '' then
      status = status .. '\nNote: ' .. frame.note
    end
    for _, detail in ipairs(row.revisions) do
      status = status .. '\n' .. detail
    end
    table.insert(
      lines,
      string.format(
        '| %d | %s | %s | %s |',
        idx,
        location,
        table_cell(status),
        frame.origin == 'manual' and 'manual' or 'trace'
      )
    )
  end

  vim.list_extend(lines, { '', '## Signatures', '' })
  for _, method in ipairs(methods) do
    local origin = method.source_type ~= 'disk' and (' (' .. method.source_type .. ')') or ''
    table.insert(lines, string.format('### S%d F%d:%d%s', method.id, method.file_id, method.start_line, origin))
    table.insert(lines, '')
    local fence = get_safe_fence(method.code)
    table.insert(lines, fence .. (method.lang or ''))
    vim.list_extend(lines, vim.split(method.code, '\n', { plain = true }))
    vim.list_extend(lines, { fence, '' })
  end
  table.insert(
    lines,
    string.format('Coverage: %d/%d included frames, %d distinct signatures.', matched, #frames, #methods)
  )
  table.insert(lines, '')
  return lines
end

--- Build structured Markdown export data from a session
---@param session table
---@param opts? table Export configuration options
---@return { lines: string[], warnings: string[], manifest: table }
function M.build(session, opts, checkouts, work)
  if not session then
    return {
      lines = { '# Unwind Investigation Export', '', '_No active session._' },
      warnings = { 'No active session' },
      manifest = {},
    }
  end

  opts = vim.tbl_deep_extend('force', {}, M.defaults, opts or {})
  if opts.mode ~= nil and opts.mode ~= 'compact' and opts.mode ~= 'full' then
    error('Unwind: Export mode must be full or compact.', 2)
  end
  if opts.scope ~= nil and opts.scope ~= 'all' and opts.scope ~= 'visible' then
    error('Unwind: Export scope must be all or visible.', 2)
  end
  local compact = opts.mode == 'compact'
  local root = session.root or vim.fs.normalize(vim.fn.getcwd())
  local filter_enabled = session.filter_enabled == true
  local raw_frames = session.raw_frames or {}
  local total_frames = #raw_frames
  local scope = opts.scope or (compact and 'visible' or 'all')
  local scope_label = scope == 'all' and 'all committed frames' or 'sidebar-visible committed frames'
  local included_frames = scope == 'visible' and filter_enabled and (session.frames or {}) or raw_frames
  local included_count = #included_frames
  local excluded_count = math.max(0, total_frames - included_count)

  local project_name = vim.fs.basename(root)
  if not project_name or project_name == '' then
    project_name = root
  end

  local session_name = session.name or 'Untitled'
  local sidebar_filter = filter_enabled and 'project source only' or 'all sources'
  local git_ctx = git.context(checkouts)
  if work then
    git_ctx.track_buffer = work.track_buffer
  end

  local warnings = {}
  local manifest = {
    session_name = session_name,
    project_name = project_name,
    filter_enabled = filter_enabled,
    scope = scope,
    scope_label = scope_label,
    total_frames = total_frames,
    included_frames = included_count,
    excluded_frames = excluded_count,
    extracted_methods = {},
    unavailable_sources = 0,
    incomplete_extractions = 0,
    export_bytes = 0,
    export_size = '',
  }

  local lines = {}
  table.insert(lines, '# Unwind Investigation Export')
  table.insert(lines, '')
  table.insert(lines, string.format('Session: %s', session_name))
  table.insert(lines, string.format('Project: %s', project_name))
  table.insert(lines, 'Sidebar filter: ' .. sidebar_filter)
  table.insert(lines, 'Export scope: ' .. scope_label)
  table.insert(lines, 'Source detail: methods and context excerpts from local source')
  table.insert(lines, '')
  if not compact then
    append_revisions(lines, session, git_ctx)
  end
  append_session_note(lines, session.note)

  -- Diagnostic preamble for receiving LLM
  table.insert(lines, '> **Diagnostic Context & Source Revision Notice**')
  table.insert(lines, '> The source code below was extracted from the local repository checkout.')
  table.insert(lines, '> Local sources may differ from the environment where the original trace was captured.')
  table.insert(
    lines,
    '> Manually added debugging steps reflect investigator exploration and do not prove runtime execution.'
  )
  table.insert(lines, '> Distinguish direct code evidence from hypotheses and propose verifiable reproduction steps.')
  table.insert(lines, '')

  -- 2. INVESTIGATION PATH
  table.insert(lines, '## Investigation Path')
  table.insert(lines, '')

  if included_count == 0 then
    table.insert(lines, '_No frames included in export._')
    table.insert(lines, '')
  end

  -- Pre-scan included frames to resolve paths and extract methods with deduplication
  -- Uses a scoped extraction context to avoid redundant file reads and parser creation
  local method_items = {}
  local context_excerpts = 0
  local method_dedup_map = {} -- key: resolved_path + ":" + start_line + ":" + end_line -> method_index
  local frame_to_method_idx = {} -- included_idx -> method_index or nil
  local unavailable_reasons, frame_warnings = {}, {}
  local inline_warning_indexes = {}
  local reported_parser_warnings = {}
  local file_ids, file_paths, compact_rows = {}, {}, {}
  local frame_revision_details = {}
  local canonical_paths = {}
  local compact_root = compact and path_util.real_path(root)

  local function record_unavailable(idx, frame, reason)
    unavailable_reasons[idx] = reason
    table.insert(warnings, string.format('Frame %d (%s): %s', idx, frame.file or frame.path or 'unknown', reason))
    inline_warning_indexes[#warnings] = true
  end

  local extraction_ctx = source_extract.create_context()
  if work then
    work.extraction = extraction_ctx
    extraction_ctx.track_buffer = work.track_buffer
  end
  local function extract_frames()
    for idx, frame in ipairs(included_frames) do
      if work then
        work.checkpoint()
      end
      local location_status = (frame.checkout or frame.source_anchor) and revisions.check(session, frame, git_ctx)
      local details = revisions.location_details(session, frame, location_status)
      frame_revision_details[idx] = details
      local verified_path = location_status and location_status.source_path
      local abs_target = verified_path or frame.resolved_path or frame.path or frame.file
      if abs_target and not path_util.is_absolute(abs_target) then
        abs_target = root .. '/' .. abs_target
      end
      if abs_target and not verified_path then
        local canonical = canonical_paths[abs_target] or git.cached_path(abs_target, git_ctx)
        canonical_paths[abs_target] = canonical
        abs_target = canonical
      end
      if work then
        work.track_buffer(git_ctx.buffers[abs_target])
      end
      local row
      if compact then
        local key = abs_target and path_util.comparison_key(abs_target) or (frame.file or frame.path or '')
        local file_id = file_ids[key]
        if not file_id then
          file_id = #file_paths + 1
          file_ids[key] = file_id
          file_paths[file_id] = abs_target and compact_path(abs_target, compact_root) or 'Unknown file'
        end
        row = { file_id = file_id, revisions = details }
        compact_rows[idx] = row
      end

      local is_available = abs_target
        and (
          (path_util.is_file(abs_target, git_ctx.stat) and (verified_path or frame.navigable ~= false))
          or git_ctx.buffers[abs_target]
        )
      local source_issue
      if location_status and location_status.line then
        source_issue = 'Sync the verified line update before exporting current source for this frame.'
      elseif revisions.needs_review(location_status) then
        source_issue = 'Review the recorded location before using current source.'
      elseif not is_available then
        source_issue = 'Source file unavailable.'
      end

      if source_issue then
        if row then
          row.issue = source_issue
        end
        frame_to_method_idx[idx] = nil
        manifest.unavailable_sources = manifest.unavailable_sources + 1
        record_unavailable(idx, frame, source_issue)
      else
        local extracted, failure = source_extract.extract(abs_target, frame.line, {
          column = frame.col or frame.column,
          method_hint = frame.method,
          fallback_context_lines = opts.fallback_context_lines,
          signature_only = compact,
          disk_only = (verified_path or session.checkout_revisions) and git.outdated(abs_target, git_ctx),
        }, extraction_ctx)

        if row then
          row.issue = failure and failure.message or (extracted and extracted.warning)
        end
        local parser_failure = failure and failure.kind == 'parser'
        if parser_failure and not reported_parser_warnings[failure.message] then
          table.insert(warnings, extracted and extracted.warning or failure.message)
          reported_parser_warnings[failure.message] = true
        end
        if not extracted then
          frame_to_method_idx[idx] = nil
          if not compact and failure and failure.kind == 'out_of_range' then
            manifest.incomplete_extractions = manifest.incomplete_extractions + 1
            record_unavailable(idx, frame, failure.message)
          elseif compact and (not failure or failure.kind ~= 'source') then
            manifest.incomplete_extractions = manifest.incomplete_extractions + 1
            if not parser_failure then
              table.insert(
                warnings,
                string.format(
                  'Method signature unavailable for frame %d: %s:%d. %s',
                  frame.raw_index or idx,
                  frame.file or frame.path or 'unknown',
                  frame.line or 1,
                  failure and failure.message or ''
                )
              )
            end
          else
            manifest.unavailable_sources = manifest.unavailable_sources + 1
            record_unavailable(idx, frame, failure and failure.message or 'Source could not be extracted.')
          end
        else
          if extracted.warning and not parser_failure then
            table.insert(
              warnings,
              string.format('Frame %d (%s): %s', frame.raw_index or idx, frame.file or frame.path, extracted.warning)
            )
            if extracted.kind == 'method' then
              frame_warnings[idx] = extracted.warning
              inline_warning_indexes[#warnings] = true
            end
          end

          local dedup_key = extracted.source_id
            or string.format('%s:%d:%d', abs_target, extracted.start_line, extracted.end_line)
          local existing_method_idx = method_dedup_map[dedup_key]

          if existing_method_idx then
            frame_to_method_idx[idx] = existing_method_idx
          else
            if extracted.kind == 'excerpt' or extracted.incomplete then
              manifest.incomplete_extractions = manifest.incomplete_extractions + 1
            end
            if extracted.kind == 'excerpt' then
              context_excerpts = context_excerpts + 1
            end

            table.insert(method_items, {
              id = #method_items + 1,
              frame_num = frame.raw_index or idx,
              file = frame.file or frame.path,
              resolved_path = abs_target,
              trace_line = frame.line,
              method_name = extracted.name,
              kind = extracted.kind,
              code = extracted.code,
              lang = extracted.lang,
              start_line = extracted.start_line,
              end_line = extracted.end_line,
              source_type = extracted.source_type,
              incomplete = extracted.incomplete or false,
              warning = extracted.kind == 'excerpt' and extracted.warning or nil,
              file_id = row and row.file_id or nil,
            })
            local new_method_idx = #method_items
            method_dedup_map[dedup_key] = new_method_idx
            frame_to_method_idx[idx] = new_method_idx
          end
        end
      end
    end
  end

  if work then
    -- The coroutine driver releases the context on error or cancellation.
    extract_frames()
    extraction_ctx:dispose()
    work.extraction = nil
  else
    local ok_extract, extract_err = pcall(extract_frames)
    extraction_ctx:dispose()
    if not ok_extract then
      error(extract_err)
    end
  end

  manifest.extracted_methods = method_items
  local text_util = require('unwind.text')
  if compact then
    lines = render_compact(
      manifest,
      session,
      git_ctx,
      included_frames,
      file_paths,
      compact_rows,
      method_items,
      frame_to_method_idx
    )
    manifest.export_bytes = #table.concat(lines, '\n')
    manifest.export_size = text_util.format_bytes(manifest.export_bytes)
    return { lines = lines, warnings = warnings, manifest = manifest }
  end

  -- Render Investigation Path items
  local method_frame_links = {}
  for idx, frame in ipairs(included_frames) do
    if work and idx % 64 == 0 then
      work.checkpoint()
    end
    local frame_num = idx
    local method_label = (frame.method and frame.method ~= '') and frame.method or (frame.file or 'Unknown')
    local method_idx = frame_to_method_idx[idx]
    local origin_suffix = (frame.origin == 'manual') and ' [manual]' or ''

    vim.list_extend(lines, { string.format('### Frame %d', frame_num), '', method_label .. origin_suffix, '' })

    local display_file = frame.file or frame.path or 'unknown'
    local line_num = frame.line or 1
    local col_num = frame.col or frame.column
    local file_line_str = (col_num and col_num > 1) and string.format('%s:%d:%d', display_file, line_num, col_num)
      or string.format('%s:%d', display_file, line_num)

    table.insert(lines, string.format('- File: %s', file_line_str))

    if frame.note and frame.note ~= '' then
      table.insert(lines, string.format('- Annotation: %s', frame.note))
    end

    for _, detail in ipairs(frame_revision_details[idx]) do
      table.insert(lines, '- ' .. detail)
    end

    if frame_warnings[idx] then
      table.insert(lines, '- Warning: ' .. frame_warnings[idx])
    end
    if method_idx then
      local m_item = method_items[method_idx]
      local label_prefix = (m_item.kind == 'excerpt') and 'Excerpt' or 'Method'
      table.insert(
        lines,
        string.format('- Source: [%s %d](#%s-%d)', label_prefix, method_idx, label_prefix:lower(), method_idx)
      )
      method_frame_links[method_idx] = method_frame_links[method_idx] or {}
      local trace_location = col_num and col_num > 1 and string.format('%d:%d', line_num, col_num) or tostring(line_num)
      table.insert(
        method_frame_links[method_idx],
        string.format('[Frame %d, line %s](#frame-%d)', frame_num, trace_location, frame_num)
      )
    else
      table.insert(lines, '- Source: Unavailable')
      if unavailable_reasons[idx] then
        table.insert(lines, '- Warning: ' .. unavailable_reasons[idx])
      end
    end

    table.insert(lines, '')
  end

  -- 3. EXTRACTED SOURCE
  table.insert(lines, '## Extracted Source')
  table.insert(lines, '')

  if #method_items == 0 then
    table.insert(lines, '_No source methods extracted._')
    table.insert(lines, '')
  else
    for _, item in ipairs(method_items) do
      if work then
        work.checkpoint()
      end
      local label_prefix = (item.kind == 'excerpt') and 'Excerpt' or 'Method'
      vim.list_extend(lines, { string.format('### %s %d', label_prefix, item.id), '', item.method_name, '' })
      table.insert(lines, string.format('File: %s', item.file))
      if item.source_type and item.source_type ~= 'disk' then
        table.insert(lines, string.format('Source origin: %s', item.source_type))
      end
      table.insert(lines, 'Trace frames: ' .. table.concat(method_frame_links[item.id], ', '))

      if item.kind == 'method' then
        table.insert(lines, string.format('Method lines: %d–%d', item.start_line, item.end_line))
      else
        table.insert(
          lines,
          string.format(
            'Context lines: %d–%d [Excerpt: Tree-sitter unavailable or location outside method]',
            item.start_line,
            item.end_line
          )
        )
      end

      if item.warning then
        table.insert(lines, string.format('Warning: %s', item.warning))
      end

      table.insert(lines, '')
      local fence = get_safe_fence(item.code)
      table.insert(lines, string.format('%s%s', fence, item.lang or ''))
      local code_lines = vim.split(item.code, '\n', { plain = true })
      for idx, c_line in ipairs(code_lines) do
        if work and idx % 256 == 0 then
          work.checkpoint()
        end
        table.insert(lines, c_line)
      end
      table.insert(lines, fence)
      table.insert(lines, '')
    end
  end

  -- 4. EXPORT SUMMARY
  table.insert(lines, '## Export Summary')
  table.insert(lines, '')
  table.insert(lines, string.format('Frames in session: %d', total_frames))
  table.insert(lines, string.format('Frames included: %d', included_count))
  table.insert(lines, string.format('Frames excluded by filter: %d', excluded_count))
  table.insert(lines, string.format('Unique methods extracted: %d', #method_items - context_excerpts))
  table.insert(lines, string.format('Context excerpts: %d', context_excerpts))
  table.insert(lines, string.format('Unavailable sources: %d', manifest.unavailable_sources))
  table.insert(lines, string.format('Incomplete extractions: %d', manifest.incomplete_extractions))

  local size_line_idx = #lines + 1
  table.insert(lines, '') -- placeholder for Export size line

  local warnings_heading = false
  for idx, w in ipairs(warnings) do
    if work and idx % 64 == 0 then
      work.checkpoint()
    end
    if not inline_warning_indexes[idx] then
      if not warnings_heading then
        table.insert(lines, '')
        table.insert(lines, '### Warnings')
        warnings_heading = true
      end
      table.insert(lines, string.format('- %s', w))
    end
  end
  table.insert(lines, '')

  -- Measure final generated output and report deterministic integer-only byte count
  local total_output_bytes = 0
  for _ = 1, 10 do
    lines[size_line_idx] = string.format('Export size: %d bytes', total_output_bytes)
    local doc = table.concat(lines, '\n')
    if #doc == total_output_bytes then
      break
    end
    total_output_bytes = #doc
  end

  -- Guarantee invariant equality
  local final_doc = table.concat(lines, '\n')
  if #final_doc ~= total_output_bytes then
    total_output_bytes = #final_doc
    lines[size_line_idx] = string.format('Export size: %d bytes', total_output_bytes)
    final_doc = table.concat(lines, '\n')
    total_output_bytes = #final_doc
  end
  assert(#final_doc == total_output_bytes, 'Export byte calculation must equal finished document byte length')

  manifest.export_bytes = total_output_bytes
  manifest.export_size = text_util.format_bytes(total_output_bytes)

  return {
    lines = lines,
    warnings = warnings,
    manifest = manifest,
  }
end

--- Export the active session to a new Markdown scratch buffer
---@param session? table Active session (defaults to state.current())
---@param opts? table Export configuration options
---@return integer bufnr Created buffer handle or -1 on error
function M.export_to_buffer(session, opts, checkouts, work)
  local state = require('unwind.state')
  session = session or state.current()

  if not session or not session.raw_frames or #session.raw_frames == 0 then
    vim.notify('Unwind: No active session to export.', vim.log.levels.WARN)
    return -1
  end

  local result = M.build(session, opts, checkouts, work)
  if work then
    work.checkpoint()
  end

  ui.ensure_source_window()
  sidebar.ensure_source_window()

  local bufnr = vim.api.nvim_create_buf(true, false)
  if not bufnr or bufnr == 0 or not vim.api.nvim_buf_is_valid(bufnr) then
    vim.notify('Unwind: Could not allocate export buffer.', vim.log.levels.ERROR)
    return -1
  end

  export_seq = export_seq + 1
  local sname = session.name or 'untitled'
  local clean_name = sname:lower():gsub('[^%w_%-]', '_')
  local session_id = (session.id and session.id ~= '') and session.id or clean_name
  local export_id = string.format('%d_%d', os.time(), export_seq)
  local bufname = string.format('unwind://export/%s/%s', session_id, export_id)

  local ok_name, err_name = pcall(vim.api.nvim_buf_set_name, bufnr, bufname)
  if not ok_name then
    pcall(vim.api.nvim_buf_delete, bufnr, { force = true })
    vim.notify('Unwind: Failed to name export buffer: ' .. tostring(err_name), vim.log.levels.ERROR)
    return -1
  end

  vim.bo[bufnr].buftype = 'nofile'
  vim.bo[bufnr].bufhidden = 'wipe'
  vim.bo[bufnr].swapfile = false
  vim.bo[bufnr].filetype = 'markdown'

  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, result.lines)
  vim.bo[bufnr].modified = false

  vim.api.nvim_set_current_buf(bufnr)

  local warn_count = #result.warnings
  if warn_count > 0 then
    vim.notify(
      string.format('Unwind: Exported to Markdown buffer with %d warning(s).', warn_count),
      vim.log.levels.WARN
    )
  else
    vim.notify('Unwind: Exported debugging session to Markdown buffer.', vim.log.levels.INFO)
  end

  return bufnr
end

--- Build a full report in slices while the originating view is still current.
function M.export_in_background(session, opts, checkouts, is_current, complete)
  local uv = vim.uv or vim.loop
  local observed = {}
  local deadline
  local work = {
    checkpoint = function()
      if uv.hrtime() >= deadline then
        coroutine.yield()
      end
    end,
    track_buffer = function(buf)
      if buf and observed[buf] == nil then
        observed[buf] = vim.api.nvim_buf_get_changedtick(buf)
      end
    end,
  }
  local worker = coroutine.create(function()
    local snapshot = vim.tbl_extend('force', {}, session, vim.deepcopy({
      raw_frames = session.raw_frames,
      frames = session.frames,
    }))
    work.checkpoint()
    M.export_to_buffer(snapshot, opts, checkouts, work)
  end)

  local stopped = false
  local function stop()
    stopped = true
    if work.extraction then
      work.extraction:dispose()
      work.extraction = nil
    end
  end
  local function advance()
    if stopped then
      return
    end
    local changed
    for buf, tick in pairs(observed) do
      if not vim.api.nvim_buf_is_loaded(buf) or vim.api.nvim_buf_get_changedtick(buf) ~= tick then
        changed = true
        break
      end
    end
    if changed or not is_current() then
      stop()
      complete()
      vim.notify('Unwind: Export skipped because the view or source changed.', vim.log.levels.INFO)
      return
    end
    deadline = uv.hrtime() + 8 * 1000 * 1000
    local ok, err = coroutine.resume(worker)
    if ok and coroutine.status(worker) ~= 'dead' then
      vim.defer_fn(advance, 1)
      return
    end
    stop()
    complete()
    if not ok then
      vim.notify('Unwind: Could not build the export: ' .. tostring(err), vim.log.levels.ERROR)
    end
  end
  vim.schedule(advance)
  return stop
end

return M
