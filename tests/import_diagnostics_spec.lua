local env = require('tests.helpers.environment')
local isolated = env.setup_isolated_env()
env.setup_test_clipboard()
local unwind = require('unwind')
local state = require('unwind.state')
local parser = require('unwind.parser')
local cwd = vim.fn.getcwd()
vim.opt.runtimepath:prepend(cwd)
vim.cmd.runtime('plugin/unwind.lua')

local root = env.create_temp_dir('import_diagnostics_')
vim.cmd.cd(vim.fn.fnameescape(root))
assert(vim.fn.writefile(vim.fn['repeat']({ 'return 1' }, 40), 'source.lua') == 0)
local line = 'source.lua:2\n'
local messages, failures = {}, {}

local function workflow(name, run)
  unwind.setup({ keymaps = false, max_frames = 1000, max_input_bytes = 2 * 1024 * 1024 })
  messages = {}
  local notify = vim.notify
  vim.notify = function(message, level)
    if message:find('Retained ', 1, true) then
      messages[#messages + 1] = { text = message, level = level }
    end
  end
  local ok, err = xpcall(run, debug.traceback)
  if not ok then
    failures[#failures + 1] = name .. '\n' .. err
  end
  unwind.clear()
  state.reset()
  vim.notify = notify
end

local function arity(...)
  return select('#', ...), ...
end

local function summary(count, byte_limit, frame_limit)
  assert(#messages == 1, 'expected exactly one import summary, got ' .. #messages)
  local message = messages[1]
  assert(message.text:find(('Retained %d frame'):format(count), 1, true), message.text)
  local byte_text = byte_limit and ('Byte limit truncated input (%d bytes)'):format(byte_limit) or 'Byte limit'
  local frame_text = frame_limit and ('Frame limit truncated trace (%d frames)'):format(frame_limit) or 'Frame limit'
  assert((message.text:find(byte_text, 1, true) ~= nil) == (byte_limit ~= nil), message.text)
  assert((message.text:find(frame_text, 1, true) ~= nil) == (frame_limit ~= nil), message.text)
  local level = (byte_limit or frame_limit or count == 0) and vim.log.levels.WARN or vim.log.levels.INFO
  assert(message.level == level, message.text)
end

workflow('the exact frame cap with non-frame trailing lines keeps a successful Lua return', function()
  unwind.setup({ max_frames = 2, filter_out_of_project = true })
  local text = line .. 'node_modules/vendor.lua:1\nordinary footer\nsource.lua:0\n'
  local count, session = arity(unwind.ingest(text))
  assert(count == 1 and session == state.current())
  assert(#session.raw_frames == 2 and #session.frames == 1)
  assert(arity(parser.parse(text, { max_frames = 2 })) == 1, 'parser return shape changed')
  summary(2)
end)

workflow('invalid Lua input preserves the active trace and never reads unrelated buffer lines', function()
  local session = assert(unwind.ingest(line))
  assert(unwind.ingest({ line }) == nil)
  assert(unwind.ingest_file({ 'source.lua' }) == nil)
  assert(unwind.ingest_range(0, 1) == nil)
  assert(unwind.ingest_range(1.5, 2) == nil)
  assert(unwind.ingest_range(1, vim.api.nvim_buf_line_count(0) + 1) == nil)
  assert(state.current() == session)
  summary(1)
end)

workflow('a recognizable frame after the cap is reported', function()
  unwind.setup({ max_frames = 2, filter_out_of_project = false })
  vim.api.nvim_buf_set_lines(0, 0, -1, false, {
    'source.lua:1',
    'source.lua:2',
    'ordinary footer',
    'source.lua:3',
  })
  vim.cmd('1,4UnwindSelection')
  assert(#state.current().raw_frames == 2)
  summary(2, nil, 2)
end)

workflow('Python rolls its remaining budget after an earlier frame', function()
  unwind.setup({ max_frames = 3 })
  local text = line
    .. 'Traceback (most recent call last):\n'
    .. '  File "source.lua", line 3, in outer\n'
    .. '  File "source.lua", line 4, in middle\n'
    .. '  File "source.lua", line 5, in inner\n'
  local session = assert(unwind.ingest(text))
  assert(#session.raw_frames == 3)
  assert(session.raw_frames[1].line == 2 and session.raw_frames[2].line == 5 and session.raw_frames[3].line == 4)
  summary(3, nil, 3)
end)

workflow('a byte-limited file at the exact frame cap reports only the byte limit', function()
  local limit = #line * 2
  unwind.setup({ max_frames = 2, max_input_bytes = limit })
  local path = 'stack with spaces.txt'
  local file = assert(io.open(path, 'wb'))
  assert(file:write(line:rep(4)))
  assert(file:close())
  vim.cmd.Unwind(path)
  assert(#state.current().raw_frames == 2)
  summary(2, limit)
end)

workflow('a file at exactly both limits reports a complete read', function()
  local text = ('source.lua:1\r\n'):rep(2)
  unwind.setup({ max_frames = 2, max_input_bytes = #text })
  local file = assert(io.open('exact.txt', 'wb'))
  assert(file:write(text))
  assert(file:close())
  local count, session = arity(unwind.ingest_file('exact.txt'))
  assert(count == 1 and #session.raw_frames == 2)
  summary(2)
end)

workflow('a high byte limit uses bounded reads even for a small file', function()
  unwind.setup({ max_input_bytes = 2 ^ 40 })
  assert(vim.fn.writefile({ 'source.lua:2' }, 'small-trace.txt') == 0)
  local open, largest_read = io.open, 0
  rawset(io, 'open', function(path, ...)
    local file, err = open(path, ...)
    if path ~= 'small-trace.txt' or not file then
      return file, err
    end
    return {
      read = function(_, count)
        largest_read = math.max(largest_read, count)
        if count > 64 * 1024 then
          return nil, 'read request exceeds fixture allocation budget'
        end
        return file:read(count)
      end,
      close = function()
        return file:close()
      end,
    }
  end)
  local ok, session = pcall(unwind.ingest_file, 'small-trace.txt')
  rawset(io, 'open', open)
  assert(ok, session)
  assert(largest_read > 0 and largest_read <= 64 * 1024, 'the import read beyond its per-read budget')
  assert(session and #session.raw_frames == 1)
  summary(1)
end)

workflow('bounded reads detect truncation after a complete frame in a later chunk', function()
  local padding = string.rep(' ', 64 * 1024)
  local limit = #padding + 1 + #line
  unwind.setup({ max_input_bytes = limit })
  assert(vim.fn.writefile({ padding, line:sub(1, -2), 'ignored.lua:1' }, 'chunked-trace.txt', 'b') == 0)
  local session = assert(unwind.ingest_file('chunked-trace.txt'))
  assert(#session.raw_frames == 1 and session.raw_frames[1].line == 2)
  summary(1, limit)
end)

workflow('an oversized clipboard can hit both limits in the same import', function()
  local limit = #line * 3
  unwind.setup({ max_frames = 2, max_input_bytes = limit })
  vim.fn.setreg('+', line:rep(4))
  vim.cmd.UnwindClipboard()
  assert(#state.current().raw_frames == 2)
  summary(2, limit, 2)
end)

workflow('a byte-limited input with no frames keeps the previous session', function()
  local previous = assert(unwind.ingest(line))
  messages = {}
  unwind.setup({ max_input_bytes = 8 })
  assert(unwind.ingest('unrelated log line\n' .. line) == nil and state.current() == previous)
  summary(0, 8)
  assert(messages[1].text:find('No stack frames recognized in input', 1, true))
end)

workflow('byte truncation never turns a partial line into a different frame', function()
  local limit = #line + #'source.lua:1'
  unwind.setup({ max_input_bytes = limit })
  local file = assert(io.open('split-frame.txt', 'wb'))
  assert(file:write(line .. 'source.lua:123\n'))
  assert(file:close())
  vim.cmd.Unwind('split-frame.txt')
  local session = assert(state.current())
  assert(#session.raw_frames == 1 and session.raw_frames[1].line == 2)
  summary(1, limit)

  messages = {}
  local boundary = assert(unwind.ingest(line .. 'source.lua:1\r\n' .. line))
  assert(#boundary.raw_frames == 2 and boundary.raw_frames[2].line == 1)
  summary(2, limit)
end)

workflow('a synchronous creation listener can stage edits before import publishes', function()
  local original = assert(unwind.ingest(line))
  vim.cmd.UnwindSidebar()
  local trace = require('unwind.buffer')
  local buf = trace.get()
  local listener = unwind.on_event('session_created', function()
    vim.api.nvim_buf_set_lines(buf, -1, -1, false, { 'source.lua:3' })
  end)
  messages = {}
  local imported = unwind.ingest('source.lua:1', true)
  unwind.off_event('session_created', listener)
  local preserved = trace.has_staged_edits(original) and vim.api.nvim_buf_get_lines(buf, 1, 2, false)[1]
  vim.bo[buf].modified = false
  assert(imported == nil and state.current() == original)
  assert(preserved == 'source.lua:3' and #original.raw_frames == 1)
  assert(#messages == 0)
end)

workflow('a deferred import keeps its immediate return and reports once after activation', function()
  unwind.setup({ max_frames = 32 })
  local count, session = arity(unwind.ingest(line:rep(33), true))
  assert(count == 0 and session == nil and state.current() == nil and #messages == 0)
  assert(vim.wait(3000, function()
    return state.current() ~= nil
  end, 5))
  assert(#state.current().raw_frames == 32)
  summary(32, nil, 32)
end)

vim.cmd.cd(vim.fn.fnameescape(cwd))
isolated.cleanup()
env.cleanup_all()
assert(#failures == 0, table.concat(failures, '\n\n'))
