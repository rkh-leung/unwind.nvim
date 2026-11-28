-- tests/leak_spec.lua
-- Memory and lifecycle regression test for unwind.nvim

package.path = './lua/?.lua;./lua/?/init.lua;' .. package.path

local ui = require('unwind.ui')
local unwind = require('unwind')

local function count_autocmds()
  return #vim.api.nvim_get_autocmds({
    event = { 'BufWriteCmd', 'BufWipeout' },
  })
end

local function snapshot()
  collectgarbage('collect')
  return {
    buffers = #vim.api.nvim_list_bufs(),
    windows = #vim.api.nvim_list_wins(),
    autocmds = count_autocmds(),
    heap_kb = collectgarbage('count'),
  }
end

local session_items = {
  { type = 'session', name = 'Test Session', frame_count = 1 },
}

local before = snapshot()

for _ = 1, 500 do
  ui.open_session_manager(session_items, {})
  ui.close()

  ui.open_input(function() end)
  ui.close_input()
end

local after = snapshot()

assert(
  after.buffers == before.buffers,
  string.format('UI buffers retained after cleanup: before %d, after %d', before.buffers, after.buffers)
)

assert(
  after.windows == before.windows,
  string.format('UI windows retained after cleanup: before %d, after %d', before.windows, after.windows)
)

assert(
  after.autocmds == before.autocmds,
  string.format('Autocommands retained after cleanup: before %d, after %d', before.autocmds, after.autocmds)
)

print('UI open/close lifecycle test passed. Buffer delta: ' .. (after.buffers - before.buffers))

-- Test repeated ingestion and clear
local before_ingest = snapshot()
local sample_trace = [[
  File "app/main.py", line 10, in do_foo
    call_bar()
  File "app/utils.py", line 25, in call_bar
    crash()
]]

for _ = 1, 100 do
  unwind.ingest(sample_trace)
  unwind.clear()
end

local after_ingest = snapshot()
assert(
  after_ingest.buffers == before_ingest.buffers,
  string.format('Ingest buffers retained after clear: before %d, after %d', before_ingest.buffers, after_ingest.buffers)
)

print('Repeated ingestion/clear lifecycle test passed.')

-- Test Lua memory / heap growth across repeated batches
print('--> Testing Lua heap growth across repeated batches...')
local orig_notify = vim.notify
vim.notify = function() end -- Stub notify during heap test to prevent notification memory contamination

local function exercise_plugin()
  unwind.ingest(sample_trace)
  ui.open_session_manager(session_items, {})
  ui.close()
  unwind.clear()
end

-- Warm up first
for _ = 1, 50 do
  exercise_plugin()
end

collectgarbage('collect')
local baseline_kb = collectgarbage('count')

for _ = 1, 300 do
  exercise_plugin()
end

collectgarbage('collect')
local final_kb = collectgarbage('count')

vim.notify = orig_notify -- Restore notify

local growth_kb = final_kb - baseline_kb
-- Generous allowable growth threshold (256 KB) to guard against unbounded linear leaks
local ALLOWABLE_GROWTH_KB = 256
assert(
  growth_kb < ALLOWABLE_GROWTH_KB,
  string.format(
    'Lua heap growth exceeded threshold: baseline %.2f KB, final %.2f KB (growth: %.2f KB > %d KB)',
    baseline_kb,
    final_kb,
    growth_kb,
    ALLOWABLE_GROWTH_KB
  )
)

print(
  string.format(
    'Heap growth test passed. Baseline: %.2f KB, Final: %.2f KB, Growth: %.2f KB',
    baseline_kb,
    final_kb,
    growth_kb
  )
)

-- Test repeated sidebar open/hide and session switching
print('--> Testing sidebar open/hide and session switching lifecycle...')
local sidebar = require('unwind.sidebar')

-- Warm up sidebar buffer once
sidebar.open({ frames = {}, files = {} })
sidebar.hide()

local before_sidebar = snapshot()
for _ = 1, 100 do
  unwind.ingest(sample_trace)
  sidebar.open(unwind.state.active_session)
  sidebar.hide()
  unwind.clear()
end
local after_sidebar = snapshot()
assert(
  after_sidebar.buffers == before_sidebar.buffers,
  string.format(
    'Sidebar buffers retained after lifecycle: before %d, after %d',
    before_sidebar.buffers,
    after_sidebar.buffers
  )
)
assert(
  after_sidebar.windows == before_sidebar.windows,
  string.format(
    'Sidebar windows retained after lifecycle: before %d, after %d',
    before_sidebar.windows,
    after_sidebar.windows
  )
)

print('Sidebar open/hide lifecycle test passed.')
