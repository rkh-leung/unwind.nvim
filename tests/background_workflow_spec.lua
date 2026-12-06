local env = require('tests.helpers.environment')
local isolated = env.setup_isolated_env()
local api = vim.api
local unwind = require('unwind')
local state = require('unwind.state')
local sessions = require('unwind.sessions')
local revisions = require('unwind.revisions')
local export = require('unwind.export')
local compare = require('unwind.compare')
local events = require('unwind.events')

local cwd = vim.fn.getcwd()
vim.opt.runtimepath:prepend(cwd)
vim.cmd.runtime('plugin/unwind.lua')
unwind.setup({ keymaps = false })
local failures = {}
local messages = {}

local function notified(fragment)
  for _, message in ipairs(messages) do
    if message:find(fragment, 1, true) then
      return true
    end
  end
end

local function workflow(name, run)
  local root = assert(vim.uv.fs_realpath(env.create_temp_dir('background_')))
  local notify, prefetch, build_export, build_compare = vim.notify, revisions.prefetch, export.build, compare.build
  vim.notify = function(message)
    messages[#messages + 1] = message
  end
  vim.cmd.cd(vim.fn.fnameescape(root))
  vim.cmd.enew()
  local ok, err = xpcall(function()
    run(root)
  end, debug.traceback)
  if not ok then
    failures[#failures + 1] = name .. '\n' .. err
  end
  unwind.clear()
  state.reset()
  events.clear_all()
  vim.notify, revisions.prefetch, export.build, compare.build = notify, prefetch, build_export, build_compare
  messages = {}
end

local function large_active(root, path)
  local records = {}
  for index = 1, 36 do
    records[index] = { file = path or 'source.lua', line = 2 }
  end
  local session = sessions.create({ root = root, frames = records })
  state.set_current(session)
  unwind.rebuild_derived(session)
  return session
end

local function delayed_git()
  local callback
  revisions.prefetch = function(_, done)
    callback = done
    return function() end
  end
  return function()
    assert(callback, 'expected the request to be waiting on Git')
    callback()
  end
end

local function wait(predicate)
  assert(vim.wait(3000, predicate, 5), 'background operation did not finish')
end

local function export_finished(buf)
  return notified('Export skipped') or api.nvim_get_current_buf() ~= buf
end

workflow('import checks the originating working directory after Git prefetch', function()
  local finish_git = delayed_git()
  local buf = api.nvim_get_current_buf()
  unwind.ingest(string.rep('source.lua:2\n', 36), true)
  local other = env.create_temp_dir('different_project_')
  vim.cmd.cd(vim.fn.fnameescape(other))
  finish_git()
  wait(function()
    return state.current() or notified('Import skipped')
  end)
  assert(state.current() == nil and api.nvim_get_current_buf() == buf, 'import took over from the previous project')
end)

workflow('a creation listener can supersede a pending import before activation', function()
  local finish_git = delayed_git()
  local newer
  events.on('session_created', function(session)
    if #session.raw_frames == 36 then
      newer = unwind.ingest('newer.lua:1')
    end
  end)
  unwind.ingest(string.rep('original.lua:2\n', 36), true)
  finish_git()
  wait(function()
    return newer ~= nil
  end)
  assert(state.current() == newer, 'the superseded import activated after its creation listener')
end)

workflow('a creation listener can supersede a small file import', function(root)
  local file = root .. '/trace.txt'
  assert(vim.fn.writefile({ 'original.lua:1' }, file) == 0)
  local newer
  unwind.on_event('session_created', function(session)
    if session.raw_frames[1].file == 'original.lua' then
      newer = unwind.ingest('newer.lua:1')
    end
  end)
  assert(unwind.ingest_file(file, true) == nil)
  assert(newer and state.current() == newer)
end)

workflow('interactive export can publish a report for an inactive session', function(root)
  local session = large_active(root)
  local origin = unwind.ingest('another.lua:1')
  local buf = api.nvim_get_current_buf()
  local finish_git = delayed_git()
  assert(unwind.export(session, nil, true) == nil)
  finish_git()
  wait(function()
    return export_finished(buf)
  end)
  assert(api.nvim_get_current_buf() ~= buf and vim.bo.filetype == 'markdown')
  assert(state.current() == origin)
end)

workflow('visible queries use the saved filter before a trace has been opened', function(root)
  local records = { { file = 'source.lua', line = 1 } }
  for index = 2, 36 do
    records[index] = { file = 'node_modules/vendor.lua', line = 1 }
  end
  local session = sessions.create({ root = root, frames = records, filter_enabled = true })
  assert(sessions.save_working(session, 'Filtered trace', state.ensure_sessions_loaded(root), root))
  local loaded = assert(sessions.load(root)[1])
  local items = unwind.get_frames({ session = loaded })
  assert(#items == 1 and items[1].session == loaded and items[1].frame == loaded.raw_frames[1])
  assert(#unwind.get_frames({ session = loaded, all = true }) == 36)

  local origin = api.nvim_get_current_buf()
  local report = assert(unwind.export(loaded, { scope = 'visible' }))
  local get_text = function(buf)
    return table.concat(api.nvim_buf_get_lines(buf, 0, -1, false), '\n')
  end
  assert(get_text(report):find('Frames included: 1\n', 1, true))
  api.nvim_set_current_buf(origin)
  local finish_git = delayed_git()
  unwind.export(loaded, { scope = 'visible' }, true)
  finish_git()
  wait(function()
    return export_finished(origin)
  end)
  assert(get_text(api.nvim_get_current_buf()):find('Frames included: 1\n', 1, true))
  assert(state.current() == nil and #loaded.frames == 0 and loaded.raw_frames[1].raw_index == nil)
end)

workflow('interactive visible export uses the current sidebar for the active saved trace', function(root)
  assert(vim.fn.writefile({ '-- source', 'return 1' }, root .. '/source.lua') == 0)
  local session = large_active(root)
  assert(sessions.save_working(session, 'Active trace', state.ensure_sessions_loaded(root), root))
  unwind.toggle_filter()
  assert(session.filter_enabled and #session.frames == 36)
  local ignore_patterns = unwind.config.ignore_patterns
  unwind.setup({ ignore_patterns = { 'source%.lua$' } })

  local finish_git = delayed_git()
  local origin = api.nvim_get_current_buf()
  assert(unwind.export(session, { scope = 'visible' }, true) == nil)
  finish_git()
  wait(function()
    return export_finished(origin)
  end)
  local contents = table.concat(api.nvim_buf_get_lines(0, 0, -1, false), '\n')
  unwind.setup({ ignore_patterns = ignore_patterns })
  assert(contents:find('Frames included: 36\n', 1, true), contents)
end)

workflow('clearing a request cancels its probe and ignores a late callback', function()
  local finish_git, cancelled
  revisions.prefetch = function(_, callback)
    finish_git = callback
    return function()
      cancelled = true
    end
  end
  local created = false
  events.on('session_created', function()
    created = true
  end)
  unwind.ingest(string.rep('source.lua:2\n', 36), true)
  vim.cmd.UnwindClear()
  assert(cancelled)
  finish_git()
  local drained = false
  vim.schedule(function()
    drained = true
  end)
  wait(function()
    return drained
  end)
  assert(not created and not state.current(), 'the cancelled import published from its late callback')
end)

workflow('refresh rejects a committed session change while still waiting on Git', function(root)
  local session = large_active(root)
  local projection = session.files
  local finish_git = delayed_git()
  vim.cmd.UnwindRefresh()
  assert(sessions.set_note(session, 'A newer committed note'))
  finish_git()
  wait(function()
    return session.files ~= projection or notified('Refresh skipped')
  end)
  assert(session.files == projection, 'refresh published after its session revision changed')
end)

workflow('export rejects a change to an on-disk source it already reviewed', function(root)
  local file = root .. '/source.lua'
  assert(vim.fn.writefile({ 'local function step()', '  return 1', 'end' }, file) == 0)
  large_active(root, file)
  local origin = api.nvim_get_current_buf()
  local extract = require('unwind.source_extract')
  local original = extract.extract
  local changed = false
  local ok, err = xpcall(function()
    extract.extract = function(path, ...)
      local result, failure = original(path, ...)
      if not changed then
        changed = true
        vim.schedule(function()
          assert(vim.fn.writefile({ 'local function step()', '  return 2026', 'end' }, file) == 0)
        end)
        coroutine.yield()
      end
      return result, failure
    end
    vim.cmd.UnwindExport('full')
    wait(function()
      return export_finished(origin)
    end)
    assert(changed and api.nvim_get_current_buf() == origin, 'export published stale disk source')
  end, debug.traceback)
  extract.extract = original
  assert(ok, err)
end)

workflow('export rejects a committed trace edit in the same view', function(root)
  local session = large_active(root)
  local origin = api.nvim_get_current_buf()
  local build = export.build
  export.build = function(...)
    vim.schedule(function()
      assert(sessions.set_note(session, 'Committed while building'))
    end)
    coroutine.yield()
    return build(...)
  end
  vim.cmd.UnwindExport('full')
  wait(function()
    return export_finished(origin)
  end)
  assert(session.note == 'Committed while building')
  assert(api.nvim_get_current_buf() == origin, 'export replaced the view with a report from the old trace')
end)

workflow('comparison publishes the pair selected at dispatch even when callers edit their tables', function(root)
  local left = { name = 'Chosen baseline', root = root, raw_frames = { { file = 'same.lua', line = 1 } } }
  local right = { name = 'Chosen comparison', root = root, raw_frames = { { file = 'same.lua', line = 1 } } }
  local build = compare.build
  compare.build = function(...)
    vim.schedule(function()
      left.name = 'Edited baseline'
      left.raw_frames[1].line = 99
    end)
    coroutine.yield()
    return build(...)
  end
  local buf = assert(compare.open(left, right))
  wait(function()
    return api.nvim_buf_get_lines(buf, 0, 1, false)[1] == 'Saved trace comparison'
  end)
  local report = table.concat(api.nvim_buf_get_lines(buf, 0, -1, false), '\n')
  vim.cmd.close()
  assert(report:find('Chosen baseline', 1, true) and report:find('No differences', 1, true))
end)

vim.cmd.cd(vim.fn.fnameescape(cwd))
isolated.cleanup()
env.cleanup_all()
assert(#failures == 0, table.concat(failures, '\n\n'))
