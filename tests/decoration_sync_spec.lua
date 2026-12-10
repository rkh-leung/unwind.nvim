-- tests/decoration_sync_spec.lua
-- Tests for synchronizing active-frame decorations and sidebar across mutations and availability changes

package.path = './lua/?.lua;./lua/?/init.lua;' .. package.path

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

local unwind = require('unwind')
local trace_buffer = require('unwind.buffer')
local decorator = require('unwind.decorator')
local sessions = require('unwind.sessions')
local state = require('unwind.state')
local sidebar = require('unwind.sidebar')
local trace = require('unwind.buffer')
local test_env = require('tests.helpers.environment')

vim.cmd.runtime('plugin/unwind.lua')

local isolated = test_env.setup_isolated_env()
local test_root = test_env.create_temp_dir('decor_sync_root_')

local function get_virtual_lines(bufnr)
  local extmarks = vim.api.nvim_buf_get_extmarks(bufnr, decorator.get_namespace(), 0, -1, { details = true })
  if #extmarks == 0 then
    return nil
  end
  return extmarks[1][4].virt_lines
end

print('--> [Decor Sync 1] Reordering active frame upward and downward updates virtual line depth...')
do
  unwind.clear()
  state.set_root(test_root)

  local file1 = test_root .. '/f1.lua'
  local f1 = io.open(file1, 'w')
  f1:write("print('1')\nprint('2')\n")
  f1:close()

  local file2 = test_root .. '/f2.lua'
  local f2 = io.open(file2, 'w')
  f2:write("print('a')\nprint('b')\n")
  f2:close()

  local buf1 = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(buf1, file1)
  vim.api.nvim_buf_set_lines(buf1, 0, -1, false, { "print('1')", "print('2')" })

  local buf2 = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(buf2, file2)
  vim.api.nvim_buf_set_lines(buf2, 0, -1, false, { "print('a')", "print('b')" })

  local raw_frames = {
    { file = 'f1.lua', resolved_path = file1, line = 1, method = 'step1', origin = 'manual' },
    { file = 'f2.lua', resolved_path = file2, line = 1, method = 'step2', origin = 'manual' },
  }

  local s = sessions.create({ root = test_root, frames = raw_frames })
  unwind.activate_session(s)
  unwind.jump_to_frame(1)

  local vl1 = get_virtual_lines(buf1)
  assert_true(vl1 ~= nil, 'extmark exists on buf1')
  assert_true(vl1[1][1][1]:find('Step 1/2: step1') ~= nil, 'initial step is 1/2')

  -- Move frame 1 down to 2
  assert_true(unwind.move_frame_in_session(s, 1, 2))
  assert_true(trace_buffer.synchronize(trace_buffer.get(), s, { skip_confirm = true }))
  assert_eq(s.active_index, 2, 'active index followed moved frame to 2')

  local vl1_after = get_virtual_lines(buf1)
  assert_true(vl1_after ~= nil, 'extmark still exists on buf1')
  assert_true(vl1_after[1][1][1]:find('Step 2/2: step1') ~= nil, 'header updated to Step 2/2 after move')

  -- Move frame 2 back up to 1
  assert_true(unwind.move_frame_in_session(s, 2, 1))
  assert_true(trace_buffer.synchronize(trace_buffer.get(), s, { skip_confirm = true }))
  assert_eq(s.active_index, 1, 'active index followed moved frame back to 1')
  local vl1_revert = get_virtual_lines(buf1)
  assert_true(vl1_revert[1][1][1]:find('Step 1/2: step1') ~= nil, 'header updated back to Step 1/2')

  pcall(vim.api.nvim_buf_delete, buf1, { force = true })
  pcall(vim.api.nvim_buf_delete, buf2, { force = true })
  unwind.clear()
end

print('--> [Decor Sync 2] Reordering a non-active frame past the active frame updates depth...')
do
  unwind.clear()
  state.set_root(test_root)

  local file = test_root .. '/steps.lua'
  local fs = io.open(file, 'w')
  fs:write('line 1\nline 2\nline 3\n')
  fs:close()

  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(buf, file)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'line 1', 'line 2', 'line 3' })

  local raw_frames = {
    { file = 'steps.lua', resolved_path = file, line = 1, method = 'first', origin = 'manual' },
    { file = 'steps.lua', resolved_path = file, line = 2, method = 'second', origin = 'manual' },
    { file = 'steps.lua', resolved_path = file, line = 3, method = 'third', origin = 'manual' },
  }

  local s = sessions.create({ root = test_root, frames = raw_frames })
  unwind.activate_session(s)
  -- Active is frame 2 ("second", line 2)
  unwind.jump_to_frame(2)

  local vl = get_virtual_lines(buf)
  assert_true(vl[1][1][1]:find('Step 2/3: second') ~= nil, 'initially Step 2/3')

  -- Move frame 3 to 1 (frames become: third, first, second)
  -- Active frame "second" is now at index 3
  assert_true(unwind.move_frame_in_session(s, 3, 1))
  assert_true(trace_buffer.synchronize(trace_buffer.get(), s, { skip_confirm = true }))
  assert_eq(s.active_index, 3, 'active index shifted to 3')

  local vl_after = get_virtual_lines(buf)
  assert_true(vl_after[1][1][1]:find('Step 3/3: second') ~= nil, 'header updated to Step 3/3 for active frame')

  pcall(vim.api.nvim_buf_delete, buf, { force = true })
  unwind.clear()
end

print('--> [Decor Sync 3] Availability refresh clears extmarks when file disappears and restores when reappears...')
do
  unwind.clear()
  state.set_root(test_root)

  local dynamic_file = test_root .. '/dynamic_sync.lua'
  local f = io.open(dynamic_file, 'w')
  f:write("print('hello')\n")
  f:close()

  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(buf, dynamic_file)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "print('hello')" })

  local s = sessions.create({
    root = test_root,
    frames = {
      { file = 'dynamic_sync.lua', resolved_path = dynamic_file, line = 1, method = 'hi', origin = 'manual' },
    },
  })
  unwind.activate_session(s)
  unwind.jump_to_frame(1)

  local vl = get_virtual_lines(buf)
  assert_true(vl ~= nil, 'extmarks exist for available file')

  local staged = { '', 'manual.lua:3' }
  local trace_buf = trace.get()
  local trace_win = sidebar.get_sidebar_win()
  vim.api.nvim_buf_set_lines(trace_buf, 0, -1, false, staged)
  vim.api.nvim_win_set_cursor(trace_win, { 2, 2 })
  local tick = vim.api.nvim_buf_get_changedtick(trace_buf)

  -- Remove file from disk
  os.remove(dynamic_file)
  vim.cmd.UnwindRefresh()

  local vl_missing = get_virtual_lines(buf)
  assert_true(vl_missing == nil, 'extmarks cleared for now-unavailable file')
  assert_eq(s.files[1].available, false, 'command updates availability while edited')
  assert_eq(vim.api.nvim_buf_get_changedtick(trace_buf), tick, 'refresh does not rewrite the staged buffer')
  assert_true(vim.deep_equal(vim.api.nvim_win_get_cursor(trace_win), { 2, 2 }), 'refresh preserves the trace cursor')

  -- Recreate file on disk
  local f2 = io.open(dynamic_file, 'w')
  f2:write("print('recreated')\n")
  f2:close()

  vim.api.nvim_win_call(trace_win, function()
    vim.cmd('normal r')
  end)
  local vl_restored = get_virtual_lines(buf)
  assert_true(vl_restored ~= nil, 'extmarks restored after file reappeared')
  assert_eq(s.files[1].available, true, 'sidebar shortcut uses the same refresh')
  assert_eq(vim.bo[trace_buf].modified, true, 'refresh leaves staged edits marked modified')
  assert_true(vim.deep_equal(vim.api.nvim_buf_get_lines(trace_buf, 0, -1, false), staged), 'staged rows are unchanged')

  sidebar.hide()
  vim.cmd.UnwindRefresh()
  sidebar.open(s)
  assert_eq(vim.api.nvim_buf_get_changedtick(trace_buf), tick, 'hidden refresh and reopening preserve the staged rows')
  vim.api.nvim_win_call(sidebar.get_sidebar_win(), function()
    vim.cmd([[execute "normal \<BS>"]])
  end)
  assert_eq(vim.bo[trace_buf].modified, false, 'discard repaints the refreshed view')
  assert_eq(vim.api.nvim_buf_line_count(trace_buf), 1, 'discard restores the latest canonical row')

  pcall(vim.api.nvim_buf_delete, buf, { force = true })
  pcall(os.remove, dynamic_file)
  unwind.clear()
end

print('--> [Decor Sync 4] Staged rows sync against the pre-refresh filter view...')
do
  unwind.setup({ ignore_patterns = { 'gains_' }, confirm_sync = false })
  local s = sessions.create({
    root = test_root,
    transient = true,
    filter_enabled = true,
    frames = {
      { file = 'gains_first.lua', line = 1 },
      { file = 'gains_second.lua', line = 2 },
      { file = 'loses.lua', line = 3 },
      { file = 'keep.lua', line = 4 },
      { file = 'remove.lua', line = 5 },
    },
  })
  unwind.activate_session(s)
  unwind.jump_to_frame(2)
  local trace_buf = trace.get()
  local rows = vim.api.nvim_buf_get_lines(trace_buf, 0, -1, false)
  assert_eq(#rows, 3, 'initial filter shows loses, keep, remove')
  vim.api.nvim_buf_set_lines(trace_buf, 0, -1, false, { rows[2], rows[2], rows[1] })

  unwind.config.ignore_patterns = { 'loses' }
  vim.cmd.UnwindRefresh()
  vim.cmd.UnwindRefresh()
  assert_eq(#s.frames, 4, 'newly visible rows are added to the live filter view')
  assert_eq(s.frames[s.active_index].file, 'keep.lua', 'active frame follows its identity across refreshes')
  assert_eq(s.active_file_index, s.frames[s.active_index].file_index, 'active file index matches the moved frame')
  assert_true(trace.has_unsynced_changes(trace_buf, s), 'staged reordering, duplication and deletion still recognized')

  vim.api.nvim_win_call(sidebar.get_sidebar_win(), function()
    vim.cmd.write()
  end)
  local files, uids = {}, {}
  for _, frame in ipairs(s.raw_frames) do
    table.insert(files, frame.file)
    assert_true(not uids[frame.uid], 'every synced frame has a distinct UID')
    uids[frame.uid] = true
  end
  assert_true(
    vim.deep_equal(files, { 'gains_first.lua', 'gains_second.lua', 'keep.lua', 'keep.lua', 'loses.lua' }),
    'sync preserves newly visible frames and applies edits exactly once to the original visible rows'
  )
  assert_eq(#s.frames, 4, 'newly hidden frame is retained in raw data')
  assert_eq(vim.bo[trace_buf].modified, false, 'successful sync clears staging')
  unwind.clear()
end

print('--> [Decor Sync 5] Returning to a clean buffer repaints deferred rows...')
do
  unwind.setup({ ignore_patterns = {}, confirm_sync = false })
  local s = sessions.create({
    root = test_root,
    transient = true,
    filter_enabled = true,
    frames = { { file = 'filter_this.lua', line = 1 }, { file = 'keep_this.lua', line = 2 } },
  })
  unwind.activate_session(s)
  local trace_buf = trace.get()
  local trace_win = sidebar.get_sidebar_win()
  vim.api.nvim_win_call(trace_win, function()
    vim.cmd('let &l:undolevels = &l:undolevels')
    vim.cmd('normal! dd')
  end)
  unwind.config.ignore_patterns = { 'filter_this' }
  vim.cmd.UnwindRefresh()
  local tick = vim.api.nvim_buf_get_changedtick(trace_buf)
  vim.api.nvim_win_call(trace_win, function()
    vim.cmd.undo()
    -- Headless execution does not drive the interactive redraw loop.
    if vim.fn.exists('##BufModifiedSet') == 1 then
      vim.api.nvim_exec_autocmds('BufModifiedSet', { buffer = trace_buf })
    else
      vim.api.nvim_exec_autocmds('OptionSet', { pattern = 'modified' })
    end
  end)
  assert_true(
    vim.wait(500, function()
      local rows = vim.api.nvim_buf_get_lines(trace_buf, 0, -1, false)
      return #rows == 1 and rows[1]:find('keep_this.lua:2', 1, true) ~= nil
    end),
    'undo to a clean state repaints from the current filter'
  )
  assert_true(vim.api.nvim_buf_get_changedtick(trace_buf) > tick, 'undo and redraw change buffer text')
  assert_eq(vim.bo[trace_buf].modified, false, 'redraw leaves trace clean')
  assert_eq(#s.raw_frames, 2, 'undo and redraw leave both session frames intact')
  unwind.clear()
end

print('--> Quickfix rechecks line-only frames after external changes and source writes')
do
  unwind.clear()
  local path = test_root .. '/line-only.txt'
  assert_eq(vim.fn.writefile({ 'recorded', 'next' }, path), 0)
  local s = unwind.ingest(path .. ':1')
  local source = vim.api.nvim_get_current_buf()
  assert_true(s.raw_frames[1].source_anchor and not s.raw_frames[1].method_anchor)
  unwind.open_sidebar()
  vim.api.nvim_buf_set_lines(0, 0, 1, false, { 'changed in buffer' })
  vim.cmd.write()
  assert_true(s.raw_frames[1].location_status.stale)
  vim.cmd.UnwindQuickfix()
  local item = vim.fn.getqflist()[1]
  assert_eq(item.valid, 1)
  assert_true(item.text:find('[STALE]', 1, true))
  vim.cmd.cclose()

  local previous_mtime = vim.uv.fs_stat(path).mtime.sec
  assert_eq(vim.fn.writefile({ 'recorded', 'next' }, path), 0)
  assert_true(vim.uv.fs_utime(path, previous_mtime + 2, previous_mtime + 2))
  vim.bo[source].autoread = true
  vim.cmd.UnwindQuickfix()
  assert_eq(vim.fn.getqflist()[1].valid, 1)
  vim.cmd.cfirst()
  assert_eq(vim.api.nvim_get_current_buf(), source)
  assert_eq(vim.api.nvim_get_current_line(), 'recorded')
  vim.cmd.cclose()
  unwind.clear()
end

isolated.cleanup()
test_env.cleanup_all()

print('All decoration sync spec tests PASSED successfully!')
