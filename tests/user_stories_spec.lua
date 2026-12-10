-- tests/user_stories_spec.lua
-- End-to-end integration tests written as user stories so the core product
-- workflows, entry points, and invariants can be inferred directly from the suite.

local env = require('tests.helpers.environment')
local annotation = require('tests.helpers.annotation')
local api = vim.api

vim.opt.runtimepath:prepend(vim.fn.getcwd())
vim.cmd.runtime('plugin/unwind.lua')

local unwind = require('unwind')
local state = require('unwind.state')
local sessions = require('unwind.sessions')
local sidebar = require('unwind.sidebar')
local buffer = require('unwind.buffer')

local isolated = env.setup_isolated_env()
env.setup_test_clipboard()
local checkout = vim.fn.getcwd()

local function assert_eq(actual, expected, msg)
  if actual ~= expected then
    error(
      string.format('%s: expected %s, got %s', msg or 'assertion failed', vim.inspect(expected), vim.inspect(actual))
    )
  end
end

local function assert_true(val, msg)
  if not val then
    error(msg or 'expected truthy value')
  end
end

local function sync_trace(session)
  local trace = assert(buffer.get())
  assert_eq(state.current(), session, 'sync targets the active trace')
  api.nvim_buf_call(trace, vim.cmd.write)
  assert_true(not buffer.has_staged_edits(session), 'trace sync should succeed')
end

local function create_sample_project(root)
  vim.fn.mkdir(root .. '/src', 'p')
  vim.fn.mkdir(root .. '/node_modules/dep', 'p')
  assert(
    vim.fn.writefile({
      'local function handle_request(req)',
      '  local user = req.user',
      '  return user',
      'end',
    }, root .. '/src/handler.lua') == 0
  )
  assert(
    vim.fn.writefile({
      'local function process_item(item)',
      '  return item + 1',
      'end',
    }, root .. '/src/worker.lua') == 0
  )
  assert(vim.fn.writefile({ 'module.exports = function() {}' }, root .. '/node_modules/dep/index.js') == 0)
end

local function story(title, fn)
  print('--> [User Story] ' .. title)
  unwind.clear()
  state.reset()
  local root = assert(vim.uv.fs_realpath(env.create_temp_dir('unwind_story_')))
  create_sample_project(root)
  vim.cmd.cd(root)
  unwind.setup({
    keymaps = false,
    confirm_sync = false,
    filter_out_of_project = false,
    add_position = 'after_active',
  })
  local ok, err = xpcall(function()
    fn(root)
  end, debug.traceback)
  unwind.clear()
  vim.cmd.cd(checkout)
  if not ok then
    error('User story failed: ' .. title .. '\n' .. err)
  end
end

-- Story 1: Importing a stacktrace from clipboard, navigating frames & files, filtering vendor noise, and using quickfix
story('Import stacktrace from clipboard, navigate frames/files, filter vendor frames, and open quickfix', function(root)
  vim.fn.setreg(
    '+',
    table.concat({
      'src/handler.lua:2: in handle_request',
      'node_modules/dep/index.js:1: in anonymous',
      'src/worker.lua:2: in process_item',
    }, '\n')
  )

  vim.cmd.UnwindClipboard()
  local session = assert(state.current(), 'clipboard import activates a session')
  assert_eq(session.origin, 'imported')
  assert_true(sidebar.is_open(), 'clipboard import opens the sidebar')
  assert_eq(#session.raw_frames, 3)
  assert_eq(session.active_index, 1, 'starts on the first frame')
  assert_eq(vim.fs.normalize(api.nvim_buf_get_name(0)), root .. '/src/handler.lua')
  assert_eq(api.nvim_win_get_cursor(0)[1], 2)

  -- Cycle frames with :UnwindNext / :UnwindPrev
  vim.cmd.UnwindNext()
  assert_eq(session.active_index, 2)
  vim.cmd.UnwindPrev()
  assert_eq(session.active_index, 1)

  -- Toggle vendor filter: hides node_modules frame while keeping all raw frames
  vim.cmd.UnwindToggleFilter()
  assert_true(session.filter_enabled)
  assert_eq(#session.frames, 2, 'vendor frame hidden from visible projection')
  assert_eq(#session.raw_frames, 3, 'raw_frames retains complete trace')

  -- Cycle distinct files with :UnwindNextFile / :UnwindPrevFile
  vim.cmd.UnwindNextFile()
  assert_eq(vim.fs.normalize(api.nvim_buf_get_name(0)), root .. '/src/worker.lua')
  vim.cmd.UnwindPrevFile()
  assert_eq(vim.fs.normalize(api.nvim_buf_get_name(0)), root .. '/src/handler.lua')

  -- Send visible frames to Neovim quickfix list
  vim.cmd.UnwindQuickfix()
  local qf = vim.fn.getqflist()
  assert_eq(#qf, 2, 'quickfix reflects visible filtered frames')
  assert_eq(qf[1].lnum, 2)
  assert_eq(qf[2].lnum, 2)
end)

-- Build a manual debugging path and share the draft across tabs.
story('Build manual trace from source, stage edits across tabs, and commit or discard', function(root)
  vim.cmd.edit(root .. '/src/handler.lua')
  api.nvim_win_set_cursor(0, { 2, 2 })
  vim.cmd.UnwindAdd()

  local session = assert(state.current(), 'UnwindAdd starts an untitled session')
  assert_eq(#session.raw_frames, 0, 'addition starts staged in draft')
  sync_trace(session)
  assert_eq(#session.raw_frames, 1)
  assert_eq(session.raw_frames[1].origin, 'manual')

  -- :UnwindAddBefore inserts before active frame; :UnwindAddAfter inserts after active frame
  vim.cmd.edit(root .. '/src/worker.lua')
  api.nvim_win_set_cursor(0, { 1, 0 })
  vim.cmd.UnwindAddBefore()
  api.nvim_win_set_cursor(0, { 3, 0 })
  vim.cmd.UnwindAddAfter()
  sync_trace(session)
  assert_eq(#session.raw_frames, 3)
  assert_eq(session.raw_frames[1].file, 'src/worker.lua')
  assert_eq(session.raw_frames[1].line, 1)
  assert_eq(session.raw_frames[2].file, 'src/handler.lua')
  assert_eq(session.raw_frames[3].file, 'src/worker.lua')
  assert_eq(session.raw_frames[3].line, 3)

  -- Configured add_position = "before_active" and "end"
  unwind.setup({ add_position = 'before_active' })
  local active_before = session.raw_frames[session.active_index]
  vim.cmd.edit(root .. '/src/handler.lua')
  api.nvim_win_set_cursor(0, { 4, 0 })
  vim.cmd.UnwindAdd()
  sync_trace(session)
  local inserted_pos
  for idx, f in ipairs(session.raw_frames) do
    if f.line == 4 and f.file == 'src/handler.lua' then
      inserted_pos = idx
      break
    end
  end
  assert_true(inserted_pos ~= nil, 'before_active frame was committed')
  assert_eq(session.raw_frames[inserted_pos + 1].uid, active_before.uid, 'before_active inserts before active frame')

  unwind.setup({ add_position = 'end' })
  api.nvim_win_set_cursor(0, { 3, 0 })
  vim.cmd.UnwindAdd()
  sync_trace(session)
  assert_eq(session.raw_frames[#session.raw_frames].line, 3, 'end appends to the end')

  -- Stage an annotation in tab 1, then switch to tab 2 and sync from there
  unwind.annotate(1)
  annotation.submit('Shared across tabs')
  assert_true(buffer.has_staged_edits(session), 'annotation is staged before sync')
  vim.cmd.tabnew()
  vim.cmd.UnwindSidebar()
  assert_true(sidebar.is_open(), 'sidebar opens in second tab with shared draft')
  api.nvim_set_current_win(assert(sidebar.get_sidebar_win()))
  local discard = vim.fn.maparg('<BS>', 'n', false, true)
  assert(discard.callback)()
  assert_true(not buffer.has_staged_edits(session), 'discard in the second tab clears the shared draft')
  assert_eq(session.raw_frames[1].note, nil, 'discarded note never reaches the committed trace')
  unwind.annotate(1)
  annotation.submit('Shared across tabs')
  sync_trace(session)
  assert_eq(session.raw_frames[1].note, 'Shared across tabs', 'sync in second tab commits staged note')
  vim.cmd.tabclose()
end)

-- Story 3: Save session, record a session note, reload after external update, and compare two saved traces
story('Save, annotate session note, reload after external save, and compare saved traces', function(root)
  local first = assert(unwind.ingest('src/handler.lua:2\nsrc/worker.lua:2'))
  local list = state.ensure_sessions_loaded(root)
  assert_true(sessions.save_working(first, 'Baseline Run', list, root))
  assert_true(sessions.set_note(first, 'Investigating timeout path', list))

  -- Simulate another Neovim instance adding a frame to the saved session on disk
  local disk_copy = vim.deepcopy(sessions.load(root))
  table.insert(disk_copy[1].raw_frames, {
    file = 'src/handler.lua',
    path = root .. '/src/handler.lua',
    line = 3,
    col = 1,
    origin = 'manual',
    raw_line = 'src/handler.lua:3',
  })
  assert_true(require('unwind.persistence').save(root, disk_copy))

  -- Attempting a local mutation detects the stale snapshot
  local stale_ok = sessions.set_note(first, 'Should conflict', list)
  assert_true(not stale_ok, 'stale write is rejected before overwriting disk changes')

  -- Reloading sessions brings in the external update
  local reloaded = state.reload_sessions(root)
  assert_eq(#reloaded[1].raw_frames, 3, 'reload picks up externally added frame')
  state.set_current(reloaded[1])

  -- Save a second trace and compare both saved traces
  local second = assert(unwind.ingest('src/handler.lua:2\nsrc/worker.lua:3'))
  list = state.ensure_sessions_loaded(root)
  assert_true(sessions.save_working(second, 'After Fix', list, root))

  local compare = require('unwind.compare')
  local report_buf = compare.open(reloaded[1], second)
  assert_true(report_buf and api.nvim_buf_is_valid(report_buf), 'comparison opens a report buffer')
  assert_true(
    vim.wait(2000, function()
      local text = table.concat(api.nvim_buf_get_lines(report_buf, 0, -1, false), '\n')
      return text:find('Baseline Run', 1, true) ~= nil and text:find('After Fix', 1, true) ~= nil
    end),
    'comparison report renders both session names'
  )
  local q_map = vim.fn.maparg('q', 'n', false, true)
  if q_map and q_map.callback then
    q_map.callback()
  end
end)

-- Detect stale frames and stage both single-frame and bulk repairs.
story('Detect stale frames, use UnwindReplace, and stage bulk repairs', function(root)
  local session = assert(unwind.ingest('src/handler.lua:99'))
  assert_eq(session.stale_locations, 1, 'out-of-bounds line is flagged as stale')

  -- :UnwindReplace with trailing whitespace still parses frame index
  vim.cmd.edit(root .. '/src/handler.lua')
  api.nvim_win_set_cursor(0, { 2, 0 })
  vim.cmd('UnwindReplace 1 ')
  sync_trace(session)
  assert_eq(session.raw_frames[1].line, 2)
  assert_eq(session.raw_frames[1].original_location.line, 99, 'replacement preserves original recorded line')

  -- Bulk repair accepts space-formatted inline comments as well as tabs
  local stale_session = assert(unwind.ingest('src/worker.lua:99'))
  assert_eq(stale_session.stale_locations, 1)
  assert_true(sidebar.is_open(), 'sidebar remains open for staged review')
  local sb_win = assert(sidebar.get_sidebar_win(), 'sidebar win is open')
  api.nvim_set_current_win(sb_win)
  local r_map = vim.fn.maparg('R', 'n', false, true)
  r_map.callback()

  local repair_buf = api.nvim_get_current_buf()
  assert_true(api.nvim_buf_get_name(repair_buf):find('unwind://repair', 1, true) ~= nil, 'opened repair buffer')
  api.nvim_buf_set_lines(
    repair_buf,
    0,
    -1,
    false,
    { '1    src/worker.lua:2:1    # src/worker.lua:99:1 · manual fix' }
  )
  vim.cmd.write()
  assert_true(buffer.has_staged_edits(stale_session), 'repair :w stages the replacement in trace buffer')
  sync_trace(stale_session)
  assert_eq(stale_session.raw_frames[1].line, 2, 'synced bulk repair updates frame line')
end)

-- Story 5: Export Markdown reports (full vs compact) and inspect MCP attachment metadata
story('Export full/compact Markdown reports and inspect walkthrough MCP attachment', function()
  local session = assert(unwind.ingest('src/handler.lua:2\nnode_modules/dep/index.js:1'))
  local list = state.ensure_sessions_loaded(session.root)
  assert_true(sessions.save_working(session, 'Export Story', list, session.root))
  assert_true(sessions.set_note(session, 'Check handler entry', list))
  vim.cmd.UnwindToggleFilter()

  local full_buf = assert(unwind.export(session, { mode = 'full', scope = 'all' }))
  local full_text = table.concat(api.nvim_buf_get_lines(full_buf, 0, -1, false), '\n')
  assert_true(full_text:find('Check handler entry', 1, true) ~= nil, 'full export includes session note')
  assert_true(full_text:find('node_modules/dep/index.js', 1, true) ~= nil, 'full/all includes vendor frame')

  local compact_buf = assert(unwind.export(session, { mode = 'compact', scope = 'visible' }))
  local compact_text = table.concat(api.nvim_buf_get_lines(compact_buf, 0, -1, false), '\n')
  assert_true(compact_text:find('src/handler.lua', 1, true) ~= nil, 'compact/visible includes project frame')
  assert_true(compact_text:find('node_modules/dep/index.js', 1, true) == nil, 'compact/visible omits vendor frame')

  -- Walkthrough selector & MCP attachment inspection
  vim.cmd.UnwindWalkthrough()
  vim.cmd('UnwindExport mcp')
  local mcp_text = table.concat(api.nvim_buf_get_lines(0, 0, -1, false), '\n')
  local payload = vim.json.decode(mcp_text)
  assert_eq(payload.version, 1)
  assert_eq(#payload.evidence, 1, 'initial attachment seeds from visible filtered frames')
  assert_eq(payload.evidence[1].file, 'src/handler.lua')
end)

isolated.cleanup()
env.cleanup_all()
print('All user stories spec tests PASSED successfully!')
