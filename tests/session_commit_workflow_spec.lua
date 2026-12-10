local environment = require('tests.helpers.environment')
local isolated = environment.setup_isolated_env()
local api = vim.api
local unwind = require('unwind')
local state = require('unwind.state')
local sessions = require('unwind.sessions')
local trace = require('unwind.buffer')
local persistence = require('unwind.persistence')

vim.opt.runtimepath:prepend(vim.fn.getcwd())
vim.cmd.runtime('plugin/unwind.lua')
unwind.setup({ confirm_sync = false, keymaps = false })

local function fixture()
  local root = assert((vim.uv or vim.loop).fs_realpath(environment.create_temp_dir('session_commit_')))
  vim.fn.mkdir(root .. '/node_modules', 'p')
  for _, file in ipairs({ 'a.lua', 'b.lua', 'node_modules/vendor.lua' }) do
    assert(vim.fn.writefile({ 'return 1', 'return 2' }, root .. '/' .. file) == 0)
  end
  vim.cmd.cd(vim.fn.fnameescape(root))
  local session = unwind.ingest('a.lua:1\nnode_modules/vendor.lua:1\nb.lua:2')
  assert(sessions.save_working(session, 'Trace', state.ensure_sessions_loaded(root), root))
  vim.cmd.UnwindBuffer()
  return root, session, trace.get()
end

local function mapping(buf, lhs)
  for _, item in ipairs(api.nvim_buf_get_keymap(buf, 'n')) do
    if item.lhs == lhs then
      return assert(item.callback)
    end
  end
  error('Missing buffer mapping ' .. lhs)
end

local function reload_from_menu()
  local origin = api.nvim_get_current_buf()
  vim.cmd.UnwindMenu()
  assert(
    vim.wait(1000, function()
      return api.nvim_get_current_buf() ~= origin
    end),
    'Session manager did not open'
  )
  local buf = api.nvim_get_current_buf()
  for row, line in ipairs(api.nvim_buf_get_lines(buf, 0, -1, false)) do
    if vim.trim(line) == 'Reload saved sessions' then
      api.nvim_win_set_cursor(0, { row, 0 })
      mapping(buf, '<CR>')()
      return
    end
  end
  require('unwind.ui').close()
  error('Session manager has no Reload saved sessions action')
end

local function projection(session)
  local result = {}
  for index, frame in ipairs(session.frames) do
    local file = assert(session.files[frame.file_index], 'visible frame has no file group')
    assert(session.raw_frames[frame.raw_index] == frame, 'visible frame points at stale raw index')
    assert(vim.tbl_contains(file.frames, frame), 'file group points at stale frame')
    result[index] = frame.file
  end
  local active = session.frames[session.active_index]
  assert(session.active_file_index == (active and active.file_index or 0), 'active file and frame disagree')
  return result, active and active.uid
end

local failures = {}
local function workflow(name, run)
  local ok, err = xpcall(run, debug.traceback)
  if not ok then
    failures[#failures + 1] = name .. '\n' .. err
  end
  require('unwind.events').clear_all()
  local buf = trace.get()
  if buf then
    vim.bo[buf].modified = false
  end
  unwind.clear()
  state.reset()
end

workflow('listeners see committed projections for filter, reorder, delete and add', function()
  local root, session, buf = fixture()
  local last_uid = session.raw_frames[3].uid
  unwind.jump_to_frame(3)
  local seen = {}
  unwind.on_event('session_changed', function(changed)
    local ok, result, active = pcall(projection, changed)
    seen[#seen + 1] = { ok, result, active, #persistence.load(root)[1].raw_frames }
  end)
  local function check(files, uid, raw_count)
    assert(#seen == 1, 'expected one event, got ' .. #seen)
    assert(seen[1][1], seen[1][2])
    assert(vim.deep_equal(seen[1][2], files), vim.inspect(seen[1][2]))
    assert(seen[1][3] == uid, 'listener saw wrong active occurrence')
    assert(seen[1][4] == raw_count, 'listener ran before persistence')
    seen = {}
  end

  vim.cmd.UnwindToggleFilter()
  check({ 'a.lua', 'b.lua' }, last_uid, 3)

  local storage = persistence.storage_path(root)
  local saved = vim.fn.readfile(storage)
  local clean_rows = api.nvim_buf_get_lines(buf, 0, -1, false)
  assert(unwind.move_frame_in_session(session, 2, 1) and trace.has_staged_edits(session),
    'Lua reorder stages the edit')
  assert(vim.deep_equal(api.nvim_buf_get_lines(buf, 0, -1, false), { clean_rows[2], clean_rows[1] }))
  assert(not unwind.move_frame_in_session(session, 2, 1), 'the same move keeps the staged order')
  unwind.delete_frame_from_session(session, 1)
  assert(vim.deep_equal(api.nvim_buf_get_lines(buf, 0, -1, false), { clean_rows[2] }),
    'Lua deletion uses the committed occurrence even after a draft move')
  assert(vim.deep_equal(projection(session), { 'a.lua', 'b.lua' }))
  assert(vim.deep_equal(vim.fn.readfile(storage), saved))
  assert(#seen == 0, 'staging published a committed session event')
  mapping(buf, '<BS>')()
  assert(not trace.has_staged_edits(session))
  assert(vim.deep_equal(api.nvim_buf_get_lines(buf, 0, -1, false), clean_rows))
  assert(vim.deep_equal(vim.fn.readfile(storage), saved) and #seen == 0)

  unwind.move_frame_in_session(session, 2, 1)
  unwind.delete_frame_from_session(session, 1)
  vim.cmd.UnwindAdd()
  assert(#seen == 0, 'staging published a committed session event')
  mapping(buf, '=')()
  check({ 'b.lua', 'b.lua' }, session.frames[2].uid, 3)
end)

workflow('sync preserves local filtered frames when the saved project root is a symlink', function()
  local parent = assert(vim.uv.fs_realpath(environment.create_temp_dir('session_root_alias_')))
  local root, alias = parent .. '/project', parent .. '/alias'
  vim.fn.mkdir(root .. '/node_modules', 'p')
  local linked, err = vim.uv.fs_symlink(root, alias, { dir = true })
  if not linked and vim.fn.has('win32') == 1 then
    print('Skipping project root symlink test: ' .. tostring(err))
    return
  end
  assert(linked, err)
  assert(vim.fn.writefile({ 'return 1' }, root .. '/a.lua') == 0)
  assert(vim.fn.writefile({ 'return 2' }, root .. '/node_modules/vendor.lua') == 0)
  assert(vim.fn.writefile({ 'return 3' }, parent .. '/outside.lua') == 0)
  vim.cmd.cd(vim.fn.fnameescape(root))
  local session = assert(unwind.ingest('a.lua:1\nnode_modules/vendor.lua:1\n' .. parent .. '/outside.lua:1'))
  vim.cmd.UnwindToggleFilter()
  assert(#session.frames == 1 and #session.raw_frames == 3)
  assert(sessions.save_working(session, 'Aliased trace', state.ensure_sessions_loaded(alias), alias))
  vim.cmd.UnwindBuffer()
  vim.cmd.normal({ args = { 'yyp' }, bang = true })
  vim.cmd.write()
  assert(vim.deep_equal(projection(session), { 'a.lua', 'a.lua' }))
  local saved = assert(sessions.load(alias)[1])
  assert(saved.filter_enabled and #saved.raw_frames == 4, 'sync must preserve both hidden frames on disk')
end)

workflow('staged sync publishes once and a listener can switch traces', function()
  local root, session, buf = fixture()
  local other = sessions.create({ root = root })
  local seen, listener_error, switched
  unwind.on_event('session_changed', function(changed)
    local ok, err = pcall(function()
      assert(changed == session)
      local files = projection(changed)
      assert(vim.deep_equal(files, { 'node_modules/vendor.lua', 'b.lua' }), vim.inspect(files))
      local saved = persistence.load(root)[1]
      assert(#saved.raw_frames == 2 and saved.raw_frames[1].file == 'node_modules/vendor.lua')
      assert(not trace.has_staged_edits(session))
      seen = (seen or 0) + 1
      unwind.activate_session(other)
      switched = state.current() == other
    end)
    if not ok then
      listener_error = err
    end
  end)
  api.nvim_buf_set_lines(buf, 0, 1, false, {})
  assert(trace.synchronize(buf, session, { skip_confirm = true }))
  assert(not listener_error, listener_error)
  assert(seen == 1 and switched and state.current() == other)
  assert(not table.concat(api.nvim_buf_get_lines(buf, 0, -1, false), '\n'):find('vendor.lua', 1, true))
end)

workflow('clean conflict reloads the saved trace and allows retry', function()
  local root, session = fixture()
  local external = sessions.load(root)
  assert(sessions.set_note(external[1], 'Saved elsewhere', external))
  local changed = 0
  unwind.on_event('session_changed', function()
    changed = changed + 1
  end)
  local messages, notify = {}, vim.notify
  vim.notify = function(message)
    messages[#messages + 1] = message
  end
  local ok, err = pcall(vim.cmd.UnwindToggleFilter)
  vim.notify = notify
  assert(ok, err)
  assert(not session.filter_enabled and changed == 0)
  assert(table.concat(messages, '\n'):find('Project sessions changed on disk', 1, true))
  assert(table.concat(messages, '\n'):find('Reload saved sessions', 1, true))
  reload_from_menu()
  local reloaded = state.current()
  assert(reloaded ~= session and reloaded.id == session.id and reloaded.note == 'Saved elsewhere')
  assert(changed == 0, 'reload is a read')
  vim.cmd.UnwindToggleFilter()
  local saved = sessions.load(root)[1]
  assert(saved.filter_enabled and saved.note == 'Saved elsewhere' and changed == 1)
end)

workflow('dirty conflict can be cancelled or recovered as an unsaved copy', function()
  local root, session, buf = fixture()
  local cached = state.ensure_sessions_loaded(root)
  local external = sessions.load(root)
  assert(sessions.set_note(external[1], 'Saved elsewhere', external))
  api.nvim_buf_set_lines(buf, 0, 1, false, {})
  local staged = api.nvim_buf_get_lines(buf, 0, -1, false)
  assert(not trace.synchronize(buf, session, { skip_confirm = true }))
  local choices, select = nil, vim.ui.select
  vim.ui.select = function(items, _, callback)
    choices = { items = items, callback = callback }
  end
  local ok, err = pcall(function()
    reload_from_menu()
    assert(choices, 'reloading a staged trace needs an explicit choice')
    choices.callback(nil)
    assert(state.current() == session and session.saved and trace.has_staged_edits(session))
    assert(state.ensure_sessions_loaded(root) == cached)
    reload_from_menu()
    assert(choices.items[1] == 'Keep staged edits in an unsaved copy')
    local old_id = session.id
    choices.callback(choices.items[1])
    local draft = state.current()
    assert(draft and draft.id ~= old_id and not draft.saved and trace.has_staged_edits(draft))
    assert(vim.deep_equal(api.nvim_buf_get_lines(buf, 0, -1, false), staged))
    assert(trace.synchronize(buf, draft, { skip_confirm = true }))
    assert(#draft.raw_frames == 2)
    assert(sessions.save_working(draft, 'Recovered trace', state.ensure_sessions_loaded(root), root))
    local saved = sessions.load(root)
    assert(#saved == 2 and saved[1].id == old_id and saved[1].note == 'Saved elsewhere')
    assert(#saved[1].raw_frames == 3 and #saved[2].raw_frames == 2)
  end)
  vim.ui.select = select
  assert(ok, err)
end)

workflow('a remotely deleted trace remains available as a working copy', function()
  local root, session = fixture()
  local external = sessions.load(root)
  assert(sessions.delete(external[1], external, root))
  local old_id = session.id
  reload_from_menu()
  assert(state.current() == session and session.id ~= old_id and not session.saved)
  assert(#session.raw_frames == 3 and #state.ensure_sessions_loaded(root) == 0)
  assert(sessions.save_working(session, 'Recovered trace', state.ensure_sessions_loaded(root), root))
  assert(#sessions.load(root) == 1)
end)

workflow('undo after discard restores the annotation and preserves the saved frame', function()
  local root, session, buf = fixture()
  local rows = api.nvim_buf_get_lines(buf, 0, -1, false)
  local frame = session.raw_frames[2]
  assert(frame.path == 'node_modules/vendor.lua' and frame.source_anchor)
  local expected = persistence.serialize_session(session).frames

  assert(trace.stage_annotation(session, frame, 'Investigate this dependency'))
  local draft = api.nvim_buf_get_lines(buf, 0, -1, false)
  vim.cmd('let &undolevels = &undolevels')
  mapping(buf, '<BS>')()
  assert(vim.deep_equal(api.nvim_buf_get_lines(buf, 0, -1, false), rows))
  assert(not trace.has_staged_edits(session))
  assert(vim.deep_equal(persistence.serialize_session(sessions.load(root)[1]).frames, expected))

  vim.cmd.undo()
  assert(vim.deep_equal(api.nvim_buf_get_lines(buf, 0, -1, false), draft))
  vim.cmd.write()
  expected[2].note = 'Investigate this dependency'
  local saved = assert(sessions.load(root)[1])
  assert(vim.deep_equal(persistence.serialize_session(saved).frames, expected), 'sync must preserve the frame evidence')
  assert(session.raw_frames[2].uid == frame.uid)
  assert(not trace.has_staged_edits(session))

  assert(#vim.fn.undotree().entries == 0, 'sync must retire the undo history for the committed draft')
  api.nvim_buf_set_lines(buf, 1, 2, false, { '^999999 vendor.lua:1' })
  assert(not trace.synchronize(buf, session), 'an unknown internal row must not be parsed or deleted')
  assert(trace.has_staged_edits(session))
  assert(vim.deep_equal(persistence.serialize_session(sessions.load(root)[1]).frames, expected))
end)

workflow('a failed reload keeps the active trace and cached list', function()
  local root, session = fixture()
  local list = state.ensure_sessions_loaded(root)
  local path = persistence.storage_path(root)
  assert(vim.fn.writefile({ 'damaged JSON' }, path) == 0)
  reload_from_menu()
  assert(state.current() == session and state.ensure_sessions_loaded(root) == list)
  assert(vim.fn.readfile(path)[1] == 'damaged JSON')
end)

isolated.cleanup()
environment.cleanup_all()
assert(#failures == 0, table.concat(failures, '\n\n'))
