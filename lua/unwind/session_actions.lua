---@module "unwind.session_actions"
--- Session modifications, frame mutations, filter reapplication, and availability refresh.

local collector = require('unwind.collector')
local decorator = require('unwind.decorator')
local sessions = require('unwind.sessions')
local frames = require('unwind.frames')
local ui = require('unwind.ui')
local parser = require('unwind.parser')
local navigation = require('unwind.navigation')
local git = require('unwind.git')
local revisions = require('unwind.revisions')
local source = require('unwind.source')
local state = require('unwind.state')

local function get_sidebar()
  return require('unwind.sidebar')
end

local M = {}

--- Ensure all frames in session have their paths normalized and resolved against root
---@param session table
---@param config table
---@param root string
function M.ensure_frames_resolved(session, config, root, force, checkpoint, ctx)
  if not session or not session.raw_frames then
    return
  end

  local needs_resolution = force == true
  if not needs_resolution then
    for _, f in ipairs(session.raw_frames) do
      if not f.resolved_path then
        needs_resolution = true
        break
      end
    end
  end

  if not needs_resolution then
    return
  end

  ctx = ctx or parser.resolution_context(root, config.path_mappings)
  for _, frame in ipairs(session.raw_frames) do
    if checkpoint then
      checkpoint()
    end
    if force or not frame.resolved_path then
      parser.resolve_frame(frame, ctx)
    end
  end
end

--- Rebuild runtime derived frames, files, and availability for a session
---@param session table
---@param config table
---@param root? string
function M.rebuild_derived(session, config, root, force, availability, work)
  if not session or not session.raw_frames then
    return
  end

  root = root or session.root or vim.fs.normalize(vim.fn.getcwd())
  local resolution
  if not availability then
    resolution = parser.resolution_context(root, config.path_mappings, nil, work)
    M.ensure_frames_resolved(session, config, root, force, work and work.checkpoint, resolution)
  end

  local collected = collector.collect(session.raw_frames, {
    root = root,
    filter_vendor = session.filter_enabled,
    ignore_patterns = config.ignore_patterns,
    file_identity = git.path,
  })

  session.frames = collected.frames
  session.files = collected.files

  for _, file in ipairs(session.files) do
    if work then
      work.checkpoint()
    end
    local path = file.resolved_path or file.file
    local reviewed = availability and availability[path]
    if reviewed then
      file.available, file.canonical_resolved = reviewed[1], reviewed[2]
    else
      file.available, file.canonical_resolved =
        source.check_file_availability(path, root, config.path_mappings, resolution)
    end
  end
end

--- Rebuild the visible projection and keep the selected occurrence where possible.
function M.rebuild_projection(session, config, opts, force)
  local previous = frames.active(session)
  local key = (opts and opts.key) or frames.key(previous)
  M.rebuild_derived(session, config, session.root, force, opts and opts.availability, opts and opts.work)
  frames.restore_selection(session, key, opts, previous)
end

--- Re-apply collection and update the active trace presentation.
function M.reapply_filter(session, config)
  if not session then
    return
  end
  M.rebuild_projection(session, config, { match_coordinates = true })
  if state.current() == session then
    get_sidebar().render(session)
  end
end

--- Toggle vendor / library filtering for active session
---@param session table
---@param saved_sessions table[]
---@param config table
function M.toggle_filter(session, saved_sessions, config)
  if not session or not session.raw_frames or #session.raw_frames == 0 then
    vim.notify('Unwind: No active stacktrace to filter.', vim.log.levels.WARN)
    return
  end

  local ok, err = sessions.set_filter(session, not session.filter_enabled, saved_sessions, config)
  if not ok then
    vim.notify('Unwind: Failed to persist filter toggle: ' .. tostring(err), vim.log.levels.ERROR)
    return
  end

  if state.current() ~= session then
    return
  end
  get_sidebar().render(session)

  if #session.frames == 0 then
    vim.notify('Unwind: All frames were filtered out as vendor/external files.', vim.log.levels.WARN)
    decorator.clear()
    return
  end

  local status = session.filter_enabled and 'enabled (hiding vendor/library files)' or 'disabled (showing all files)'
  vim.notify(
    string.format('Unwind: Vendor filter %s (%d frames, %d files).', status, #session.frames, #session.files),
    vim.log.levels.INFO
  )

  local target = session.active_index > 0 and session.active_index or 1
  navigation.jump_to_frame(session, target)
end

--- Synchronize active presentation (sidebar selection, footer, and virtual-line extmarks)
--- without changing the focused source window.
--- If the active frame's file is loaded in a buffer, refreshes virtual lines to match current depth/total.
--- If missing or invalid, clears virtual lines without creating dummy buffers.
---@param session table
---@param trace_already_rendered? boolean
function M.refresh_active_presentation(session, trace_already_rendered)
  if state.current() ~= session then
    return
  end
  if not session or not session.frames or #session.frames == 0 then
    decorator.clear()
    if not trace_already_rendered then
      get_sidebar().render(session)
    end
    return
  end

  local frame, idx = frames.select(session, session.active_index)
  if not trace_already_rendered then
    get_sidebar().render(session)
  end

  local target = source.review(session, frame)
  local buf = target.buffer
  local group = source.file_group(session, frame)
  if target.reason or not buf or (group and group.available == false) then
    decorator.clear()
    return
  end

  local text = vim.api.nvim_buf_get_lines(buf, target.line - 1, target.line, false)[1]
  if text and source.matches_verified_line(target, frame, text) then
    decorator.render(buf, target.line, idx, frame.method, frame.file, #session.frames, {
      origin = frame.origin,
      note = frame.note,
    })
  else
    decorator.clear()
  end
end

--- Move a frame in session (reorder up/down)
---@param session table
---@param from_idx number
---@param to_idx number
---@param saved_sessions table[]
---@param config table
function M.move_frame_in_session(session, from_idx, to_idx, saved_sessions, config)
  if not session or not session.frames or not session.frames[from_idx] or not session.frames[to_idx] then
    return
  end

  local raw_from = frames.raw_index(session, session.frames[from_idx])
  local raw_to = frames.raw_index(session, session.frames[to_idx])
  if raw_from and raw_to then
    local ok, err = sessions.move_frame(session, raw_from, raw_to, saved_sessions, config)
    if ok then
      M.refresh_active_presentation(session)
    elseif err then
      vim.notify('Unwind: Failed to move frame: ' .. err, vim.log.levels.ERROR)
    end
  end
end

--- Replace a frame in session with current source location
---@param session table
---@param frame_idx number
---@param saved_sessions table[]
---@param config table
function M.replace_frame_in_session(session, frame_idx, saved_sessions, config)
  local target_frame = session and (session.frames or {})[frame_idx]
  if not target_frame then
    return
  end
  local key = frames.key(target_frame)

  ui.ensure_source_window()
  get_sidebar().ensure_source_window()

  local bufnr = vim.api.nvim_get_current_buf()
  local bufname = vim.api.nvim_buf_get_name(bufnr)
  if not bufname or bufname == '' or vim.bo[bufnr].buftype ~= '' then
    vim.notify('Unwind: Cannot replace frame from unnamed or non-file buffer.', vim.log.levels.WARN)
    return
  end

  local root = session.root or vim.fs.normalize(vim.fn.getcwd())
  local cursor = vim.api.nvim_win_get_cursor(0)
  local row = cursor[1]
  local col = cursor[2] + 1

  local ok_loc, location = pcall(require, 'unwind.location')
  local frame_data = nil
  if ok_loc and location and location.from_cursor then
    frame_data = location.from_cursor({
      bufnr = bufnr,
      row = row,
      col = col,
      root = root,
    })
  end

  if not frame_data then
    local rel_path = bufname
    if vim.startswith(bufname, root .. '/') then
      rel_path = bufname:sub(#root + 2)
    end
    frame_data = {
      path = bufname,
      file = rel_path,
      line = row,
      col = col,
      column = col,
      method = nil,
      origin = 'manual',
      raw_line = string.format('%s:%d:%d', rel_path, row, col),
    }
  end

  local raw_idx, current = frames.find(session.raw_frames, key)
  if not raw_idx or state.current() ~= session then
    return
  end
  target_frame = current

  -- Resolve the method for display, while keeping the user's exact cursor location.
  frame_data.line, frame_data.col, frame_data.column = row, col, col
  frame_data.raw_line = string.format('%s:%d:%d', frame_data.file, row, col)
  frame_data.note = target_frame.note
  frame_data.original_location = target_frame.original_location
    or {
      path = target_frame.path or target_frame.file,
      line = target_frame.line,
      col = target_frame.col,
      checkout = target_frame.checkout,
    }

  local ok, err = sessions.update_frame(session, raw_idx, frame_data, saved_sessions, {
    config = config,
    select_replacement = true,
  })
  if not ok then
    vim.notify('Unwind: Failed to replace frame: ' .. tostring(err), vim.log.levels.ERROR)
    return
  end

  if state.current() == session then
    if session.frames[session.active_index] == target_frame then
      get_sidebar().render(session)
      navigation.jump_to_frame(session, session.active_index)
    else
      M.refresh_active_presentation(session)
    end
  end
  return true
end

--- Annotate the original occurrence after a picker or prompt completes.
function M.annotate_frame_by_key(session, key, note_text, saved_sessions)
  local raw_idx, target = frames.find(session.raw_frames, key)
  if not raw_idx then
    return false
  end

  local clean_note = nil
  if note_text ~= nil then
    local trimmed = vim.trim(tostring(note_text))
    if trimmed ~= '' then
      clean_note = trimmed
    end
  end

  local ok, err = sessions.set_frame_note(session, raw_idx, clean_note, saved_sessions)
  if not ok then
    vim.notify('Unwind: Failed to persist annotation: ' .. tostring(err), vim.log.levels.ERROR)
    return false
  end

  if state.current() ~= session then
    return true
  end
  get_sidebar().render(session)

  if frames.active(session) == target then
    navigation.jump_to_frame(session, session.active_index)
  end
  return true
end

--- Annotate a visible frame index or frame object.
function M.annotate_frame_in_session(session, index_or_frame, note, saved_sessions)
  if not session then
    return false
  end
  local frame = type(index_or_frame) == 'table' and index_or_frame or (session.frames or {})[index_or_frame]
  return M.annotate_frame_by_key(session, frames.key(frame), note, saved_sessions)
end

--- Recheck persisted provenance after resolving the session's sources.
function M.refresh_revisions(session, saved_sessions, ctx)
  ctx = ctx or git.context()
  if not sessions.capture_resolved(session, saved_sessions, ctx) then
    vim.notify('Unwind: Failed to save newly resolved checkout information.', vim.log.levels.ERROR)
  end
  revisions.refresh(session, ctx)
end

--- Remove a frame from a session
---@param session table
---@param frame_idx number
---@param saved_sessions table[]
---@param config table
function M.delete_frame_from_session(session, frame_idx, saved_sessions, config)
  if not session or not session.frames or not session.frames[frame_idx] then
    return
  end

  local index = frames.raw_index(session, session.frames[frame_idx])
  local ok, err = sessions.remove_frame(session, index, saved_sessions, config)
  if not ok then
    vim.notify('Unwind: Failed to delete frame: ' .. tostring(err), vim.log.levels.ERROR)
    return
  end
  if state.current() == session then
    if session.active_index > 0 then
      get_sidebar().render(session)
      navigation.jump_to_frame(session, session.active_index)
    else
      M.refresh_active_presentation(session)
    end
  end
end

-- A refresh plan may be prepared across editor turns. Copy frame tables so
-- resolution and provenance leave the live projection and staged rows intact.
function M.prepare_refresh(session, config, checkouts, work)
  local raw_frames = {}
  for index, frame in ipairs(session.raw_frames) do
    if index % 128 == 0 then
      work.checkpoint()
    end
    raw_frames[index] = vim.tbl_extend('force', {}, frame)
  end
  local draft = vim.tbl_extend('force', {}, session, { raw_frames = raw_frames })
  local ctx = git.context(checkouts, work)
  local resolution = parser.resolution_context(draft.root, config.path_mappings, nil, work)
  M.ensure_frames_resolved(draft, config, draft.root, true, work.checkpoint, resolution)
  local availability = {}
  for _, frame in ipairs(raw_frames) do
    local path = frame.resolved_path or frame.file
    if not availability[path] then
      work.checkpoint()
      availability[path] = { source.check_file_availability(path, draft.root, config.path_mappings, resolution) }
    end
  end
  draft.availability = availability

  sessions.prepare_resolved(draft, ctx, work.checkpoint)
  revisions.refresh(draft, ctx, work.checkpoint)
  return draft
end

local refreshed_fields =
  { 'file', 'resolved_path', 'navigable', 'external', 'source_kind', 'resolution', 'location_status' }

local function apply_refresh(session, draft)
  for index, frame in ipairs(session.raw_frames) do
    local reviewed = draft.raw_frames[index]
    for _, field in ipairs(refreshed_fields) do
      frame[field] = reviewed[field]
    end
  end
  session.checkout_changed = draft.checkout_changed
  session.stale_locations = draft.stale_locations
end

--- Re-check availability of all unique files in active session, rerunning source resolution
---@param session table
---@param config table
function M.refresh_availability(session, config, saved_sessions, ruby_prepared, checkouts, draft)
  if not session then
    return
  end
  local root = session.root or vim.fs.normalize(vim.fn.getcwd())

  if not ruby_prepared then
    local ok_ruby, ruby_resolver = pcall(require, 'unwind.resolvers.ruby')
    if ok_ruby and ruby_resolver.invalidate then
      ruby_resolver.invalidate(root)
    end
  end

  if draft then
    apply_refresh(session, draft)
  end
  M.rebuild_projection(session, config, draft and { availability = draft.availability }, not draft)
  if not draft then
    M.refresh_revisions(session, saved_sessions, checkouts and git.context(checkouts))
  elseif not sessions.capture_resolved(session, saved_sessions, nil, draft) then
    vim.notify('Unwind: Failed to save newly resolved checkout information.', vim.log.levels.ERROR)
    revisions.refresh(session, git.context(checkouts))
  end
  M.refresh_active_presentation(session)
  local message = 'Unwind: Refreshed file availability and checkout information.'
  if session.stale_locations > 0 then
    message = string.format(
      'Unwind: Refreshed files. %d recorded locations need review. Use :UnwindLocation.',
      session.stale_locations
    )
  elseif session.checkout_changed then
    message = 'Unwind: Refreshed files. Checkout changed. Use :UnwindLocation to review a frame.'
  end
  vim.notify(message, vim.log.levels.INFO)
end

return M
