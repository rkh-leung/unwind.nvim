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

local function pending_annotation()
  local prompt = ui.prompt_input
  local submit
  ui.prompt_input = function(_, _, callback)
    submit = callback
  end
  local ok, err = pcall(vim.cmd, 'UnwindAnnotate')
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

vim.cmd.cd(vim.fn.fnameescape(cwd))
isolated.cleanup()
environment.cleanup_all()
assert(#failures == 0, table.concat(failures, '\n\n'))
