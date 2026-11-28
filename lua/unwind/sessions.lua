---@module "unwind.sessions"
--- Persistent session store, session lifecycle management, and mutation API.

local events = require('unwind.events')
local persistence = require('unwind.persistence')
local git = require('unwind.git')
local revisions = require('unwind.revisions')

local M = {}

--- Counter for unique in-memory session IDs
local session_id_seq = 0

local function next_session_id()
  session_id_seq = session_id_seq + 1
  return string.format('sess_%d_%s_%d', vim.fn.getpid(), tostring((vim.uv or vim.loop).hrtime()), session_id_seq)
end

local function alloc_frame_uid()
  return persistence.alloc_frame_uid()
end

--- Delegates storage path computation to persistence module (backwards-compatible)
function M.storage_path(root)
  return persistence.storage_path(root)
end

--- Delegates session serialization to persistence module (backwards-compatible)
function M.serialize_session(session)
  return persistence.serialize_session(session)
end

--- Delegates session loading to persistence module (backwards-compatible)
function M.load(root)
  return persistence.load(root)
end

--- Delegates atomic save to persistence module (backwards-compatible)
function M.save(root, sessions_list)
  return persistence.save(root, sessions_list)
end

--- Standardize a frame table into canonical UnwindFrame format
---@param frame table
---@return table
local function normalize_frame(frame)
  local path = frame.path or frame.resolved_path or frame.file or ''
  local file = frame.file or frame.path or ''
  local line = frame.line or 1
  local col = frame.col or frame.column or 1
  local method = frame.method or ''
  local origin = frame.origin or 'stacktrace'
  local raw_line = frame.raw_line or ''
  local external = frame.external
  local source_kind = frame.source_kind
  local resolution = frame.resolution
  local note = frame.note
  if note ~= nil then
    note = vim.trim(tostring(note))
    if note == '' then
      note = nil
    end
  end

  local uid = frame.uid
  if uid == nil then
    uid = alloc_frame_uid()
  end

  return {
    uid = uid,
    path = path,
    file = file,
    line = line,
    col = col,
    column = col,
    method = method,
    origin = origin,
    raw_line = raw_line,
    resolved_path = frame.resolved_path,
    navigable = frame.navigable,
    external = external,
    source_kind = source_kind,
    resolution = resolution,
    note = note,
    checkout = frame.checkout,
    checkout_pending = frame.checkout_pending,
    source_anchor = frame.source_anchor,
    method_anchor = frame.method_anchor,
    original_location = frame.original_location,
  }
end

local function capture(session, frame, ctx)
  if not frame.checkout and not frame.checkout_pending then
    frame.checkout, frame.checkout_pending, frame.source_anchor, frame.method_anchor =
      revisions.capture(session, frame, ctx)
  end
end

--- Shallow-copy all fields of frame, assign fresh uid, and clear derived fields
---@param frame table
---@return table cloned
function M.clone_frame(frame)
  if not frame then
    return nil
  end
  local cloned = {}
  for k, v in pairs(frame) do
    cloned[k] = v
  end
  cloned.uid = alloc_frame_uid()
  cloned.raw_index = nil
  cloned.file_index = nil
  return cloned
end

--- Backfill missing runtime uids on a list of frames
---@param frames table[]?
function M.ensure_uids(frames)
  if not frames then
    return
  end
  for _, f in ipairs(frames) do
    if not f.uid or f.uid == 0 then
      f.uid = alloc_frame_uid()
    end
  end
end

--- Create a new session
--- Defaults to an unnamed transient session with empty frames
---@param opts? { id?: string, name?: string, transient?: boolean, root?: string, frames?: table[], filter_enabled?: boolean, runtime_sha?: string }
---@return table session
---@param ctx? table Operation-scoped checkout and source context
function M.prepare_create(opts, ctx, checkpoint)
  opts = opts or {}
  local root = opts.root or vim.fs.normalize(vim.fn.getcwd())
  local name = opts.name
  local transient = opts.transient
  if transient == nil then
    transient = (name == nil)
  end

  local raw_frames = {}
  if opts.frames then
    for index, f in ipairs(opts.frames) do
      if checkpoint and index % 128 == 0 then
        checkpoint()
      end
      local frame = normalize_frame(f)
      -- The incoming frame does not carry its previous session's repository baselines.
      frame.checkout, frame.checkout_pending, frame.original_location, frame.source_anchor = nil, nil, nil, nil
      frame.method_anchor = nil
      table.insert(raw_frames, frame)
    end
  end

  local session = {
    id = opts.id or next_session_id(),
    name = name,
    transient = transient,
    saved = not transient and name ~= nil,
    root = vim.fs.normalize(root),
    runtime_sha = git.sha(opts.runtime_sha),
    created_at = os.time(),
    updated_at = os.time(),
    raw_frames = raw_frames,
    frames = {},
    files = {},
    active_index = #raw_frames > 0 and 1 or 0,
    active_file_index = 0,
    filter_enabled = opts.filter_enabled or false,
  }

  ctx = ctx or git.context()
  revisions.capture_primary(session, ctx)
  for _, frame in ipairs(raw_frames) do
    if checkpoint then
      checkpoint()
    end
    capture(session, frame, ctx)
  end
  return session
end

function M.create(opts, ctx)
  local session = M.prepare_create(opts, ctx)
  events.emit('session_created', session)
  return session
end

--- Backwards-compatible new_working
---@param root string
---@param raw_frames table[]
---@param filter_enabled? boolean
---@return table session
function M.new_working(root, raw_frames, filter_enabled)
  return M.create({
    root = root,
    frames = raw_frames,
    filter_enabled = filter_enabled,
    transient = true,
  })
end

--- Centralized mutation executor with fine-grained transactional persistence and events.
--- Uses operation-specific rollback rather than deepcopying entire session frame arrays (O(1) memory).
---@param session table
---@param apply fun(session: table): fun()? Apply returns an optional undo function
---@param session_list? table[] Saved sessions list for disk persistence
---@return boolean ok
---@return any err
local function mutate(session, apply, session_list)
  local slot, cached
  if session.name and session.saved and session_list then
    for index, candidate in ipairs(session_list) do
      if candidate == session then
        slot = index
        break
      end
      if candidate.id == session.id and persistence.same_snapshot(candidate, session) then
        slot = index
      end
    end
    if not slot then
      return false, 'Saved session is no longer available.'
    end
    cached = session_list[slot]
  end
  local old_updated_at = session.updated_at
  local old_active_index = session.active_index
  local old_revisions = session.checkout_revisions

  local undo = apply(session)
  session.updated_at = os.time()

  if slot then
    session_list[slot] = session
    local ok = M.save(session.root, session_list)
    if not ok then
      session_list[slot] = cached
      if undo then
        undo()
      end
      session.updated_at = old_updated_at
      session.active_index = old_active_index
      session.checkout_revisions = old_revisions
      return false, 'Failed to persist mutation to disk'
    end
  end

  events.emit('session_changed', session)
  return true, nil
end

local function resolved_pending(frame)
  return frame.checkout_pending and frame.navigable
end

-- Capture against a detached refresh draft. The live commit handles disk
-- persistence and emits the lifecycle event.
function M.prepare_resolved(session, ctx, checkpoint)
  for _, frame in ipairs(session.raw_frames or {}) do
    if resolved_pending(frame) then
      checkpoint()
      frame.checkout, frame.checkout_pending, frame.source_anchor, frame.method_anchor =
        revisions.capture(session, frame, ctx)
    end
  end
end

--- Capture pending locations only after their previously missing source resolves.
function M.capture_resolved(session, session_list, ctx, draft)
  local pending = {}
  for index, frame in ipairs(session.raw_frames or {}) do
    if resolved_pending(frame) then
      table.insert(pending, index)
    end
  end
  if #pending == 0 then
    return true
  end
  if not draft then
    ctx = ctx or git.context()
  end
  return mutate(session, function(s)
    if draft then
      s.checkout_revisions = draft.checkout_revisions
    end
    for _, index in ipairs(pending) do
      local frame = s.raw_frames[index]
      if draft then
        local captured = draft.raw_frames[index]
        frame.checkout, frame.checkout_pending = captured.checkout, captured.checkout_pending
        frame.source_anchor, frame.method_anchor = captured.source_anchor, captured.method_anchor
      else
        frame.checkout, frame.checkout_pending, frame.source_anchor, frame.method_anchor =
          revisions.capture(s, frame, ctx)
      end
    end
    return function()
      for _, index in ipairs(pending) do
        local frame = s.raw_frames[index]
        frame.checkout, frame.checkout_pending, frame.source_anchor = nil, true, nil
        frame.method_anchor = nil
      end
    end
  end, session_list)
end

function M.set_filter(session, enabled, session_list)
  local previous = session.filter_enabled
  return mutate(session, function(s)
    s.filter_enabled = enabled
    return function()
      s.filter_enabled = previous
    end
  end, session_list)
end

function M.set_runtime_revision(session, sha, session_list)
  local previous = session.runtime_sha
  return mutate(session, function(s)
    s.runtime_sha = sha
    return function()
      s.runtime_sha = previous
    end
  end, session_list)
end

--- Update the session note, preserving paragraph breaks and treating blank text as a clear.
---@param session table
---@param text string
---@param session_list? table[]
---@return boolean ok
---@return string? err
function M.set_note(session, text, session_list)
  local note = text:gsub('\r\n', '\n'):gsub('\r', '\n')
  if vim.trim(note) == '' then
    note = nil
  end
  if note == session.note then
    return true
  end

  if session.saved and not session_list then
    return false, 'Saved session is no longer available.'
  end
  local previous = session.note
  return mutate(session, function(s)
    s.note = note
    return function()
      s.note = previous
    end
  end, session_list)
end

--- Get the session size in bytes and whether it is an exact persisted size.
--- Session size measures the serialized JSON metadata size of the session itself,
--- not the size of referenced source files or generated Markdown exports.
---@param session table
---@return number bytes
---@return boolean is_exact True if size is from successfully committed on-disk persistence
function M.get_size(session)
  if not session then
    return 0, false
  end
  if session.saved and session._persisted_size then
    return session._persisted_size, true
  end
  -- For transient, unsaved, or saved sessions that have not yet been successfully persisted:
  -- Report serialized metadata size as an uncommitted estimate (is_exact = false).
  local serialized = persistence.serialize_session(session)
  local ok_enc, encoded = pcall(vim.json.encode, serialized)
  if ok_enc and encoded then
    return #encoded, false
  end
  return 0, false
end

--- Get the number of project/codebase frames in session.
--- Uses authoritative collector.is_vendor_or_ignored classification semantics,
--- respecting the session's own root.
--- Computed dynamically to prevent stale cached counts across config/metadata changes.
---@param session table
---@param root? string Optional override (defaults to session.root or current root)
---@param ignore_patterns? string[]
---@return number count
function M.get_project_frame_count(session, root, ignore_patterns)
  if not session or not session.raw_frames then
    return 0
  end
  local collector = require('unwind.collector')
  local sess_root = session.root or root or vim.fs.normalize(vim.fn.getcwd())
  local count = 0
  for _, f in ipairs(session.raw_frames) do
    local is_vendor = false
    if f.external == true then
      is_vendor = true
    elseif f.external == false then
      is_vendor = false
    else
      local target_loc = f.resolved_path or f.file
      if collector.is_vendor_or_ignored(target_loc, ignore_patterns, sess_root) then
        is_vendor = true
      elseif f.resolved_path then
        is_vendor = false
      elseif
        collector.is_vendor_or_ignored(f.file, ignore_patterns, sess_root)
        or collector.is_vendor_or_ignored(f.path, ignore_patterns, sess_root)
      then
        is_vendor = true
      end
    end

    if not is_vendor then
      count = count + 1
    end
  end
  return count
end

--- Add a single frame to a session
---@param session table
---@param frame table
---@param index? integer Optional insertion index (defaults to append)
---@param session_list? table[]
---@return boolean ok
function M.add_frame(session, frame, index, session_list)
  if not session then
    return false
  end
  local normalized = normalize_frame(frame)
  return mutate(session, function(s)
    capture(s, normalized, git.context())
    local insert_at = (index and index >= 1 and index <= #s.raw_frames + 1) and index or (#s.raw_frames + 1)
    table.insert(s.raw_frames, insert_at, normalized)
    if not s.active_index or s.active_index <= 0 then
      s.active_index = 1
    end
    return function()
      table.remove(s.raw_frames, insert_at)
    end
  end, session_list)
end

--- Add multiple frames to a session
---@param session table
---@param frames table[]
---@param session_list? table[]
---@return boolean ok
function M.add_frames(session, frames, session_list)
  if not session or not frames then
    return false
  end
  local normalized_list = {}
  for _, f in ipairs(frames) do
    table.insert(normalized_list, normalize_frame(f))
  end
  return mutate(session, function(s)
    local ctx = git.context()
    local start_len = #s.raw_frames
    for _, f in ipairs(normalized_list) do
      capture(s, f, ctx)
      table.insert(s.raw_frames, f)
    end
    if (#s.raw_frames > 0) and (not s.active_index or s.active_index <= 0) then
      s.active_index = 1
    end
    return function()
      for _ = 1, #normalized_list do
        table.remove(s.raw_frames)
      end
    end
  end, session_list)
end

--- Remove a frame from a session by index
---@param session table
---@param index integer
---@param session_list? table[]
---@return boolean ok
function M.remove_frame(session, index, session_list)
  if not session or not session.raw_frames or not session.raw_frames[index] then
    return false
  end
  return mutate(session, function(s)
    local removed = table.remove(s.raw_frames, index)
    if #s.raw_frames == 0 then
      s.active_index = 0
    elseif s.active_index and s.active_index > #s.raw_frames then
      s.active_index = #s.raw_frames
    end
    return function()
      table.insert(s.raw_frames, index, removed)
    end
  end, session_list)
end

--- Update/replace a frame at index
---@param session table
---@param index integer
---@param new_frame table
---@param session_list? table[]
---@return boolean ok
function M.update_frame(session, index, new_frame, session_list)
  if not session or not session.raw_frames or not session.raw_frames[index] then
    return false
  end
  local normalized = normalize_frame(new_frame)
  return mutate(session, function(s)
    capture(s, normalized, git.context())
    local previous = s.raw_frames[index]
    -- Update existing table in-place if previous is a table, preserving table reference identity
    if type(previous) == 'table' and type(normalized) == 'table' then
      local old_copy = {}
      for k, v in pairs(previous) do
        old_copy[k] = v
        previous[k] = nil
      end
      for k, v in pairs(normalized) do
        previous[k] = v
      end
      return function()
        for k in pairs(previous) do
          previous[k] = nil
        end
        for k, v in pairs(old_copy) do
          previous[k] = v
        end
      end
    else
      s.raw_frames[index] = normalized
      return function()
        s.raw_frames[index] = previous
      end
    end
  end, session_list)
end

function M.set_frame_note(session, index, note, session_list)
  local frame = session.raw_frames[index]
  local previous = frame.note
  return mutate(session, function()
    frame.note = note
    return function()
      frame.note = previous
    end
  end, session_list)
end

--- Move a frame from one index to another (reordering)
---@param session table
---@param from_idx integer
---@param to_idx integer
---@param session_list? table[]
---@return boolean ok
function M.move_frame(session, from_idx, to_idx, session_list)
  if not session or not session.raw_frames then
    return false
  end
  local total = #session.raw_frames
  if from_idx < 1 or from_idx > total or to_idx < 1 or to_idx > total or from_idx == to_idx then
    return false
  end
  return mutate(session, function(s)
    local item = table.remove(s.raw_frames, from_idx)
    table.insert(s.raw_frames, to_idx, item)
    if s.active_index == from_idx then
      s.active_index = to_idx
    elseif from_idx < to_idx and s.active_index > from_idx and s.active_index <= to_idx then
      s.active_index = s.active_index - 1
    elseif from_idx > to_idx and s.active_index >= to_idx and s.active_index < from_idx then
      s.active_index = s.active_index + 1
    end
    return function()
      local moved = table.remove(s.raw_frames, to_idx)
      table.insert(s.raw_frames, from_idx, moved)
    end
  end, session_list)
end

--- Batch replace session raw frames using transactional mutate
---@param session table
---@param new_raw_frames table[]
---@param session_list? table[]
---@return boolean ok
---@return any err
function M.replace_frames(session, new_raw_frames, session_list)
  if not session or not new_raw_frames then
    return false, 'Invalid session or new_raw_frames'
  end

  local normalized_list = {}
  local new_locations = {}
  for _, f in ipairs(new_raw_frames) do
    local frame = normalize_frame(f)
    frame.location_status = f.location_status
    table.insert(normalized_list, frame)
    if not f.uid then
      table.insert(new_locations, frame)
    end
  end

  return mutate(session, function(s)
    if #new_locations > 0 then
      local ctx = git.context()
      for _, frame in ipairs(new_locations) do
        capture(s, frame, ctx)
      end
    end
    local old_raw_frames = s.raw_frames
    local old_active = s.active_index
    s.raw_frames = normalized_list
    if #normalized_list == 0 then
      s.active_index = 0
    else
      local cur_active = s.active_index or 1
      s.active_index = math.max(1, math.min(cur_active, #normalized_list))
    end
    return function()
      s.raw_frames = old_raw_frames
      s.active_index = old_active
    end
  end, session_list)
end

--- Save and name a working session into persistent sessions list
---@param session table
---@param name string
---@param sessions table[]
---@param root string
---@return boolean success
---@return string? error_message
function M.save_working(session, name, sessions, root)
  if session._persisted_size or vim.tbl_contains(sessions, session) then
    return false, 'Session is already saved. Rename it in the session manager.'
  end
  local trimmed = vim.trim(name or '')
  if trimmed == '' then
    return false, 'Session name cannot be empty.'
  end

  for _, s in ipairs(sessions) do
    if s.saved and s.name == trimmed then
      return false, string.format("Session '%s' already exists.", trimmed)
    end
  end

  local old_name = session.name
  local old_saved = session.saved
  local old_transient = session.transient
  local old_root = session.root
  local old_updated_at = session.updated_at

  session.name = trimmed
  session.saved = true
  session.transient = false
  session.root = vim.fs.normalize(root)
  session.updated_at = os.time()
  table.insert(sessions, session)

  local ok = M.save(root, sessions)
  if not ok then
    -- Rollback
    for idx, s in ipairs(sessions) do
      if s == session then
        table.remove(sessions, idx)
        break
      end
    end
    session.name = old_name
    session.saved = old_saved
    session.transient = old_transient
    session.root = old_root
    session.updated_at = old_updated_at
    return false, 'Failed to write session to disk.'
  end

  events.emit('session_changed', session)
  return true, nil
end

--- Rename a saved session
---@param session table
---@param new_name string
---@param sessions table[]
---@param root string
---@return boolean success
---@return string? error_message
function M.rename(session, new_name, sessions, root)
  local trimmed = vim.trim(new_name or '')
  if trimmed == '' then
    return false, 'Session name cannot be empty.'
  end

  for _, s in ipairs(sessions) do
    if s ~= session and s.saved and s.name == trimmed then
      return false, string.format("Session '%s' already exists.", trimmed)
    end
  end

  local old_name, old_updated_at = session.name, session.updated_at
  session.name = trimmed
  session.updated_at = os.time()
  local ok = M.save(root, sessions)
  if not ok then
    -- Rollback
    session.name = old_name
    session.updated_at = old_updated_at
    return false, 'Failed to persist session rename.'
  end

  events.emit('session_changed', session)
  return true, nil
end

--- Delete a saved session from the persisted sessions list
---@param session table
---@param sessions table[]
---@param root string
---@return boolean success
function M.delete(session, sessions, root)
  local target_idx = nil
  for idx, s in ipairs(sessions) do
    if s == session or (session.id and s.id == session.id and persistence.same_snapshot(s, session)) then
      target_idx = idx
      break
    end
  end

  if not target_idx then
    return false
  end

  local cached = table.remove(sessions, target_idx)
  local old_saved = session.saved
  local old_transient = session.transient
  local old_persisted_size = session._persisted_size
  session.saved = false
  session.transient = true
  session._persisted_size = nil

  local ok = M.save(root, sessions)
  if not ok then
    -- Rollback
    table.insert(sessions, target_idx, cached)
    session.saved = old_saved
    session.transient = old_transient
    session._persisted_size = old_persisted_size
    return false
  end

  events.emit('session_deleted', session)
  return true
end

return M
