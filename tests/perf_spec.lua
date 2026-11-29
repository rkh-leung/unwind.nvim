-- tests/perf_spec.lua
-- Deterministic performance-regression assertions (call counts, cache behavior).
-- Does NOT assert wall-clock timing.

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

local cwd = vim.fs.normalize(vim.fn.getcwd())

print('--> [Perf Spec 1] Events: listener IDs remain unique after removals...')
do
  local events = require('unwind.events')
  events.clear_all()

  local received = {}
  local id1 = events.on('test_event', function(arg)
    table.insert(received, 'id1:' .. arg)
  end)
  local id2 = events.on('test_event', function(arg)
    table.insert(received, 'id2:' .. arg)
  end)

  assert_true(id1 ~= id2, 'id1 and id2 must be distinct')

  events.off('test_event', id1)

  local id3 = events.on('test_event', function(arg)
    table.insert(received, 'id3:' .. arg)
  end)
  assert_true(id2 ~= id3, 'id2 and id3 must have distinct IDs')
  assert_true(id1 ~= id3, 'id3 must not reuse old id1 directly in a way that collides')

  events.emit('test_event', 'hello')
  assert_eq(#received, 2, '2 listeners received event')
  assert_eq(received[1], 'id2:hello', 'id2 received event')
  assert_eq(received[2], 'id3:hello', 'id3 received event')

  events.clear_all()
end

print('--> [Perf Spec 2] Ruby resolver: repeated identical path resolution...')
do
  local ok_ruby, ruby_resolver = pcall(require, 'unwind.resolvers.ruby')
  if ok_ruby and ruby_resolver and ruby_resolver.resolve then
    local env_mod = require('unwind.resolvers.ruby.environment')
    local original_probe = env_mod.probe_ruby
    local probe_count = 0
    env_mod.probe_ruby = function(...)
      probe_count = probe_count + 1
      return original_probe(...)
    end

    local path = '/gems/rack-2.2.8/lib/rack.rb'
    for _ = 1, 100 do
      ruby_resolver.resolve(path, { root = cwd })
    end

    assert_true(probe_count <= 1, string.format('probe_ruby was called %d times, expected at most 1', probe_count))
    env_mod.probe_ruby = original_probe
  end
end

print('--> [Perf Spec 3] Ruby refresh: environment probe occurs at most once across 1000 frames...')
do
  local unwind = require('unwind')
  local sessions = require('unwind.sessions')
  local env_mod = require('unwind.resolvers.ruby.environment')
  local original_probe = env_mod.probe_ruby
  local probe_count = 0
  env_mod.probe_ruby = function(...)
    probe_count = probe_count + 1
    return original_probe(...)
  end

  local raw_frames = {}
  for i = 1, 1000 do
    local path = string.format('/gems/rack-2.2.8/lib/rack_%d.rb', i % 10)
    table.insert(raw_frames, { file = path, path = path, line = i, col = 1 })
  end

  local session = sessions.create({ root = cwd, transient = true, frames = raw_frames })
  unwind.state.active_session = session

  unwind.refresh_availability()

  assert_true(probe_count <= 1, string.format('Ruby refresh probed %d times, expected at most 1', probe_count))
  env_mod.probe_ruby = original_probe
  unwind.clear()
end

print('--> [Perf Spec 4] Transient mutation does not invoke vim.deepcopy...')
do
  local sessions = require('unwind.sessions')
  local orig_deepcopy = vim.deepcopy
  local deepcopy_called = 0
  vim.deepcopy = function(...)
    deepcopy_called = deepcopy_called + 1
    return orig_deepcopy(...)
  end

  local session = sessions.create({ root = cwd, transient = true, frames = { { file = 'a.py', line = 1 } } })
  sessions.add_frame(session, { file = 'b.py', line = 2 })
  sessions.update_frame(session, 1, { file = 'a2.py', line = 1 })
  sessions.move_frame(session, 1, 2)
  sessions.remove_frame(session, 2)

  assert_eq(deepcopy_called, 0, 'vim.deepcopy was not called during transient mutations')
  vim.deepcopy = orig_deepcopy
end

print('--> [Perf Spec 5] Collector: filter disabled does not allocate new frame table...')
do
  local collector = require('unwind.collector')
  local frames = { { file = 'a.py', line = 1 } }
  local res = collector.collect(frames, { root = cwd, filter_vendor = false })
  assert_true(res.frames == frames, 'frame table reused directly when filtering is disabled')
end

print('--> [Perf Spec 6] Frame actions use raw_index directly...')
do
  local unwind = require('unwind')
  local sessions = require('unwind.sessions')
  local raw_frames = {
    { file = 'a.py', line = 1 },
    { file = 'b.py', line = 2 },
  }
  local session = sessions.create({ root = cwd, transient = true, frames = raw_frames })
  unwind.activate_session(session)

  assert_eq(session.frames[1].raw_index, 1)
  assert_eq(session.frames[2].raw_index, 2)

  unwind.move_frame_in_session(session, 1, 2)
  assert_eq(session.raw_frames[1].line, 2)
  assert_eq(session.raw_frames[2].line, 1)

  unwind.clear()
end

print('--> [Perf Spec 7] Bulk resolution indexes exact loaded paths once per operation...')
do
  local parser = require('unwind.parser')
  local root = vim.fn.tempname()
  local exact = vim.api.nvim_create_buf(false, false)
  vim.api.nvim_buf_set_name(exact, root .. '/src/exact[1].js')
  local sibling = vim.api.nvim_create_buf(false, false)
  vim.api.nvim_buf_set_name(sibling, root .. '/elsewhere/other.js')
  local unloaded = vim.fn.bufadd(root .. '/src/unloaded.js')
  local trace = table.concat({
    '    at Handler.execute (src/exact[1].js:10:5)',
    '    at Handler.execute (src/other.js:10:5)',
    '    at Handler.execute (src/unloaded.js:10:5)',
  }, '\n')

  local list_bufs = vim.api.nvim_list_bufs
  local scans = 0
  vim.api.nvim_list_bufs = function()
    scans = scans + 1
    return list_bufs()
  end
  local frames = parser.parse(trace, { root = root })
  vim.api.nvim_list_bufs = list_bufs
  assert_eq(scans, 1, 'all missing paths share one loaded-buffer index')
  assert_true(frames[1].navigable, 'literal brackets in the loaded file name match')
  assert_eq(frames[1].resolved_path, root .. '/src/exact[1].js', 'loaded path resolves against the project')
  assert_eq(frames[2].navigable, false, 'an unrelated buffer with the same basename stays unavailable')
  assert_eq(frames[3].navigable, false, 'unloaded buffer is excluded')

  vim.api.nvim_buf_delete(exact, { force = true })
  assert_eq(parser.parse(trace, { root = root })[1].navigable, false, 'the next operation sees the closed buffer')
  vim.api.nvim_buf_delete(sibling, { force = true })
  vim.api.nvim_buf_delete(unloaded, { force = true })
end

print('--> Export indexes loaded buffers once even when extracting distinct sources')
do
  local env = require('tests.helpers.environment')
  local root = env.create_temp_dir('export_buffer_index_')
  local frames = {}
  for index = 1, 8 do
    local path = root .. '/step_' .. index .. '.lua'
    assert_eq(vim.fn.writefile({ 'local function step()', '  return ' .. index, 'end' }, path), 0)
    frames[index] = { file = path, line = 2 }
  end
  vim.cmd.edit(vim.fn.fnameescape(frames[8].file))
  local source_buf = vim.api.nvim_get_current_buf()
  vim.api.nvim_buf_set_lines(source_buf, 1, 2, false, { '  return 99' })
  local list = vim.api.nvim_list_bufs
  local scans = 0
  vim.api.nvim_list_bufs = function()
    scans = scans + 1
    return list()
  end
  local ok, report = pcall(require('unwind.export').build, { root = root, raw_frames = frames })
  vim.api.nvim_list_bufs = list
  assert_true(ok, report)
  assert_eq(scans, 2, 'one provenance scan and one extraction scan')
  assert_true(table.concat(report.lines, '\n'):find('return 99', 1, true), 'export keeps unsaved source')
  vim.api.nvim_buf_delete(source_buf, { force = true })
  env.cleanup_all()
end

print('--> Ruby refresh waits without applying stale requests or probing twice')
do
  local environment = require('tests.helpers.environment')
  local isolated = environment.setup_isolated_env()
  local root = environment.create_temp_dir('async_ruby_refresh_')
  local unwind = require('unwind')
  local state = require('unwind.state')
  local sessions = require('unwind.sessions')
  local ruby = require('unwind.resolvers.ruby.environment')
  local detect, probe, system = ruby.detect_ruby_executable, ruby.probe_ruby, vim.system
  ruby.detect_ruby_executable = function()
    return { manager = 'test', ruby_bin = vim.v.progpath }
  end
  ruby.probe_ruby = function()
    error('the command must use the asynchronous environment')
  end
  local submitted, stopped = {}, 0
  vim.system = function(argv, opts, on_exit)
    if argv[2] ~= '-rrubygems' then
      return system(argv, opts, on_exit)
    end
    assert_true(on_exit ~= nil)
    table.insert(submitted, on_exit)
    return {
      kill = function()
        stopped = stopped + 1
      end,
    }
  end

  local file = '/gems/rack-2.2.8/lib/rack.rb'
  local gems = root .. '/gems'
  local installed = gems .. '/gems/rack-2.2.8/lib/rack.rb'
  vim.fn.mkdir(vim.fs.dirname(installed), 'p')
  assert_eq(vim.fn.writefile({ 'valued source' }, installed), 0)
  local session = sessions.create({ root = root, frames = { { file = file, line = 1, navigable = false } } })
  state.set_current(session)
  vim.cmd.runtime('plugin/unwind.lua')

  vim.cmd.UnwindRefresh()
  vim.cmd.UnwindRefresh()
  assert_eq(#submitted, 2)
  assert_eq(stopped, 1)
  assert_eq(#session.frames, 0)
  submitted[1]({ code = 0, stdout = vim.json.encode({ gem_paths = { gems } }) })
  local next_turn = false
  vim.schedule(function()
    next_turn = true
  end)
  assert_true(vim.wait(1000, function()
    return next_turn
  end))
  assert_eq(#session.frames, 0, 'superseded completion cannot refresh the session')
  submitted[2]({ code = 0, stdout = vim.json.encode({ gem_paths = { gems } }) })
  assert_true(vim.wait(1000, function()
    return #session.frames == 1
  end))
  assert_eq(session.frames[1].resolved_path, installed)
  assert_eq(session.frames[1].navigable, true)

  vim.cmd.UnwindRefresh()
  state.set_current(sessions.create({ root = root }))
  submitted[3]({ code = 1 })
  next_turn = false
  vim.schedule(function()
    next_turn = true
  end)
  assert_true(vim.wait(1000, function()
    return next_turn
  end))
  assert_eq(session.frames[1].navigable, true, 'a switched-away session must not be updated')

  ruby.detect_ruby_executable, ruby.probe_ruby, vim.system = detect, probe, system
  unwind.clear()
  state.reset()
  isolated.cleanup()
  environment.cleanup_all()
end

print('--> Large imports reuse the Git capture and never apply to a different view')
do
  local environment = require('tests.helpers.environment')
  local root = assert((vim.uv or vim.loop).fs_realpath(environment.create_temp_dir('interactive_import_')))
  local original_cwd = vim.fn.getcwd()
  vim.opt.runtimepath:prepend(original_cwd)
  vim.cmd.cd(vim.fn.fnameescape(root))
  vim.fn.mkdir(root .. '/.git', 'p')
  assert_eq(vim.fn.writefile({ 'first line' }, root .. '/source.txt'), 0)
  local trace_path = root .. '/trace.txt'
  assert_eq(vim.fn.writefile(vim.fn['repeat']({ 'source.txt:1' }, 32), trace_path), 0)

  local unwind, state = require('unwind'), require('unwind.state')
  local old_system, submitted = vim.system, {}
  vim.system = function(argv, opts, callback)
    if argv[1] ~= 'git' then
      return old_system(argv, opts, callback)
    end
    assert_true(callback ~= nil, 'a large import should start Git without waiting')
    table.insert(submitted, callback)
    return { kill = function() end }
  end
  local sha = string.rep('b', 40)
  local result = { code = 0, stdout = root .. '\n' .. sha .. '\nrefs/heads/main\n' }
  local original = vim.api.nvim_get_current_buf()
  vim.cmd.UnwindFile(trace_path)
  assert_true(vim.wait(1000, function()
    return #submitted == 1
  end))
  assert_eq(state.current(), nil, 'no import is visible while Git is outstanding')
  local replacement = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_set_current_buf(replacement)
  submitted[1](result)
  local next_turn = false
  vim.schedule(function()
    next_turn = true
  end)
  assert_true(vim.wait(1000, function()
    return next_turn
  end))
  assert_eq(state.current(), nil, 'the stale result cannot take over another buffer')

  vim.api.nvim_set_current_buf(original)
  vim.cmd.UnwindFile(trace_path)
  assert_true(vim.wait(1000, function()
    return #submitted == 2
  end))
  submitted[2](result)
  assert_true(vim.wait(1000, function()
    return state.current() and state.current().frames[1] ~= nil
  end))
  assert_eq(#state.current().frames, 32)
  assert_eq(state.current().checkout_revisions[root].sha, sha)
  assert_eq(#submitted, 2, 'activation reuses capture instead of issuing another Git command')

  vim.system = old_system
  unwind.clear()
  state.reset()
  vim.cmd.cd(vim.fn.fnameescape(original_cwd))
  environment.cleanup_all()
end

print('--> A sliced export cancels if a captured source buffer changes and releases scratch buffers')
do
  local env = require('tests.helpers.environment')
  local root = env.create_temp_dir('sliced_export_')
  local source = root .. '/step.lua'
  local other = root .. '/other.lua'
  assert_eq(vim.fn.writefile({ 'local function step()', '  return 1', 'end' }, source), 0)
  assert_eq(vim.fn.writefile({ 'local function step()', '  return 2', 'end' }, other), 0)
  vim.cmd.edit(vim.fn.fnameescape(source))
  local source_buf = vim.api.nvim_get_current_buf()
  local sessions = require('unwind.sessions')
  local state = require('unwind.state')
  local unwind = require('unwind')
  local extract = require('unwind.source_extract')
  local original_extract = extract.extract
  local frames = { { file = other, line = 2 } }
  for index = 2, 40 do
    frames[index] = { file = source, line = 2 }
  end
  local session = sessions.create({ root = root, frames = frames })
  state.set_current(session)
  local known = {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    known[buf] = true
  end

  local changed, cancelled = false, false
  local notify = vim.notify
  vim.notify = function(message, ...)
    if message:find('Export skipped', 1, true) then
      cancelled = true
    end
    return notify(message, ...)
  end
  extract.extract = function(file, ...)
    local result, err = original_extract(file, ...)
    if file == (vim.uv or vim.loop).fs_realpath(source) and not changed then
      changed = true
      vim.schedule(function()
        vim.api.nvim_buf_set_lines(source_buf, 1, 2, false, { '  return 99' })
      end)
      -- Ensure a checkpoint occurs before the report can complete.
      local uv = vim.uv or vim.loop
      local deadline = uv.hrtime() + 9 * 1000 * 1000
      repeat
      until uv.hrtime() >= deadline
    end
    return result, err
  end
  vim.cmd.UnwindExport('full')
  assert_true(vim.wait(5000, function()
    return cancelled
  end))
  extract.extract, vim.notify = original_extract, notify
  assert_eq(vim.api.nvim_get_current_buf(), source_buf)
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    assert_true(known[buf], 'cancelled report must not leave a scratch buffer')
  end

  vim.cmd.UnwindExport('full')
  assert_true(vim.wait(5000, function()
    return vim.api.nvim_get_current_buf() ~= source_buf
  end))
  local report = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n')
  assert_true(report:find('Frames included: 40', 1, true))
  vim.api.nvim_buf_delete(0, { force = true })
  vim.api.nvim_buf_delete(source_buf, { force = true })
  unwind.clear()
  state.reset()
  env.cleanup_all()
end

print('--> Sliced refresh publishes together and rejects a file changed during review')
do
  local env = require('tests.helpers.environment')
  local root = env.create_temp_dir('sliced_refresh_')
  local uv = vim.uv or vim.loop
  local source = assert(uv.fs_realpath(root)) .. '/review.lua'
  local text = { 'local function review()', '  return 1', 'end' }
  assert_eq(vim.fn.writefile(text, source), 0)

  local unwind = require('unwind')
  local state = require('unwind.state')
  local sessions = require('unwind.sessions')
  local revisions = require('unwind.revisions')
  local frames = {}
  for index = 1, 40 do
    frames[index] = { file = source, line = 2 }
  end
  local active = sessions.create({ root = root, frames = frames })
  state.set_current(active)
  unwind.rebuild_derived(active)
  revisions.refresh(active)
  local original = active.raw_frames[1]
  local old_status = original.location_status
  assert_true(old_status and not old_status.stale and not old_status.line)
  assert_eq(vim.fn.writefile({ '-- shift', unpack(text) }, source), 0)

  local check, notify = revisions.check, vim.notify
  local reviewed, changed, aborted = false, false, false
  vim.notify = function(message, ...)
    if message:find('Refresh skipped because', 1, true) then
      aborted = true
    end
    return notify(message, ...)
  end
  revisions.check = function(session, frame, ctx)
    local status = check(session, frame, ctx)
    if session ~= active and not reviewed then
      reviewed = true
      vim.schedule(function()
        assert_eq(original.location_status, old_status, 'review has not published partial results')
        assert_eq(vim.fn.writefile({ '-- shift', 'local function review()', '  return 999', 'end' }, source), 0)
        changed = true
        active.active_index = 2
      end)
      local deadline = uv.hrtime() + 7 * 1000 * 1000
      repeat
      until uv.hrtime() >= deadline
    end
    return status
  end

  vim.cmd.UnwindRefresh()
  assert_true(vim.wait(5000, function()
    return aborted
  end))
  revisions.check, vim.notify = check, notify
  assert_true(changed)
  assert_eq(original.location_status, old_status, 'stale review does not update any live frame')

  vim.cmd.UnwindRefresh()
  assert_true(vim.wait(5000, function()
    return original.location_status ~= old_status
  end))
  assert_eq(active.raw_frames[1], original, 'refresh preserves live frame identity')
  assert_eq(active.frames[1], original)
  assert_eq(active.active_index, 2, 'refresh keeps a selection made during review')
  assert_true(original.location_status.stale)
  assert_true(active.raw_frames[40].location_status.stale, 'last status arrives with the first')
  unwind.clear()
  state.reset()
  env.cleanup_all()
end

print('--> Sliced refresh persists newly resolved provenance only on successful commit')
do
  local env = require('tests.helpers.environment')
  local isolated = env.setup_isolated_env()
  local root = env.create_temp_dir('pending_refresh_')
  local path = root .. '/pending.txt'
  local unwind = require('unwind')
  local state = require('unwind.state')
  local sessions = require('unwind.sessions')
  local persistence = require('unwind.persistence')
  local frames = {}
  for index = 1, 40 do
    frames[index] = { file = path, line = 1, navigable = false }
  end
  local active = sessions.create({ root = root, frames = frames })
  assert_true(sessions.save_working(active, 'Pending', state.ensure_sessions_loaded(root), root))
  state.set_current(active)
  unwind.rebuild_derived(active)
  assert_true(active.raw_frames[1].checkout_pending)
  assert_eq(vim.fn.writefile({ 'available now' }, path), 0)

  local save, notify = persistence.save, vim.notify
  local failed = false
  persistence.save = function()
    return false
  end
  vim.notify = function(message, ...)
    if message:find('Failed to save newly resolved', 1, true) then
      failed = true
    end
    return notify(message, ...)
  end
  vim.cmd.UnwindRefresh()
  assert_true(vim.wait(5000, function()
    return failed
  end))
  persistence.save, vim.notify = save, notify
  assert_true(active.raw_frames[1].checkout_pending)
  assert_eq(active.raw_frames[1].source_anchor, nil)
  assert_eq(active.raw_frames[1].location_status, nil)
  assert_true(sessions.load(root)[1].raw_frames[40].checkout_pending)

  vim.cmd.UnwindRefresh()
  assert_true(vim.wait(5000, function()
    return active.raw_frames[40].source_anchor ~= nil
  end))
  local saved = sessions.load(root)[1]
  assert_eq(saved.raw_frames[1].source_anchor, vim.fn.sha256('available now'))
  assert_eq(saved.raw_frames[40].checkout_pending, nil)
  unwind.clear()
  state.reset()
  isolated.cleanup()
  env.cleanup_all()
end

print('All deterministic perf spec tests PASSED successfully!')
