---@module "unwind.persistence"
--- Atomic state persistence and serialization for saved Unwind sessions (Disk schema v1).

local git = require('unwind.git')
local frame_model = require('unwind.frames')
local path_util = require('unwind.path')
local M = {}
local uv = vim.uv or vim.loop
local snapshots = setmetatable({}, { __mode = 'k' })
local last_write = {}
local session_snapshots = setmetatable({}, { __mode = 'k' })

local function remember_snapshot(sessions, root, id)
  local snapshot = { root = root, id = id }
  snapshots[sessions] = snapshot
  for _, session in ipairs(sessions) do
    session_snapshots[session] = snapshot
  end
end

function M.same_snapshot(left, right)
  local a, b = session_snapshots[left], session_snapshots[right]
  return a and b and a.root == b.root and a.id == b.id
end

-- Retain the existing helper for callers of the storage module.
M.alloc_frame_uid = frame_model.alloc_uid

--- Compute canonical storage path for project root
--- Directory: stdpath("state")/unwind/
--- Filename: <sha256(normalized-project-root)>.json
---@param root string
---@return string filepath
---@return string dirpath
function M.storage_path(root)
  local norm_root = vim.fs.normalize(root)
  local hash = vim.fn.sha256(norm_root)
  local state_dir = vim.fs.normalize(vim.fn.stdpath('state')) .. '/unwind'
  return state_dir .. '/' .. hash .. '.json', state_dir
end

--- Serializes a session for disk persistence
--- Persists ONLY stable debugging facts:
---   id, name, note, filter_enabled, created_at, updated_at,
---   frames (path, file, line, col, method, origin, raw_line)
--- Does NOT persist:
---   resolved_path, navigable, file existence/availability,
---   file_index, primary_frame_index, active_index, active_file_index,
---   sidebar window/buf IDs, extmarks
---@param session table
---@return table
function M.serialize_session(session)
  local frames = {}
  for _, f in ipairs(session.raw_frames or {}) do
    local serialized_f = {
      path = f.path or f.resolved_path or f.file,
      file = f.file,
      line = f.line,
      col = f.col or f.column or 1,
      method = f.method or '',
      origin = f.origin or 'stacktrace',
      raw_line = f.raw_line or '',
      checkout = f.checkout,
      checkout_pending = f.checkout_pending,
      runtime_source = f.runtime_source,
      source_anchor = f.source_anchor,
      method_anchor = f.method_anchor,
      original_location = f.original_location,
    }
    if f.external ~= nil then
      serialized_f.external = f.external
    end
    if f.source_kind ~= nil then
      serialized_f.source_kind = f.source_kind
    end
    if f.resolution ~= nil then
      serialized_f.resolution = f.resolution
    end
    if f.note ~= nil and f.note ~= '' then
      serialized_f.note = f.note
    end
    table.insert(frames, serialized_f)
  end

  return {
    id = session.id,
    name = session.name or 'Untitled',
    origin = session.origin,
    note = session.note,
    primary_repo = session.primary_repo,
    checkout_revisions = session.checkout_revisions,
    runtime_sha = session.runtime_sha,
    filter_enabled = session.filter_enabled or false,
    created_at = session.created_at or os.time(),
    updated_at = session.updated_at or os.time(),
    frames = frames,
  }
end

local function validate_revision(value)
  local sha = type(value) == 'table' and git.sha(value.sha)
  if not sha then
    return nil
  end
  local branch = type(value.branch) == 'string' and value.branch ~= '' and value.branch or nil
  return { sha = sha, branch = branch }
end

local function absolute_path(value)
  return type(value) == 'string' and not value:find('\0', 1, true) and path_util.is_absolute(value)
end

local function validate_checkout(value)
  if type(value) ~= 'table' then
    return nil
  end
  local checkout = { unsaved = value.unsaved == true or nil, outdated = value.outdated == true or nil }
  if type(value.dirty) == 'boolean' then
    checkout.dirty = value.dirty
  end
  if
    absolute_path(value.repo)
    and type(value.path) == 'string'
    and value.path ~= ''
    and not path_util.is_absolute(value.path)
    and not value.path:find('[%z\\]')
    and not ('/' .. value.path .. '/'):find('/../', 1, true)
  then
    checkout.repo = value.repo
    checkout.path = value.path
    checkout.override = validate_revision(value.override)
  end
  return next(checkout) and checkout or nil
end

local function validate_method_anchor(value)
  if
    type(value) ~= 'table'
    or type(value.name) ~= 'string'
    or value.name == ''
    or type(value.path) ~= 'string'
    or not path_util.is_absolute(value.path)
    or type(value.digest) ~= 'string'
    or #value.digest ~= 64
    or not git.sha(value.digest)
    or type(value.offset) ~= 'number'
    or value.offset < 0
    or value.offset % 1 ~= 0
  then
    return nil
  end
  return { path = value.path, name = value.name, digest = value.digest:lower(), offset = value.offset }
end

local function validate_original(value)
  if
    type(value) ~= 'table'
    or type(value.path) ~= 'string'
    or value.path == ''
    or type(value.line) ~= 'number'
    or value.line < 1
    or value.line % 1 ~= 0
  then
    return nil
  end
  local col = type(value.col) == 'number' and value.col >= 1 and value.col % 1 == 0 and value.col or 1
  return { path = value.path, line = value.line, col = col, checkout = validate_checkout(value.checkout) }
end

--- Track paths with corrupt or unreadable persisted state to prevent accidental overwrite
M._corrupted_roots = {}

--- Check if a project root has a corrupted state file that shouldn't be overwritten blindly
---@param root string
---@return boolean
function M.is_corrupted(root)
  local norm_root = vim.fs.normalize(root)
  return M._corrupted_roots[norm_root] == true
end

local function coordinate(value, legacy)
  if value == nil then
    return 1
  end
  local number = tonumber(value)
  if legacy and number == 0 then
    return 1
  end
  if number and number >= 1 and number < math.huge and number % 1 == 0 then
    return number
  end
end

local function frame_location(frame, legacy)
  if type(frame) ~= 'table' then
    return
  end
  local path = frame.path or frame.file
  if type(path) ~= 'string' or vim.trim(path) == '' then
    return
  end
  local line = coordinate(frame.line, legacy)
  local col = coordinate(frame.col or frame.column, legacy)
  if line and col then
    return path, line, col
  end
end

local function validate_resolution(value)
  if type(value) == 'string' then
    return value
  end
  if type(value) ~= 'table' then
    return
  end
  local resolution = {}
  for _, field in ipairs({ 'manager', 'ruby_version', 'gem', 'gem_version', 'revision', 'stdlib_module' }) do
    if type(value[field]) == 'string' then
      resolution[field] = value[field]
    end
  end
  return next(resolution) and resolution or nil
end

--- Validate a decoded frame. Older writers could persist zero coordinates.
local function validate_frame(f)
  local path, line, col = frame_location(f, true)
  if not (path and line and col) then
    return
  end
  local file = (type(f.file) == 'string' and f.file ~= '') and f.file or path
  local method = (type(f.method) == 'string') and f.method or ''
  local origin = (f.origin == 'manual' or f.origin == 'stacktrace') and f.origin or 'stacktrace'
  local raw_line = (type(f.raw_line) == 'string') and f.raw_line or ''

  local note = nil
  if f.note ~= nil then
    local note_str = vim.trim(tostring(f.note))
    if note_str ~= '' then
      note = note_str
    end
  end

  return {
    uid = frame_model.alloc_uid(),
    path = path,
    file = file,
    line = math.floor(line),
    col = math.floor(col),
    column = math.floor(col),
    method = method,
    origin = origin,
    raw_line = raw_line,
    external = type(f.external) == 'boolean' and f.external or nil,
    source_kind = type(f.source_kind) == 'string' and f.source_kind or nil,
    resolution = validate_resolution(f.resolution),
    note = note,
    checkout = validate_checkout(f.checkout),
    checkout_pending = f.checkout_pending == true or nil,
    runtime_source = f.runtime_source == true or nil,
    source_anchor = type(f.source_anchor) == 'string' and #f.source_anchor == 64 and git.sha(f.source_anchor) or nil,
    method_anchor = validate_method_anchor(f.method_anchor),
    original_location = validate_original(f.original_location),
  }
end

-- Read the exact snapshot used for optimistic concurrency. Missing files are
-- represented by false, while nil signals an I/O failure.
local function read_snapshot(filepath)
  local stat, err, code = uv.fs_stat(filepath)
  if not stat then
    if code == 'ENOENT' then
      return false
    end
    return nil, err
  end
  if stat.type ~= 'file' then
    return nil, 'not a regular file'
  end
  -- libuv reads binary bytes and sets delete sharing on Windows.
  local fd, open_err = uv.fs_open(filepath, 'r', 0)
  if not fd then
    return nil, open_err
  end
  local opened, stat_err = uv.fs_fstat(fd)
  local content, read_err
  if opened and opened.type == 'file' then
    content, read_err = uv.fs_read(fd, math.max(1, opened.size), 0)
  end
  uv.fs_close(fd)
  if not content or not opened then
    return nil, read_err or stat_err or 'not a regular file'
  elseif #content ~= opened.size then
    return nil, 'session snapshot changed during read'
  end
  return content
end

local function snapshot_id(content)
  return content and vim.fn.sha256(content)
end

local function recover_lock(lock, owner, host)
  local entries, err = uv.fs_scandir(lock)
  if not entries then
    return nil, err
  end
  local previous = uv.fs_scandir_next(entries)
  local previous_host, pid
  if previous then
    local host_id, pid_text = previous:match('^(%x+)%.(%d+)%.%d+$')
    previous_host, pid = host_id, tonumber(pid_text)
  end
  if not previous or not pid or uv.fs_scandir_next(entries) then
    return nil, 'Lock has no recognized owner. Close all editors using this store before removing ' .. lock
  end
  if previous_host ~= host then
    return nil, 'Another host owns the project lock.'
  end

  local _, _, code = uv.kill(pid, 0)
  if code ~= 'ESRCH' then
    return nil, 'Another process owns the project lock.'
  end
  -- Only one writer can rename this particular owner's marker. A newer lock
  -- has a different marker, so a delayed reclaimer cannot take it over.
  return uv.fs_rename(lock .. '/' .. previous, lock .. '/' .. owner)
end

local function acquire_lock(lock, owner, host)
  -- Older versions acquire an empty directory at this path. An exclusive
  -- mkdir also contends with those writers without replacing their lock.
  local made, mkdir_err, code = uv.fs_mkdir(lock, 448)
  if not made then
    if code == 'EEXIST' then
      local stat = uv.fs_lstat(lock)
      if stat and stat.type == 'directory' then
        return recover_lock(lock, owner, host)
      end
    end
    return nil, mkdir_err
  end

  -- Ownership must be visible before any store access. An empty directory is
  -- treated conservatively, whether a legacy writer or an interrupted mkdir left it.
  local fd, open_err = uv.fs_open(lock .. '/' .. owner, 'wx', 384)
  if not fd then
    uv.fs_rmdir(lock)
    return nil, open_err
  end
  uv.fs_close(fd)
  return true
end

local function release_lock(lock, stage, owner)
  -- Move the directory out of the way before removing the owner marker.
  if uv.fs_rename(lock, stage) then
    uv.fs_unlink(stage .. '/' .. owner)
    uv.fs_rmdir(stage)
  else
    vim.notify('Unwind: Could not release project lock at ' .. lock, vim.log.levels.WARN)
  end
end

--- Load persisted sessions from disk for a given project root
--- Lazy-loaded on demand. Handles corrupt files gracefully with structural validation.
--- Preserves original bytes and tags root as corrupted if invalid.
---@param root string
---@return table[] sessions List of session tables
function M.load(root)
  local norm_root = vim.fs.normalize(root)
  local filepath = M.storage_path(norm_root)

  local content = read_snapshot(filepath)
  if content == false then
    local empty = {}
    remember_snapshot(empty, norm_root, false)
    M._corrupted_roots[norm_root] = nil
    return empty
  elseif type(content) ~= 'string' then
    M._corrupted_roots[norm_root] = true
    vim.notify('Unwind: Could not open existing session file for read: ' .. filepath, vim.log.levels.WARN)
    return {}
  end

  if vim.trim(content) == '' then
    -- Empty state file is invalid/corrupt
    M._corrupted_roots[norm_root] = true
    vim.notify('Unwind: Persisted sessions file is empty: ' .. filepath, vim.log.levels.WARN)
    return {}
  end

  local is_list = vim.islist

  local ok, data = pcall(vim.json.decode, content)
  if not ok or type(data) ~= 'table' or is_list(data) then
    M._corrupted_roots[norm_root] = true
    vim.notify('Unwind: Could not parse persisted sessions file (corrupt JSON): ' .. filepath, vim.log.levels.WARN)
    return {}
  end

  -- Validate top-level schema v1 requirements:
  -- schema_version: required and must equal 1
  if data.schema_version ~= 1 then
    M._corrupted_roots[norm_root] = true
    vim.notify(
      string.format('Unwind: Unsupported schema_version (%s) in %s', tostring(data.schema_version), filepath),
      vim.log.levels.WARN
    )
    return {}
  end

  -- root: required, must be nonempty string matching normalized root
  if type(data.root) ~= 'string' or vim.trim(data.root) == '' or vim.fs.normalize(data.root) ~= norm_root then
    M._corrupted_roots[norm_root] = true
    vim.notify(
      string.format('Unwind: Missing or mismatched root (%s) in %s', tostring(data.root), filepath),
      vim.log.levels.WARN
    )
    return {}
  end

  -- sessions: required and must be an array (list)
  if type(data.sessions) ~= 'table' or not is_list(data.sessions) then
    M._corrupted_roots[norm_root] = true
    vim.notify('Unwind: Missing or corrupt sessions field (expected array) in ' .. filepath, vim.log.levels.WARN)
    return {}
  end

  local sessions_list = {}
  local raw_list = data.sessions
  local ids, names = {}, {}
  local function unique(value, used)
    local candidate, suffix = value, 2
    while used[candidate] do
      candidate = value .. ' (' .. suffix .. ')'
      suffix = suffix + 1
    end
    used[candidate] = true
    return candidate
  end

  for s_idx, s_data in ipairs(raw_list) do
    if type(s_data) ~= 'table' or type(s_data.name) ~= 'string' or vim.trim(s_data.name) == '' then
      M._corrupted_roots[norm_root] = true
      vim.notify('Unwind: Malformed session entry in ' .. filepath, vim.log.levels.WARN)
      return {}
    end

    local raw_frames = s_data.frames
    if raw_frames ~= nil and (type(raw_frames) ~= 'table' or not is_list(raw_frames)) then
      M._corrupted_roots[norm_root] = true
      vim.notify('Unwind: Malformed frames array in session ' .. tostring(s_data.name), vim.log.levels.WARN)
      return {}
    end

    local frames = {}
    for _, f in ipairs(raw_frames or {}) do
      local valid_f = validate_frame(f)
      if not valid_f then
        -- Any invalid frame means corrupt data; fail closed to avoid data loss!
        M._corrupted_roots[norm_root] = true
        vim.notify('Unwind: Malformed frame in session ' .. tostring(s_data.name), vim.log.levels.WARN)
        return {}
      end
      table.insert(frames, valid_f)
    end

    local ok_enc, encoded = pcall(vim.json.encode, s_data)
    local persisted_size = (ok_enc and encoded) and #encoded or nil

    local note = s_data.note
    if type(note) ~= 'string' or vim.trim(note) == '' then
      note = nil
    end
    local origin = s_data.origin
    if origin ~= 'imported' and origin ~= 'walkthrough' then
      origin = nil
      if note == 'Generated walkthrough of :UnwindClipboard' then
        origin = 'walkthrough'
      else
        for _, frame in ipairs(frames) do
          if frame.source_kind == 'walkthrough' then
            origin = 'walkthrough'
            break
          elseif frame.origin == 'stacktrace' then
            origin = 'imported'
          end
        end
      end
    end
    local checkout_revisions = {}
    if type(s_data.checkout_revisions) == 'table' then
      for repo, value in pairs(s_data.checkout_revisions) do
        if absolute_path(repo) then
          checkout_revisions[repo] = validate_revision(value)
        end
      end
    end
    table.insert(sessions_list, {
      id = unique((type(s_data.id) == 'string' and s_data.id ~= '') and s_data.id or ('legacy_' .. s_idx), ids),
      name = unique(vim.trim(s_data.name), names),
      note = note,
      origin = origin,
      primary_repo = checkout_revisions[s_data.primary_repo] and s_data.primary_repo or nil,
      checkout_revisions = next(checkout_revisions) and checkout_revisions or nil,
      runtime_sha = git.sha(s_data.runtime_sha),
      transient = false,
      saved = true,
      root = norm_root,
      created_at = tonumber(s_data.created_at) or os.time(),
      updated_at = tonumber(s_data.updated_at) or os.time(),
      raw_frames = frames,
      frames = {},
      files = {},
      active_index = 0,
      active_file_index = 0,
      filter_enabled = s_data.filter_enabled == true,
      _persisted_size = persisted_size,
    })
  end

  -- Successfully decoded and validated
  M._corrupted_roots[norm_root] = nil
  remember_snapshot(sessions_list, norm_root, snapshot_id(content))
  return sessions_list
end

--- Atomically write saved sessions to disk for a project root
--- Writes to <filepath>.tmp first, then renames to <filepath>
---@param root string
---@param sessions table[]
---@return boolean success
---@return string? error_message
function M.save(root, sessions)
  local norm_root = vim.fs.normalize(root)
  local filepath, state_dir = M.storage_path(norm_root)

  -- Safety policy: Refuse to overwrite if the existing file on disk failed validation
  -- unless explicitly cleared or no corrupted state is flagged.
  if M.is_corrupted(norm_root) then
    vim.notify('Unwind: Refusing to overwrite existing corrupt session file: ' .. filepath, vim.log.levels.ERROR)
    return false
  end

  local made, mkdir_error = pcall(vim.fn.mkdir, state_dir, 'p')
  if not made then
    local message = 'Could not create the session directory: ' .. tostring(mkdir_error)
    vim.notify('Unwind: ' .. message, vim.log.levels.ERROR)
    return false, message
  end

  local serialized_sessions = {}
  local staged_sizes = {}
  local ids, names = {}, {}
  for _, s in ipairs(sessions or {}) do
    if s.saved then
      local id = s.id
      local name = type(s.name) == 'string' and vim.trim(s.name) or ''
      if type(id) ~= 'string' or id == '' or ids[id] or name == '' or names[name] then
        vim.notify('Unwind: Saved session IDs and names must be unique and nonempty.', vim.log.levels.ERROR)
        return false
      end
      ids[id], names[name] = true, true
      local serialized = M.serialize_session(s)
      serialized.name = name
      for index, frame in ipairs(serialized.frames) do
        if not frame_location(frame) then
          vim.notify(
            string.format("Unwind: Invalid location in session '%s', frame %d.", name, index),
            vim.log.levels.ERROR
          )
          return false
        end
      end
      local ok_enc, encoded = pcall(vim.json.encode, serialized)
      if ok_enc and encoded then
        staged_sizes[s] = #encoded
      end
      table.insert(serialized_sessions, serialized)
    end
  end

  local payload = {
    schema_version = 1,
    root = norm_root,
    sessions = serialized_sessions,
  }

  local ok_json, json_text = pcall(vim.json.encode, payload)
  if not ok_json or not json_text then
    vim.notify('Unwind: Failed to encode sessions JSON: ' .. tostring(json_text), vim.log.levels.ERROR)
    return false
  end

  local lock = filepath .. '.lock'
  local host = vim.fn.sha256(uv.os_gethostname() or ''):sub(1, 16)
  local owner = ('%s.%d.%.0f'):format(host, uv.os_getpid(), uv.hrtime())
  local stage = lock .. '.' .. owner
  local locked, lock_err = acquire_lock(lock, owner, host)
  if not locked then
    vim.notify('Unwind: Could not lock project sessions: ' .. tostring(lock_err), vim.log.levels.ERROR)
    return false
  end

  local tmp_path
  local ok, saved, err = pcall(function()
    local content, read_err = read_snapshot(filepath)
    if content == nil then
      return false, read_err
    end
    local snapshot = snapshots[sessions]
    -- Snapshot-bound lists keep their own version, even if another list was
    -- loaded or saved in this process. Fresh lists can replace our own write.
    local expected = last_write[norm_root]
    if snapshot and snapshot.root == norm_root then
      expected = snapshot.id
    end
    if snapshot_id(content) ~= (expected or false) then
      return false, 'Project sessions changed on disk. Use Reload saved sessions in :UnwindMenu, then retry.'
    end

    local path = filepath .. '.tmp.' .. owner
    local fd, open_err = uv.fs_open(path, 'wx', 384)
    if not fd then
      return false, open_err
    end
    tmp_path = path
    local wrote, write_err = uv.fs_write(fd, json_text, 0)
    local closed, close_err = uv.fs_close(fd)
    if wrote ~= #json_text or not closed then
      return false, write_err or close_err or 'short write'
    end
    return uv.fs_rename(tmp_path, filepath)
  end)
  if tmp_path and not (ok and saved) then
    uv.fs_unlink(tmp_path)
  end
  release_lock(lock, stage, owner)
  if not (ok and saved) then
    local message = tostring(ok and err or saved)
    vim.notify('Unwind: Failed to save project sessions: ' .. message, vim.log.levels.ERROR)
    return false, message
  end
  local id = snapshot_id(json_text)
  last_write[norm_root] = id
  if sessions then
    remember_snapshot(sessions, norm_root, id)
  end

  -- Only commit staged persisted sizes after atomic disk write succeeds
  for s, sz in pairs(staged_sizes) do
    s._persisted_size = sz
  end

  return true
end

return M
