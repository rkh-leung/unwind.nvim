---@module "unwind"
--- Main facade: setup, keymaps, commands, and high-level orchestration

local decorator = require('unwind.decorator')
local ui = require('unwind.ui')
local sessions = require('unwind.sessions')
local frame_model = require('unwind.frames')
local sidebar = require('unwind.sidebar')
local trace = require('unwind.buffer')
local events = require('unwind.events')
local state = require('unwind.state')
local navigation = require('unwind.navigation')
local session_actions = require('unwind.session_actions')
local ingest = require('unwind.ingest')
local export = require('unwind.export')
local text_util = require('unwind.text')
local keymaps_mod = require('unwind.keymaps')
local validator = require('unwind.config.validator')
local hooks = require('unwind.hooks')
local async_parser = require('unwind.async.parser')
local git = require('unwind.git')
local revisions = require('unwind.revisions')
local source_work = require('unwind.source_work')
local background = require('unwind.background')

local M = {}
local requests = {}

--- Hooks extensibility API
M.hooks = hooks
M.register_resolver = hooks.register_resolver
M.unregister_resolver = hooks.unregister_resolver
M.register_ui_component = hooks.register_ui_component
M.unregister_ui_component = hooks.unregister_ui_component
M.register_exporter = hooks.register_exporter
M.unregister_exporter = hooks.unregister_exporter
M.register_picker = hooks.register_picker
M.unregister_picker = hooks.unregister_picker
M.get_picker = hooks.get_picker
M.on_event = hooks.on_event
M.off_event = hooks.off_event

--- Compatibility metatable delegating to state module
M.state = state.compat

--- Default configuration
local default_keymaps = {
  menu = '<leader>w',
  clipboard = '<leader>c',
  next = ']u',
  prev = '[u',
  next_file = ']f',
  prev_file = '[f',
}

M.config = {
  filter_out_of_project = false,
  path_mappings = {},
  max_input_bytes = 2 * 1024 * 1024,
  max_frames = 1000,
  ignore_patterns = vim.deepcopy(require('unwind.collector.data').default_ignore_patterns),
  export = {
    fallback_context_lines = 10,
  },
  keymaps = vim.deepcopy(default_keymaps),
  add_position = 'after_active',
  confirm_sync = true,
  picker = 'auto',
  picker_opts = {},
}

--- Compatibility access to installed keymaps
M._installed_keymaps = keymaps_mod.installed_keymaps

--- Centralized keymap installer with ownership tracking
---@param keymaps table|boolean|nil Keymap table or false to disable
---@param force? boolean If true, overrides existing non-Unwind keymaps
function M.install_keymaps(keymaps, force)
  if keymaps == true then
    keymaps = default_keymaps
  elseif type(keymaps) == 'table' then
    keymaps = vim.tbl_extend('force', {}, keymaps)
    for action, default in pairs(default_keymaps) do
      if keymaps[action] == true then
        keymaps[action] = default
      end
    end
  end
  keymaps_mod.install_keymaps(keymaps, force, {
    menu = function()
      M.menu()
    end,
    clipboard = function()
      M.ingest_clipboard(true)
    end,
    next = function()
      M.next()
    end,
    prev = function()
      M.prev()
    end,
    next_file = function()
      M.next_file()
    end,
    prev_file = function()
      M.prev_file()
    end,
  })
  M._installed_keymaps = keymaps_mod.installed_keymaps
end

--- Parse raw stacktrace text asynchronously
---@param text string
---@param cb fun(frames: table[]?, err: string?)
---@return userdata? handle Active job handle for cancellation
function M.parse_async(text, cb)
  vim.notify('Unwind: Parsing...', vim.log.levels.INFO)
  return async_parser.parse_async(text, function(frames, err)
    if err then
      vim.notify('Unwind: Parsing failed: ' .. tostring(err), vim.log.levels.ERROR)
    else
      vim.notify('Unwind: Parsing... done', vim.log.levels.INFO)
    end
    if cb then
      cb(frames, err)
    end
  end)
end

--- Cancel active async parsing job
---@param handle userdata
function M.cancel_parse_async(handle)
  async_parser.cancel(handle)
end
---@param opts? table
function M.setup(opts)
  if opts then
    local valid, err = validator.validate(opts)
    if not valid then
      vim.notify('Unwind: Configuration error: ' .. tostring(err), vim.log.levels.ERROR)
      return
    end
  end

  local user_opts = opts and vim.tbl_extend('force', {}, opts) or {}
  if user_opts.ignore_patterns then
    local valid_patterns = {}
    for _, pat in ipairs(user_opts.ignore_patterns) do
      if type(pat) == 'string' then
        local ok, _ = pcall(string.find, '', pat)
        if ok then
          table.insert(valid_patterns, pat)
        else
          vim.notify('Unwind: Invalid ignore pattern discarded: ' .. tostring(pat), vim.log.levels.WARN)
        end
      end
    end
    M.config.ignore_patterns = valid_patterns
    user_opts.ignore_patterns = nil
  end
  if type(user_opts.keymaps) == 'boolean' then
    M.config.keymaps = user_opts.keymaps and vim.deepcopy(default_keymaps) or false
    user_opts.keymaps = nil
  end
  local force = user_opts.force_keymaps or false
  user_opts.force_keymaps = nil

  M.config = vim.tbl_deep_extend('force', M.config, user_opts)
  M.install_keymaps(M.config.keymaps, force)
end

--- Ensure persisted sessions are loaded for project root
---@param root? string
function M.ensure_sessions_loaded(root)
  state.ensure_sessions_loaded(root)
end

--- Check availability of a file path against root
---@param file_path string
---@param root string
---@return boolean available
---@return string resolved_path
function M.check_file_availability(file_path, root)
  return navigation.check_file_availability(file_path, root, M.config.path_mappings)
end

--- Rebuild runtime derived frames, files, and availability for a session
---@param session table
function M.rebuild_derived(session)
  if session then
    session_actions.rebuild_projection(session, M.config)
  end
end

--- Clear active session presentation and state
function M.clear()
  if not trace.allow_session_update(state.current()) then
    return
  end
  for _, key in ipairs({ 'import', 'export', 'refresh', 'compare_selection' }) do
    background.cancel(requests, key)
  end
  decorator.clear()
  ui.close_sidebar_help()
  ui.close()
  ui.close_input()
  ui.close_prompt()
  sidebar.hide_all()

  state.set_current(nil)
  trace.clear_view()
  vim.notify('Unwind: Cleared stacktrace state and diagnostics.', vim.log.levels.INFO)
end

--- Jump to a specific frame by index
---@param idx number
---@return boolean selected
---@return boolean opened
function M.jump_to_frame(idx)
  return navigation.jump_to_frame(state.current(), idx)
end

--- Jump to a specific file by index
---@param file_idx number
---@return boolean success
function M.jump_to_file(file_idx)
  return navigation.jump_to_file(state.current(), file_idx)
end

--- Cycle sequentially to next unique file
function M.next_file()
  navigation.next_file(state.current())
end

--- Cycle sequentially to previous unique file
function M.prev_file()
  navigation.prev_file(state.current())
end

--- Cycle sequentially to next stack frame
function M.next()
  navigation.next(state.current())
end

--- Cycle sequentially to previous stack frame
function M.prev()
  navigation.prev(state.current())
end

--- Re-apply collection and update active session with current filter setting
function M.reapply_filter()
  if not trace.allow_session_update(state.current()) then
    return
  end
  session_actions.reapply_filter(state.current(), M.config)
end

--- Toggle vendor / library filtering for active session
function M.toggle_filter()
  local current_session = state.current()
  if not trace.allow_session_update(current_session) then
    return
  end
  local root = current_session and current_session.root or state.get_root()
  local saved_sessions = state.ensure_sessions_loaded(root)
  session_actions.toggle_filter(current_session, saved_sessions, M.config)
end

--- Activate a specific session
---@param session table
---@param capture_context? table Context from the immediate import capture
function M.activate_session(session, capture_context)
  if not session then
    return
  end
  local current = state.current()
  if session ~= current and not trace.allow_session_update(current) then
    return false
  end
  state.set_current(session)
  local saved_sessions = session.root and state.ensure_sessions_loaded(session.root)

  session_actions.rebuild_projection(session, M.config, nil, session.saved == true)
  session_actions.refresh_revisions(session, saved_sessions, capture_context)
  if state.current() ~= session then
    return
  end
  sidebar.open(session)
  if state.current() ~= session then
    return
  end
  events.emit('session_activated', session)
  if state.current() ~= session then
    return
  end

  if session.frames and #session.frames > 0 then
    local target = (session.active_index and session.active_index > 0) and session.active_index or 1
    M.jump_to_frame(target)
  else
    frame_model.select(session, 0)
    decorator.clear()
    sidebar.render(session)
  end
  if state.current() ~= session then
    return
  end
  if session.stale_locations > 0 then
    vim.notify(
      string.format('Unwind: %d recorded locations need review. Use :UnwindLocation.', session.stale_locations),
      vim.log.levels.WARN
    )
  elseif session.checkout_changed then
    vim.notify('Unwind: Checkout changed. Use :UnwindLocation to review a frame.', vim.log.levels.WARN)
  end
end

-- Preserve the immediate path for small traces and synchronous Lua callers.
local background_min_frames = 32

local function same_session_version(session)
  local root, id = session and session.root, session and session.id
  local raw, files = session and session.raw_frames, session and session.files
  local revision = sessions.revision(session)
  return function()
    return not session
      or (
        session.root == root
        and session.id == id
        and session.raw_frames == raw
        and session.files == files
        and sessions.revision(session) == revision
      )
  end
end

local function same_active_session(session)
  local same_version = same_session_version(session)
  return function()
    return state.current() == session and same_version()
  end
end

local function same_view()
  local win, buf = vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf()
  return function()
    return vim.api.nvim_get_current_win() == win and vim.api.nvim_get_current_buf() == buf
  end
end

local function task_notice(stale, failure)
  return function(reason, err)
    if reason == 'stale' then
      vim.notify('Unwind: ' .. stale, vim.log.levels.INFO)
    elseif reason == 'error' then
      vim.notify('Unwind: ' .. failure .. ': ' .. tostring(err), vim.log.levels.ERROR)
    end
  end
end

local function prefetch(task, session, next_stage, capturing)
  task:stage(function(done)
    local cancel = revisions.prefetch(session, done, capturing)
    if not cancel then
      done()
    end
    return cancel
  end, next_stage)
end

local function prepare_import(interactive)
  background.cancel(requests, 'import')
  if not interactive then
    return
  end

  local original = state.current()
  local same_session, view_current, config = same_active_session(original), same_view(), M.config
  return function(root, frames, capture, publish)
    if #frames < background_min_frames then
      return false
    end
    local task = background.replace(requests, 'import', {
      is_current = function()
        return same_session()
          and view_current()
          and M.config == config
          and vim.fs.normalize(vim.fn.getcwd()) == root
          and not trace.has_staged_edits(original)
      end,
      finished = task_notice(
        'Import skipped because the view or source changed.',
        'Could not review the imported trace'
      ),
    })
    prefetch(task, { root = root, raw_frames = frames }, function(checkouts)
      local observed = source_work.observe()
      task:run(function(work)
        return capture(checkouts, work)
      end, function(session, ctx)
        publish(session, ctx, function()
          if not task:check() then
            return false
          end
          if not observed.validate() then
            task:finish('stale')
            return false
          end
          return true
        end)
      end, { work = observed, budget_ms = 6 })
    end, true)
    vim.notify('Unwind: Reviewing the imported trace…', vim.log.levels.INFO)
    return true
  end
end

--- Ingest a raw plain-text stacktrace string
--- Direct string ingestion updates active session and derived frames without opening sidebar
--- unless the sidebar was already open, preserving existing view layout for programmatic callers.
--- Interactive ingestion entry points (clipboard, scratchpad, file) open the sidebar via activate_session.
--- In all cases, a new transient session is created and active state is updated.
---@param text string
---@return table|nil session
function M.ingest(text, interactive)
  local original = state.current()
  if not trace.allow_session_update(original) then
    return
  end
  local was_sidebar_open = sidebar.is_open()
  local is_current = same_active_session(original)
  return ingest.from_text(text, M.config, function(sess)
    if not is_current() or not trace.allow_session_update(original) then
      return false
    end
    state.set_current(sess)
    M.rebuild_derived(sess)
    if was_sidebar_open then
      sidebar.open(sess)
    else
      sidebar.render(sess)
    end
    if state.current() ~= sess then
      return false
    end
    events.emit('session_activated', sess)
    if state.current() ~= sess then
      return false
    end

    if sess.frames and #sess.frames > 0 then
      local target = (sess.active_index and sess.active_index > 0) and sess.active_index or 1
      M.jump_to_frame(target)
    else
      frame_model.select(sess, 0)
      decorator.clear()
      if was_sidebar_open then
        sidebar.render(sess)
      end
    end
    return state.current() == sess
  end, prepare_import(interactive))
end

local function activate_import(original)
  local is_current = same_active_session(original)
  return function(session, capture_context)
    if not is_current() then
      return false
    end
    return M.activate_session(session, capture_context) ~= false and state.current() == session
  end
end

--- Ingest stacktrace from clipboard register '+'
---@return table|nil session
function M.ingest_clipboard(interactive)
  local original = state.current()
  if not trace.allow_session_update(original) then
    return
  end
  return ingest.from_clipboard(M.config, activate_import(original), prepare_import(interactive))
end

--- Ingest stacktrace from a 1-indexed line range
---@param line1 number
---@param line2 number
function M.ingest_range(line1, line2, interactive)
  local original = state.current()
  if not trace.allow_session_update(original) then
    return
  end
  return ingest.from_range(line1, line2, M.config, activate_import(original), prepare_import(interactive))
end

--- Ingest stacktrace from visual selection range
function M.ingest_selection(interactive)
  local original = state.current()
  if not trace.allow_session_update(original) then
    return
  end
  return ingest.from_selection(M.config, activate_import(original), prepare_import(interactive))
end

--- Populate the quickfix list for native frame navigation
function M.quickfix()
  navigation.quickfix(state.current())
end

local function needs_visible_projection(session)
  return session and session.saved and session.filter_enabled and state.current() ~= session
end

--- Export active debugging session to a Markdown scratch buffer
---@param session? table Defaults to state.current()
---@param opts? table Export configuration overrides
---@return integer? bufnr Created buffer handle for a synchronous export
function M.export(session, opts, interactive)
  session = session or state.current()
  local config = M.config
  local export_opts = vim.tbl_deep_extend('force', {}, config.export or {}, opts or {})
  local visible_scope = export_opts.scope == 'visible' or (not export_opts.scope and export_opts.mode == 'compact')
  local reproject = visible_scope and needs_visible_projection(session)
  background.cancel(requests, 'export')
  if
    interactive
    and session
    and session.raw_frames
    and export_opts.mode ~= 'compact'
    and #session.raw_frames >= background_min_frames
  then
    local same_origin = same_active_session(state.current())
    local same_target, view_current = same_session_version(session), same_view()
    local task = background.replace(requests, 'export', {
      is_current = function()
        return same_origin() and same_target() and view_current() and M.config == config
      end,
      finished = task_notice(
        'Export skipped because the view, trace, or source changed.',
        'Could not build the export'
      ),
    })
    prefetch(task, session, function(checkouts)
      local snapshot = vim.deepcopy(session)
      task:run(function(work)
        if reproject then
          session_actions.rebuild_projection(snapshot, config, { work = work }, true)
        end
        return export.build(snapshot, export_opts, checkouts, work)
      end, function(result)
        export.open_report(snapshot, result)
      end, { work = source_work.observe() })
    end)
    vim.notify('Unwind: Building the Markdown export…', vim.log.levels.INFO)
    return
  end
  if reproject then
    session = vim.deepcopy(session)
    session_actions.rebuild_projection(session, config, nil, true)
  end
  return export.export_to_buffer(session, export_opts)
end

--- Ingest stacktrace from a file path
---@param filepath string
function M.ingest_file(filepath, interactive)
  local original = state.current()
  if not trace.allow_session_update(original) then
    return
  end
  return ingest.from_file(filepath, M.config, activate_import(original), prepare_import(interactive))
end

--- Open an interactive floating scratchpad to paste/type a stacktrace
function M.open_input()
  if not trace.allow_session_update(state.current()) then
    return
  end
  ui.open_input(function(text)
    M.ingest(text, true)
  end)
end

--- Unified command dispatcher
---@param arg? string
function M.unwind(arg, interactive)
  if arg and vim.trim(arg) ~= '' then
    M.ingest_file(vim.trim(arg), interactive)
  else
    M.open_input()
  end
end

--- Create a new empty untitled session and open sidebar
---@return table? session
function M.new_session()
  local original = state.current()
  if not trace.allow_session_update(original) then
    return
  end
  local is_current = same_active_session(original)
  local root = state.get_root()
  local session = sessions.create({
    root = root,
    name = nil,
    transient = true,
  })
  if is_current() and M.activate_session(session) ~= false and state.current() == session then
    return session
  end
end

--- Annotate a frame in the active session (prompts user for annotation note)
---@param frame_idx? number Frame index (defaults to active_index)
---@param session? table Target session (defaults to state.current())
function M.annotate(frame_idx, session)
  session = session or state.current()
  if not trace.allow_session_update(session) then
    return
  end
  if not session then
    vim.notify('Unwind: No active frames to annotate.', vim.log.levels.WARN)
    return
  end

  local target_frame
  if type(frame_idx) == 'table' then
    target_frame = frame_idx
  else
    local frames = session.frames or {}
    local index = frame_idx or session.active_index
    if not index or index < 1 or index > #frames then
      index = (session.active_index and session.active_index > 0) and session.active_index or 1
    end
    target_frame = frames[index]
  end
  local key = frame_model.key(target_frame)
  local _, committed = frame_model.find(session.raw_frames, key)
  if not committed then
    vim.notify('Unwind: Frame not found.', vim.log.levels.WARN)
    return
  end

  local original = state.current()
  local current_note = committed.note or ''

  ui.prompt_input('Annotate frame', current_note, function(input_text)
    if state.current() ~= original or not trace.allow_session_update(session) then
      return
    end

    local root = session.root or state.get_root()
    local saved_sessions = state.ensure_sessions_loaded(root)
    session_actions.annotate_frame_by_key(session, key, input_text, saved_sessions)
  end)
end

--- Prompt for session name and save working session
---@param session table
function M.prompt_save_session(session)
  if not session then
    return
  end
  if session.saved then
    vim.notify('Unwind: Session is already saved. Rename it in the session manager.', vim.log.levels.INFO)
    return
  end
  if not trace.allow_session_update(session) then
    return
  end
  local root = session and session.root or state.get_root()
  ui.prompt_input('Save session as', session.name or 'Session 1', function(name)
    if not trace.allow_session_update(session) then
      return
    end
    local ok, err = sessions.save_working(session, name, state.ensure_sessions_loaded(root), root)
    if not ok then
      vim.notify('Unwind: ' .. tostring(err), vim.log.levels.ERROR)
    else
      vim.notify("Unwind: Saved session '" .. session.name .. "'.", vim.log.levels.INFO)
      if session == state.current() then
        sidebar.render(session)
      end
    end
  end)
end

--- Add current source location to active session
---@param opts? { position?: "after_active"|"before_active"|"end", index?: number }
function M.add_current_location(opts)
  local session = state.current()
  if not trace.allow_session_update(session) then
    return
  end
  opts = opts or {}
  local insert_idx = opts.index
  local frame_count = #(session and session.raw_frames or {})
  if
    insert_idx ~= nil
    and (type(insert_idx) ~= 'number' or insert_idx % 1 ~= 0 or insert_idx < 1 or insert_idx > frame_count + 1)
  then
    vim.notify(
      ('Unwind: Insertion index must be a whole number from 1 to %d.'):format(frame_count + 1),
      vim.log.levels.WARN
    )
    return
  end
  ui.ensure_source_window()
  sidebar.ensure_source_window()

  local bufnr = vim.api.nvim_get_current_buf()
  local bufname = vim.api.nvim_buf_get_name(bufnr)

  if not bufname or bufname == '' or vim.bo[bufnr].buftype ~= '' then
    vim.notify('Unwind: Cannot add frame from unnamed or non-file buffer.', vim.log.levels.WARN)
    return
  end

  local root = state.get_root()
  local saved_sessions = state.ensure_sessions_loaded(root)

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

  if not session then
    local is_current = same_active_session(nil)
    session = sessions.create({
      root = root,
      name = nil,
      transient = true,
      filter_enabled = M.config.filter_out_of_project or false,
    })
    if not is_current() then
      return
    end
    state.set_current(session)
  end

  local raw_frames = session.raw_frames or {}
  if not insert_idx then
    local pos = opts.position or M.config.add_position or 'after_active'
    local raw_index = frame_model.raw_index(session, frame_model.active(session))
    if pos == 'after_active' then
      insert_idx = (raw_index or #raw_frames) + 1
    elseif pos == 'before_active' then
      insert_idx = raw_index or 1
    else
      insert_idx = #raw_frames + 1
    end
  end

  local ok, err = sessions.add_frame(session, frame_data, insert_idx, saved_sessions, true)
  if not ok then
    vim.notify('Unwind: Failed to add location: ' .. tostring(err or 'persistence error'), vim.log.levels.ERROR)
    return
  end

  if state.current() ~= session then
    return
  end

  local buffer_mod = require('unwind.buffer')

  if not sidebar.is_open() then
    -- Only open sidebar if the unwind buffer is not already visible in any window
    local unwind_buf = buffer_mod.get_or_create()
    local buf_winid = vim.fn.bufwinid(unwind_buf)
    if buf_winid == -1 then
      sidebar.open(session)
    else
      buffer_mod.render(session, unwind_buf)
    end
  else
    sidebar.render(session)
  end

  if session.active_index > 0 then
    M.jump_to_frame(session.active_index)
  else
    decorator.clear()
  end

  vim.notify(
    string.format('Unwind: Added location %s:%d to session.', frame_data.file or frame_data.path, frame_data.line),
    vim.log.levels.INFO
  )
end

--- Select two persisted sessions without activating either one.
function M.compare_saved_traces()
  background.cancel(requests, 'compare_selection')
  local root = state.get_root()
  local saved = sessions.load(root)
  if #saved < 2 then
    vim.notify('Unwind: Save two traces in this project to compare them.', vim.log.levels.WARN)
    return
  end

  local task = background.replace(requests, 'compare_selection', {
    is_current = function()
      return state.get_root() == root
    end,
    finished = task_notice('Compare skipped because the project changed.', 'Could not select saved traces'),
  })
  local function label(session)
    return vim.fn.strtrans(session.name)
  end
  task:stage(function(done)
    vim.ui.select(saved, { prompt = 'Select baseline trace', format_item = label }, done)
  end, function(baseline)
    if not baseline then
      task:cancel()
      return
    end
    local others = vim.tbl_filter(function(session)
      return session ~= baseline
    end, saved)
    task:stage(function(done)
      vim.ui.select(others, { prompt = 'Compare with ' .. label(baseline), format_item = label }, done)
    end, function(comparison)
      if comparison then
        task:publish(require('unwind.compare').open, baseline, comparison)
      else
        task:cancel()
      end
    end)
  end)
end

local function reload_saved_sessions(root)
  local active = state.current()
  local active_id = active and active.id
  local saved_here = active and active.root == root and active.saved

  local function reload(keep_copy)
    if state.get_root() ~= root or state.current() ~= active or (active and active.id ~= active_id) then
      return
    end
    local loaded = state.reload_sessions(root)
    if not loaded then
      return
    end

    if saved_here then
      local replacement
      if not keep_copy then
        for _, saved in ipairs(loaded) do
          if saved.id == active_id then
            replacement = saved
            break
          end
        end
      end
      if replacement then
        replacement.active_index = active.active_index
        session_actions.rebuild_projection(replacement, M.config)
        revisions.refresh(replacement, git.context())
        state.set_current(replacement)
        events.emit('session_activated', replacement)
        session_actions.refresh_active_presentation(replacement)
      else
        sessions.detach(active)
        local buf = trace.get()
        if buf then
          trace.update_view_chrome(active, buf)
        end
        vim.notify(
          'Unwind: Reloaded saved sessions and kept the current trace as an unsaved copy.',
          vim.log.levels.INFO
        )
        return
      end
    end
    vim.notify('Unwind: Reloaded saved sessions for this project.', vim.log.levels.INFO)
  end

  if saved_here and trace.has_staged_edits(active) then
    local keep = 'Keep staged edits in an unsaved copy'
    vim.ui.select({ keep, 'Cancel' }, { prompt = 'Reload saved sessions with staged trace edits?' }, function(choice)
      if choice == keep then
        reload(true)
      end
    end)
  else
    reload(false)
  end
end

--- Open persistent session manager menu
function M.menu()
  local root = state.get_root()
  local saved_sessions = state.ensure_sessions_loaded(root)

  local items = {}
  table.insert(items, { type = 'new_session' })
  table.insert(items, { type = 'import_clipboard' })
  table.insert(items, { type = 'reload_sessions' })
  if #saved_sessions >= 2 then
    table.insert(items, { type = 'compare' })
  end
  table.insert(items, { type = 'blank' })

  local session = state.current()
  if session then
    local total_count = session.raw_frames and #session.raw_frames or 0
    local project_count = sessions.get_project_frame_count(session, root, M.config.ignore_patterns)
    local sz, is_exact = sessions.get_size(session)
    local sz_str
    if is_exact then
      sz_str = text_util.format_bytes(sz)
    else
      sz_str = 'approx. ' .. text_util.format_bytes(sz)
    end
    table.insert(items, {
      type = 'current_status',
      name = session.name or 'Untitled',
      total_frames = total_count,
      project_frames = project_count,
      size_str = sz_str,
    })
    table.insert(items, { type = 'edit_note' })
    if not session.saved then
      table.insert(items, { type = 'save_action' })
    end
    table.insert(items, { type = 'blank' })
  end

  if #saved_sessions > 0 then
    table.insert(items, { type = 'separator', text = 'Saved Sessions' })
    local mappings = M.config.path_mappings
    local resolution = mappings and next(mappings) and require('unwind.parser').resolution_context(root, mappings)
    for _, s in ipairs(saved_sessions) do
      local total_count = s.raw_frames and #s.raw_frames or 0
      -- Match what activation would resolve without changing the cached trace.
      local project_count =
        sessions.get_project_frame_count(s, root, M.config.ignore_patterns, s ~= session and resolution)
      local sz, is_exact = sessions.get_size(s)
      local sz_str
      if is_exact then
        sz_str = text_util.format_bytes(sz)
      else
        sz_str = 'approx. ' .. text_util.format_bytes(sz)
      end
      table.insert(items, {
        type = 'session',
        name = s.name,
        total_frames = total_count,
        project_frames = project_count,
        size_str = sz_str,
        session = s,
      })
    end
  end

  ui.open_session_manager(items, {
    on_new = function()
      M.new_session()
    end,
    on_import_clipboard = function()
      M.ingest_clipboard(true)
    end,
    on_compare = M.compare_saved_traces,
    on_reload = function()
      reload_saved_sessions(root)
    end,
    on_save = function()
      if session then
        M.prompt_save_session(session)
      end
    end,
    on_edit_note = function()
      ui.open_input(function(text)
        if state.current() ~= session then
          vim.notify('Unwind: The active session changed while editing the note.', vim.log.levels.WARN)
          return false
        end
        local ok, err = sessions.set_note(session, text, saved_sessions)
        if not ok then
          vim.notify('Unwind: ' .. err, vim.log.levels.ERROR)
        end
        return ok
      end, {
        name = 'session-note',
        title = ' Session note  |  :w save  |  q cancel ',
        text = session.note or '',
        retry_on_failure = true,
      })
    end,
    on_select = function(selected_session)
      M.activate_session(selected_session)
    end,
    on_rename = function(target_session)
      ui.prompt_input('Rename session', target_session.name, function(new_name)
        local current_list = state.ensure_sessions_loaded(root)
        if not vim.tbl_contains(current_list, target_session) then
          vim.notify('Unwind: Reopen the session manager to rename the current saved session.', vim.log.levels.WARN)
          return
        end
        local ok, err = sessions.rename(target_session, new_name, current_list, root)
        if not ok then
          vim.notify('Unwind: ' .. tostring(err), vim.log.levels.ERROR)
        else
          vim.notify("Unwind: Renamed session to '" .. target_session.name .. "'.", vim.log.levels.INFO)
          if state.current() == target_session then
            sidebar.render(target_session)
          end
        end
      end)
    end,
    on_delete = function(target_session)
      if not trace.allow_session_update(target_session) then
        return
      end
      local ok, err = sessions.delete(target_session, saved_sessions, root)
      if not ok then
        vim.notify('Unwind: ' .. (err or 'The saved session could not be deleted.'), vim.log.levels.ERROR)
      else
        vim.notify("Unwind: Deleted session '" .. (target_session.name or '') .. "'.", vim.log.levels.INFO)
        if state.current() == target_session then
          decorator.clear()
          sidebar.hide_all()
          state.set_current(nil)
          trace.clear_view()
        end
      end
    end,
  })
end

--- Open right vertical split sidebar
function M.open_sidebar()
  local session = state.current()
  if session then
    sidebar.open(session)
  else
    vim.notify('Unwind: No active session to display in sidebar.', vim.log.levels.WARN)
  end
end

--- Open unwind call-trace buffer in current window
function M.open_buffer()
  local session = state.current()
  if not session then
    local is_current = same_active_session(nil)
    session = sessions.create({
      root = state.get_root(),
      name = nil,
      transient = true,
      filter_enabled = M.config.filter_out_of_project or false,
    })
    if not is_current() then
      return
    end
    state.set_current(session)
  end

  local buffer_mod = require('unwind.buffer')
  local buf = buffer_mod.get_or_create()
  local cur_win = vim.api.nvim_get_current_win()
  vim.api.nvim_set_current_buf(buf)
  buffer_mod.configure_window(cur_win)
  if buffer_mod.has_staged_edits(session) then
    buffer_mod.update_chrome(session, cur_win)
  else
    buffer_mod.render(session, buf, cur_win)
  end
end

--- Toggle right sidebar
function M.toggle_sidebar()
  if sidebar.is_open() then
    sidebar.hide()
  else
    M.open_sidebar()
  end
end

--- Move a frame in session
function M.move_frame_in_session(session, from_idx, to_idx)
  if not trace.allow_session_update(session) then
    return
  end
  local root = session and session.root or state.get_root()
  local saved_sessions = state.ensure_sessions_loaded(root)
  session_actions.move_frame_in_session(session, from_idx, to_idx, saved_sessions, M.config)
end

--- Replace a frame in session
function M.replace_frame_in_session(session, frame_idx)
  if not trace.allow_session_update(session) then
    return
  end
  local root = session and session.root or state.get_root()
  local saved_sessions = state.ensure_sessions_loaded(root)
  session_actions.replace_frame_in_session(session, frame_idx, saved_sessions, M.config)
end

--- Remove a frame from a session
function M.delete_frame_from_session(session, frame_idx)
  if not trace.allow_session_update(session) then
    return
  end
  local root = session and session.root or state.get_root()
  local saved_sessions = state.ensure_sessions_loaded(root)
  session_actions.delete_frame_from_session(session, frame_idx, saved_sessions, M.config)
end

--- Refresh file availability. The command can defer external probes.
function M.refresh_availability(interactive)
  background.cancel(requests, 'refresh')
  local session = state.current()
  if not session then
    return
  end

  local root, config = session.root, M.config
  local same_session = same_active_session(session)
  local task = background.replace(requests, 'refresh', {
    is_current = function()
      return same_session() and M.config == config
    end,
    finished = task_notice('Refresh skipped because the trace or source changed.', 'Could not review the trace'),
  })
  local function refresh(ruby, env)
    local function publish(checkouts, draft)
      if ruby then
        ruby.use_environment(root, env)
      end
      session_actions.refresh_availability(
        session,
        config,
        state.ensure_sessions_loaded(root),
        ruby ~= nil,
        checkouts,
        draft
      )
    end
    if not interactive or #session.raw_frames < background_min_frames then
      task:publish(publish)
      return
    end

    prefetch(task, session, function(checkouts)
      local work = source_work.observe()
      if ruby then
        work.ruby_environment = env or false
      end
      task:run(function(review)
        return session_actions.prepare_refresh(session, config, checkouts, review)
      end, function(draft)
        publish(checkouts, draft)
      end, { work = work, budget_ms = 6 })
    end)
  end

  local ok, ruby
  if interactive then
    ok, ruby = pcall(require, 'unwind.resolvers.ruby')
  end
  if ok then
    local seen = {}
    for _, frame in ipairs(session.raw_frames or {}) do
      local path = frame.path or frame.file
      if path and not seen[path] then
        seen[path] = true
        if ruby.is_library_path(path) then
          task:stage(function(done)
            local process = ruby.read_environment_async(root, done)
            if process then
              vim.notify('Unwind: Checking the Ruby environment…', vim.log.levels.INFO)
              return function()
                pcall(process.kill, process, 15)
              end
            end
          end, function(env)
            refresh(ruby, env)
          end)
          return
        end
      end
    end
  end

  refresh()
end

local function revision_frame(session, index)
  local frame = session and session.frames and session.frames[index or session.active_index]
  if not frame then
    vim.notify('Unwind: No frame at that index.', vim.log.levels.WARN)
  end
  return frame
end

function M.show_location(index)
  local session = state.current()
  local frame = revision_frame(session, index)
  if not frame then
    return
  end
  local status = revisions.check(session, frame, git.context())
  if revisions.update_status(session, frame, status) then
    session_actions.refresh_active_presentation(session)
  end
  local details = {
    string.format('Unwind: Recorded location %s:%d:%d', frame.path or frame.file, frame.line or 1, frame.col or 1),
    'Runtime revision: ' .. (session.runtime_sha or 'unknown'),
  }
  vim.list_extend(details, revisions.location_details(session, frame, status))
  if not status.recorded and not session.checkout_revisions and not frame.checkout then
    table.insert(details, 'Recorded checkout: unknown')
  end
  if status.stale then
    table.insert(
      details,
      'Place the cursor at the intended source and run :UnwindReplace ' .. (index or session.active_index) .. '.'
    )
  end
  vim.notify(table.concat(details, '\n'), vim.log.levels.INFO)
end

function M.replace_location(index)
  local session = state.current()
  if not revision_frame(session, index) then
    return
  end
  M.replace_frame_in_session(session, index or session.active_index)
end

function M.set_runtime_revision(text)
  local session = state.current()
  if not session then
    vim.notify('Unwind: No active session.', vim.log.levels.WARN)
    return
  end
  local sha = git.sha(text)
  if text ~= '' and not sha then
    vim.notify('Unwind: Enter a full Git commit SHA.', vim.log.levels.WARN)
    return
  end
  local ok, err = sessions.set_runtime_revision(session, sha, state.ensure_sessions_loaded(session.root))
  if not ok then
    vim.notify('Unwind: ' .. err, vim.log.levels.ERROR)
  else
    vim.notify('Unwind: Runtime revision ' .. (sha and ('set to ' .. sha) or 'cleared') .. '.', vim.log.levels.INFO)
  end
end

--- Get normalized frame items for active or given session
---@param opts? { all?: boolean, session?: table }
---@return table[] items
function M.get_frames(opts)
  opts = opts or {}
  local session = opts.session or state.current()
  local picker = require('unwind.picker')
  if needs_visible_projection(session) then
    local projected = vim.deepcopy(session)
    session_actions.rebuild_projection(projected, M.config, nil, true)
    for index, frame in ipairs(projected.raw_frames) do
      if frame.resolved_path ~= session.raw_frames[index].resolved_path then
        frame.location_status = nil
      end
    end
    local items = picker.get_items(projected, opts)
    for _, item in ipairs(items) do
      item.session = session
      item.frame = session.raw_frames[item.raw_index]
    end
    return items
  end
  return picker.get_items(session, opts)
end

--- Fuzzy search / picker for call trace frames
---@param opts? { picker?: string|function, all?: boolean }
function M.search(opts)
  local picker = require('unwind.picker')
  picker.search(opts)
end

--- Show Ruby environment diagnostic info
function M.ruby_info()
  local root = state.get_root()
  local ok_ruby, ruby = pcall(require, 'unwind.resolvers.ruby')
  if not ok_ruby or not ruby then
    vim.notify('Unwind: Ruby resolver not available.', vim.log.levels.ERROR)
    return
  end

  local env = ruby.info(root)
  if not env then
    local lines = {
      'Unwind Ruby environment',
      '',
      'Project: ' .. root,
      'Status: No Ruby environment detected or probe failed.',
    }
    vim.notify(table.concat(lines, '\n'), vim.log.levels.WARN)
    return
  end

  local lines = {
    'Unwind Ruby environment',
    '',
    'Project:',
    '  ' .. tostring(env.root),
    '',
    'Manager:',
    '  ' .. tostring(env.manager),
    '',
    'Ruby version:',
    '  '
      .. tostring(env.ruby_version)
      .. (
        env.discovered_version
          and (' (declared: ' .. env.discovered_version .. ' in ' .. tostring(env.version_source) .. ')')
        or ''
      ),
    '',
    'Ruby executable:',
    '  ' .. tostring(env.ruby_bin),
    '',
    'Ruby API:',
    '  ' .. tostring(env.ruby_api_version),
    '',
    'Gem home:',
    '  ' .. tostring(env.gem_dir),
    '',
    'Gem roots:',
  }
  for _, gp in ipairs(env.gem_paths or {}) do
    table.insert(lines, '  ' .. tostring(gp))
  end
  table.insert(lines, '')
  table.insert(lines, 'Stdlib:')
  table.insert(lines, '  ' .. tostring(env.rubylibdir))

  local text = table.concat(lines, '\n')
  print(text)
  vim.notify(text, vim.log.levels.INFO)
end

return M
