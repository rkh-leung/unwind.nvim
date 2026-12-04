---@module "unwind.navigation"
--- Buffer navigation, cursor jumping, frame cycling, file cycling, and quickfix export.

local parser = require('unwind.parser')
local path_util = require('unwind.path')
local decorator = require('unwind.decorator')
local ui = require('unwind.ui')
local git = require('unwind.git')
local revisions = require('unwind.revisions')

local function get_sidebar()
  return require('unwind.sidebar')
end

local M = {}

--- Check availability of a file path against root
---@param file_path string
---@param root string
---@param path_mappings? table<string, string>
---@param resolution_opts? table Shared parser options for an availability pass
---@return boolean available
---@return string resolved_path
function M.check_file_availability(file_path, root, path_mappings, resolution_opts)
  if not file_path or file_path == '' or parser.is_non_navigable_path(file_path) then
    return false, file_path
  end

  local norm_opts = resolution_opts or {
    root = root,
    path_mappings = path_mappings,
  }
  local _, resolved, _ = parser.resolve_and_normalize_path(file_path, norm_opts)

  local target_path = resolved
  if not path_util.is_absolute(target_path) then
    target_path = root .. '/' .. target_path
  end
  target_path = vim.fs.normalize(target_path)

  if path_util.is_file(target_path, norm_opts.stat_cache) then
    return true, target_path
  end

  return false, target_path
end

--- Jump to a specific frame by index in active session
---@param session table
---@param idx number
---@return boolean selected
---@return boolean opened
function M.jump_to_frame(session, idx)
  if not session or not session.frames or #session.frames == 0 then
    vim.notify('Unwind: No active stacktrace.', vim.log.levels.WARN)
    return false, false
  end

  if idx < 1 then
    idx = 1
  elseif idx > #session.frames then
    idx = #session.frames
  end

  local frame = session.frames[idx]
  local root = session.root or vim.fs.normalize(vim.fn.getcwd())
  local status = frame.location_status
  if frame.source_anchor then
    local ctx = git.context()
    ctx.source_only = true
    status = revisions.check(session, frame, ctx)
    if revisions.update_status(session, frame, status) then
      get_sidebar().render(session)
    end
  end

  if revisions.needs_review(status) then
    session.active_index = idx
    session.active_file_index = frame.file_index or 0
    decorator.clear()
    get_sidebar().set_active(session, idx)
    vim.notify('Unwind: Recorded source changed. Use :UnwindLocation to review it.', vim.log.levels.WARN)
    return true, false
  end

  -- Fast-path availability check on selection
  local file_entry = (frame.file_index and session.files) and session.files[frame.file_index] or nil
  local target_candidate = (status and status.source_path)
    or (file_entry and file_entry.canonical_resolved)
    or frame.resolved_path
    or frame.file

  local is_avail = false
  local resolved_path = target_candidate
  if not parser.is_non_navigable_path(frame.file) and target_candidate and target_candidate ~= '' then
    local check_path = target_candidate
    if not path_util.is_absolute(check_path) then
      check_path = root .. '/' .. check_path
    end
    check_path = vim.fs.normalize(check_path)
    if path_util.is_file(check_path) then
      is_avail = true
      resolved_path = check_path
    end
  end

  if file_entry then
    file_entry.available = is_avail
    if is_avail then
      file_entry.canonical_resolved = resolved_path
    end
  end

  if not is_avail or parser.is_non_navigable_path(frame.file) then
    session.active_index = idx
    if frame.file_index and session.files[frame.file_index] then
      session.active_file_index = frame.file_index
    else
      for f_idx, f_ent in ipairs(session.files or {}) do
        if (f_ent.resolved_path and f_ent.resolved_path == frame.resolved_path) or f_ent.file == frame.file then
          session.active_file_index = f_idx
          break
        end
      end
    end

    decorator.clear()
    get_sidebar().set_active(session, idx)
    vim.notify('Unwind: File not found: ' .. tostring(frame.file), vim.log.levels.WARN)
    return true, false
  end

  ui.ensure_source_window()
  get_sidebar().ensure_source_window()

  local target_path = resolved_path or frame.resolved_path or frame.file
  if not path_util.is_absolute(target_path) then
    target_path = root .. '/' .. target_path
  end
  target_path = vim.fs.normalize(target_path)

  local current_path = vim.fs.normalize(vim.api.nvim_buf_get_name(0))

  if target_path ~= current_path then
    local existing_buf = vim.fn.bufnr(target_path)
    local already_loaded = existing_buf ~= -1
      and vim.api.nvim_buf_is_valid(existing_buf)
      and vim.api.nvim_buf_is_loaded(existing_buf)

    if already_loaded then
      vim.api.nvim_set_current_buf(existing_buf)
    else
      local ok, err = pcall(vim.cmd.edit, vim.fn.fnameescape(target_path))
      if not ok then
        vim.notify(
          'Unwind: Could not open file ' .. tostring(frame.file) .. ': ' .. tostring(err),
          vim.log.levels.ERROR
        )
        session.active_index = idx
        decorator.clear()
        get_sidebar().set_active(session, idx)
        return true, false
      end
    end
  end

  local bufnr = vim.api.nvim_get_current_buf()
  if
    (frame.original_location or (status and status.source_path))
    and git.outdated(git.path(target_path), git.context())
  then
    pcall(vim.cmd, string.format('%dchecktime', bufnr))
    if git.outdated(git.path(target_path), git.context()) then
      session.active_index = idx
      decorator.clear()
      get_sidebar().set_active(session, idx)
      vim.notify('Unwind: Reload the source buffer before jumping to the recorded line.', vim.log.levels.WARN)
      return true, false
    end
  end
  local line_count = vim.api.nvim_buf_line_count(bufnr)
  local target_line = math.max(1, math.min((status and status.line) or frame.line or 1, line_count))
  local target_col = math.max(0, (frame.col or 1) - 1)

  local line_str = vim.api.nvim_buf_get_lines(bufnr, target_line - 1, target_line, false)[1] or ''
  if
    status
    and status.source_path
    and frame.method_anchor
    and vim.fn.sha256((line_str:gsub('\r$', ''))) ~= frame.source_anchor
  then
    session.active_index = idx
    decorator.clear()
    get_sidebar().set_active(session, idx)
    vim.notify('Unwind: Source changed before the jump. Use :UnwindLocation to review it.', vim.log.levels.WARN)
    return true, false
  end
  local max_col = math.max(0, #line_str - 1)
  local clamped_col = math.min(target_col, max_col)
  if not pcall(vim.api.nvim_win_set_cursor, 0, { target_line, clamped_col }) then
    pcall(vim.api.nvim_win_set_cursor, 0, { target_line, 0 })
  end

  session.active_index = idx
  if frame.file_index and session.files and session.files[frame.file_index] then
    session.active_file_index = frame.file_index
  else
    for f_idx, f_ent in ipairs(session.files or {}) do
      if (f_ent.resolved_path and f_ent.resolved_path == frame.resolved_path) or f_ent.file == frame.file then
        session.active_file_index = f_idx
        break
      end
    end
  end

  decorator.render(bufnr, target_line, idx, frame.method, frame.file, #session.frames, {
    origin = frame.origin,
    note = frame.note,
  })
  get_sidebar().set_active(session, idx)
  return true, true
end

--- Jump to a specific file by index
---@param session table
---@param file_idx number
---@return boolean success
function M.jump_to_file(session, file_idx)
  if not session or not session.files or #session.files == 0 then
    vim.notify('Unwind: No active stacktrace files.', vim.log.levels.WARN)
    return false
  end

  if file_idx < 1 then
    file_idx = 1
  elseif file_idx > #session.files then
    file_idx = #session.files
  end

  local file_entry = session.files[file_idx]
  local target_frame_idx = file_entry.primary_frame_index
  if not target_frame_idx or not session.frames[target_frame_idx] then
    for idx, frame in ipairs(session.frames) do
      if (frame.resolved_path and frame.resolved_path == file_entry.resolved_path) or frame.file == file_entry.file then
        target_frame_idx = idx
        break
      end
    end
  end

  if target_frame_idx then
    local selected, _ = M.jump_to_frame(session, target_frame_idx)
    return selected
  end

  return false
end

--- Cycle sequentially to next unique file
---@param session table
function M.next_file(session)
  if not session or not session.files or #session.files == 0 then
    vim.notify('Unwind: No active stacktrace files.', vim.log.levels.WARN)
    return
  end
  local total = #session.files
  local start = session.active_file_index or 0
  local candidate = (start % total) + 1
  M.jump_to_file(session, candidate)
end

--- Cycle sequentially to previous unique file
---@param session table
function M.prev_file(session)
  if not session or not session.files or #session.files == 0 then
    vim.notify('Unwind: No active stacktrace files.', vim.log.levels.WARN)
    return
  end
  local total = #session.files
  local start = session.active_file_index or 1
  local candidate = ((start - 2) % total) + 1
  if candidate <= 0 then
    candidate = candidate + total
  end
  M.jump_to_file(session, candidate)
end

--- Cycle sequentially to next stack frame
---@param session table
function M.next(session)
  if not session or not session.frames or #session.frames == 0 then
    vim.notify('Unwind: No active stacktrace.', vim.log.levels.WARN)
    return
  end
  local total = #session.frames
  local start = session.active_index or 0
  local candidate = (start % total) + 1
  M.jump_to_frame(session, candidate)
end

--- Cycle sequentially to previous stack frame
---@param session table
function M.prev(session)
  if not session or not session.frames or #session.frames == 0 then
    vim.notify('Unwind: No active stacktrace.', vim.log.levels.WARN)
    return
  end
  local total = #session.frames
  local start = session.active_index or 1
  local candidate = ((start - 2) % total) + 1
  if candidate <= 0 then
    candidate = candidate + total
  end
  M.jump_to_frame(session, candidate)
end

local function quickfix_buffer_outdated(path, ctx, reload_attempted)
  if not path or not path_util.is_absolute(path) then
    return false
  end
  local file = git.cached_path(path, ctx)
  if not git.outdated(file, ctx) then
    return false
  end
  local buf = ctx.buffers[file]
  if not reload_attempted[file] and vim.api.nvim_get_option_value('autoread', { buf = buf }) then
    reload_attempted[file] = true
    pcall(vim.cmd, string.format('%dchecktime', buf))
    ctx.stale_buffers[file] = nil
    if not vim.api.nvim_buf_is_loaded(buf) then
      ctx.buffers[file] = nil
    end
    return git.outdated(file, ctx)
  end
  return true
end

--- Populate Neovim's quickfix list for frame navigation
---@param session table
function M.quickfix(session)
  if not session or not session.frames or #session.frames == 0 then
    vim.notify('Unwind: No active frames to export.', vim.log.levels.WARN)
    return
  end

  local qf_items = {}
  local reload_attempted = {}
  local ctx = git.context()
  ctx.source_only = true

  for _, frame in ipairs(session.frames) do
    local file_entry = (frame.file_index and session.files) and session.files[frame.file_index] or nil
    local status = frame.location_status
    if frame.checkout or frame.source_anchor then
      status = revisions.check(session, frame, ctx)
    end
    local navigable_path = (status and status.source_path)
      or (file_entry and file_entry.canonical_resolved)
      or frame.resolved_path
      or frame.file

    local is_missing = not (status and status.source_path)
      and ((file_entry and file_entry.available == false) or frame.navigable == false)
    local stale = revisions.needs_review(status)
    local outdated = not stale and not is_missing and quickfix_buffer_outdated(navigable_path, ctx, reload_attempted)

    local method_text = (frame.method and frame.method ~= '') and ('at ' .. frame.method) or nil
    local raw_text = (frame.raw_line and frame.raw_line ~= '') and frame.raw_line or nil
    local item_text = method_text or raw_text or (frame.file or '')
    if outdated then
      item_text = '[STALE] Reload the source buffer: ' .. item_text
    elseif stale then
      item_text = '[STALE] ' .. item_text
    elseif is_missing then
      item_text = '[N/A] ' .. item_text
    end

    -- With no valid entries, native quickfix can still select an invalid row.
    local qf_item = {
      filename = not outdated and navigable_path or nil,
      module = outdated and navigable_path or nil,
      lnum = not outdated and ((status and status.line) or frame.line or 1) or nil,
      col = not outdated and (frame.col or 1) or nil,
      text = item_text,
      valid = (stale or is_missing or outdated) and 0 or 1,
    }
    table.insert(qf_items, qf_item)
  end

  vim.fn.setqflist({}, 'r', { items = qf_items, title = session.name or 'Unwind Stacktrace' })
  vim.cmd('copen')
end

return M
