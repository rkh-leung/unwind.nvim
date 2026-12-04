---@module "unwind.session_actions"
--- Session modifications, frame mutations, filter reapplication, and availability refresh.

local collector = require('unwind.collector')
local decorator = require('unwind.decorator')
local sessions = require('unwind.sessions')
local ui = require('unwind.ui')
local parser = require('unwind.parser')
local navigation = require('unwind.navigation')
local git = require('unwind.git')
local revisions = require('unwind.revisions')
local state = require('unwind.state')

local function get_sidebar()
  return require('unwind.sidebar')
end

local M = {}

--- Ensure all frames in session have their paths normalized and resolved against root
---@param session table
---@param config table
---@param root string
function M.ensure_frames_resolved(session, config, root, force, checkpoint)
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

  local stat_cache = {}
  local path_cache = {}
  local compiled_mappings = config.path_mappings and parser.compile_path_mappings(config.path_mappings) or nil
  local norm_opts = {
    root = root,
    compiled_mappings = compiled_mappings,
    cache = path_cache,
    stat_cache = stat_cache,
  }

  for _, f in ipairs(session.raw_frames) do
    if checkpoint then
      checkpoint()
    end
    if force or not f.resolved_path then
      local orig_path = f.path or f.file
      local display, resolved, navigable, metadata = parser.resolve_and_normalize_path(orig_path, norm_opts)
      f.file = display
      f.resolved_path = resolved
      f.navigable = navigable
      if metadata then
        f.external = metadata.external
        f.source_kind = metadata.source_kind
        f.resolution = metadata.resolution
      else
        f.external = nil
        f.source_kind = nil
        f.resolution = nil
      end
    end
  end
end

--- Rebuild runtime derived frames, files, and availability for a session
---@param session table
---@param config table
---@param root? string
function M.rebuild_derived(session, config, root, force)
  if not session or not session.raw_frames then
    return
  end

  root = root or session.root or vim.fs.normalize(vim.fn.getcwd())
  M.ensure_frames_resolved(session, config, root, force)

  local collected = collector.collect(session.raw_frames, {
    root = root,
    filter_vendor = session.filter_enabled,
    ignore_patterns = config.ignore_patterns,
  })

  session.frames = collected.frames
  session.files = collected.files

  local resolution_opts = {
    root = root,
    compiled_mappings = parser.compile_path_mappings(config.path_mappings),
    stat_cache = {},
  }
  for _, f_entry in ipairs(session.files) do
    local is_avail, resolved = navigation.check_file_availability(
      f_entry.resolved_path or f_entry.file,
      root,
      config.path_mappings,
      resolution_opts
    )
    f_entry.available = is_avail
    f_entry.canonical_resolved = resolved
  end
end

--- Re-apply collection and update active session with current filter setting
---@param session table
---@param config table
function M.reapply_filter(session, config)
  if not session or not session.raw_frames or #session.raw_frames == 0 then
    return
  end

  local prev_frame = (session.active_index and session.active_index > 0) and session.frames[session.active_index] or nil
  local prev_idx = session.active_index or 0

  M.rebuild_derived(session, config)

  if #session.frames == 0 then
    session.active_index = 0
    session.active_file_index = 0
    if state.current() == session then
      get_sidebar().render(session)
    end
    return
  end

  local new_active_index, matching_coordinate
  if prev_frame then
    for idx, f in ipairs(session.frames) do
      if f == prev_frame or (prev_frame.uid and f.uid == prev_frame.uid) then
        new_active_index = idx
        break
      end
      if not matching_coordinate
        and f.resolved_path == prev_frame.resolved_path
        and f.line == prev_frame.line
        and f.col == prev_frame.col
        and f.method == prev_frame.method
      then
        matching_coordinate = idx
      end
    end
  end
  new_active_index = new_active_index or matching_coordinate

  if not new_active_index then
    if prev_idx > 0 then
      new_active_index = math.max(1, math.min(prev_idx, #session.frames))
    else
      new_active_index = 1
    end
  end

  session.active_index = new_active_index
  local active_frame = session.frames[new_active_index]
  if active_frame and active_frame.file_index and session.files[active_frame.file_index] then
    session.active_file_index = active_frame.file_index
  else
    session.active_file_index = 1
  end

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

  local ok, err = sessions.set_filter(session, not session.filter_enabled, saved_sessions)
  if not ok then
    vim.notify('Unwind: Failed to persist filter toggle: ' .. tostring(err), vim.log.levels.ERROR)
    return
  end

  M.reapply_filter(session, config)
  if state.current() ~= session then
    return
  end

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

  local idx = session.active_index
  if not idx or idx < 1 or idx > #session.frames then
    idx = math.max(1, math.min(idx or 1, #session.frames))
    session.active_index = idx
  end

  if not trace_already_rendered then
    get_sidebar().render(session)
  end

  local frame = session.frames[idx]
  if not frame then
    decorator.clear()
    return
  end

  -- Sync active_file_index
  if frame.file_index and session.files and session.files[frame.file_index] then
    session.active_file_index = frame.file_index
  end

  if revisions.needs_review(frame.location_status) then
    decorator.clear()
    return
  end

  local file_entry = (frame.file_index and session.files) and session.files[frame.file_index] or nil
  local is_avail = (file_entry and file_entry.available ~= false) and (frame.navigable ~= false)
  if not is_avail then
    decorator.clear()
    return
  end

  local root = session.root or vim.fs.normalize(vim.fn.getcwd())
  local status = frame.location_status
  local target_path = (status and status.source_path)
    or (file_entry and file_entry.canonical_resolved)
    or frame.resolved_path
    or frame.file
  if not require('unwind.path').is_absolute(target_path) then
    target_path = root .. '/' .. target_path
  end
  target_path = vim.fs.normalize(target_path)

  local bufnr = vim.fn.bufnr(target_path)
  if bufnr ~= -1 and vim.api.nvim_buf_is_valid(bufnr) and vim.api.nvim_buf_is_loaded(bufnr) then
    local line = (status and status.line) or frame.line or 1
    if status and status.source_path and frame.method_anchor then
      local visible = vim.api.nvim_buf_get_lines(bufnr, line - 1, line, false)[1]
      if not visible or vim.fn.sha256((visible:gsub('\r$', ''))) ~= frame.source_anchor then
        decorator.clear()
        return
      end
    end
    decorator.render(bufnr, line, idx, frame.method, frame.file, #session.frames, {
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

  local active_frame = (session.active_index and session.active_index > 0) and session.frames[session.active_index]
    or nil

  local target_frame = session.frames[from_idx]
  local raw_from_idx = target_frame.raw_index

  local dest_frame = session.frames[to_idx]
  local raw_to_idx = dest_frame.raw_index

  if raw_from_idx and raw_to_idx then
    local ok = sessions.move_frame(session, raw_from_idx, raw_to_idx, saved_sessions)
    if ok then
      M.rebuild_derived(session, config)
      -- If the moved frame was active, it moved to to_idx.
      -- If another frame was moved, find where active_frame landed in session.frames
      if active_frame == target_frame then
        session.active_index = to_idx
      elseif active_frame then
        for i, f in ipairs(session.frames) do
          if f == active_frame or f.raw_index == active_frame.raw_index then
            session.active_index = i
            break
          end
        end
      end
      M.refresh_active_presentation(session)
    end
  end
end

--- Replace a frame in session with current source location
---@param session table
---@param frame_idx number
---@param saved_sessions table[]
---@param config table
function M.replace_frame_in_session(session, frame_idx, saved_sessions, config)
  if not session or not session.frames or not session.frames[frame_idx] then
    return
  end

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

  local target_frame = session.frames[frame_idx]
  local raw_idx = target_frame.raw_index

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

  if not raw_idx then
    return
  end
  local ok, err = sessions.update_frame(session, raw_idx, frame_data, saved_sessions)
  if not ok then
    vim.notify('Unwind: Failed to replace frame: ' .. tostring(err), vim.log.levels.ERROR)
    return
  end

  M.rebuild_derived(session, config)
  for index, frame in ipairs(session.frames) do
    if frame == target_frame then
      session.active_index = index
      if state.current() == session then
        get_sidebar().render(session)
        navigation.jump_to_frame(session, index)
      end
      return true
    end
  end
  M.refresh_active_presentation(session)
  return true
end

--- Replace all raw frames in session and rebuild derived state
---@param session table
---@param new_raw_frames table[]
---@param saved_sessions table[]
---@param config table
---@return boolean ok
---@return any err
function M.replace_frames_in_session(session, new_raw_frames, saved_sessions, config)
  if not session then
    return false, 'No session'
  end
  local active_frame = (session.frames or {})[session.active_index]
  local ok, err = sessions.replace_frames(session, new_raw_frames, saved_sessions)
  if not ok then
    return false, err
  end
  M.rebuild_derived(session, config)
  if #session.frames == 0 then
    session.active_index = 0
    session.active_file_index = 0
  elseif active_frame then
    for idx, frame in ipairs(session.frames) do
      if frame.uid == active_frame.uid then
        session.active_index = idx
        break
      end
    end
  end
  return true, nil
end

--- Annotate a frame in session
---@param session table
---@param frame_idx_or_target number|table Frame index in session.frames or the frame object itself
---@param note_text? string
---@param saved_sessions table[]
---@param config table
---@return boolean ok
function M.annotate_frame_in_session(session, frame_idx_or_target, note_text, saved_sessions, config)
  if not session then
    return false
  end

  local target_frame
  if type(frame_idx_or_target) == 'table' then
    target_frame = frame_idx_or_target
  elseif type(frame_idx_or_target) == 'number' then
    target_frame = session.frames and session.frames[frame_idx_or_target]
  end

  if not target_frame then
    return false
  end

  -- Locate raw_idx stably by exact object identity
  local raw_idx = nil
  for idx, rf in ipairs(session.raw_frames or {}) do
    if rf == target_frame then
      raw_idx = idx
      break
    end
  end

  -- If target was passed as a numeric index, allow using target_frame.raw_index if still pointing to target_frame
  if not raw_idx and type(frame_idx_or_target) == 'number' and target_frame.raw_index then
    if session.raw_frames and session.raw_frames[target_frame.raw_index] == target_frame then
      raw_idx = target_frame.raw_index
    end
  end

  if not raw_idx or not session.raw_frames or not session.raw_frames[raw_idx] then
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

  M.rebuild_derived(session, config)
  if state.current() ~= session then
    return true
  end
  get_sidebar().render(session)

  -- Find where the frame is in derived frames now
  local updated_visible_idx = nil
  for idx, f in ipairs(session.frames or {}) do
    if f.raw_index == raw_idx then
      updated_visible_idx = idx
      break
    end
  end

  if updated_visible_idx and session.active_index == updated_visible_idx then
    navigation.jump_to_frame(session, updated_visible_idx)
  end

  return true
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

  local previous_active_frame = (session.active_index and session.active_index > 0)
      and session.frames[session.active_index]
    or nil
  local target_frame = session.frames[frame_idx]
  local removed_raw_idx = target_frame.raw_index

  if removed_raw_idx then
    local ok = sessions.remove_frame(session, removed_raw_idx, saved_sessions)
    if not ok then
      vim.notify('Unwind: Failed to persist frame deletion.', vim.log.levels.ERROR)
      return
    end
  end

  M.rebuild_derived(session, config)

  if #session.frames == 0 then
    session.active_index = 0
    session.active_file_index = 0
    M.refresh_active_presentation(session)
  else
    local new_index = nil
    if previous_active_frame and previous_active_frame ~= target_frame then
      for idx, f in ipairs(session.frames) do
        if f == previous_active_frame then
          new_index = idx
          break
        end
      end
    end

    if not new_index then
      new_index = math.max(1, math.min(frame_idx, #session.frames))
    end

    if state.current() == session then
      get_sidebar().render(session)
      navigation.jump_to_frame(session, new_index)
    else
      session.active_index = new_index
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
  M.ensure_frames_resolved(draft, config, draft.root, true, work.checkpoint)

  local ctx = git.context(checkouts, work)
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

  local active_frame = (session.frames or {})[session.active_index]
  if draft then
    apply_refresh(session, draft)
  end
  M.rebuild_derived(session, config, root, not draft)
  if not draft then
    M.refresh_revisions(session, saved_sessions, checkouts and git.context(checkouts))
  elseif not sessions.capture_resolved(session, saved_sessions, nil, draft) then
    vim.notify('Unwind: Failed to save newly resolved checkout information.', vim.log.levels.ERROR)
    revisions.refresh(session, git.context(checkouts))
  end
  if #(session.frames or {}) == 0 then
    session.active_index = 0
    session.active_file_index = 0
  elseif active_frame then
    for idx, frame in ipairs(session.frames) do
      if frame == active_frame then
        session.active_index = idx
        break
      end
    end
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
