local env = require('tests.helpers.environment')
local seeded = require('tests.helpers.seeded')
local api = vim.api
local unwind = require('unwind')
local state = require('unwind.state')
local sessions = require('unwind.sessions')
local trace = require('unwind.buffer')
local persistence = require('unwind.persistence')
local checkout = vim.fn.getcwd()
local isolated = env.setup_isolated_env()
local operations = { 'insert', 'duplicate', 'delete', 'move' }
local exercised = {}

local function location(frame)
  return ('%s:%d'):format(frame.file, frame.line)
end

local function split_locations(frames, filtered)
  local visible, hidden = {}, {}
  for _, frame in ipairs(frames) do
    local rows = filtered and frame.file:find('^node_modules/') and hidden or visible
    rows[#rows + 1] = location(frame)
  end
  return visible, hidden
end

local function equal(actual, expected, label)
  assert(vim.deep_equal(actual, expected), label .. ': ' .. vim.inspect({ actual = actual, expected = expected }))
end

local function edit(buf, draft, draw)
  local action = operations[draw(#operations)]
  if #draft == 0 or (#draft < 2 and action == 'move') then
    action = 'insert'
  end
  exercised[action] = (exercised[action] or 0) + 1
  if action == 'insert' then
    local index = draw(#draft + 1)
    local value = ('source.lua:%d'):format(draw(24))
    local last = #draft == 0 and 1 or index - 1
    api.nvim_buf_set_lines(buf, index - 1, last, false, { value })
    table.insert(draft, index, value)
    return ('insert %s at %d'):format(value, index)
  end

  local index = draw(#draft)
  api.nvim_win_set_cursor(0, { index, 0 })
  if action == 'duplicate' then
    vim.cmd.normal({ args = { 'yyp' }, bang = true })
    table.insert(draft, index + 1, draft[index])
  elseif action == 'delete' then
    vim.cmd.normal({ args = { 'dd' }, bang = true })
    table.remove(draft, index)
  else
    local target = draw(#draft - 1)
    if target >= index then
      target = target + 1
    end
    vim.cmd.move({ args = { tostring(target < index and target - 1 or target) } })
    table.insert(draft, target, table.remove(draft, index))
    return ('move %d to %d'):format(index, target)
  end
  return ('%s %d'):format(action, index)
end

local function verify(session, disk, expected, hidden, filtered, buf)
  equal(vim.tbl_map(location, session.frames), expected, 'live visible order')
  local visible, live_hidden = split_locations(session.raw_frames, filtered)
  equal(visible, expected, 'committed order')
  equal(live_hidden, hidden, 'hidden occurrences')
  assert(disk.filter_enabled == filtered, 'saved filter changed')
  equal(vim.tbl_map(location, disk.raw_frames), vim.tbl_map(location, session.raw_frames), 'saved order')

  local uids = {}
  for _, frame in ipairs(session.raw_frames) do
    assert(frame.uid and not uids[frame.uid], 'missing or reused occurrence ID')
    uids[frame.uid] = true
  end
  local rows = api.nvim_buf_get_lines(buf, 0, -1, false)
  if #expected == 0 then
    equal(rows, { '' }, 'empty trace placeholder')
  else
    assert(#rows == #expected, 'sidebar count disagrees with committed projection')
  end
  for index, frame in ipairs(session.frames) do
    assert(session.raw_frames[frame.raw_index] == frame, 'invalid raw index')
    assert(vim.tbl_contains(session.files[frame.file_index].frames, frame), 'invalid file grouping')
    assert(rows[index]:match('^%^' .. frame.uid .. ' '), 'sidebar row refers to a different occurrence')
  end
  local active = session.frames[session.active_index]
  assert((active ~= nil) == (#expected > 0), 'invalid active index')
  assert(session.active_file_index == (active and active.file_index or 0), 'invalid active file index')
end

local function simulate(seed, filtered)
  local root = assert(vim.uv.fs_realpath(env.create_temp_dir('trace_simulation_')))
  vim.cmd.cd(vim.fn.fnameescape(root))
  vim.fn.mkdir('node_modules', 'p')
  assert(vim.fn.writefile({ 'return 1', 'return 2' }, 'node_modules/vendor.lua') == 0)
  assert(vim.fn.writefile(vim.fn['repeat']({ 'return 1' }, 24), 'source.lua') == 0)
  unwind.setup({ keymaps = false, confirm_sync = false, filter_out_of_project = filtered })
  local session = assert(unwind.ingest(table.concat({
    'source.lua:1',
    'node_modules/vendor.lua:2',
    'source.lua:2',
    'node_modules/vendor.lua:1',
    'source.lua:1',
  }, '\n')))
  assert(sessions.save_working(session, 'Simulation', state.ensure_sessions_loaded(root), root))
  vim.cmd.UnwindBuffer()
  local buf = assert(trace.get())
  local expected, hidden = split_locations(session.raw_frames, filtered)
  local draw = seeded(seed)
  for round = 1, 24 do
    local history = {}
    local ok, err = xpcall(function()
      local path = persistence.storage_path(root)
      local before = vim.fn.readfile(path)
      local draft = vim.deepcopy(expected)
      for _ = 1, draw(5) do
        history[#history + 1] = edit(buf, draft, draw)
      end
      assert(trace.has_staged_edits(session), 'edited rows should be staged')
      equal(vim.tbl_map(location, session.frames), expected, 'staging changed the live trace')
      equal(vim.fn.readfile(path), before, 'staging wrote to disk')

      if draw(4) == 1 then
        history[#history + 1] = 'discard'
        exercised.discard = (exercised.discard or 0) + 1
        local discard = vim.fn.maparg('<BS>', 'n', false, true)
        assert(discard.callback)()
        equal(vim.fn.readfile(path), before, 'discard wrote to disk')
      else
        if round % 6 == 0 and not vim.deep_equal(draft, expected) then
          history[#history + 1] = 'failed save'
          exercised.retry = (exercised.retry or 0) + 1
          local save = persistence.save
          local attempted = false
          rawset(persistence, 'save', function()
            attempted = true
            return false, 'simulated write failure'
          end)
          local wrote, failure = pcall(vim.cmd.write)
          rawset(persistence, 'save', save)
          assert(wrote, failure)
          assert(attempted and trace.has_staged_edits(session), 'failed write lost the staged rows')
          equal(vim.tbl_map(location, session.frames), expected, 'failed write changed the live trace')
          equal(vim.fn.readfile(path), before, 'failed write changed the stored trace')
        end
        history[#history + 1] = 'sync'
        exercised.sync = (exercised.sync or 0) + 1
        vim.cmd.write()
        expected = draft
      end
      assert(not trace.has_staged_edits(session), 'draft remains after sync or discard')
      verify(session, assert(sessions.load(root)[1]), expected, hidden, filtered, buf)
    end, debug.traceback)
    assert(
      ok,
      ('seed %d round %d (filter %s)\n%s\n%s'):format(
        seed,
        round,
        tostring(filtered),
        table.concat(history, ', '),
        tostring(err)
      )
    )
  end
  unwind.clear()
  state.reset()
  vim.cmd.enew()
  vim.cmd.cd(vim.fn.fnameescape(checkout))
end

vim.cmd.runtime('plugin/unwind.lua')
local notify = vim.notify
rawset(vim, 'notify', function(message, level, opts)
  if level and level >= vim.log.levels.WARN and not message:find('simulated write failure', 1, true) then
    notify(message, level, opts)
  end
end)
local ok, err = xpcall(function()
  for index, seed in ipairs({ 611, 3911, 7211, 19681 }) do
    simulate(seed, index % 2 == 0)
  end
  for _, action in ipairs({ 'insert', 'duplicate', 'delete', 'move', 'discard', 'sync', 'retry' }) do
    assert(exercised[action] and exercised[action] > 0, 'simulation missed ' .. action)
  end
end, debug.traceback)
rawset(vim, 'notify', notify)
vim.cmd.cd(vim.fn.fnameescape(checkout))
isolated.cleanup()
env.cleanup_all()
assert(ok, err)
print('Trace edit simulation passed for 96 edit batches')
