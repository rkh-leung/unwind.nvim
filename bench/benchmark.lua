-- bench/benchmark.lua
-- Microbenchmarks for unwind.nvim measuring wall-clock performance
-- Generates synthetic traces in memory to avoid committing multi-megabyte fixtures.

package.path = './lua/?.lua;./lua/?/init.lua;' .. package.path

local timing = dofile('bench/timing.lua')
local measure = timing.measure
local function benchmark(name, iterations, fn, warmup_count, check)
  return measure(name, fn, { samples = iterations, warmup = warmup_count or 5, check = check })
end

local test_env = require('tests.helpers.environment')

local parser = require('unwind.parser')
local collector = require('unwind.collector')
local sessions = require('unwind.sessions')
local sidebar = require('unwind.sidebar')
local unwind = require('unwind')

local cwd = test_env.create_temp_dir('bench_root_')
local original_notify = vim.notify
vim.notify = function() end

print('=========================================================================')
print(string.format('Neovim %s · %s', tostring(vim.version()), jit and jit.version or _VERSION))
print('=========================================================================')

local results = {}

-- 1. Parser: ~2 MiB mostly non-matching log
do
  local lines = {}
  local approx_bytes = 0
  local target_bytes = 2 * 1024 * 1024
  local dummy_line =
    '2026-03-30T10:15:30.123456Z [INFO] worker.service: Processing job event payload without stacktrace data...\n'
  local frame_line = '    at Service.processJob (src/worker/service.ts:142:15)\n'

  local counter = 0
  while approx_bytes < target_bytes do
    counter = counter + 1
    if counter % 100 == 0 then
      table.insert(lines, frame_line)
      approx_bytes = approx_bytes + #frame_line
    else
      table.insert(lines, dummy_line)
      approx_bytes = approx_bytes + #dummy_line
    end
  end
  local trace_2mb = table.concat(lines)

  table.insert(
    results,
    benchmark(
      '2 MiB mixed parse',
      10,
      function()
        return parser.parse(trace_2mb, { root = cwd, max_frames = 1000 })
      end,
      nil,
      function(frames)
        assert(#frames == math.floor(counter / 100))
      end
    )
  )
end

-- 2. Parser: 1000 frames using one repeated path
do
  local lines = {}
  for i = 1, 1000 do
    table.insert(lines, string.format('    at Handler.execute (src/handler.js:%d:5)', i))
  end
  local trace_1000_repeated = table.concat(lines, '\n')

  table.insert(
    results,
    benchmark(
      '1000 repeated path parse',
      20,
      function()
        return parser.parse(trace_1000_repeated, { root = cwd, max_frames = 1000 })
      end,
      nil,
      function(frames)
        assert(#frames == 1000)
      end
    )
  )
end

-- 3. Parser: 1000 frames using unique paths
do
  local lines = {}
  for i = 1, 1000 do
    table.insert(lines, string.format('    at Handler.execute (src/handlers/file_%d.js:10:5)', i))
  end
  local trace_1000_unique = table.concat(lines, '\n')

  table.insert(
    results,
    benchmark(
      '1000 unique path parse',
      20,
      function()
        return parser.parse(trace_1000_unique, { root = cwd, max_frames = 1000 })
      end,
      nil,
      function(frames)
        assert(#frames == 1000 and frames[1].path ~= frames[1000].path)
      end
    )
  )
end

-- 4. Parser: 5000-frame Python traceback capped to 1000
do
  local lines = { 'Traceback (most recent call last):' }
  for i = 1, 5000 do
    table.insert(lines, string.format('  File "app/core/step_%d.py", line %d, in run_step', i, i * 2))
    table.insert(lines, '    result = compute_step()')
  end
  table.insert(lines, 'ZeroDivisionError: division by zero')
  local trace_python_5000 = table.concat(lines, '\n')

  table.insert(
    results,
    benchmark(
      '5000 Python frames, retain 1000',
      15,
      function()
        return parser.parse(trace_python_5000, { root = cwd, max_frames = 1000 })
      end,
      nil,
      function(frames)
        assert(#frames == 1000 and frames[1].line == 10000)
      end
    )
  )
end

-- 5 & 6. Collector: 1000 frames, filtering disabled and enabled
do
  local raw_frames = {}
  for i = 1, 1000 do
    local is_vendor = (i % 2 == 0)
    local path = is_vendor and string.format('vendor/bundle/ruby/3.3.0/gems/lib_%d/foo.rb', i % 50)
      or string.format('app/models/user_%d.rb', i % 50)
    table.insert(raw_frames, {
      file = path,
      resolved_path = cwd .. '/' .. path,
      line = (i % 100) + 1,
      col = 1,
      method = 'method_' .. i,
      raw_line = path .. ':1',
    })
  end

  table.insert(
    results,
    benchmark(
      'collector filter off',
      20,
      function()
        return collector.collect(raw_frames, {
          root = cwd,
          filter_vendor = false,
          ignore_patterns = { 'vendor/bundle/' },
        })
      end,
      nil,
      function(result)
        assert(#result.frames == 1000)
      end
    )
  )

  table.insert(
    results,
    benchmark(
      'collector filter on',
      20,
      function()
        return collector.collect(raw_frames, {
          root = cwd,
          filter_vendor = true,
          ignore_patterns = { 'vendor/bundle/' },
        })
      end,
      nil,
      function(result)
        assert(#result.frames == 500)
      end
    )
  )
end

-- 7. Sessions: repeated mutation of a 1000-frame transient session
do
  local base_frames = {}
  for i = 1, 1000 do
    table.insert(base_frames, {
      file = 'src/foo.py',
      line = i,
      col = 1,
      method = 'step',
      raw_line = 'src/foo.py:' .. i,
    })
  end

  table.insert(
    results,
    benchmark(
      'Create transient session, 1000 missing frames',
      20,
      function()
        return sessions.create({ root = cwd, transient = true, frames = base_frames })
      end,
      nil,
      function(session)
        assert(#session.raw_frames == 1000 and not session.saved)
      end
    )
  )

  local session = sessions.create({ root = cwd, transient = true, frames = base_frames })
  table.insert(
    results,
    benchmark(
      '10 add/remove pairs in an existing 1000-frame session',
      20,
      function()
        for i = 1, 10 do
          sessions.add_frame(session, { file = 'src/bar.py', line = i, col = 1 })
          sessions.remove_frame(session, 1)
        end
      end,
      nil,
      function()
        assert(#session.raw_frames == 1000 and session.raw_frames[1000].file == 'src/bar.py')
      end
    )
  )
end

-- 8. Sessions: save project containing multiple 1000-frame saved sessions
do
  local saved_sessions = {}
  for s = 1, 3 do
    local s_frames = {}
    for i = 1, 1000 do
      table.insert(s_frames, {
        file = string.format('app/worker_%d.rb', i % 20),
        line = i,
        col = 1,
        method = 'work',
        raw_line = 'app/worker:1',
      })
    end
    local sess = sessions.create({
      root = cwd,
      name = 'Bench Saved ' .. s,
      transient = false,
      frames = s_frames,
    })
    table.insert(saved_sessions, sess)
  end

  table.insert(
    results,
    benchmark(
      'Write three saved sessions, 1000 frames each',
      20,
      function()
        return sessions.save(cwd, saved_sessions)
      end,
      nil,
      function(ok)
        assert(ok, 'fixture sessions were not persisted')
      end
    )
  )

  local filepath = sessions.storage_path(cwd)
  pcall(os.remove, filepath)
end

-- 9. Sidebar: render 1000 frames
do
  local frames = {}
  for i = 1, 1000 do
    table.insert(frames, {
      file = string.format('app/services/process_%d.rb', i % 50),
      resolved_path = cwd .. '/app/services/process.rb',
      line = i,
      col = 1,
      method = 'call_step_' .. i,
    })
  end
  local session = sessions.create({ root = cwd, frames = frames, transient = true })
  session.frames = frames
  session.files = { { file = 'app/services/process.rb', available = true } }
  sidebar.open(session)

  table.insert(
    results,
    benchmark('1000-row sidebar render', 20, function()
      sidebar.render(session)
    end)
  )

  local name_prefix = 'edited_step_'
  table.insert(
    results,
    measure('1000-row sidebar render with changed labels', function()
      sidebar.render(session)
    end, {
      prepare = function()
        name_prefix = name_prefix == 'edited_step_' and 'call_step_' or 'edited_step_'
        for i, frame in ipairs(frames) do
          frame.method = name_prefix .. i
        end
      end,
      check = function()
        local line = vim.api.nvim_buf_get_lines(require('unwind.buffer').get(), 0, 1, false)[1]
        assert(line and line:find(name_prefix, 1, true))
      end,
    })
  )

  sidebar.hide()
end

-- 10. Ruby resolver: repeated identical Ruby gem paths
do
  local ok_ruby, ruby_resolver = pcall(require, 'unwind.resolvers.ruby')
  if ok_ruby and ruby_resolver and ruby_resolver.resolve then
    local gem_path = '/gems/unwind-bench-unavailable-0.0.0/lib/fixture.rb'
    table.insert(
      results,
      benchmark(
        'Ruby cached missing gem lookup, 100 calls',
        50,
        function()
          local source
          for _ = 1, 100 do
            source = ruby_resolver.resolve(gem_path, { root = cwd })
          end
          return source
        end,
        nil,
        function(source)
          assert(source == nil, 'the benchmark expects a cached miss')
        end
      )
    )
  end
end

-- 11. Ruby refresh: session containing many Ruby frames but few unique paths
do
  local raw_frames = {}
  for i = 1, 1000 do
    local path = string.format('/gems/unwind-bench-unavailable-0.0.0/lib/relation_%d.rb', i % 20)
    table.insert(raw_frames, {
      file = path,
      path = path,
      line = i,
      col = 1,
      method = 'resolve',
      raw_line = path .. ':1',
    })
  end
  local session = sessions.create({ root = cwd, transient = true, frames = raw_frames })
  unwind.state.active_session = session

  table.insert(
    results,
    benchmark(
      'Refresh 1000 frames with 20 unresolved Ruby paths',
      7,
      function()
        unwind.refresh_availability()
      end,
      1,
      function()
        assert(#session.frames == 1000 and session.frames[1].navigable == false)
      end
    )
  )

  local environment = require('unwind.resolvers.ruby.environment')
  if environment.detect_ruby_executable(cwd, environment.discover_ruby_version(cwd).version) then
    vim.cmd.runtime('plugin/unwind.lua')
    measure('Ruby refresh command, 1000 frames through completion', function()
      local interaction = timing.observe(vim.cmd.UnwindRefresh, function()
        return #session.frames == 1000
      end)
      return session, interaction
    end, {
      samples = 7,
      warmup = 1,
      prepare = function()
        session.frames = {}
      end,
      check = function(result)
        assert(not result.frames[1].navigable)
      end,
      observe = true,
    })
  else
    print('Skipped interactive Ruby refresh benchmark: Ruby unavailable')
  end

  unwind.clear()
end

-- 12. Markdown export: repeated text fixture (lightweight Markdown assembly)
do
  local export = require('unwind.export')
  local fixture = cwd .. '/trace_excerpt.txt'
  assert(vim.fn.writefile({ 'first line', 'recorded line', 'last line' }, fixture) == 0)
  local export_frames = {}
  for i = 1, 200 do
    table.insert(export_frames, {
      file = 'trace_excerpt.txt',
      resolved_path = fixture,
      line = 2,
      col = 1,
      method = 'step_' .. (i % 10),
      raw_line = 'trace_excerpt.txt:2',
    })
  end
  local session = sessions.create({
    root = cwd,
    name = 'Export Bench',
    transient = true,
    frames = export_frames,
  })

  table.insert(
    results,
    benchmark(
      'Full export build, 200 frames share one text excerpt',
      20,
      function()
        return export.build(session)
      end,
      nil,
      function(report)
        local manifest = report.manifest
        assert(manifest.included_frames == 200 and manifest.unavailable_sources == 0)
        assert(#manifest.extracted_methods == 1 and manifest.extracted_methods[1].kind == 'excerpt')
      end
    )
  )
end

-- 13. Markdown export: multiple methods in real Lua source
do
  local export = require('unwind.export')
  local fixture_path = cwd .. '/bench_methods.lua'
  local r_file = assert(io.open(fixture_path, 'w'))
  for m = 1, 20 do
    r_file:write(string.format('local function method_%d()\n  local x = %d\n  return x * 2\nend\n\n', m, m))
  end
  r_file:close()

  local multi_frames = {}
  for i = 1, 200 do
    local method_num = (i % 20) + 1
    local line_num = (method_num - 1) * 5 + 2
    table.insert(multi_frames, {
      file = 'bench_methods.lua',
      resolved_path = fixture_path,
      line = line_num,
      col = 3,
      method = 'method_' .. method_num,
      raw_line = 'bench_methods.lua:' .. line_num,
    })
  end

  local session_multi = sessions.create({
    root = cwd,
    name = 'Multi Method Export Bench',
    transient = true,
    frames = multi_frames,
  })

  local parser_ok, lua_parser = pcall(vim.treesitter.get_string_parser, 'return 1', 'lua')
  if parser_ok and lua_parser then
    table.insert(
      results,
      benchmark(
        'Full export build, 200 frames across 20 Lua methods',
        20,
        function()
          return export.build(session_multi)
        end,
        nil,
        function(report)
          local methods = report.manifest.extracted_methods
          assert(#methods == 20 and report.manifest.unavailable_sources == 0)
          for _, method in ipairs(methods) do
            assert(method.kind == 'method')
          end
        end
      )
    )
  else
    print('Skipped Lua-method export benchmark: Lua Tree-sitter parser unavailable')
  end
end

-- 14. Reorder one location in a 200-frame session with a real source file.
do
  local actions = require('unwind.session_actions')
  local trace = require('unwind.buffer')
  local source = 'reorder.txt'
  assert(vim.fn.writefile({ 'source' }, cwd .. '/' .. source) == 0)
  local frames = {}
  for i = 1, 200 do
    frames[i] = { file = source, line = 1, method = 'action_' .. i }
  end
  local session = sessions.create({ root = cwd, transient = true, frames = frames })
  local config = { ignore_patterns = {} }
  actions.rebuild_derived(session, config)
  local previous = unwind.state.active_session
  unwind.state.active_session = session
  sidebar.open(session)
  local buf = assert(trace.get())

  table.insert(
    results,
    measure('Stage and sync one move in a 200-frame trace', function()
      assert(unwind.move_frame_in_session(session, 1, 2))
      assert(trace.synchronize(buf, session, { skip_confirm = true }))
      return session.frames[2]
    end, {
      prepare = function()
        return session.frames[1].uid
      end,
      check = function(result, _, uid)
        assert(result.uid == uid and session.raw_frames[2].uid == uid and session.files[1].available)
      end,
    })
  )
  sidebar.hide()
  unwind.state.active_session = previous
end

-- 15. Async parsing latency
do
  local async_parser = require('unwind.async.parser')
  local test_trace = [[
Traceback (most recent call last):
  File "app/main.py", line 42, in run
    service.execute()
  File "app/service.py", line 105, in execute
    db.query()
  File "lib/db.py", line 12, in query
    raise ConnectionError("timeout")
]]
  local sync_parse = parser.parse
  local fallback_calls = 0
  parser.parse = function(...)
    fallback_calls = fallback_calls + 1
    return sync_parse(...)
  end
  table.insert(
    results,
    benchmark(
      'Async worker startup through parse callback, 3 frames',
      20,
      function()
        local done, result, failure
        local worker = async_parser.parse_async(test_trace, function(frames, err)
          done = true
          result, failure = frames, err
        end)
        assert(
          vim.wait(5000, function()
            return done
          end, 5),
          'Async parser benchmark timed out'
        )
        if failure then
          error(failure)
        end
        return result, worker
      end,
      2,
      function(result, worker)
        assert(result and #result == 3, 'Async parser benchmark returned unexpected frames')
        assert(worker and fallback_calls == 0, 'Async benchmark fell back to the in-process parser')
      end
    )
  )
  parser.parse = sync_parse
end

print('=========================================================================')
print('Benchmark run complete.')
print('=========================================================================')

vim.notify = original_notify
test_env.cleanup_all()

return results
