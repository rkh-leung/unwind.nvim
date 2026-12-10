-- tests/sidebar_spec.lua
-- Tests for sidebar UTF-8 truncation, window management, and active row highlighting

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

local sidebar = require('unwind.sidebar')
local buffer = require('unwind.buffer')
local text = require('unwind.text')
local sessions = require('unwind.sessions')
local unwind = require('unwind')

vim.cmd.runtime('plugin/unwind.lua')

print('--> [Sidebar Spec 1] UTF-8 safe display truncation...')
do
  local strwidth = vim.api.nvim_strwidth
  -- Ordinary ASCII
  local s1 = 'Hello World This Is A Long String'
  local t1 = text.truncate_display(s1, 10)
  assert_true(strwidth(t1) <= 10, 'ASCII truncated within width')

  -- Accented Latin: café
  local s2 = 'café au lait très bon'
  local t2 = text.truncate_display(s2, 6)
  assert_true(strwidth(t2) <= 6, 'Latin accented truncated within width')

  -- Japanese (multibyte, 2-cell width per character)
  local s3 = 'こんにちは世界'
  local t3 = text.truncate_display(s3, 5)
  assert_true(strwidth(t3) <= 5, 'Japanese truncated within width')
  assert_eq(t3, 'こん', '2 full characters (width 4 <= 5)')

  -- Emoji
  local s4 = '🚀🔥✨🎉'
  local t4 = text.truncate_display(s4, 4)
  assert_true(strwidth(t4) <= 4, 'Emoji truncated within width')
end

print('--> [Sidebar Spec 2] Sidebar render and active state...')
do
  local cwd = vim.fs.normalize(vim.fn.getcwd())
  local sess = sessions.create({
    root = cwd,
    transient = true,
    frames = {
      { file = 'a.py', line = 1, method = 'test_method' },
    },
  })
  sess.frames = sess.raw_frames
  sess.files = { { file = 'a.py', available = true } }

  sidebar.open(sess)
  assert_true(sidebar.is_open(), 'sidebar opened')
  sidebar.render(sess)
  sidebar.set_active(sess, 1)

  local win = sidebar.get_sidebar_win()
  local source = vim.api.nvim_get_current_win()
  local buf = vim.api.nvim_win_get_buf(win)
  local frames = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local function eval_chrome(option, width)
    local opts = { winid = win, use_winbar = option == 'winbar', maxwidth = width or 36 }
    return vim.api.nvim_eval_statusline(vim.wo[win][option], opts).str
  end
  sess.name, sess.origin = 'Example run', 'imported'
  sess.checkout_changed = true
  buffer.update_chrome(sess, win)
  assert_true(eval_chrome('winbar'):find('Imported stack trace: Example run', 1, true), 'full title fits')
  assert_true(not eval_chrome('winbar'):find('?', 1, true), 'help hint leaves the title area')
  assert_true(eval_chrome('statusline'):find('[Git]', 1, true), 'checkout marker stays separate from the title')
  assert_true(eval_chrome('statusline'):match('Enter open  = sync  %? $'), 'help hint is at the end of the footer')
  assert_true(eval_chrome('statusline', 16):match('%? $'), 'narrow footer keeps the help hint')
  sess.name = "Run's 100% }"
  buffer.update_chrome(sess, win)
  assert_true(eval_chrome('winbar'):find(sess.name, 1, true), 'punctuation stays literal in the title')
  vim.api.nvim_win_set_width(win, 18)
  buffer.update_chrome(sess, win)
  assert_true(eval_chrome('winbar', 18):find(sess.name, 1, true), 'narrow checkout title keeps the session name')
  vim.api.nvim_win_set_width(win, 36)
  buffer.update_chrome(sess, win)
  assert_eq(#frames, 1, 'only frames appear as editable rows')

  vim.api.nvim_set_current_win(win)
  vim.cmd('normal ?')
  local help_win = vim.api.nvim_get_current_win()
  local help_buf = vim.api.nvim_get_current_buf()
  assert_true(require('unwind.ui').is_floating(help_win), 'shortcut guide opens in a float')
  local help = table.concat(vim.api.nvim_buf_get_lines(help_buf, 0, -1, false), '\n')
  assert_true(help:find('Open selected frame', 1, true), 'guide includes frame navigation')
  assert_true(help:find('/ or <leader>f', 1, true), 'guide shows both search keys')
  assert_eq(vim.bo[help_buf].modifiable, false, 'shortcut guide is read-only')
  vim.cmd('normal q')
  assert_eq(vim.api.nvim_get_current_win(), win, 'closing the guide goes back to the sidebar')
  assert_true(not vim.api.nvim_buf_is_valid(help_buf), 'guide buffer is wiped on close')

  vim.api.nvim_buf_set_lines(buf, 0, 0, false, { '' })
  assert_true(eval_chrome('winbar'):find('[+]', 1, true), 'modified indicator updates immediately')
  assert_true(eval_chrome('statusline'):match('= sync  BS discard  %? $'), 'edited footer keeps the help hint')

  vim.api.nvim_buf_set_lines(buf, 0, -1, false, frames)
  vim.bo[buf].modified = false
  vim.api.nvim_set_current_win(source)
  sidebar.hide()
  assert_true(not sidebar.is_open(), 'sidebar closed')
end

print('--> [Sidebar Spec 3] Session-manager Unicode safe truncation and narrow window rendering...')
do
  local ui = require('unwind.ui')
  local items = {
    { type = 'new_session' },
    {
      type = 'current_status',
      name = '非常に長いマルチバイトセッション名テスト',
      total_frames = 10,
      project_frames = 8,
      size_str = '2.4 KiB',
    },
    { type = 'separator', text = 'Saved Sessions' },
    { type = 'session', name = 'Normal session', total_frames = 5, project_frames = 5, size_str = '850 B' },
    {
      type = 'session',
      name = 'Emojis 🚀🔥✨ and wide characters 漢字',
      total_frames = 20,
      project_frames = 15,
      size_str = '12.0 KiB',
    },
  }

  -- Test in narrow terminal
  local prev_cols = vim.o.columns
  vim.o.columns = 40

  ui.open_session_manager(items, {})
  assert_true(ui.is_floating(), 'menu opened in narrow terminal')
  ui.close()
  assert_true(not ui.is_floating(), 'menu closed cleanly')

  vim.o.columns = prev_cols
end

print('--> [Sidebar] Frame rows reserve the full line number across widths...')
do
  local cases = {
    { file = 'src/StatementRequestProcessor.java', method = 'processStatementRequest' },
    { file = 'src/非常に長いファイル名🚀テスト.lua', method = '処理テスト' },
    { file = 'src/VeryLongFileWithoutAMethodName.lua' },
    { file = 'src/VeryLongMissingFileName.lua', method = 'missing', navigable = false, note = 'Check this' },
  }
  for _, frame in ipairs(cases) do
    frame.uid = 42
    frame.line = 123456
    for _, width in ipairs({ 7, 12, 18, 24, 36, 80 }) do
      local line = buffer.format_frame_line(frame, 1001, {}, width)
      assert_eq(line:sub(1, 4), '^42 ', 'UID still starts the canonical row')
      local visible = line:sub(5)
      assert_true(visible:sub(-7) == ':123456', 'line number survives at width ' .. width)
      assert_true(vim.api.nvim_strwidth(visible) <= width, 'visible row fits at width ' .. width)
      assert_eq(vim.fn.strtrans(visible), visible, 'visible row contains printable UTF-8')
    end
  end
  local full = buffer.format_frame_line({ file = 'src/test.lua', method = 'run', line = 9, uid = 3 }, 1, {}, 36)
  assert_true(full:find('run  test.lua:9', 1, true), 'roomy rows keep both full labels')
  local missing = buffer.format_frame_line(cases[4], 1, {}, 36)
  assert_true(missing:find('N/A', 1, true) and missing:find('●', 1, true), 'missing and note markers stay visible')
  local stale = cases[1]
  stale.location_status = { stale = true }
  for _, width in ipairs({ 7, 13, 24, 36 }) do
    local visible = buffer.format_frame_line(stale, 1, {}, width):sub(5)
    assert_true(visible:match('^Stale'), 'stale label stays visible at width ' .. width)
    assert_true(vim.api.nvim_strwidth(visible) <= width, 'stale row fits at width ' .. width)
  end
end

print('--> [Sidebar] Resizing updates clean rows and preserves staged text...')
do
  local s = unwind.ingest('File "long_filename_for_sidebar_resize.lua", line 12345, in run')
  sidebar.open(s)
  local win = sidebar.get_sidebar_win()
  local buf = buffer.get()
  vim.api.nvim_win_set_width(win, 18)
  vim.api.nvim_exec_autocmds('WinResized', {})
  local row = vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1]:gsub('^%^%d+ ', '')
  assert_true(vim.api.nvim_strwidth(row) <= 18 and row:sub(-6) == ':12345', 'row fits after shrinking')
  assert_eq(vim.bo[buf].modified, false, 'resizing leaves clean trace unmodified')

  vim.api.nvim_buf_set_lines(buf, 1, 1, false, { 'staged.lua:1' })
  local tick = vim.api.nvim_buf_get_changedtick(buf)
  vim.api.nvim_win_set_width(win, 24)
  vim.api.nvim_exec_autocmds('WinResized', {})
  assert_eq(vim.api.nvim_buf_get_changedtick(buf), tick, 'resizing does not rewrite edited rows')
  buffer.render(s, buf)
  unwind.clear()
end

print('--> [Sidebar] Stale labels and newly staged frames use their visible colors...')
do
  local session = sessions.create({
    root = vim.fn.getcwd(),
    transient = true,
    frames = {
      { file = 'first.lua', line = 1 },
      { file = 'second.lua', line = 2 },
      { file = 'missing.lua', line = 3 },
    },
  })
  session.frames = session.raw_frames
  session.frames[2].location_status = { stale = true }
  session.frames[3].navigable = false
  require('unwind.state').set_current(session)
  sidebar.open(session)
  local win = assert(sidebar.get_sidebar_win())
  local start = vim.fn.win_screenpos(win)
  local function cell(row, column)
    return vim.fn.screenattr(start[1] + row, start[2] + column - 1)
  end

  vim.cmd.redraw()
  assert_eq(vim.fn.screenstring(start[1] + 2, start[2]), 'S', 'stale label is visible')
  assert_eq(cell(2, 1), cell(3, 6), 'stale label uses the same error color as a missing row')
  assert_true(cell(2, 1) ~= cell(2, 6), 'stale label stands out from the rest of the row')
  sidebar.set_active(session, 2)
  vim.cmd.redraw()
  assert_true(cell(2, 1) ~= cell(2, 6), 'selection preserves the stale label highlight')
  sidebar.set_active(session, 1)

  assert_true(buffer.stage_location(session, { file = 'added.lua', line = 4 }, 2), 'location staged')
  vim.cmd.redraw()
  assert_eq(vim.fn.screenstring(start[1] + 2, start[2] + 5), 'a', 'staged frame is visible')
  assert_eq(cell(2, 6), cell(3, 6), 'staged and existing frame text use the same color')
  assert_eq(cell(3, 1), cell(4, 6), 'stale label keeps the error color after inserting a row')

  buffer.render(session)
  unwind.clear()
end

print('--> [Sidebar] Frame jumps prefer the current tab and split there when needed...')
do
  local original_tab = vim.api.nvim_get_current_tabpage()
  local original_win = vim.api.nvim_get_current_win()
  local s = unwind.ingest('File "tests/fixtures/dummy.txt", line 1, in run')
  sidebar.open(s)
  local original_cursor = vim.api.nvim_win_get_cursor(original_win)

  vim.cmd.tabnew()
  local tab = vim.api.nvim_get_current_tabpage()
  local source = vim.api.nvim_get_current_win()
  vim.cmd.vnew()
  local trace_win = vim.api.nvim_get_current_win()
  vim.cmd.UnwindBuffer()
  vim.cmd([[execute "normal \<CR>"]])
  assert_eq(vim.api.nvim_get_current_tabpage(), tab, 'Enter stays in the trace tab')
  assert_eq(vim.api.nvim_get_current_win(), source, 'Enter uses the normal window in this tab')
  assert_true(vim.api.nvim_buf_get_name(0):find('tests/fixtures/dummy.txt', 1, true), 'frame file opened')
  assert_eq(vim.api.nvim_win_get_buf(trace_win), buffer.get(), 'trace remains visible')
  vim.cmd.tabclose()

  vim.cmd.tabnew()
  tab = vim.api.nvim_get_current_tabpage()
  vim.cmd.UnwindBuffer()
  trace_win = vim.api.nvim_get_current_win()
  local float_buf = vim.api.nvim_create_buf(false, true)
  vim.bo[float_buf].bufhidden = 'wipe'
  local float = vim.api.nvim_open_win(float_buf, true, {
    relative = 'editor',
    row = 1,
    col = 1,
    width = 10,
    height = 1,
  })
  vim.cmd.UnwindNext()
  assert_eq(vim.api.nvim_get_current_tabpage(), tab, 'jump from a float stays in its tab')
  assert_true(
    vim.api.nvim_get_current_win() ~= trace_win and vim.api.nvim_get_current_win() ~= float,
    'jump creates a separate source split when only trace and float windows exist'
  )
  assert_true(vim.api.nvim_buf_get_name(0):find('tests/fixtures/dummy.txt', 1, true), 'new split opens frame file')
  assert_true(vim.deep_equal(vim.api.nvim_win_get_cursor(original_win), original_cursor), 'other tab cursor untouched')
  vim.api.nvim_win_close(float, true)
  vim.cmd.tabclose()
  assert_eq(vim.api.nvim_get_current_tabpage(), original_tab, 'returned to original tab')
  unwind.clear()
end

print('--> [Sidebar] Independent tab splits share one staged trace...')
do
  unwind.setup({ confirm_sync = false })
  local first_tab = vim.api.nvim_get_current_tabpage()
  local first_source = vim.api.nvim_get_current_win()
  local s = unwind.ingest([[
    File "tests/fixtures/dummy.txt", line 1, in first
    File "tests/fixtures/dummy.txt", line 2, in second
    File "tests/fixtures/dummy.txt", line 3, in third
  ]])
  vim.cmd.UnwindSidebar()
  local first_sidebar = sidebar.get_sidebar_win()
  local buf = buffer.get()
  unwind.jump_to_frame(2)
  local active_uid = s.frames[2].uid
  local rows = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { rows[2], rows[1] })
  local tick = vim.api.nvim_buf_get_changedtick(buf)

  vim.cmd.tabnew()
  local second_tab = vim.api.nvim_get_current_tabpage()
  local second_source = vim.api.nvim_get_current_win()
  vim.cmd.UnwindSidebar()
  local second_sidebar = sidebar.get_sidebar_win()
  assert_true(second_sidebar and second_sidebar ~= first_sidebar, 'toggle opens a dedicated split in the current tab')
  assert_eq(vim.api.nvim_win_get_buf(second_sidebar), buf, 'both splits show the same editable buffer')
  assert_eq(vim.api.nvim_buf_get_changedtick(buf), tick, 'opening another view leaves staged text alone')

  vim.cmd.UnwindToggleFilter()
  vim.cmd.UnwindClear()
  assert_eq(unwind.state.active_session, s, 'clear is blocked while the shared view has staged edits')
  assert_eq(s.filter_enabled, false, 'filter toggle cannot change the staged projection')
  assert_eq(
    unwind.ingest('File "tests/fixtures/dummy.txt", line 1, in replacement'),
    nil,
    'ingest cannot replace a session with staged edits'
  )
  assert_eq(unwind.new_session(), nil, 'new-session action also respects staged edit ownership')
  assert_eq(vim.api.nvim_buf_get_changedtick(buf), tick, 'blocked commands leave staged text and undo unchanged')

  local confirm = vim.fn.confirm
  vim.fn.confirm = function()
    error('closing one of multiple views must not prompt')
  end
  vim.api.nvim_set_current_win(second_sidebar)
  vim.cmd('normal q')
  vim.fn.confirm = confirm
  assert_true(not vim.api.nvim_win_is_valid(second_sidebar), 'q closes only the local split')
  assert_eq(sidebar.get_sidebar_win(first_tab), first_sidebar, "the other tab's sidebar stays open")
  assert_eq(vim.api.nvim_get_current_win(), second_source, 'the local source keeps focus')
  assert_eq(vim.api.nvim_buf_get_changedtick(buf), tick, 'closing one view leaves shared edits staged')

  vim.cmd.UnwindBuffer()
  vim.fn.confirm = function()
    error('closing one of multiple views must not prompt')
  end
  vim.cmd('normal q')
  vim.fn.confirm = confirm
  assert_eq(vim.api.nvim_get_current_tabpage(), second_tab, 'q in the last split leaves its tab open')
  assert_true(vim.api.nvim_get_current_buf() ~= buf, 'q leaves the full-window trace view')
  assert_eq(vim.bo[buf].modified, true, 'the other sidebar still holds the staged text')

  vim.cmd.UnwindSidebar()
  second_sidebar = sidebar.get_sidebar_win()
  vim.api.nvim_win_call(second_sidebar, function()
    vim.cmd.write()
  end)
  assert_eq(#s.raw_frames, 2, 'sync commits the shared deletion once')
  assert_eq(s.active_index, 1, 'sync follows the active frame through reordering')
  assert_eq(s.frames[1].uid, active_uid, 'active frame keeps its UID')
  assert_eq(vim.bo[buf].modified, false, 'sync clears the shared modified flag')
  assert_true(vim.wo[first_sidebar].statusline:find('1/2', 1, true), 'the inactive tab footer updates too')
  assert_true(vim.wo[second_sidebar].statusline:find('1/2', 1, true), 'the current tab footer stays in sync')

  local first_trace_cursor = vim.api.nvim_win_get_cursor(first_sidebar)
  unwind.jump_to_frame(2)
  assert_eq(vim.api.nvim_get_current_tabpage(), second_tab, 'jump stays in the second tab')
  assert_true(
    vim.deep_equal(vim.api.nvim_win_get_cursor(first_sidebar), first_trace_cursor),
    "a jump leaves the other tab's trace cursor alone"
  )
  assert_eq(vim.api.nvim_win_get_tabpage(first_source), first_tab, "the other tab's source remains in place")

  vim.cmd.UnwindSidebar()
  local replacement = unwind.ingest('File "tests/fixtures/dummy.txt", line 1, in new_trace_from_second_tab')
  assert_true(replacement and replacement ~= s, 'clean ingest can activate a new trace from a tab without a sidebar')
  assert_eq(sidebar.get_sidebar_win(), nil, 'direct ingest does not open a local split')
  assert_eq(vim.api.nvim_buf_line_count(buf), 1, 'the sidebar in the other tab shows the new projection')
  assert_true(vim.wo[first_sidebar].statusline:find('1/1', 1, true), 'the inactive tab shows the new frame count')

  vim.cmd.UnwindSidebar()
  unwind.clear()
  assert_eq(sidebar.get_sidebar_win(first_tab), nil, "clear hides the first tab's sidebar")
  assert_eq(sidebar.get_sidebar_win(second_tab), nil, "clear hides the second tab's sidebar")
  assert_eq(vim.api.nvim_get_current_tabpage(), second_tab, 'clear leaves both tabs open')
  vim.cmd.tabclose()
end

print('--> [Sidebar] Native quit can cancel, and undo cannot restore rows from another session...')
do
  local s = unwind.ingest([[
    File "tests/fixtures/dummy.txt", line 1, in before
    File "tests/fixtures/dummy.txt", line 2, in also_before
  ]])
  vim.cmd.UnwindSidebar()
  local win = sidebar.get_sidebar_win()
  local buf = buffer.get()
  vim.api.nvim_set_current_win(win)
  vim.cmd('normal! dd')
  local confirm = vim.fn.confirm
  vim.fn.confirm = function()
    return 3
  end
  local ok = pcall(vim.cmd.quit)
  vim.fn.confirm = confirm
  assert_eq(ok, false, 'Cancel explicitly aborts :quit')
  assert_true(vim.api.nvim_win_is_valid(win), 'the last trace view stays open')
  assert_eq(vim.bo[buf].modified, true, 'cancel leaves the edits staged')

  vim.cmd([[execute "normal \<BS>"]])
  local replacement = unwind.ingest('File "tests/fixtures/dummy.txt", line 3, in after')
  assert_true(replacement and replacement ~= s, 'a clean trace can switch sessions')
  local row = vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1]
  vim.api.nvim_win_call(win, function()
    pcall(vim.cmd.undo)
  end)
  assert_eq(vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1], row, 'undo cannot resurrect old session rows')
  assert_eq(vim.api.nvim_buf_line_count(buf), 1, "the new session's row count survives undo")
  unwind.clear()
end

print('--> [Sidebar] A jump in another tab leaves unfinished stacktrace input intact...')
do
  local ui = require('unwind.ui')
  local s = unwind.ingest('File "tests/fixtures/dummy.txt", line 1, in jump_target')
  local first_tab = vim.api.nvim_get_current_tabpage()
  ui.open_input(function()
    error('navigation must not submit input')
  end)
  local input_win = vim.api.nvim_get_current_win()
  local input_buf = vim.api.nvim_get_current_buf()
  vim.api.nvim_buf_set_lines(input_buf, 0, -1, false, { 'unfinished draft' })
  vim.cmd.tabnew()
  local second_tab = vim.api.nvim_get_current_tabpage()
  unwind.jump_to_frame(1)
  assert_eq(vim.api.nvim_get_current_tabpage(), second_tab, 'jump stays in the invoking tab')
  assert_true(vim.api.nvim_win_is_valid(input_win), 'input float in the first tab remains open')
  assert_eq(vim.api.nvim_buf_get_lines(input_buf, 0, 1, false)[1], 'unfinished draft', 'draft text survives')
  assert_eq(unwind.state.active_session, s, 'jump retains the active session')
  vim.cmd.tabclose()
  assert_eq(vim.api.nvim_get_current_tabpage(), first_tab, 'first tab is still open')
  ui.close_input()
  unwind.clear()
end

print('All sidebar spec tests PASSED successfully!')
