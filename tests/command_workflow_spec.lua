-- Exercise state transitions through the public Ex commands.
local env = require('tests.helpers.environment')
local api = vim.api
vim.opt.runtimepath:prepend(vim.fn.getcwd())
vim.cmd.runtime('plugin/unwind.lua')
local unwind = require('unwind')
local state = require('unwind.state')
local sessions = require('unwind.sessions')
local sidebar = require('unwind.sidebar')
local annotation = require('tests.helpers.annotation')
local cases = {}

local function project(root, text)
  vim.fn.mkdir(root .. '/vendor/bundle', 'p')
  vim.fn.writefile({ text, 'return 2', 'return 3' }, root .. '/source.lua')
  vim.fn.writefile({ 'return 4' }, root .. '/vendor/bundle/helper.lua')
  vim.fn.writefile({ 'return 5' }, root .. '/other.lua')
end

local function trace(lines)
  return assert(unwind.ingest(table.concat(lines, '\n')))
end

local function sync(session)
  local buffer = require('unwind.buffer')
  return buffer.synchronize(buffer.get(), session, { skip_confirm = true })
end

local function press(key)
  local mapping = vim.fn.maparg(key, 'n', false, true)
  assert(mapping.buffer == 1, key)
  mapping.callback()
end

cases.root = function(root)
  local a, b = root .. '/a', root .. '/b'
  project(a, 'return "a"')
  project(b, 'return "b"')
  vim.cmd.cd(a)
  local first = trace({ 'source.lua:1' })
  assert(sessions.save_working(first, 'Project A', state.ensure_sessions_loaded(a), a))

  vim.cmd.cd(b)
  assert(state.current().root == a, 'Changing directories must preserve the active session')
  vim.cmd.UnwindClear()
  vim.cmd.edit(b .. '/source.lua')
  vim.cmd.UnwindAdd()
  local second = state.current()
  assert(second.root == b and #second.raw_frames == 0, 'first capture stays staged')
  assert(sync(second))
  assert(second.root == b and second.raw_frames[1].file == 'source.lua', 'Manual capture inherited project A')
  assert(sessions.save_working(second, 'Project B', state.ensure_sessions_loaded(b), b))
  assert(#sessions.load(a) == 1 and sessions.load(a)[1].name == 'Project A')
  assert(#sessions.load(b) == 1 and sessions.load(b)[1].name == 'Project B')

  vim.cmd.UnwindClear()
  vim.cmd.cd(a)
  vim.cmd.UnwindMenu()
  assert(vim.wait(1000, function()
    return vim.api.nvim_win_get_config(0).relative ~= ''
  end))
  local text = table.concat(api.nvim_buf_get_lines(0, 0, -1, false), '\n')
  assert(text:find('Project A', 1, true) and not text:find('Project B', 1, true))
end

cases.reentry = function()
  for _, scenario in ipairs({
    {
      command = 'UnwindAdd',
      staged = true,
      committed = function(session)
        return #session.raw_frames == 3
      end,
    },
    {
      command = 'UnwindToggleFilter',
      committed = function(session)
        return session.filter_enabled
      end,
    },
    {
      command = 'UnwindReplace 2',
      staged = true,
      committed = function(session)
        return session.raw_frames[2].origin == 'manual'
      end,
    },
  }) do
    local first = trace({ 'source.lua:1', 'source.lua:2' })
    local second = trace({ 'other.lua:1' })
    unwind.activate_session(first)
    local listener = unwind.on_event('session_changed', function(changed)
      if changed == first then
        unwind.activate_session(second)
      end
    end)
    vim.cmd(scenario.command)
    if scenario.staged then
      assert(state.current() == first and not scenario.committed(first))
      assert(sync(first))
    end
    unwind.off_event('session_changed', listener)
    assert(scenario.committed(first), scenario.command .. ': original mutation did not commit')
    assert(state.current() == second, scenario.command .. ': callback did not switch sessions')
    local rows = api.nvim_buf_get_lines(api.nvim_win_get_buf(assert(sidebar.get_sidebar_win())), 0, -1, false)
    assert(#rows == 1 and rows[1]:find('other.lua:1', 1, true), scenario.command .. ': painted the wrong session')
    assert(vim.fs.basename(api.nvim_buf_get_name(0)) == 'other.lua', scenario.command .. ': jumped in the wrong file')
  end
end

cases.filter = function()
  local session = trace({ 'source.lua:1', 'vendor/bundle/helper.lua:1', 'source.lua:1' })
  unwind.annotate(1)
  annotation.submit('First occurrence')
  unwind.annotate(3)
  annotation.submit('Second occurrence')
  assert(sync(session))
  local selected = session.raw_frames[3]
  vim.cmd.UnwindPrev()
  assert(session.frames[session.active_index] == selected)
  for _, expected in ipairs({ 2, 3 }) do
    vim.cmd.UnwindToggleFilter()
    assert(
      session.active_index == expected and session.frames[expected].uid == selected.uid,
      'Filter selected another occurrence of the same coordinate'
    )
    assert(session.frames[expected].note == 'Second occurrence')
  end
end

cases.index = function()
  local session = trace({ 'source.lua:1', 'source.lua:2' })
  local before = vim.deepcopy(session.raw_frames)
  for _, arg in ipairs({ 'typo', '2.9', '0', '-1', '4', '1e0' }) do
    vim.cmd('UnwindAdd ' .. arg)
    assert(vim.deep_equal(session.raw_frames, before), 'Invalid index mutated the trace: ' .. arg)
  end
  vim.cmd('UnwindAdd 3')
  vim.cmd.UnwindAdd()
  assert(vim.deep_equal(session.raw_frames, before), 'both additions stay staged until sync')
  assert(sync(session))
  assert(#session.raw_frames == 4 and session.raw_frames[2].origin == 'manual')
  assert(session.raw_frames[4].origin == 'manual')
end

cases.paste = function()
  local old = trace({ 'other.lua:1' })
  for _, name in ipairs({ 'UnwindFile', 'UnwindInput', 'UnwindFind', 'UnwindRuntimeRevision', 'UnwindLocation' }) do
    assert(not api.nvim_get_commands({ builtin = false })[name], name .. ' must stay retired')
  end
  assert(not unwind.set_runtime_revision and not unwind.show_location)
  vim.cmd.Unwind()
  local canceled = api.nvim_get_current_buf()
  api.nvim_buf_set_lines(canceled, 0, -1, false, { 'source.lua:3' })
  vim.cmd('normal q')
  assert(not api.nvim_buf_is_valid(canceled) and state.current() == old)

  vim.cmd.Unwind()
  local input = api.nvim_get_current_buf()
  assert(api.nvim_buf_get_name(input):find('unwind://input/', 1, true))
  local commands = api.nvim_buf_get_commands(input, {})
  assert(not commands.W and not commands.Write, 'the paste editor uses the standard write command')
  api.nvim_buf_set_lines(input, 0, -1, false, { 'source.lua:2' })
  vim.cmd.write()
  assert(vim.wait(1000, function()
    return state.current() and not api.nvim_buf_is_valid(input)
  end))
  assert(state.current().raw_frames[1].line == 2)
  vim.cmd.Unwind()
  local via_key = api.nvim_get_current_buf()
  api.nvim_buf_set_lines(via_key, 0, -1, false, { 'source.lua:3' })
  vim.cmd([[execute "normal \<C-s>"]])
  assert(vim.wait(1000, function()
    return not api.nvim_buf_is_valid(via_key)
  end))
  assert(state.current().raw_frames[1].line == 3)
end

cases.edit_draft = function(root)
  local session = trace({ 'source.lua:1', 'source.lua:2' })
  assert(sessions.save_working(session, 'Draft', state.ensure_sessions_loaded(root), root))
  sidebar.open(session)
  local win = assert(sidebar.get_sidebar_win())
  local source_win = api.nvim_get_current_win()
  api.nvim_win_set_cursor(source_win, { 3, 0 })
  assert(unwind.move_frame_in_session(session, 2, 1))
  local function edit_row(row, key)
    api.nvim_set_current_win(win)
    api.nvim_win_set_cursor(win, { row, 0 })
    vim.cmd('normal ' .. key)
  end
  edit_row(1, 'a')
  annotation.submit('Moved frame note')
  edit_row(1, 'e')
  edit_row(1, 'o')
  edit_row(2, 'a')
  annotation.submit('Draft addition note')
  api.nvim_win_set_cursor(source_win, { 2, 0 })
  edit_row(2, 'e')
  edit_row(2, 'O')
  assert(#session.raw_frames == 2 and not session.raw_frames[2].note)
  local saved = sessions.load(root)[1]
  assert(#saved.raw_frames == 2 and saved.raw_frames[2].line == 2)
  assert(sync(session))
  saved = sessions.load(root)[1]
  assert(#saved.raw_frames == 4)
  assert(saved.raw_frames[1].line == 3 and saved.raw_frames[1].note == 'Moved frame note')
  assert(saved.raw_frames[2].line == 2 and not saved.raw_frames[2].note)
  assert(saved.raw_frames[3].line == 2 and saved.raw_frames[3].note == 'Draft addition note')
  assert(saved.raw_frames[4].line == 1)
end

cases.saved_menu = function(root)
  local session = trace({ 'source.lua:1' })
  assert(sessions.save_working(session, 'Saved trace for menu', state.ensure_sessions_loaded(root), root))
  local function select_saved(name)
    local previous = api.nvim_get_current_buf()
    vim.cmd.UnwindMenu()
    assert(vim.wait(1000, function() return api.nvim_get_current_buf() ~= previous end))
    local selected
    for row, line in ipairs(api.nvim_buf_get_lines(0, 0, -1, false)) do
      if line:find('Saved Sessions', 1, true) then
        selected = true
      elseif selected and line:find(name, 1, true) then
        api.nvim_win_set_cursor(0, { row, 0 })
        return
      end
    end
    error('Saved session row missing: ' .. name)
  end
  select_saved('Saved trace for menu')
  vim.cmd('normal r')
  annotation.submit('Renamed through menu')
  assert(sessions.load(root)[1].name == 'Renamed through menu')
  select_saved('Renamed through menu')
  vim.cmd('normal d')
  assert(#sessions.load(root) == 0 and state.current() == nil)
end

cases.selector = function()
  trace({ 'source.lua:1' })
  local original_notify = vim.notify
  local published
  vim.notify = function(message)
    published = message:match('published at (.+)$') or published
  end
  for _, approve in ipairs({ false, true }) do
    vim.cmd.UnwindWalkthroughStart()
    local selector = api.nvim_get_current_buf()
    if approve then
      press('y')
      assert(published and vim.fn.filereadable(published .. '/snapshot.json') == 1)
    end
    press('q')
    assert(not api.nvim_buf_is_valid(selector), 'Closed external selector still holds a buffer')
  end
  assert(vim.fn.filereadable(published .. '/snapshot.json') == 1, 'Selector disposal closed an approved exchange')
  vim.ui.select = function(items, _, choose)
    choose(items[1])
  end
  vim.cmd.UnwindWalkthroughClose()
  assert(vim.fn.isdirectory(published) == 0)
  vim.notify = original_notify
end

cases.replacement = function()
  trace({ 'source.lua:1' })
  local original_system = vim.system
  local turn
  vim.system = function(argv, opts, complete)
    if argv[1] ~= 'codex' then
      return original_system(argv, opts, complete)
    end
    turn = { cwd = opts.cwd, complete = complete }
    return {
      kill = function()
        turn.cancelled = true
      end,
    }
  end
  vim.cmd('UnwindWalkthrough!')
  local old = api.nvim_get_current_buf()
  api.nvim_buf_set_lines(old, -2, -1, false, { 'Pending request' })
  press('y')
  assert(turn and vim.fn.isdirectory(turn.cwd) == 1)
  vim.cmd('noautocmd UnwindWalkthroughNew!')
  local fresh = api.nvim_get_current_buf()
  assert(fresh ~= old and not api.nvim_buf_is_valid(old))
  assert(turn.cancelled and vim.fn.isdirectory(turn.cwd) == 0)
  turn.complete({ code = 0, stdout = '{"type":"turn.completed"}' })
  local drained = false
  vim.schedule(function()
    drained = true
  end)
  assert(vim.wait(1000, function()
    return drained
  end))
  vim.cmd('UnwindWalkthrough!')
  assert(api.nvim_get_current_buf() == fresh)
  local text = table.concat(api.nvim_buf_get_lines(fresh, 0, -1, false), '\n')
  assert(not text:find('Pending request', 1, true))
  vim.system = original_system
end

cases.keymaps = function()
  local key = '<F8>'
  local function global_map()
    for _, map in ipairs(api.nvim_get_keymap('n')) do
      if map.lhs == key then
        return map
      end
    end
  end

  unwind.setup({ keymaps = { next = key } })
  assert(global_map().desc == 'Unwind: Next stack frame')
  vim.keymap.set('n', key, '<Nop>', { buffer = 0, desc = 'Local mapping' })
  unwind.setup({ keymaps = false })
  local shadowed = global_map()
  assert(vim.fn.maparg(key, 'n', false, true).desc == 'Local mapping')
  vim.keymap.del('n', key, { buffer = 0 })
  assert(not shadowed, 'buffer-local mapping hid the global mapping from teardown')

  unwind.setup({ keymaps = { next = key } })
  vim.keymap.set('n', key, '<Nop>', { desc = 'Replacement mapping' })
  unwind.setup({ keymaps = false })
  assert(global_map().desc == 'Replacement mapping')
  vim.keymap.del('n', key)

  unwind.setup({ keymaps = true })
  assert(unwind.config.keymaps.next == ']u')
  assert(vim.fn.maparg(']u', 'n', false, true).desc == 'Unwind: Next stack frame')
  unwind.setup({ keymaps = { next = false } })
  assert(vim.fn.maparg(']u', 'n') == '')
  unwind.setup({ keymaps = { next = true } })
  assert(vim.fn.maparg(']u', 'n', false, true).desc == 'Unwind: Next stack frame')
  unwind.setup({ keymaps = false })

  vim.g.mapleader = ','
  unwind.setup({ keymaps = true })
  vim.g.mapleader = ';'
  unwind.setup({ keymaps = false })
  assert(vim.fn.maparg(',w', 'n') == '', 'teardown should remove mappings made with the previous leader')
  vim.g.mapleader = nil

  vim.keymap.set('n', key, '<Nop>', { desc = 'Unwind: unrelated global mapping' })
  vim.keymap.set('n', key, '<Nop>', { buffer = 0 })
  unwind.setup({ keymaps = { next = key } })
  assert(global_map().desc == 'Unwind: unrelated global mapping')
  vim.keymap.del('n', key, { buffer = 0 })
  vim.keymap.del('n', key)

  local previous = unwind.config
  local notify = vim.notify
  local message
  vim.notify = function(text)
    message = text
  end
  local ok, err = pcall(unwind.setup, { picker_opts = true, picker = 'select' })
  vim.notify = notify
  assert(ok, err)
  assert(unwind.config == previous, 'invalid picker_opts should leave configuration intact')
  assert(message and message:find('picker_opts', 1, true), 'setup should explain the invalid option')
  for _, options in ipairs({
    { max_input_bytes = math.huge },
    { max_frames = 0.5 },
    { export = { fallback_context_lines = 0 / 0 } },
  }) do
    unwind.setup(options)
    assert(unwind.config == previous, 'invalid limits should leave configuration intact')
  end
  unwind.setup({ max_frames = 2.5 })
  assert(#assert(unwind.ingest('one.lua:1\ntwo.lua:2\nthree.lua:3')).raw_frames == 2)
end

local requested = vim.env.UNWIND_COMMAND_CASE
assert(not requested or cases[requested], 'Unknown UNWIND_COMMAND_CASE: ' .. tostring(requested))
local isolated = env.setup_isolated_env()
local checkout = vim.fn.getcwd()
local workflows = {
  'root', 'reentry', 'filter', 'index', 'paste', 'edit_draft', 'saved_menu', 'selector', 'replacement', 'keymaps',
}
for _, name in ipairs(workflows) do
  if not requested or requested == name then
    print('--> Command workflow: ' .. name)
    unwind.clear()
    state.reset()
    local root = vim.uv.fs_realpath(env.create_temp_dir('unwind_command_' .. name))
    project(root, 'return 1')
    vim.cmd.cd(root)
    cases[name](root)
  end
end
unwind.clear()
vim.cmd.cd(checkout)
isolated.cleanup()
env.cleanup_all()
