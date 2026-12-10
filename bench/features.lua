-- Benchmarks for saved trace features. The runner supplies isolated XDG and temporary directories.
local timing = dofile('bench/timing.lua')
local measure = timing.measure
local env = require('tests.helpers.environment')
local uv = vim.uv or vim.loop
local api = vim.api
local sessions = require('unwind.sessions')
local state = require('unwind.state')
local revisions = require('unwind.revisions')
local compare = require('unwind.compare')
local export = require('unwind.export')
local unwind = require('unwind')

local original_dir = vim.fn.getcwd()
vim.opt.runtimepath:prepend(original_dir)
vim.cmd.runtime('plugin/unwind.lua')
local parser_ok, lua_parser = pcall(vim.treesitter.get_string_parser, 'return 1', 'lua')
print(string.format('Neovim %s · %s', tostring(vim.version()), jit and jit.version or _VERSION))

local function directory(label)
  local path = env.create_temp_dir(label)
  return uv.fs_realpath(path) or path
end

local function write(path, lines)
  vim.fn.mkdir(vim.fs.dirname(path), 'p')
  assert(vim.fn.writefile(lines, path) == 0)
end

local function git(root, ...)
  local command = {
    'git',
    '-C',
    root,
    '-c',
    'core.autocrlf=false',
    '-c',
    'commit.gpgsign=false',
    '-c',
    'user.name=Unwind Bench',
    '-c',
    'user.email=bench@example.invalid',
  }
  vim.list_extend(command, { ... })
  local result = vim.system(command, { text = true, timeout = 10000 }):wait()
  assert(result.code == 0, result.stderr)
  return vim.trim(result.stdout)
end

local function workload(name, run, check, prepare, cleanup, observe)
  measure(
    name,
    run,
    { samples = 9, warmup = 1, check = check, prepare = prepare, cleanup = cleanup, observe = observe }
  )
end

local function note_workloads()
  local root = directory('note_')
  local frames = {}
  for i = 1, 1000 do
    frames[i] = { file = 'app.lua', line = i, method = 'step' }
  end
  local active = sessions.create({ name = 'Investigation', root = root, frames = frames })
  local companion = sessions.create({ name = 'Baseline', root = root, frames = frames })
  local saved = { active, companion }
  local note_a = '## Expected behavior\n\nFinish the request.\n\n```lua\nreturn true\n```'
  local note_b = '## Observed behavior\n\nRetry the request.\n\n```lua\nreturn false\n```'
  active.note = note_a
  assert(sessions.save(root, saved))

  measure('Edit session note and persist two 1000-frame sessions', function(note)
    return sessions.set_note(active, note, saved)
  end, {
    prepare = function()
      return active.note == note_a and note_b or note_a
    end,
    check = function(ok, err, note)
      assert(ok and active.note == note, err)
      assert(sessions.load(root)[1].note == note, 'the edited note must reach disk')
    end,
  })

  measure('Reload two saved 1000-frame sessions with note', function()
    return sessions.load(root)
  end, {
    check = function(loaded)
      assert(#loaded == 2 and #loaded[1].raw_frames == 1000 and #loaded[2].raw_frames == 1000)
      assert(loaded[1].note == active.note, 'multiline note round trip')
    end,
  })
end

local function export_workloads()
  if not (parser_ok and lua_parser) then
    print('Skipped filtered full and compact export benchmarks: Lua Tree-sitter parser unavailable')
    return
  end
  local root = directory('export_')
  local frames = {}
  for i = 1, 24 do
    local prefix = i <= 16 and 'project/' or 'vendor/bundle/'
    local path = prefix .. 'step_' .. i .. '.lua'
    local method = 'step_' .. i
    write(root .. '/' .. path, { 'local function ' .. method .. '()', '  return ' .. i, 'end' })
    for _ = 1, 10 do
      table.insert(frames, { file = path, line = 2, method = method })
    end
  end
  vim.list_extend(frames, {
    { file = 'project/step_1.lua', line = 2, method = 'step_1', origin = 'manual' },
    { file = 'project/missing.lua', line = 1 },
    { file = 'project/step_1.lua', line = 99 },
  })
  local session = sessions.create({ root = root, frames = frames, filter_enabled = true })
  session.note = 'Expected one request.\n\nObserved a retry.\n\n```'
  unwind.rebuild_derived(session)
  assert(#session.raw_frames == 243 and #session.frames == 163, 'fixture must hide exactly 80 vendor frames')

  for _, mode in ipairs({ 'full', 'compact' }) do
    local full = mode == 'full'
    measure('Build ' .. mode .. ' report, filtered trace with note', function()
      return export.build(session, { mode = mode })
    end, {
      check = function(result)
        local manifest = result.manifest
        local text = table.concat(result.lines, '\n')
        assert(manifest.included_frames == (full and 243 or 163))
        assert(manifest.unavailable_sources == 1 and #manifest.extracted_methods == (full and 24 or 16))
        assert(manifest.extracted_methods[1].kind == (full and 'method' or 'signature'))
        assert(text:find(session.note, 1, true) and manifest.export_bytes == #text)
        assert(text:find('Recorded line 99', 1, true))
        assert((text:find('step_24', 1, true) ~= nil) == full)
        if full then
          assert(text:find('#frame-241', 1, true), 'the shared source links back to the manual frame')
        else
          assert(not text:find('return 1', 1, true), 'compact report must omit method bodies')
        end
      end,
    })
  end
end

local function comparison_workloads()
  local root = directory('compare_')
  local left, right =
    { name = 'Base', root = root, raw_frames = {} }, { name = 'Follow-up', root = root, raw_frames = {} }

  for i = 1, 20000 do
    local frame = { file = 'app.lua', line = i % 17 + 1, method = 'step' }
    left.raw_frames[i] = frame
    right.raw_frames[i] = vim.tbl_extend('force', {}, frame)
  end
  table.insert(right.raw_frames, 1000, { file = 'manual.lua', origin = 'manual', line = 1 })
  workload('Build comparison, 20000 repeated frames + manual insertion', function()
    return compare.build(left, right)
  end, function(lines, stats)
    assert(stats.matched == 20000 and stats.added == 1 and stats.removed == 0)
    assert(table.concat(lines, '\n'):find('First imported sequence difference  none', 1, true))
  end)

  left.raw_frames, right.raw_frames = {}, {}
  for i = 1, 1000 do
    local frame = { file = 'app.lua', line = i, method = 'step' }
    left.raw_frames[i] = frame
    right.raw_frames[1001 - i] = vim.tbl_extend('force', {}, frame)
  end
  workload('Build comparison, 1000 reversed unique frames', function()
    return compare.build(left, right)
  end, function(_, stats)
    assert(stats.matched == 1 and stats.removed == 999 and stats.added == 999)
  end)

  left.raw_frames, right.raw_frames = {}, {}
  for i = 1, 20000 do
    local frame = { file = i <= 10000 and 'first.lua' or 'second.lua', line = 1 }
    left.raw_frames[i] = frame
    right.raw_frames[20001 - i] = vim.tbl_extend('force', {}, frame)
  end
  workload('Build comparison, 20000 frames in swapped repeated runs', function()
    return compare.build(left, right)
  end, function(_, stats)
    assert(stats.matched == 10000 and stats.added == 10000 and stats.removed == 10000)
  end)

  left.raw_frames, right.raw_frames = {}, {}
  local paths = { 'first.lua', 'second.lua', 'third.lua', 'fourth.lua' }
  for i = 1, 4000 do
    local path = paths[i % 2 + (i <= 2000 and 1 or 3)]
    left.raw_frames[i] = { file = path, line = 1 }
    right.raw_frames[(i + 1999) % 4000 + 1] = { file = path, line = 1 }
  end
  workload('Build comparison, 4000 interleaved frames reordered', function()
    return compare.build(left, right)
  end, function(_, stats)
    assert(stats.matched == 2000 and stats.added == 2000 and stats.removed == 2000)
  end)

  local function first_line(buf)
    return api.nvim_buf_get_lines(buf, 0, 1, false)[1]
  end
  measure('Open interleaved 4000-frame comparison through report', function()
    local buf = assert(compare.open(left, right))
    local timer_during_work = false
    vim.defer_fn(function()
      timer_during_work = api.nvim_buf_is_valid(buf) and first_line(buf) == 'Comparing saved traces…'
    end, 1)
    assert(
      vim.wait(30000, function()
        return first_line(buf) == 'Saved trace comparison'
      end, 1),
      'interleaved comparison did not finish'
    )
    return buf, timer_during_work
  end, {
    samples = 5,
    warmup = 1,
    check = function(buf, timer_during_work)
      assert(timer_during_work, 'comparison should service timers while alignment is in progress')
      local text = table.concat(api.nvim_buf_get_lines(buf, 0, -1, false), '\n')
      assert(text:find('Aligned 2000  ·  Removed 2000  ·  Added 2000', 1, true))
    end,
    cleanup = function(buf)
      api.nvim_buf_delete(buf, { force = true })
    end,
  })
end

local function git_workloads()
  if vim.fn.executable('git') ~= 1 then
    print('Skipped Git workloads: Git unavailable')
    return
  end

  local workspace = directory('checkout_')
  local root, sibling = workspace .. '/project', workspace .. '/sibling'
  vim.fn.mkdir(root, 'p')
  vim.fn.mkdir(sibling, 'p')
  git(root, 'init', '-b', 'main')
  git(sibling, 'init', '-b', 'main')
  local frames, trace = {}, {}
  for i = 1, 120 do
    local name = string.format('source_%03d.lua', i)
    local file = i <= 108 and name or ('../sibling/' .. name)
    write(
      i <= 108 and (root .. '/' .. name) or (sibling .. '/' .. name),
      { 'local function run_' .. i .. '()', '  return ' .. i, 'end' }
    )
    frames[i] = { file = file, line = 2, method = 'run_' .. i }
    trace[i] = string.format('  File "%s", line 2, in run_%d', file, i)
  end
  for _, repo in ipairs({ root, sibling }) do
    git(repo, 'add', '-A')
    git(repo, 'commit', '-m', 'Baseline')
  end
  local base_sha = git(root, 'rev-parse', 'HEAD')
  local sibling_sha = git(sibling, 'rev-parse', 'HEAD')
  local runtime_sha = string.rep('d', #base_sha)
  table.insert(trace, 1, 'Runtime revision: ' .. runtime_sha)
  local trace_path = workspace .. '/trace.txt'
  write(trace_path, trace)
  local function check_capture(session)
    assert(#session.raw_frames == 120 and session.checkout_revisions[root].sha == base_sha)
    assert(session.checkout_revisions[sibling].sha == sibling_sha)
    for _, frame in ipairs(session.raw_frames) do
      assert(frame.checkout and frame.source_anchor and not frame.checkout.unsaved)
    end
  end

  workload('Capture 120 locations across two Git repositories', function()
    return sessions.create({ root = root, frames = frames })
  end, check_capture)

  vim.cmd.cd(vim.fn.fnameescape(root))
  workload('Import file and open trace with 120 tracked sources', function()
    local interaction = timing.observe(function()
      vim.cmd.Unwind(trace_path)
    end, state.current)
    return state.current(), interaction
  end, function(session)
    check_capture(session)
    assert(session.runtime_sha == runtime_sha and #session.frames == 120)
  end, function()
    unwind.clear()
    state.reset()
  end, nil, true)
  unwind.clear()
  local opened_source = vim.fn.bufnr(root .. '/source_001.lua')
  if opened_source > 0 then
    api.nvim_buf_delete(opened_source, { force = true })
  end

  local base = sessions.create({ root = root, name = 'Base', frames = frames })
  base.note = 'Review the recorded return value.\n\nCheck it against the current checkout.'
  git(root, 'switch', '-c', 'follow-up')
  write(root .. '/source_001.lua', { '-- insertion', 'local function run_1()', '  return 1', 'end' })
  git(root, 'add', '-A')
  git(root, 'commit', '-m', 'Shift one file')
  local changed = vim.deepcopy(frames)
  changed[1].line = 3
  local follow = sessions.create({ root = root, name = 'Follow-up', frames = changed })
  local follow_sha = git(root, 'rev-parse', 'HEAD')
  local function check_discrepancy(session)
    local status = session.raw_frames[1].location_status
    assert(not status.stale and status.changed and status.line == 3 and session.raw_frames[1].line == 2)
  end

  workload('Review checkout in memory, 120 files and one shift', function()
    revisions.refresh(base)
    return base
  end, check_discrepancy)

  assert(sessions.save(root, { base, follow }))
  local function reset_active()
    unwind.clear()
    state.reset()
    state.set_root(root)
  end
  local function open_baseline()
    local saved = state.ensure_sessions_loaded(root)
    unwind.activate_session(saved[1])
    return saved[1]
  end

  workload('Load and activate saved trace after checkout change', open_baseline, check_discrepancy, reset_active)
  workload('Refresh active saved trace after checkout change', function()
    local session = state.current()
    local before = session.raw_frames[1].location_status
    local interaction = timing.observe(vim.cmd.UnwindRefresh, function()
      return session.raw_frames[1].location_status ~= before
    end)
    return session, interaction
  end, check_discrepancy, nil, nil, true)

  local shifted_source = { '-- insertion', 'local function run_1()', '  return 1', 'end' }
  workload('Write one source and update the 120-frame sidebar', function()
    vim.cmd('silent write')
    return state.current()
  end, function(session)
    check_discrepancy(session)
    local win = assert(require('unwind.sidebar').get_sidebar_win())
    local rows = api.nvim_buf_get_lines(api.nvim_win_get_buf(win), 0, 1, false)
    assert(rows[1]:find(':3~', 1, true))
  end, function()
    write(root .. '/source_001.lua', { 'local function run_1()', '  return 1', 'end' })
    vim.cmd.edit(vim.fn.fnameescape(root .. '/source_001.lua'))
    vim.cmd('edit!')
    unwind.refresh_availability()
    assert(not state.current().raw_frames[1].location_status.line)
    api.nvim_buf_set_lines(0, 0, -1, false, shifted_source)
  end)
  local function prepare_saved_mutation()
    reset_active()
    assert(sessions.save(root, { base, follow }))
    check_discrepancy(open_baseline())
  end
  local function sync_current_trace()
    local trace_buffer = require('unwind.buffer')
    local session = assert(state.current())
    assert(trace_buffer.synchronize(trace_buffer.get(), session, { skip_confirm = true }))
    return session
  end
  workload('Add and persist a manual frame from another checkout', function()
    vim.cmd.UnwindAdd()
    return sync_current_trace()
  end, function(session)
    assert(#session.raw_frames == 121)
    local frame = session.raw_frames[2]
    assert(frame.origin == 'manual' and frame.checkout.override.sha == follow_sha)
    assert(sessions.load(root)[1].raw_frames[2].checkout.override.sha == follow_sha)
  end, function()
    prepare_saved_mutation()
    vim.cmd.edit(vim.fn.fnameescape(root .. '/source_002.lua'))
    api.nvim_win_set_cursor(0, { 2, 0 })
  end)

  local trace_buf
  workload('Sync a verified line shift and persist', function()
    assert(require('unwind.buffer').synchronize(trace_buf, state.current(), { skip_confirm = true }))
    return state.current()
  end, function(session)
    assert(session.raw_frames[1].line == 3 and session.raw_frames[1].original_location.line == 2)
    assert(sessions.load(root)[1].raw_frames[1].line == 3)
  end, function()
    prepare_saved_mutation()
    trace_buf = api.nvim_win_get_buf(assert(require('unwind.sidebar').get_sidebar_win()))
  end)
  assert(sessions.save(root, { base, follow }))
  reset_active()
  open_baseline()

  workload('Build comparison from saved checkout snapshots', function(snapshots)
    return compare.build(snapshots[1], snapshots[2])
  end, function(_, stats)
    assert(stats.matched == 119 and stats.removed == 1 and stats.added == 1 and stats.checkout == 107)
  end, function()
    return sessions.load(root)
  end)

  local select_original = vim.ui.select
  vim.ui.select = function(items, _, on_choice)
    on_choice(items[1])
  end
  workload(
    'Compare command, saved session load through report split',
    function()
      vim.cmd.UnwindCompare()
      local win = api.nvim_get_current_win()
      local buf = api.nvim_win_get_buf(win)
      assert(vim.wait(5000, function()
        return api.nvim_buf_get_lines(buf, 0, 1, false)[1] == 'Saved trace comparison'
      end, 1))
      return win
    end,
    function(win)
      local buf = api.nvim_win_get_buf(win)
      assert(vim.bo[buf].filetype == 'unwindcompare' and not vim.bo[buf].modifiable)
      local text = table.concat(api.nvim_buf_get_lines(buf, 0, -1, false), '\n')
      assert(text:find('Aligned 119', 1, true) and text:find('Removed 1', 1, true) and text:find('Added 1', 1, true))
    end,
    nil,
    function(win)
      api.nvim_win_close(win, true)
    end
  )
  vim.ui.select = select_original

  workload(
    'Full export command, 120 files with checkout telemetry',
    function()
      local original = api.nvim_get_current_buf()
      local interaction = timing.observe(function()
        vim.cmd.UnwindExport('full')
      end, function()
        return api.nvim_get_current_buf() ~= original
      end)
      return api.nvim_get_current_buf(), interaction
    end,
    function(buf)
      local text = table.concat(api.nvim_buf_get_lines(buf, 0, -1, false), '\n')
      assert(text:find('Frames included: 120', 1, true) and text:find('Current line: 3 (unchanged method)', 1, true))
      assert(text:find(base.note, 1, true))
    end,
    nil,
    function(buf)
      api.nvim_buf_delete(buf, { force = true })
    end,
    true
  )

  -- Also exercise many changed local files, a rename, and a deleted line.
  for i = 2, 10 do
    local name = string.format('%s/source_%03d.lua', root, i)
    write(name, { '-- insertion ' .. i, 'local function run_' .. i .. '()', '  return ' .. i, 'end' })
  end
  git(root, 'mv', 'source_011.lua', 'renamed_011.lua')
  write(root .. '/source_012.lua', { 'local function run_12()', 'end' })
  git(root, 'add', '-A')
  git(root, 'commit', '-m', 'Shift ten files, rename one, delete a line')
  workload('Review checkout in memory, 120 files with 12 affected', function()
    revisions.refresh(base)
    return base
  end, function(session)
    check_discrepancy(session)
    assert(session.raw_frames[10].location_status.line == 3 and not session.raw_frames[10].location_status.stale)
    assert(session.raw_frames[11].location_status.reason:find('unavailable', 1, true))
    assert(session.raw_frames[12].location_status.reason:find('changed', 1, true))
  end)
  workload('Replace an edited frame explicitly and persist', function()
    vim.cmd.UnwindReplace('12')
    return sync_current_trace()
  end, function(session)
    local frame = session.raw_frames[12]
    assert(frame.line == 1 and frame.original_location.line == 2)
    assert(sessions.load(root)[1].raw_frames[12].line == 1)
  end, function()
    prepare_saved_mutation()
    vim.cmd.edit(vim.fn.fnameescape(root .. '/source_012.lua'))
    api.nvim_win_set_cursor(0, { 1, 0 })
    assert(state.current().raw_frames[12].location_status.stale)
  end)
end

local original_notify = vim.notify
vim.notify = function() end
local ok, err = xpcall(function()
  note_workloads()
  export_workloads()
  comparison_workloads()
  git_workloads()
end, debug.traceback)
vim.notify = original_notify
vim.cmd.cd(vim.fn.fnameescape(original_dir))
env.cleanup_all()
if not ok then
  error(err, 0)
end
