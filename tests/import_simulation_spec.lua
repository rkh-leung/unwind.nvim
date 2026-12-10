local env = require('tests.helpers.environment')
local seeded = require('tests.helpers.seeded')
local unwind = require('unwind')
local state = require('unwind.state')
local checkout = vim.fn.getcwd()
local root = env.create_temp_dir('import_simulation_')
local isolated = env.setup_isolated_env()
local notify = vim.notify
local summary

local function generate(draw)
  local parts, frames = {}, {}
  local bytes = 0
  local function line(text, ending)
    local row = text .. ending
    parts[#parts + 1] = row
    bytes = bytes + #row
    return bytes - #ending
  end

  local ending = ({ '\n', '\r\n' })[draw(2)]
  for _ = 1, draw(4) + 2 do
    local kind = draw(3)
    if kind == 1 then
      local lnum, col = draw(24), draw(5)
      local stop = line(('source.lua:%d:%d'):format(lnum, col), ending)
      frames[#frames + 1] = { line = lnum, col = col, method = '', stop = stop }
    elseif kind == 2 then
      line('Traceback (most recent call last):', ending)
      local block = {}
      for index = 1, draw(5) + 1 do
        local lnum, method = draw(24), 'call_' .. index
        local stop = line(('  File "source.lua", line %d, in %s'):format(lnum, method), ending)
        block[index] = { line = lnum, col = 1, method = method, stop = stop }
        line('    message = "ignored.lua:42"', ending)
      end
      line('ValueError: café', ending)
      for index = #block, 1, -1 do
        frames[#frames + 1] = block[index]
      end
    else
      line('ignored.lua:0', ending)
    end
  end
  line('ordinary footer', draw(2) == 1 and '' or ending)
  return table.concat(parts), frames
end

local function check_import(import, frames, bytes, limit, byte_limit)
  local previous = state.current()
  local expected, available = {}, 0
  for _, frame in ipairs(frames) do
    if frame.stop <= byte_limit then
      available = available + 1
      if available <= limit then
        expected[available] = { frame.line, frame.col, frame.method }
      end
    end
  end

  summary = {}
  local session = import()
  local actual = {}
  if #expected == 0 then
    assert(session == nil and state.current() == previous, 'empty import replaced the active trace')
  else
    assert(session and state.current() == session and session ~= previous, 'import did not activate a new trace')
    for index, frame in ipairs(session.raw_frames) do
      assert(frame.file == 'source.lua', frame.file)
      actual[index] = { frame.line, frame.col, frame.method }
    end
  end
  assert(vim.deep_equal(actual, expected), vim.inspect({ actual = actual, expected = expected }))
  assert(#summary == 1, 'expected one import summary, got ' .. #summary)
  local message, level = unpack(summary[1])
  assert(message:find(('Retained %d frame'):format(#expected), 1, true), message)
  assert((message:find('Byte limit', 1, true) ~= nil) == (bytes > byte_limit), message)
  assert((message:find('Frame limit', 1, true) ~= nil) == (available > limit), message)
  local warn = bytes > byte_limit or available > limit or #expected == 0
  assert(level == (warn and vim.log.levels.WARN or vim.log.levels.INFO), message)
end

local ok, err = xpcall(function()
  vim.cmd.cd(vim.fn.fnameescape(root))
  assert(vim.fn.writefile(vim.fn['repeat']({ 'return 1' }, 24), 'source.lua') == 0)
  unwind.setup({ keymaps = false })
  assert(unwind.ingest('source.lua:1'))
  rawset(vim, 'notify', function(message, level)
    if message:find('Retained ', 1, true) then
      summary[#summary + 1] = { message, level }
    end
  end)
  for _, seed in ipairs({ 727, 4603, 21837, 98123 }) do
    local draw = seeded(seed)
    for case = 1, 16 do
      local text, frames = generate(draw)
      local limit = draw(math.max(1, #frames + 1))
      local byte_limit = #text
      if case % 3 == 1 and #frames > 0 then
        byte_limit = frames[draw(#frames)].stop
      elseif case % 3 == 2 then
        byte_limit = draw(#text)
      end
      unwind.setup({ max_input_bytes = byte_limit, max_frames = limit })
      local file = assert(io.open('trace.txt', 'wb'))
      assert(file:write(text))
      assert(file:close())
      local function check(name, import)
        local passed, failure = pcall(check_import, import, frames, #text, limit, byte_limit)
        assert(
          passed,
          ('seed %d case %d (%s, %d bytes, %d frames)\n%s\n%q'):format(
            seed,
            case,
            name,
            byte_limit,
            limit,
            tostring(failure),
            text
          )
        )
      end
      check('text', function()
        return unwind.ingest(text)
      end)
      check('file', function()
        return unwind.ingest_file('trace.txt')
      end)
    end
  end
end, debug.traceback)

rawset(vim, 'notify', notify)
unwind.clear()
vim.cmd.cd(vim.fn.fnameescape(checkout))
isolated.cleanup()
env.cleanup_all()
assert(ok, err)
print('Generated import checks passed for 64 traces through text and file ingestion')
