local environment = require('tests.helpers.environment')
local isolated = environment.setup_isolated_env()
local unwind = require('unwind')
local api = vim.api
local root = assert(vim.uv.fs_realpath(environment.create_temp_dir('audit_followup_')))
local cwd = vim.fn.getcwd()
vim.opt.runtimepath:prepend(cwd)
vim.cmd.runtime('plugin/unwind.lua')
unwind.setup({ keymaps = false })
vim.cmd.cd(vim.fn.fnameescape(root))

vim.fn.mkdir(root .. '/node_modules', 'p')
assert(vim.fn.writefile({ 'return 1', 'return 2' }, root .. '/main.lua') == 0)
assert(vim.fn.writefile({ 'return 3', 'return 4' }, root .. '/node_modules/vendor.lua') == 0)

local failures = {}
local function check(name, callback)
  local ok, err = xpcall(callback, debug.traceback)
  if not ok then
    failures[#failures + 1] = name .. '\n' .. err
  end
  unwind.clear()
end

check('filter, grouping and project counts share classification', function()
  local collector = require('unwind.collector')
  local session = assert(unwind.ingest('main.lua:1\nnode_modules/vendor.lua:2'))
  session.raw_frames[2].external = false
  local all = collector.collect(session.raw_frames, { root = root })
  assert(all.files[2].is_vendor, 'ignore rule should win over the local resolution flag')
  vim.cmd.UnwindToggleFilter()
  assert(#session.frames == 1)
  assert(require('unwind.sessions').get_project_frame_count(session) == #session.frames)
  assert(
    not collector.is_vendor_or_ignored('/project/source.lua', {}, '/'),
    'filesystem root should include its children'
  )
end)

check('all-frame search opens a hidden source without changing the trace selection', function()
  local session = assert(unwind.ingest('main.lua:1\nnode_modules/vendor.lua:2'))
  vim.cmd.UnwindToggleFilter()
  local active, file = session.active_index, session.active_file_index
  local found
  unwind.search({
    all = true,
    picker = function(items, actions)
      assert(#items == 2)
      actions.jump(items[2])
      found = true
    end,
  })
  assert(found and api.nvim_buf_get_name(0) == root .. '/node_modules/vendor.lua')
  assert(api.nvim_win_get_cursor(0)[1] == 2)
  assert(session.filter_enabled and session.active_index == active and session.active_file_index == file)
  assert(#session.frames == 1)

  local select = vim.ui.select
  vim.ui.select = function(items, _, callback)
    assert(#items == 2)
    callback(items[2])
  end
  local ok, err = pcall(vim.cmd, 'UnwindSearch!')
  vim.ui.select = select
  assert(ok, err)
end)

check('a filter change is shown while keeping the captured selection intact', function()
  local session = assert(unwind.ingest('main.lua:1\nnode_modules/vendor.lua:2'))
  local attachment = require('unwind.attachment')
  local capture = attachment.capture(session)
  vim.cmd.UnwindWalkthrough()
  local chat = api.nvim_get_current_buf()

  local function press(key)
    local map = vim.fn.maparg(key, 'n', false, true)
    assert(map.buffer == 1, key)
    map.callback()
  end

  local function text()
    return table.concat(api.nvim_buf_get_lines(0, 0, -1, false), '\n')
  end

  press('i')
  local initial = vim.json.decode(text())
  press('q')
  press('q')
  vim.cmd.UnwindToggleFilter()
  assert(
    not attachment.is_current(capture, session),
    'the attachment still looks current after its default selection changed'
  )
  vim.cmd.UnwindWalkthrough()
  assert(api.nvim_get_current_buf() == chat)
  assert(text():find('sidebar visibility changed', 1, true))
  press('i')
  assert(vim.deep_equal(vim.json.decode(text()), initial))
  press('q')
  press('r')
  assert(not text():find('sidebar visibility changed', 1, true))
  press('i')
  assert(#vim.json.decode(text()).evidence == 1)
  press('q')
  press('q')
end)

check('the saved menu count follows current path mappings before opening the trace', function()
  local sessions = require('unwind.sessions')
  local state = require('unwind.state')
  local prefix = '/usr/deploy/unwind-audit/'
  unwind.setup({ path_mappings = { [prefix] = root .. '/' }, filter_out_of_project = true })
  local session = assert(unwind.ingest(prefix .. 'main.lua:1\nnode_modules/vendor.lua:2'))
  assert(#session.frames == 1)
  assert(sessions.save_working(session, 'Mapped trace', state.ensure_sessions_loaded(root), root))
  local path = sessions.storage_path(root)
  local saved_bytes = vim.fn.readfile(path, 'b')
  unwind.clear()
  state.reset()
  local loaded = state.ensure_sessions_loaded(root)[1]
  assert(loaded.raw_frames[1].resolved_path == nil)

  local function open_from_menu(expected)
    vim.cmd.UnwindMenu()
    assert(vim.wait(1000, function()
      return api.nvim_win_get_config(0).relative ~= ''
    end))
    for index, row in ipairs(api.nvim_buf_get_lines(0, 0, -1, false)) do
      if row:find('Mapped trace', 1, true) then
        assert(tonumber(row:match('(%d+) project')) == expected, row)
        assert(state.current() == nil and vim.deep_equal(vim.fn.readfile(path, 'b'), saved_bytes))
        return index
      end
    end
    error('Saved trace was missing from the session menu')
  end

  local function select_row(row, expected)
    api.nvim_win_set_cursor(0, { row, 0 })
    vim.fn.maparg('<CR>', 'n', false, true).callback()
    assert(state.current() == loaded)
    assert(#loaded.frames == expected, 'saved count differs from the filtered sidebar')
  end

  local row = open_from_menu(1)
  assert(loaded.raw_frames[1].resolved_path == nil, 'listing must not change the saved frame')
  select_row(row, 1)

  unwind.clear()
  local outside = assert(vim.uv.fs_realpath(environment.create_temp_dir('audit_remap_')))
  assert(vim.fn.writefile({ 'return 5' }, outside .. '/main.lua') == 0)
  unwind.setup({ path_mappings = { [prefix] = outside .. '/' } })
  assert(#unwind.get_frames({ session = loaded }) == 0, 'an inactive trace query should use current path mappings')
  local original_buf = api.nvim_get_current_buf()
  local report = assert(unwind.export(loaded, { mode = 'compact' }))
  local contents = table.concat(api.nvim_buf_get_lines(report, 0, -1, false), '\n')
  assert(contents:find('0/2 frames included', 1, true), contents)
  api.nvim_set_current_buf(original_buf)
  row = open_from_menu(0)
  assert(loaded.raw_frames[1].resolved_path == root .. '/main.lua', 'listing must preserve the prior runtime state')
  select_row(row, 0)
end)

vim.cmd.cd(vim.fn.fnameescape(cwd))
isolated.cleanup()
environment.cleanup_all()
assert(#failures == 0, table.concat(failures, '\n\n'))
