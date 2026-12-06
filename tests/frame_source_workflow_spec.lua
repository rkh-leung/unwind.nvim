local environment = require('tests.helpers.environment')
local isolated = environment.setup_isolated_env()
local api = vim.api
local state = require('unwind.state')
local trace = require('unwind.buffer')
local ui = require('unwind.ui')
local unwind = require('unwind')
local cwd = vim.fn.getcwd()
vim.opt.runtimepath:prepend(cwd)
vim.cmd.runtime('plugin/unwind.lua')
unwind.setup({ keymaps = false, confirm_sync = false })
local failures = {}

local function workflow(name, run)
  local root = assert(vim.uv.fs_realpath(environment.create_temp_dir('frame_source_')))
  vim.cmd.cd(vim.fn.fnameescape(root))
  local ok, err = xpcall(function()
    assert(vim.fn.writefile({ '-- original comment', 'return 1', 'return 2' }, root .. '/source.lua') == 0)
    run(root)
  end, debug.traceback)
  if not ok then
    failures[#failures + 1] = name .. '\n' .. err
  end
  vim.cmd.cclose()
  if trace.get() then
    vim.bo[trace.get()].modified = false
  end
  unwind.clear()
  state.reset()
end

local function pending_annotation(frame, session)
  local prompt = ui.prompt_input
  local submit
  ui.prompt_input = function(_, _, callback)
    submit = callback
  end
  local ok, err
  if session then
    ok, err = pcall(unwind.annotate, frame, session)
  else
    ok, err = pcall(vim.cmd, 'UnwindAnnotate')
  end
  ui.prompt_input = prompt
  assert(ok, err)
  return assert(submit)
end

workflow('a delayed annotation follows the same occurrence through staged sync', function()
  local session = assert(unwind.ingest('source.lua:2\nsource.lua:2\nsource.lua:3'))
  unwind.jump_to_frame(2)
  local occurrence = session.frames[2].uid
  local submit = pending_annotation()
  vim.cmd.UnwindBuffer()
  local buf = trace.get()
  local rows = api.nvim_buf_get_lines(buf, 0, -1, false)
  api.nvim_buf_set_lines(buf, 0, -1, false, { rows[2], rows[3], rows[1] })
  assert(trace.synchronize(buf, session))
  assert(session.frames[session.active_index].uid == occurrence)
  submit('Second occurrence only')
  assert(session.raw_frames[1].note == 'Second occurrence only')
  assert(session.raw_frames[3].note == nil)
end)

workflow('a delayed annotation for an explicitly replaced location expires', function()
  local session = assert(unwind.ingest('source.lua:2\nsource.lua:2'))
  local submit = pending_annotation()
  api.nvim_win_set_cursor(0, { 3, 0 })
  vim.cmd('UnwindReplace 1')
  assert(session.raw_frames[1].line == 3)
  submit('This text was for the old location')
  assert(session.raw_frames[1].note == nil and session.raw_frames[2].note == nil)
end)

workflow('a Lua annotation can target an inactive saved trace', function(root)
  local saved = assert(unwind.ingest('source.lua:2'))
  local sessions = require('unwind.sessions')
  assert(sessions.save_working(saved, 'Inactive trace', state.ensure_sessions_loaded(root), root))
  local active = assert(unwind.ingest('source.lua:3'))
  local submit = pending_annotation(saved.frames[1], saved)
  submit('Note on the inactive trace')
  assert(state.current() == active and active.frames[1].note == nil)
  assert(sessions.load(root)[1].raw_frames[1].note == 'Note on the inactive trace')
end)

workflow('invalid Lua navigation indices preserve the selection', function()
  local session = assert(unwind.ingest('source.lua:2\nsource.lua:3'))
  local selected, opened = unwind.jump_to_frame(1.5)
  assert(not selected and not opened)
  assert(not unwind.jump_to_file('1'))
  assert(session.active_index == 1 and api.nvim_get_current_line() == 'return 1')
end)

workflow('a redirected source jump preserves frame selection without moving the other buffer cursor', function(root)
  local session = assert(unwind.ingest('source.lua:2\nother.lua:2'))
  local other = root .. '/other.lua'
  assert(vim.fn.writefile({ 'return 3', 'return 4' }, other) == 0)
  local redirected = api.nvim_get_current_buf()
  api.nvim_win_set_cursor(0, { 1, 0 })
  api.nvim_create_autocmd('BufEnter', {
    pattern = other,
    once = true,
    callback = function()
      api.nvim_set_current_buf(redirected)
    end,
  })
  local selected, opened = unwind.jump_to_frame(2)
  assert(selected and not opened and session.active_index == 2)
  assert(api.nvim_get_current_buf() == redirected and api.nvim_win_get_cursor(0)[1] == 1)
end)

workflow('a source buffer callback can replace an incoming trace during its initial jump', function(root)
  local replacement
  api.nvim_create_autocmd('BufEnter', {
    pattern = root .. '/source.lua',
    once = true,
    callback = function()
      replacement = unwind.ingest('replacement.lua:1')
    end,
  })
  assert(unwind.ingest('source.lua:2') == nil)
  assert(replacement and state.current() == replacement)
end)

workflow('picker preview reads the same live source as a verified jump', function()
  local session = assert(unwind.ingest('source.lua:2'))
  local source = api.nvim_get_current_buf()
  api.nvim_buf_set_lines(source, 0, 1, false, { '-- unsaved preview marker' })
  local output
  local cached = package.loaded['fzf-lua']
  package.loaded['fzf-lua'] = {
    fzf_exec = function(entries, options)
      output = table.concat(options.preview({ entries[1] }), '\n')
      options.actions.default({ entries[1] })
    end,
  }
  local ok, err = pcall(unwind.search, { picker = 'fzf-lua' })
  package.loaded['fzf-lua'] = cached
  vim.bo[source].modified = false
  assert(ok, err)
  assert(state.current() == session and api.nvim_get_current_line() == 'return 1')
  assert(output:find('unsaved preview marker', 1, true), output)
end)

workflow('a newly available source can be jumped to, exported, and put in quickfix', function(root)
  local session = assert(unwind.ingest('future.lua:2'))
  assert(vim.fn.writefile({ '-- appeared after import', 'return 4' }, root .. '/future.lua') == 0)
  local report = require('unwind.export').build(session)
  assert(report.manifest.unavailable_sources == 0, vim.inspect(report.warnings))
  vim.cmd.UnwindQuickfix()
  local item = vim.fn.getqflist()[1]
  assert(item.valid == 1 and item.lnum == 2 and api.nvim_buf_get_name(item.bufnr) == root .. '/future.lua')
  vim.cmd.cclose()
  local _, opened = unwind.jump_to_frame(1)
  assert(opened and api.nvim_get_current_line() == 'return 4')
end)

workflow('quickfix omits any jump target for a stale recorded location', function(root)
  assert(unwind.ingest('source.lua:2'))
  assert(vim.fn.writefile({ '-- original comment', 'return 9', 'return 2' }, root .. '/source.lua') == 0)
  vim.cmd.UnwindQuickfix()
  local item = vim.fn.getqflist()[1]
  assert(item.valid == 0 and item.text:find('[STALE]', 1, true))
  assert(item.bufnr == 0, 'native quickfix can jump to a stale target even when the entry is invalid')
end)

workflow('direct jumps and quickfix reject outdated buffers for frames without source fingerprints', function(root)
  local path = root .. '/later.txt'
  local session = assert(unwind.ingest('later.txt:1'))
  assert(not session.raw_frames[1].source_anchor)
  assert(vim.fn.writefile({ 'original text' }, path) == 0)
  vim.cmd.edit(vim.fn.fnameescape(path))
  local buf = api.nvim_get_current_buf()
  vim.bo[buf].autoread = false
  assert(vim.fn.writefile({ 'updated text' }, path) == 0)
  local selected, opened = unwind.jump_to_frame(1)
  vim.cmd.UnwindQuickfix()
  local item = vim.fn.getqflist()[1]
  assert(item.valid == 0 and item.text:find('[STALE]', 1, true))
  assert(selected and not opened and session.active_index == 1)
  assert(api.nvim_buf_get_lines(buf, 0, 1, false)[1] == 'original text')
end)

workflow('a loaded target honors the same nohidden failure contract as an unloaded target', function(root)
  local target = root .. '/other.lua'
  assert(vim.fn.writefile({ 'return 3' }, target) == 0)
  local loaded = vim.fn.bufadd(target)
  vim.fn.bufload(loaded)
  local session = assert(unwind.ingest('source.lua:2\nother.lua:1'))
  local old = api.nvim_get_current_buf()
  local hidden = vim.o.hidden
  vim.o.hidden = false
  api.nvim_buf_set_lines(old, 0, 1, false, { '-- unsaved change' })
  local ok, selected, opened = pcall(unwind.jump_to_frame, 2)
  vim.o.hidden = hidden
  assert(vim.bo[old].modified and api.nvim_get_current_buf() == old)
  vim.bo[old].modified = false
  assert(ok, selected)
  assert(selected and not opened and session.active_index == 2)
end)

workflow('a recorded line beyond EOF has no jump or quickfix destination', function(root)
  assert(vim.fn.writefile({ 'return 3' }, root .. '/other.lua') == 0)
  local session = assert(unwind.ingest('source.lua:2\nsource.lua:99\nother.lua:99'))
  local position = api.nvim_win_get_cursor(0)
  local selected, opened = unwind.jump_to_frame(2)
  assert(selected and not opened and session.active_index == 2)
  assert(vim.deep_equal(api.nvim_win_get_cursor(0), position))
  vim.cmd.UnwindQuickfix()
  local items = vim.fn.getqflist()
  assert(items[1].valid == 1 and items[1].lnum == 2)
  for index = 2, 3 do
    assert(items[index].valid == 0 and items[index].bufnr == 0)
    assert(items[index].text:find('outside the source file', 1, true))
  end
end)

workflow('file cycling groups a symlink and its target without collapsing their frames', function(root)
  local linked, err = vim.uv.fs_symlink(root .. '/source.lua', root .. '/alias.lua')
  if not linked and vim.fn.has('win32') == 1 then
    print('Skipping source symlink test: ' .. tostring(err))
    return
  end
  assert(linked, err)
  assert(vim.fn.writefile({ 'return 3' }, root .. '/other.lua') == 0)
  local session = assert(unwind.ingest('source.lua:2\nalias.lua:3\nother.lua:1'))
  assert(#session.frames == 3 and #session.files == 2)
  assert(session.frames[1].uid ~= session.frames[2].uid)
  assert(session.frames[1].file_index == session.frames[2].file_index)
  vim.cmd.UnwindNextFile()
  assert(session.active_index == 3 and vim.fn.expand('%:t') == 'other.lua')
  vim.cmd.UnwindPrevFile()
  assert(session.active_index == 1 and vim.fn.expand('%:t') == 'source.lua')
end)

workflow('source review matches the literal buffer name', function(root)
  local literal = root .. '/source[1].lua'
  local decoy = root .. '/source1.lua'
  assert(vim.fn.writefile({ 'return 1' }, literal) == 0)
  assert(vim.fn.writefile({ 'return 2' }, decoy) == 0)
  vim.fn.bufload(vim.fn.bufadd(decoy))
  local buf = vim.fn.bufadd(literal)
  vim.fn.bufload(buf)
  local source = require('unwind.source')
  local session = { root = root }
  local frame = { file = 'source[1].lua', line = 1 }
  assert(source.review(session, frame).buffer == buf)
  api.nvim_buf_delete(buf, { force = true })
  assert(source.review(session, frame).buffer == nil)
end)

vim.cmd.cd(vim.fn.fnameescape(cwd))
isolated.cleanup()
environment.cleanup_all()
assert(#failures == 0, table.concat(failures, '\n\n'))
