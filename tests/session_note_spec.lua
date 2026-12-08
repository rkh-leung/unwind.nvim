local environment = require('tests.helpers.environment')
local isolated = environment.setup_isolated_env()
local root = environment.create_temp_dir('session_note_spec_')
local unwind = require('unwind')
local state = require('unwind.state')
local sessions = require('unwind.sessions')
local persistence = require('unwind.persistence')
local annotation = require('tests.helpers.annotation')
local original_dir = vim.fn.getcwd()

local function current_text()
  return table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n')
end

local function select_menu_item(label)
  vim.cmd.UnwindMenu()
  local source_buf = vim.api.nvim_get_current_buf()
  assert(
    vim.wait(1000, function()
      return vim.api.nvim_get_current_buf() ~= source_buf
    end),
    'menu did not open'
  )
  for line, text in ipairs(vim.api.nvim_buf_get_lines(0, 0, -1, false)) do
    if vim.startswith(vim.trim(text), label) then
      vim.api.nvim_win_set_cursor(0, { line, 0 })
      vim.cmd([[execute "normal \<CR>"]])
      return
    end
  end
  error('Menu item missing: ' .. label)
end

local function open_note(expected)
  select_menu_item('Edit session note')
  assert(vim.api.nvim_buf_get_name(0):find('unwind://session-note/', 1, true), 'note editor did not open')
  assert(current_text() == expected, 'note editor did not restore expected text')
  assert(not vim.bo.modified, 'opening the note leaves it clean')
  return vim.api.nvim_get_current_buf()
end

local function set_editor_lines(lines)
  vim.api.nvim_buf_set_lines(0, 0, -1, false, lines)
end

local function save_note(buf)
  vim.cmd.write()
  assert(
    vim.wait(1000, function()
      return not vim.api.nvim_buf_is_valid(buf)
    end),
    'note editor did not close'
  )
end

vim.cmd.runtime('plugin/unwind.lua')
vim.opt.runtimepath:prepend(original_dir)
vim.cmd.cd(vim.fn.fnameescape(root))
unwind.setup({ filter_out_of_project = true })
vim.fn.mkdir(root .. '/vendor/bundle', 'p')
vim.fn.writefile({ 'local function project_step()', '  return true', 'end' }, root .. '/project.lua')
vim.fn.writefile({ 'local function vendor_step()', '  return 41', 'end' }, root .. '/vendor/bundle/helper.lua')
vim.fn.writefile({
  '  File "project.lua", line 2, in project_step',
  '  File "vendor/bundle/helper.lua", line 2, in vendor_step',
  '  File "missing.lua", line 7, in missing_step',
  '  File "project.lua", line 90, in stale_step',
}, root .. '/trace.txt')

print('--> Imported and manually added frames reach the full export command in committed order')
vim.cmd.Unwind(root .. '/trace.txt')
local first = assert(state.current())
assert(#first.raw_frames == 4 and #first.frames == 3, 'imported vendor frame is hidden in the sidebar')
vim.cmd('UnwindAdd 3')
local trace = require('unwind.buffer')
assert(trace.synchronize(trace.get(), state.current(), { skip_confirm = true }))
assert(first.raw_frames[3].origin == 'manual' and #first.frames == 4, 'manual frame is committed')

print('--> A working note survives saving, reloading, and switching sessions through the menu')
local first_note = 'Symptom on first request.\n\nExpected café to load.\n\n### Frame 1\n```'
local note_buf = open_note('')
set_editor_lines(vim.split(first_note, '\n', { plain = true }))
vim.cmd.Unwind()
assert(
  vim.api.nvim_get_current_buf() == note_buf and current_text() == first_note,
  'opening paste does not discard the draft'
)
save_note(note_buf)
assert(first.note == first_note, 'working note retains paragraph breaks')
assert(#sessions.load(first.root) == 0, 'working session stays transient')

local saved = state.ensure_sessions_loaded(first.root)
assert(sessions.save_working(first, 'First trace', saved, first.root))
local second = sessions.new_working(first.root, first.raw_frames)
assert(sessions.save_working(second, 'Second trace', saved, first.root))
unwind.clear()
state.reset()
state.set_root(first.root)
select_menu_item('Second trace')
assert(state.current().name == 'Second trace' and state.current().note == nil, 'legacy record opens without a note')
note_buf = open_note('')
set_editor_lines({ 'Second trace only.' })
save_note(note_buf)

select_menu_item('First trace')
local reopened = state.current()
assert(reopened ~= first and reopened.note == first_note, 'first note is restored from disk')
note_buf = open_note(first_note)
set_editor_lines({ 'Discard this change.' })
vim.cmd('normal q')
assert(not vim.api.nvim_buf_is_valid(note_buf) and reopened.note == first_note, 'cancel discards editor changes')

print('--> Both export modes show the note and preserve their respective frame scopes')
vim.cmd.UnwindExport()
local default_export = current_text()
vim.cmd.UnwindExport('full')
assert(current_text() == default_export, 'default and explicit full exports match')
local literal_note = '## Session note\n\n````text\n' .. first_note .. '\n````'
local note_heading = assert(default_export:find(literal_note, 1, true))
assert(note_heading < assert(default_export:find('## Investigation Path', 1, true)))
assert(default_export:find('### Frame 2\n\nvendor_step', 1, true))
local manual_start = assert(default_export:find('### Frame 3\n', 1, true))
local missing_start = assert(default_export:find('### Frame 4\n', manual_start, true))
assert(default_export:sub(manual_start, missing_start - 1):find('[manual]', 1, true))
assert(
  default_export:find('missing.lua:7\n- Source: Unavailable\n- Warning: Source file unavailable.', missing_start, true)
)
assert(default_export:find('### Frame 5\n\nstale_step', missing_start, true))
assert(default_export:find('Recorded line 90 is outside the current source (3 lines).', missing_start, true))
vim.cmd.UnwindExport('compact')
local compact = current_text()
assert(compact:find(literal_note, 1, true))
assert(compact:find('Filter: project only · 4/5 frames included', 1, true))
assert(not compact:find('vendor_step', 1, true))

print('--> A failed note save keeps the edit available for retry, and clearing persists')
note_buf = open_note(first_note)
set_editor_lines({ 'Updated symptom.', '', 'Expected result.' })
local save = persistence.save
local failed = false
persistence.save = function()
  failed = true
  return false
end
local write_ok, write_err = pcall(vim.cmd.write)
persistence.save = save
assert(failed and not write_ok and tostring(write_err):find('Failed to persist mutation to disk', 1, true))
assert(vim.api.nvim_buf_is_valid(note_buf) and vim.bo.modified, 'the failed save leaves the draft open and modified')
assert(reopened.note == first_note and sessions.load(first.root)[1].note == first_note, 'failed save rolls back')
assert(current_text() == 'Updated symptom.\n\nExpected result.', 'failed save preserves the draft')
save_note(note_buf)
assert(sessions.load(first.root)[1].note == 'Updated symptom.\n\nExpected result.', 'retry persists the edit')

note_buf = open_note('Updated symptom.\n\nExpected result.')
set_editor_lines({ ' ', '' })
save_note(note_buf)
local reloaded = sessions.load(first.root)
assert(reopened.note == nil and reloaded[1].note == nil, 'saving blank text clears the note')
assert(reloaded[2].note == 'Second trace only.', 'the other saved note is unaffected')
local cached = state.ensure_sessions_loaded(first.root)
local frame_note = 'Note from an independently loaded session'
unwind.activate_session(reloaded[1])
unwind.annotate(1)
annotation.submit(frame_note)
assert(sessions.load(first.root)[1].raw_frames[1].note == nil)
assert(trace.synchronize(trace.get(), reloaded[1], { skip_confirm = true }))
assert(
  cached[1] == reloaded[1] and sessions.load(first.root)[1].raw_frames[1].note == frame_note,
  'mutating an independently loaded saved session updates disk and the project cache'
)
for _, mode in ipairs({ 'full', 'compact' }) do
  vim.cmd.UnwindExport(mode)
  assert(not current_text():find('## Session note', 1, true), 'blank note section is omitted')
end

unwind.clear()
vim.cmd.cd(vim.fn.fnameescape(original_dir))
isolated.cleanup()
environment.cleanup_all()
