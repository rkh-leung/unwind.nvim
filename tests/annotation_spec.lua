-- tests/annotation_spec.lua
-- Tests for frame annotations, contextual labels, persistence, and sidebar presentation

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

local sessions = require('unwind.sessions')
local persistence = require('unwind.persistence')
local decorator = require('unwind.decorator')
local sidebar = require('unwind.sidebar')
local unwind = require('unwind')
local trace_buffer = require('unwind.buffer')
local annotation = require('tests.helpers.annotation')

vim.cmd.runtime('plugin/unwind.lua')
unwind.setup({ confirm_sync = false })

local function trace_command(command)
  vim.api.nvim_buf_call(assert(trace_buffer.get()), function()
    vim.cmd(command)
  end)
end

-- Use a dedicated isolated temporary directory for test storage so user sessions are never touched
local test_root = vim.fs.normalize(vim.fn.tempname() .. '_unwind_ann_test')
vim.fn.mkdir(test_root, 'p')
local storage_file = sessions.storage_path(test_root)

print('--> [Annotation Spec 2] Loading legacy sessions without note property & persistence round-trip...')
do
  pcall(os.remove, storage_file)
  -- 1. Create a legacy json without note fields
  local legacy_json = vim.json.encode({
    schema_version = 1,
    root = test_root,
    sessions = {
      {
        id = 'sess_legacy_1',
        name = 'Legacy Session',
        filter_enabled = false,
        created_at = os.time(),
        updated_at = os.time(),
        frames = {
          {
            path = 'src/old.lua',
            file = 'src/old.lua',
            line = 5,
            col = 1,
            method = 'legacy_fn',
            origin = 'stacktrace',
            raw_line = 'src/old.lua:5',
          },
        },
      },
    },
  })
  local _, state_dir = persistence.storage_path(test_root)
  vim.fn.mkdir(state_dir, 'p')
  local f = io.open(storage_file, 'w')
  f:write(legacy_json)
  f:close()

  -- Load legacy session
  local loaded = persistence.load(test_root)
  assert_eq(#loaded, 1, 'legacy session loaded')
  assert_eq(loaded[1].name, 'Legacy Session', 'legacy name matches')
  assert_eq(#loaded[1].raw_frames, 1, '1 raw frame')
  assert_eq(loaded[1].raw_frames[1].note, nil, 'legacy frame note must be nil')

  -- Add an annotation to the loaded session and persist
  loaded[1].raw_frames[1].note = 'Legacy frame observed'
  local ok_save = persistence.save(test_root, loaded)
  assert_true(ok_save, 'saved annotated session to disk')

  -- Reload and verify note persisted
  local reloaded = persistence.load(test_root)
  assert_eq(reloaded[1].raw_frames[1].note, 'Legacy frame observed', 'persisted note restored correctly')

  pcall(os.remove, storage_file)
end

print('--> [Annotation Spec 3] Preserving notes across frame reorder and replacement...')
do
  local f1 =
    { file = 'tests/fixtures/dummy.txt', line = 1, col = 1, method = 'm1', origin = 'manual', note = 'Note for F1' }
  local f2 =
    { file = 'tests/fixtures/dummy.txt', line = 1, col = 1, method = 'm2', origin = 'manual', note = 'Note for F2' }
  local s = sessions.create({
    root = test_root,
    frames = { f1, f2 },
  })

  -- Move frame 1 to 2
  local ok_move = sessions.move_frame(s, 1, 2)
  assert_true(ok_move, 'move frame succeeded')
  assert_eq(s.raw_frames[1].method, 'm2', 'frame 1 is now m2')
  assert_eq(s.raw_frames[1].note, 'Note for F2', 'frame 1 retained Note for F2')
  assert_eq(s.raw_frames[2].method, 'm1', 'frame 2 is now m1')
  assert_eq(s.raw_frames[2].note, 'Note for F1', 'frame 2 retained Note for F1')

  -- Replace frame 2: note should be preserved if not explicitly overwritten
  unwind.clear()
  unwind.activate_session(s)
  -- Create real file in test_root so check_file_availability and replace_frame succeed
  local dummy_file = test_root .. '/dummy.txt'
  local f_dummy = io.open(dummy_file, 'w')
  f_dummy:write('dummy line\n')
  f_dummy:close()

  vim.cmd.edit(vim.fn.fnameescape(dummy_file))
  vim.api.nvim_win_set_cursor(0, { 1, 0 })

  unwind.replace_frame_in_session(s, 2)
  local trace = require('unwind.buffer')
  assert_true(trace.synchronize(trace.get(), s, { skip_confirm = true }))
  assert_eq(
    s.raw_frames[2].resolved_path,
    (vim.uv or vim.loop).fs_realpath(dummy_file),
    "replacement moved to the cursor's file"
  )
  assert_eq(s.raw_frames[2].note, 'Note for F1', 'replacing frame preserved existing note')

  pcall(os.remove, dummy_file)
  unwind.clear()
end

print('--> [Annotation Spec 4] Duplicate source locations retain independent annotations...')
do
  local s = sessions.create({
    root = test_root,
    frames = {
      { file = 'src/dup.lua', line = 20, method = 'dup_fn', origin = 'stacktrace', note = 'First call observation' },
      {
        file = 'src/dup.lua',
        line = 20,
        method = 'dup_fn',
        origin = 'stacktrace',
        note = 'Second recursive call observation',
      },
    },
    transient = true,
  })

  assert_eq(#s.raw_frames, 2, '2 duplicate frames')
  assert_eq(s.raw_frames[1].note, 'First call observation', 'frame 1 note')
  assert_eq(s.raw_frames[2].note, 'Second recursive call observation', 'frame 2 note')
end

print('--> [Annotation Spec 5] Filtered views update correct raw frame and note indicator in sidebar...')
do
  local vendor_and_app_trace = [[
core/app/feed.rb:10:in `render'
/apps/myapp/shared/bundle/ruby/3.3.0/gems/activesupport/callbacks.rb:27:in `run'
app/models/brand.rb:5:in `name'
]]
  unwind.clear()
  unwind.ingest(vendor_and_app_trace)
  local s = unwind.state.active_session

  -- Enable filter: hides callbacks.rb (vendor)
  s.filter_enabled = true
  unwind.reapply_filter()
  assert_eq(#s.frames, 2, '2 filtered frames (feed.rb and brand.rb)')
  assert_eq(s.frames[2].file, 'app/models/brand.rb', 'frame 2 in filtered view is brand.rb')

  -- Annotate frame 2 in filtered view
  unwind.annotate(2)
  annotation.submit('Brand lookup note')
  assert_eq(s.raw_frames[3].note, nil, 'filtered annotation stays in the draft')
  assert_true(trace_buffer.has_staged_edits(s))
  trace_command('write')

  -- Verify raw_frames[3] (brand.rb) has the note
  assert_eq(s.raw_frames[3].note, 'Brand lookup note', 'brand.rb in raw_frames has note')
  assert_eq(s.raw_frames[2].note, nil, 'vendor callbacks.rb was NOT modified')

  unwind.search({
    all = true,
    picker = function(items, actions)
      assert_eq(items[2].raw_index, 2, 'the picker receives the hidden occurrence')
      actions.annotate(items[2])
    end,
  })
  annotation.submit('Hidden callback note')
  assert_eq(s.raw_frames[2].note, nil, 'hidden annotation stays in the draft')
  trace_command('write')
  assert_eq(#s.frames, 2, 'annotating a hidden occurrence preserves the filter')
  assert_eq(s.raw_frames[2].note, 'Hidden callback note')

  -- Disable filter: all 3 frames present, brand.rb still has note
  s.filter_enabled = false
  unwind.reapply_filter()
  assert_eq(#s.frames, 3, '3 frames restored')
  assert_eq(s.frames[3].note, 'Brand lookup note', 'frame 3 retains note')

  -- Verify sidebar renders indicator ●
  unwind.toggle_sidebar()
  local side_buf = vim.fn.bufnr('unwind://sidebar')
  assert_true(side_buf ~= -1, 'sidebar buffer found')
  local lines = vim.api.nvim_buf_get_lines(side_buf, 0, -1, false)
  -- In mini.files-style 1:1 buffer, line 1 is frame 1, line 3 is frame 3
  local frame3_line = lines[3]
  assert_true(
    frame3_line and frame3_line:find('●') ~= nil,
    'frame 3 row contains ● indicator: ' .. tostring(frame3_line)
  )
  local frame1_line = lines[1]
  assert_true(
    frame1_line and frame1_line:find('●') == nil,
    'frame 1 row does not contain ● indicator: ' .. tostring(frame1_line)
  )

  sidebar.hide()
  unwind.clear()
end

print('--> [Annotation Spec 6] Virtual-line rendering and contextual labels ([DEBUG PATH] vs [STACK FRAME])...')
do
  local decor_buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(decor_buf, 0, -1, false, { 'def my_code', 'end' })

  -- 1. Manual frame with note
  local ext_id_manual = decorator.render(decor_buf, 1, 1, 'test_step', 'app/service.rb', 3, {
    origin = 'manual',
    note = 'Testing validation error',
  })
  assert_true(ext_id_manual ~= nil, 'rendered manual frame')

  local extmarks_manual = vim.api.nvim_buf_get_extmarks(decor_buf, decorator.get_namespace(), 0, -1, { details = true })
  assert_eq(#extmarks_manual, 1, '1 extmark for manual frame')
  local virt_lines_m = extmarks_manual[1][4].virt_lines
  assert_eq(#virt_lines_m, 3, '3 virtual lines (header, details, note)')
  local header_m = virt_lines_m[1][1][1]
  local header_hl_m = virt_lines_m[1][1][2]
  assert_true(
    header_m:find('%[DEBUG PATH%] Step 1/3: test_step%(%)') ~= nil,
    'header has [DEBUG PATH] Step 1/3: ' .. header_m
  )
  assert_eq(header_hl_m, 'UnwindDecorManual', 'header hl group UnwindDecorManual')

  local details_m = virt_lines_m[2][1][1]
  assert_true(details_m:find('↳ app/service.rb:1') ~= nil, 'details line has ↳ file:line: ' .. details_m)

  local note_m = virt_lines_m[3][1][1]
  local note_hl_m = virt_lines_m[3][1][2]
  assert_true(note_m:find('💬 Testing validation error') ~= nil, 'note line has 💬 text: ' .. note_m)
  assert_eq(note_hl_m, 'UnwindAnnotation', 'note hl group UnwindAnnotation')

  -- 2. Stacktrace frame without note
  local ext_id_stack = decorator.render(decor_buf, 1, 2, 'process', 'gems/lib.rb', 10, {
    origin = 'stacktrace',
    note = nil,
  })
  assert_true(ext_id_stack ~= nil, 'rendered stacktrace frame')

  local extmarks_stack = vim.api.nvim_buf_get_extmarks(decor_buf, decorator.get_namespace(), 0, -1, { details = true })
  local virt_lines_s = extmarks_stack[1][4].virt_lines
  assert_eq(#virt_lines_s, 2, '2 virtual lines (header, details; no note line)')
  local header_s = virt_lines_s[1][1][1]
  local header_hl_s = virt_lines_s[1][1][2]
  assert_true(
    header_s:find('%[STACK FRAME%] Frame 2/10: process%(%)') ~= nil,
    'header has [STACK FRAME] Frame 2/10: ' .. header_s
  )
  assert_eq(header_hl_s, 'UnwindDecorStack', 'header hl group UnwindDecorStack')

  -- 3. Verify underlying source buffer content was NEVER modified
  local buf_lines = vim.api.nvim_buf_get_lines(decor_buf, 0, -1, false)
  assert_eq(#buf_lines, 2, 'source buffer still has 2 lines')
  assert_eq(buf_lines[1], 'def my_code', 'source line 1 untouched')
  assert_eq(buf_lines[2], 'end', 'source line 2 untouched')

  pcall(vim.api.nvim_buf_delete, decor_buf, { force = true })
end

print("--> [Annotation Spec 7] :UnwindAnnotate and sidebar 'a' action integration...")
do
  unwind.clear()
  unwind.ingest('File "tests/fixtures/dummy.txt", line 1, in do_work\n')
  local s = unwind.state.active_session

  -- Simulate ui.prompt_input by mocking it temporarily
  local ui = require('unwind.ui')
  local orig_prompt = ui.prompt_input
  local prompt_called = false
  local prompt_default = nil

  ui.prompt_input = function(_, default_val, on_submit)
    prompt_called = true
    prompt_default = default_val
    on_submit('Simulated annotation note')
  end

  -- Call :UnwindAnnotate (delegates to unwind.annotate())
  vim.cmd('UnwindAnnotate')
  assert_true(prompt_called, 'prompt_input was called by :UnwindAnnotate')
  assert_eq(prompt_default, '', 'initial default value was empty')
  local trace = require('unwind.buffer')
  assert_eq(s.frames[1].note, nil, 'annotation stays staged')
  assert_true(trace.synchronize(trace.get(), s, { skip_confirm = true }))
  assert_eq(s.frames[1].note, 'Simulated annotation note', 'frame note updated via prompt')

  -- Call :UnwindAnnotate again: should prepopulate existing note
  prompt_called = false
  ui.prompt_input = function(_, default_val)
    prompt_called = true
    prompt_default = default_val
    -- User cancels (does not invoke on_submit)
  end

  vim.cmd('UnwindAnnotate')
  assert_true(prompt_called, 'prompt_input was called second time')
  assert_eq(prompt_default, 'Simulated annotation note', 'prepopulated with existing note')
  assert_eq(s.frames[1].note, 'Simulated annotation note', 'canceling prompt leaves note unchanged')

  -- Test sidebar 'a' keybinding
  unwind.open_sidebar()
  local side_win = nil
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    if sidebar.is_sidebar_window(w) then
      side_win = w
      break
    end
  end
  assert_true(side_win ~= nil, 'sidebar window open')
  -- Position cursor on frame 1 in sidebar (line 1 in 1:1 buffer)
  vim.api.nvim_win_set_cursor(side_win, { 1, 0 })

  prompt_called = false
  ui.prompt_input = function(_, _, on_submit)
    prompt_called = true
    on_submit("Annotation via sidebar keybinding 'a'")
  end

  vim.api.nvim_win_call(side_win, function()
    vim.cmd([[execute "normal a"]])
  end)

  assert_true(prompt_called, "sidebar 'a' keybinding invoked prompt_input")
  assert_true(trace.synchronize(trace.get(), s, { skip_confirm = true }))
  assert_eq(s.frames[1].note, "Annotation via sidebar keybinding 'a'", "note updated via 'a' keybinding")

  sidebar.hide()
  ui.prompt_input = orig_prompt
  unwind.clear()
end

print('--> A pending annotation composes with a staged move in one sync...')
do
  unwind.clear()
  unwind.ingest([[
  File "tests/fixtures/dummy.txt", line 1, in func_a
  File "tests/fixtures/dummy.txt", line 1, in func_b
]])
  local s = unwind.state.active_session
  assert_eq(#s.frames, 2, '2 frames initially')
  local frame_a = s.frames[1]
  local frame_b = s.frames[2]

  local ui = require('unwind.ui')
  local orig_prompt = ui.prompt_input
  local captured_submit = nil

  ui.prompt_input = function(_, _, on_submit)
    captured_submit = on_submit
  end

  -- Start annotating frame 1 (func_a)
  unwind.annotate(1)
  assert_true(captured_submit ~= nil, 'annotation prompt opened for frame 1')

  -- Now reorder frames: move frame 1 down to index 2 BEFORE submitting
  assert_true(unwind.move_frame_in_session(s, 1, 2))
  assert_eq(s.frames[1].uid, frame_a.uid, 'the staged move leaves the committed order alone')

  -- Submit the pending annotation
  captured_submit('Note intended for func_a')
  assert_eq(s.frames[1].note, nil, 'the annotation is part of the same draft')

  -- Verify annotation was attached to frame_a (by identity), NOT frame_b
  trace_command('write')
  assert_eq(s.frames[2].uid, frame_a.uid)
  assert_eq(s.frames[2].note, 'Note intended for func_a', 'frame_a received the note despite position change')
  assert_eq(s.frames[1].uid, frame_b.uid)
  assert_eq(s.frames[1].note, nil, 'frame_b at old position 1 was NOT modified')

  ui.prompt_input = orig_prompt
  unwind.clear()
end

print('--> [Annotation Spec 9] Session switch while prompt is pending aborts cleanly...')
do
  unwind.clear()
  unwind.ingest('File "tests/fixtures/dummy.txt", line 1, in s1_func\n')
  local s1 = unwind.state.active_session

  local ui = require('unwind.ui')
  local orig_prompt = ui.prompt_input
  local captured_submit = nil

  ui.prompt_input = function(_, _, on_submit)
    captured_submit = on_submit
  end

  -- Start annotating s1
  unwind.annotate(1)
  assert_true(captured_submit ~= nil, 'prompt opened for s1')

  -- Switch active session by ingesting a new session
  unwind.ingest('File "tests/fixtures/dummy.txt", line 1, in s2_func\n')
  local s2 = unwind.state.active_session
  assert_true(s1 ~= s2, 'active session switched to s2')

  -- Now submit the pending prompt from s1
  captured_submit('Stale session annotation')

  -- Assert s1 was NOT modified and s2 was NOT modified
  assert_eq(s1.frames[1].note, nil, 's1 note remained nil because session was inactive')
  assert_eq(s2.frames[1].note, nil, 's2 was not contaminated by stale prompt')
  assert_true(not trace_buffer.has_staged_edits(s2), 'stale prompt creates no draft in the new trace')

  ui.prompt_input = orig_prompt
  unwind.clear()
end

print('--> A saved annotation stages, survives a failed sync, and can be retried or cleared...')
do
  pcall(os.remove, storage_file)
  unwind.clear()
  local s = sessions.create({
    root = test_root,
    transient = true,
    frames = { { file = 'dummy.txt', line = 1, note = 'Last committed note' } },
  })
  unwind.activate_session(s)
  local list = require('unwind.state').ensure_sessions_loaded(test_root)
  assert_true(sessions.save_working(s, 'Persist Rollback Test', list, test_root))
  local baseline = vim.fn.readfile(storage_file)
  local changed = 0
  local listener = unwind.on_event('session_changed', function()
    changed = changed + 1
  end)

  local save = persistence.save
  local attempts = 0
  persistence.save = function()
    attempts = attempts + 1
    return false
  end
  local ok, err = pcall(function()
    vim.cmd.UnwindAnnotate()
    annotation.submit('  First draft  ')
    vim.cmd.UnwindAnnotate()
    assert_eq(vim.api.nvim_get_current_line(), '> First draft', 'reopening edits the staged note')
    annotation.submit('  Retried note  ')
    assert_true(trace_buffer.has_staged_edits(s))
    assert_eq(attempts, 0, 'submitting an annotation never attempts a save')
    assert_eq(s.raw_frames[1].note, 'Last committed note')
    assert_true(vim.deep_equal(vim.fn.readfile(storage_file), baseline))
    local draft = vim.api.nvim_buf_get_lines(trace_buffer.get(), 0, -1, false)
    local synced, sync_error = pcall(trace_command, 'normal =')
    assert_true(not synced and tostring(sync_error):find('Sync failed', 1, true),
      'the failed sync reports the persistence error')
    assert_eq(attempts, 1, 'explicit sync attempted the save')
    assert_true(trace_buffer.has_staged_edits(s), 'failed sync keeps the draft modified')
    assert_true(vim.deep_equal(vim.api.nvim_buf_get_lines(trace_buffer.get(), 0, -1, false), draft))
    assert_eq(s.raw_frames[1].note, 'Last committed note')
    assert_eq(sessions.load(test_root)[1].raw_frames[1].note, 'Last committed note')
    assert_true(vim.deep_equal(vim.fn.readfile(storage_file), baseline))
    assert_eq(changed, 0, 'staging and failed sync emit no committed change')
  end)
  persistence.save = save
  assert(ok, err)

  trace_command('write')
  assert_eq(changed, 1, 'successful retry emits one change')
  assert_true(not trace_buffer.has_staged_edits(s))
  assert_eq(s.raw_frames[1].note, 'Retried note')
  assert_eq(sessions.load(test_root)[1].raw_frames[1].note, 'Retried note')

  for _, action in ipairs({ [[execute "normal \<BS>"]], 'normal =' }) do
    vim.cmd.UnwindAnnotate()
    annotation.submit('   ')
    assert_true(trace_buffer.has_staged_edits(s))
    assert_eq(sessions.load(test_root)[1].raw_frames[1].note, 'Retried note', 'clearing stays staged')
    trace_command(action)
    assert_true(not trace_buffer.has_staged_edits(s))
    if action ~= 'normal =' then
      assert_eq(changed, 1, 'discard emits no change')
      assert_eq(s.raw_frames[1].note, 'Retried note')
      assert_eq(sessions.load(test_root)[1].raw_frames[1].note, 'Retried note')
    end
  end
  assert_eq(changed, 2)
  assert_eq(s.raw_frames[1].note, nil)
  assert_eq(sessions.load(test_root)[1].raw_frames[1].note, nil)
  unwind.off_event('session_changed', listener)
  sessions.delete(s, list, test_root)
  pcall(os.remove, storage_file)
  unwind.clear()
end

print(
  '--> [Annotation Spec 11] Deleted frame with pending prompt does NOT annotate remaining frame at same location...'
)
do
  unwind.clear()
  unwind.ingest([[
  File "tests/fixtures/dummy.txt", line 1, in duplicate_loc
  File "tests/fixtures/dummy.txt", line 1, in duplicate_loc
]])
  local s = unwind.state.active_session
  assert_eq(#s.frames, 2, '2 identical frames')
  local frame_b = s.frames[2]

  local ui = require('unwind.ui')
  local orig_prompt = ui.prompt_input
  local captured_submit = nil

  ui.prompt_input = function(_, _, on_submit)
    captured_submit = on_submit
  end

  -- Start annotating frame A (index 1)
  unwind.annotate(1)
  assert_true(captured_submit ~= nil, 'prompt opened for frame A')

  -- Delete frame A while prompt is pending
  assert_true(unwind.delete_frame_from_session(s, 1))
  assert_true(trace_buffer.synchronize(trace_buffer.get(), s, { skip_confirm = true }))
  assert_eq(#s.frames, 1, '1 frame remaining after delete')
  assert_eq(s.frames[1].uid, frame_b.uid, 'frame B moved into position 1')

  -- Now submit the pending annotation for frame A
  captured_submit('Note intended for deleted frame A')

  -- Frame B must NOT receive frame A's note
  assert_eq(s.frames[1].note, nil, 'remaining frame B at same location must remain unannotated')
  assert_true(not trace_buffer.has_staged_edits(s), 'the deleted occurrence cannot create a draft')

  ui.prompt_input = orig_prompt
  unwind.clear()
end

print('All annotation spec tests PASSED successfully!')
