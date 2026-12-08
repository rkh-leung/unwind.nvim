-- tests/async_parser_spec.lua
-- Unit tests for async parser absolute path lookup and cancellation

package.path = './lua/?.lua;./lua/?/init.lua;' .. package.path

local async_parser = require('unwind.async.parser')
local unwind = require('unwind')
local uv = vim.uv or vim.loop

local function assert_eq(a, b, msg)
  if a ~= b then
    error(string.format('Assertion failed: expected %s, got %s. %s', vim.inspect(b), vim.inspect(a), msg or ''))
  end
end

local function assert_true(cond, msg)
  if not cond then
    error('Assertion failed: ' .. (msg or 'expected true'))
  end
end

print('--> [Async Parser Spec 1] Absolute worker path exists and is resolved...')
local worker_file = vim.api.nvim_get_runtime_file('lua/unwind/parser_worker.lua', false)[1]
assert_true(worker_file ~= nil and worker_file ~= '', 'parser_worker.lua must be resolvable via runtime')
assert_true(uv.fs_stat(worker_file) ~= nil, 'Resolved worker file must exist on disk')

print('--> The Lua API parses a trace in the worker and returns frame coordinates...')
local trace = [[
File "test_async.py", line 12, in sample_func
  execute()
]]

local parsed = false
local result_frames = nil
unwind.parse_async(trace, function(frames, err)
  assert_eq(err, nil)
  result_frames = frames
  parsed = true
end)

local start = uv.hrtime()
while not parsed and (uv.hrtime() - start) < 5e9 do
  vim.wait(20, function()
    return parsed
  end)
end

assert_true(parsed, 'Async parse must complete successfully')
assert_true(#result_frames > 0, 'Frames must be parsed')
assert_eq(result_frames[1].file, 'test_async.py')
assert_eq(result_frames[1].line, 12)

print('--> [Async Parser Spec 3] Cancel helper aborts active job...')
-- Launch a parse job and cancel it immediately
local cancelled_callback = false
local handle = async_parser.parse_async(trace, function()
  cancelled_callback = true
end)

assert_true(handle ~= nil, 'Handle must be returned from parse_async')
local cancelled = async_parser.cancel(handle)
assert_true(cancelled, 'Job must report as cancelled')

-- Also test M.cancel() with no argument returns false when no job active
local cancel_empty = async_parser.cancel()
assert_true(not cancel_empty, 'M.cancel() when no active job must return false')

local canceled_via_api = false
local api_handle = assert(unwind.parse_async(trace, function()
  canceled_via_api = true
end))
unwind.cancel_parse_async(api_handle)
assert(not async_parser.cancel(api_handle), 'the public cancellation already released the worker')
assert(not vim.wait(100, function() return canceled_via_api end), 'the canceled callback must stay suppressed')

print('--> A replacement worker delivers complete output and suppresses the superseded callback')
local superseded = false
local previous = assert(async_parser.parse_async(trace, function()
  superseded = true
end))
local large_result
assert(async_parser.parse_async(string.rep('large.lua:1 in worker\n', 1000), function(frames)
  large_result = frames
end))
assert(not async_parser.cancel(previous), 'an old handle should not cancel the replacement')
assert(vim.wait(5000, function()
  return large_result ~= nil
end))
assert_eq(#large_result, 1000)
assert(not superseded and not cancelled_callback)

print('--> An externally terminated worker falls back and delivers its result')
local recovered
local failed_worker = assert(async_parser.parse_async(trace, function(frames, err)
  recovered = { frames = frames, error = err }
end))
assert(failed_worker:kill('sigterm'))
assert(
  vim.wait(2000, function()
    return recovered ~= nil
  end),
  'the externally terminated worker did not deliver a callback'
)
assert_eq(recovered.error, nil)
assert_eq(#recovered.frames, 1)
assert_eq(recovered.frames[1].file, 'test_async.py')

print('--> Pending fallback work is superseded and invalid input is reported')
local environment = require('tests.helpers.environment')
local cwd = vim.fn.getcwd()
local origin = assert(uv.fs_realpath(environment.create_temp_dir('parser_origin_')))
local other = environment.create_temp_dir('parser_other_')
assert(vim.fn.writefile({ 'origin' }, origin .. '/test_async.py') == 0)
assert(vim.fn.writefile({ 'other' }, other .. '/test_async.py') == 0)
vim.cmd.cd(vim.fn.fnameescape(origin))
local spawn = uv.spawn
uv.spawn = function()
  return nil, 'worker unavailable'
end
local superseded_fallback, fallback_result
assert(async_parser.parse_async(trace, function()
  superseded_fallback = true
end) == nil)
assert(async_parser.parse_async(trace, function(frames)
  fallback_result = frames
end) == nil)
uv.spawn = spawn
vim.cmd.cd(vim.fn.fnameescape(other))
assert(vim.wait(2000, function()
  return fallback_result ~= nil
end))
assert(not superseded_fallback, 'superseded fallback delivered a callback')
assert_eq(fallback_result[1].resolved_path, origin .. '/test_async.py')
vim.cmd.cd(vim.fn.fnameescape(cwd))

local invalid_result
assert(async_parser.parse_async({ trace }, function(frames, err)
  invalid_result = frames == nil and err
end) == nil)
assert(vim.wait(2000, function()
  return invalid_result ~= nil
end))
assert(type(invalid_result) == 'string')

print('--> Worker runs from an installation path with spaces')
local root = environment.create_temp_dir('worker_install_') .. '/plugin with spaces'
vim.fn.mkdir(root .. '/lua/unwind', 'p')
assert(uv.fs_copyfile(worker_file, root .. '/lua/unwind/parser_worker.lua'))
assert(
  uv.fs_copyfile(vim.api.nvim_get_runtime_file('lua/unwind/parser.lua', false)[1], root .. '/lua/unwind/parser.lua')
)
assert(uv.fs_copyfile(vim.api.nvim_get_runtime_file('lua/unwind/path.lua', false)[1], root .. '/lua/unwind/path.lua'))
local parser = require('unwind.parser')
local original_parse = parser.parse
local fallback = false
parser.parse = function(...)
  fallback = true
  return original_parse(...)
end
vim.opt.runtimepath:prepend(root)
package.loaded['unwind.async.parser'] = nil
local spaced_worker = require('unwind.async.parser')
local frames
assert(spaced_worker.parse_async(trace, function(result)
  frames = result
end))
assert(vim.wait(5000, function()
  return frames ~= nil
end))
assert(#frames == 1 and not fallback, 'the child process should return the frames')
parser.parse = original_parse
environment.cleanup_all()

print('All async parser spec tests PASSED successfully!')
