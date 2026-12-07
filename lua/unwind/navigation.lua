---@module "unwind.navigation"
--- Buffer navigation, cursor jumping, frame cycling, file cycling, and quickfix export.

local frames = require('unwind.frames')
local source = require('unwind.source')
local decorator = require('unwind.decorator')
local ui = require('unwind.ui')
local git = require('unwind.git')
local revisions = require('unwind.revisions')
local state = require('unwind.state')

local function get_sidebar()
  return require('unwind.sidebar')
end

local M = {}

M.check_file_availability = source.check_file_availability

-- A hidden result can open its source without changing the sidebar selection or decoration.
local function finish_jump(session, index, frame, bufnr, line)
  if not index then
    return
  end
  frames.select(session, index)
  if bufnr then
    decorator.render(bufnr, line, index, frame.method, frame.file, #session.frames, {
      origin = frame.origin,
      note = frame.note,
    })
  else
    decorator.clear()
  end
  get_sidebar().set_active(session, index)
end

local function open_frame(session, frame, index)
  local active = state.current()
  local review = index and 'Use :UnwindLocation to review it.' or 'Show the frame in the sidebar to review it.'
  local ctx = git.context()
  ctx.source_only = true
  local target = source.review(session, frame, ctx)
  if target.status and revisions.update_status(session, frame, target.status) then
    get_sidebar().render(session)
  end
  local file = source.file_group(session, frame)
  if file and target.reason ~= 'stale' then
    file.available = not target.reason
  end
  if target.reason then
    finish_jump(session, index, frame)
    local message
    if target.reason == 'stale' then
      local warning = target.status.out_of_range and 'Recorded line is outside the source file. '
        or 'Recorded source changed. '
      message = warning .. review
    else
      message = 'File not found: ' .. tostring(frame.file)
    end
    vim.notify('Unwind: ' .. message, vim.log.levels.WARN)
    return false
  end

  ui.ensure_source_window()
  get_sidebar().ensure_source_window()
  if state.current() ~= active then
    return false
  end

  local current = vim.api.nvim_get_current_buf()
  local ok, err = true, nil
  if target.buffer then
    if target.buffer ~= current then
      ok, err = pcall(vim.api.nvim_set_current_buf, target.buffer)
    end
  elseif target.path ~= vim.fs.normalize(vim.api.nvim_buf_get_name(current)) then
    ok, err = pcall(vim.cmd.edit, vim.fn.fnameescape(target.path))
  end
  if state.current() ~= active then
    return false
  end
  if not ok then
    vim.notify('Unwind: Could not open file ' .. tostring(frame.file) .. ': ' .. tostring(err), vim.log.levels.ERROR)
    finish_jump(session, index, frame)
    return false
  end

  local bufnr = vim.api.nvim_get_current_buf()
  local name = vim.api.nvim_buf_get_name(bufnr)
  if name == '' or git.cached_path(name, ctx) ~= target.path then
    finish_jump(session, index, frame)
    vim.notify('Unwind: The editor redirected the source jump.', vim.log.levels.WARN)
    return false
  end
  if source.buffer_outdated(target.path, ctx, {}) then
    finish_jump(session, index, frame)
    vim.notify('Unwind: Reload the source buffer before jumping to the recorded line.', vim.log.levels.WARN)
    return false
  end
  local target_line = target.line
  if target_line < 1 or target_line > vim.api.nvim_buf_line_count(bufnr) then
    finish_jump(session, index, frame)
    vim.notify('Unwind: Recorded line is outside the source file. ' .. review, vim.log.levels.WARN)
    return false
  end
  local target_col = math.max(0, target.col - 1)
  local line_str = vim.api.nvim_buf_get_lines(bufnr, target_line - 1, target_line, false)[1] or ''
  if not source.matches_verified_line(target, frame, line_str) then
    finish_jump(session, index, frame)
    vim.notify('Unwind: Source changed before the jump. ' .. review, vim.log.levels.WARN)
    return false
  end
  local max_col = math.max(0, #line_str - 1)
  local clamped_col = math.min(target_col, max_col)
  if not pcall(vim.api.nvim_win_set_cursor, 0, { target_line, clamped_col }) then
    pcall(vim.api.nvim_win_set_cursor, 0, { target_line, 0 })
  end

  finish_jump(session, index, frame, bufnr, target_line)
  return true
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
  if type(idx) ~= 'number' or idx % 1 ~= 0 then
    return false, false
  end

  if idx < 1 then
    idx = 1
  elseif idx > #session.frames then
    idx = #session.frames
  end

  local active = state.current()
  local opened = open_frame(session, session.frames[idx], idx)
  return state.current() == active, opened
end

--- Open a committed frame outside the visible projection.
function M.open_hidden_frame(session, frame)
  return open_frame(session, frame)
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
  if type(file_idx) ~= 'number' or file_idx % 1 ~= 0 then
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
  M.jump_to_frame(session, candidate)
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
    local target = source.review(session, frame, ctx)
    local outdated = not target.reason and source.buffer_outdated(target.path, ctx, reload_attempted)
    local out_of_range = (target.status and target.status.out_of_range)
      or (not (target.reason or outdated) and not source.has_line(target, ctx))
    local invalid = target.reason or outdated or out_of_range

    local method_text = (frame.method and frame.method ~= '') and ('at ' .. frame.method) or nil
    local raw_text = (frame.raw_line and frame.raw_line ~= '') and frame.raw_line or nil
    local item_text = method_text or raw_text or (frame.file or '')
    if outdated then
      item_text = '[STALE] Reload the source buffer: ' .. item_text
    elseif out_of_range then
      item_text = '[N/A] Recorded line is outside the source file: ' .. item_text
    elseif target.reason == 'stale' then
      item_text = '[STALE] ' .. item_text
    elseif target.reason == 'missing' then
      item_text = '[N/A] ' .. item_text
    end

    -- With no valid entries, native quickfix can still select an invalid row.
    local qf_item = {
      filename = not invalid and target.path or nil,
      module = invalid and (target.path or frame.file) or nil,
      lnum = not (outdated or out_of_range) and target.line or nil,
      col = not (outdated or out_of_range) and target.col or nil,
      text = item_text,
      valid = invalid and 0 or 1,
    }
    table.insert(qf_items, qf_item)
  end

  vim.fn.setqflist({}, 'r', { items = qf_items, title = session.name or 'Unwind Stacktrace' })
  vim.cmd('copen')
end

return M
