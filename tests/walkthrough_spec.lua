-- Real Neovim commands and both stdio entry points.
local api = vim.api
local sessions = require('unwind.sessions')
local attachment = require('unwind.attachment')
local state = require('unwind.state')
local unwind = require('unwind')
local trace = require('unwind.buffer')
local annotation = require('tests.helpers.annotation')
vim.opt.runtimepath:prepend(vim.fn.getcwd())
vim.cmd('runtime plugin/unwind.lua')
local base = vim.fn.getcwd()
local root = vim.fn.tempname()
vim.fn.mkdir(root .. '/vendor/bundle', 'p')
vim.cmd.cd(vim.fn.fnameescape(root))
vim.fn.writefile({ 'def process', '  settle', 'end' }, root .. '/payments.rb')
vim.fn.writefile({ 'def middleware', 'end' }, root .. '/vendor/bundle/helper.rb')
local source = sessions.create({
  root = root,
  name = 'Payment investigation',
  filter_enabled = true,
  frames = {
    { file = root .. '/payments.rb', line = 2, col = 4, note = 'private note' },
    { file = root .. '/vendor/bundle/helper.rb', line = 1 },
    { file = root .. '/payments.rb', line = 2, col = 4, origin = 'manual' },
  },
})
unwind.activate_session(source)
assert(#source.frames == 2 and #source.raw_frames == 3)
local original_notify = vim.notify
local messages = {}
vim.notify = function(msg)
  messages[#messages + 1] = msg
end

local function press(key)
  local map = vim.fn.maparg(key, 'n', false, true)
  assert(map.buffer == 1, key)
  map.callback()
end

local function inspect(command)
  if command then
    vim.cmd(command)
  else
    press('i')
  end
  assert(vim.bo.filetype == 'json')
  local lines = api.nvim_buf_get_lines(0, 0, -1, false)
  local filename = vim.fn.tempname()
  vim.cmd.write(vim.fn.fnameescape(filename))
  assert(vim.deep_equal(lines, vim.fn.readfile(filename)))
  press('q')
  return vim.json.decode(table.concat(lines, '\n')), lines
end

local function start(select_all)
  vim.cmd('UnwindWalkthroughStart')
  local unapproved = inspect()
  assert(messages[#messages]:find('unapproved', 1, true))
  if select_all then
    press('a')
  end
  local before, lines = inspect('UnwindExport mcp')
  press('y')
  local path = assert(messages[#messages]:match('published at (.+)$'))
  assert(vim.deep_equal(lines, vim.fn.readfile(path .. '/snapshot.json')))
  assert(vim.deep_equal(before, inspect()))
  assert(messages[#messages]:find('approved', 1, true) and not messages[#messages]:find('unapproved', 1, true))
  press('q')
  return path, before, unapproved
end

local origin = api.nvim_get_current_buf()
vim.cmd('UnwindExport mcp')
assert(api.nvim_get_current_buf() == origin and messages[#messages]:find('Choose an attachment', 1, true))
local directory, snap = start(false)
local second, other, initial = start(true)
assert(snap.version == 1 and #snap.evidence == 2 and #other.evidence == 3 and #initial.evidence == 2)
assert(snap.snapshot ~= other.snapshot and snap.evidence[2].id == 'frame-3')
assert(snap.evidence[1].column == 4 and snap.evidence[2].origin == 'manual')
assert(snap.evidence[1].method == nil and snap.evidence[1].note == nil)
assert(snap.evidence[1].file == 'payments.rb')
local begin = api.nvim_get_current_buf()
vim.cmd('UnwindExport mcp')
assert(api.nvim_get_current_buf() == begin and messages[#messages]:find('Choose an attachment', 1, true))

local empty = vim.empty_dict()
local function req(id, method, params)
  return vim.json.encode({ jsonrpc = '2.0', id = id, method = method, params = params })
end
local function call(id, name, args)
  return req(id, 'tools/call', { name = name, arguments = args })
end
local function propose(snapshot, steps)
  return { snapshot = snapshot, steps = steps }
end
local steps =
  { { id = 'frame-3', note = 'Inspect repeat frame-3' }, { id = 'frame-1', note = 'Check first occurrence' } }
local proposal = propose(snap.snapshot, steps)
local invalid = {
  propose(other.snapshot, steps),
  propose(snap.snapshot, { { id = 'frame-2', note = 'Excluded' } }),
  propose(snap.snapshot, { steps[1], steps[1] }),
  propose(snap.snapshot, {}),
  propose(snap.snapshot, { { id = {}, note = 'invalid' } }),
  propose(snap.snapshot, { { id = 'frame-1', note = ' 　' } }),
  propose(snap.snapshot, { { id = 'frame-1', note = 'line separator' } }),
  propose(snap.snapshot, { { id = 'frame-1', note = string.rep('α', 1001) } }),
  propose(snap.snapshot, { { id = 'frame-1', note = 'value', extra = 'invalid' } }),
}
local oversized = {}
for i = 1, 65 do
  oversized[i] = { id = 'frame-' .. i, note = 'Exceeds proposal limit' }
end
invalid[#invalid + 1] = propose(snap.snapshot, oversized)
local requests = {
  'bad json',
  '[]',
  '{"jsonrpc":"2.0","id":false,"method":"ping"}',
  req(
    1,
    'initialize',
    { protocolVersion = '2025-06-18', capabilities = empty, clientInfo = { name = 'fixture', version = '1' } }
  ),
  '{"jsonrpc":"2.0","method":"notifications/initialized"}',
  req(2, 'tools/list', empty),
  req(3, 'tools/call', 'invalid'),
  req(4, 'made_up', empty),
  call(5, 'read_investigation', empty),
  call(6, 'propose_walkthrough', proposal),
}
local editor_snapshot = attachment.capture(source).attachment
editor_snapshot.wire.snapshot = snap.snapshot
for i, args in ipairs(invalid) do
  requests[#requests + 1] = call(6 + i, 'propose_walkthrough', args)
  assert(not pcall(attachment.validate, editor_snapshot, args))
end

local function rpc(executable, path, lines, by_env)
  local args = { 'python3', base .. '/' .. executable }
  if not by_env then
    args[#args + 1] = path
  end
  local result = vim
    .system(args, {
      stdin = table.concat(lines, '\n') .. '\n',
      text = true,
      env = by_env and { UNWIND_EXCHANGE = path } or nil,
    })
    :wait()
  assert(result.code == 0, result.stderr)
  return vim.tbl_map(vim.json.decode, vim.split(vim.trim(result.stdout), '\n'))
end
local package = 'mcp/unwind/server.py'
for _, server in ipairs({ package, 'scripts/walkthrough_mcp.py' }) do
  local responses = rpc(server, directory, requests, server == package)
  for index, code in ipairs({ -32700, -32600, -32600 }) do
    assert(responses[index].error.code == code)
  end
  assert(responses[4].result.protocolVersion == '2025-06-18')
  assert(#responses[5].result.tools == 2)
  assert(responses[6].error.code == -32602 and responses[7].error.code == -32601)
  local result_text = responses[8].result.content[1].text
  assert(not result_text:find('": ', 1, true), 'MCP sends minified object text')
  assert(vim.deep_equal(vim.json.decode(result_text), snap))
  assert(vim.json.decode(responses[9].result.content[1].text).accepted == 2)
  for i = 10, #responses do
    assert(responses[i].result.isError and responses[i].result.content[1].text:find('^invalid_proposal:'))
  end
end
local continuation = { limit = 1, after = 'frame-1', snapshot = snap.snapshot }
local paged = rpc(package, directory, {
  call(1, 'read_investigation', { limit = 1 }),
  call(2, 'read_investigation', continuation),
  call(3, 'read_investigation', { after = 'frame-3', snapshot = snap.snapshot }),
  call(4, 'read_investigation', { after = 'frame-1' }),
  call(5, 'read_investigation', { after = 'frame-1', snapshot = other.snapshot }),
  call(6, 'read_investigation', { after = 'frame-2', snapshot = snap.snapshot }),
  call(7, 'read_investigation', { limit = 51 }),
  call(8, 'read_investigation', { limit = true }),
  call(9, 'read_investigation', { surprise = true }),
})
local first_page = vim.json.decode(paged[1].result.content[1].text)
assert(first_page.snapshot == snap.snapshot and first_page.next_after == 'frame-1')
assert(vim.deep_equal(first_page.evidence, { snap.evidence[1] }))
local last_page = vim.json.decode(paged[2].result.content[1].text)
assert(last_page.next_after == nil and vim.deep_equal(last_page.evidence, { snap.evidence[2] }))
assert(#vim.json.decode(paged[3].result.content[1].text).evidence == 0)
for index = 4, #paged do
  assert(paged[index].result.isError and paged[index].result.content[1].text:find('^invalid_arguments:'))
end
local invalid_snapshot = directory .. '/snapshot.json'
local snapshot_lines = vim.fn.readfile(invalid_snapshot)
local malformed = table.concat(snapshot_lines, '\n'):gsub('"snapshot"%s*:%s*"[^"]*"', '"snapshot":"\\ud800"', 1)
assert(malformed:find('\\ud800', 1, true))
assert(vim.fn.writefile(vim.split(malformed, '\n'), invalid_snapshot) == 0)
local bad_attachment = rpc(package, directory, { call(1, 'read_investigation', empty), req(2, 'ping', empty) })
assert(bad_attachment[1].result.isError and bad_attachment[2].result)
assert(vim.fn.writefile(snapshot_lines, invalid_snapshot) == 0)

assert(vim.fn.filereadable(second .. '/draft.json') == 0)
vim.cmd('UnwindWalkthroughOpen ' .. other.snapshot)
assert(state.current() == source)
vim.cmd('UnwindWalkthroughOpen ' .. snap.snapshot)
local session = state.current()
assert(session.origin == 'walkthrough' and #session.frames == 2)
assert(session.frames[1].note == steps[1].note)
local function check_jumps()
  for index = 1, 2 do
    local selected, opened = unwind.jump_to_frame(index)
    assert(selected and opened)
    assert(
      vim.uv.fs_realpath(api.nvim_buf_get_name(0)) == vim.uv.fs_realpath(vim.fs.joinpath(session.root, 'payments.rb')),
      api.nvim_buf_get_name(0)
    )
    assert(vim.fn.line('.') == 2 and vim.fn.col('.') == 4)
  end
end
check_jumps()
unwind.annotate(1)
annotation.submit('Edited in Unwind')
assert(session.frames[1].note == steps[1].note)
assert(trace.synchronize(trace.get(), session, { skip_confirm = true }))
assert(sessions.save_working(session, 'Walkthrough test', {}, session.root))
local loaded = sessions.load(session.root)[1]
assert(loaded.raw_frames[1].note == 'Edited in Unwind' and loaded.origin == 'walkthrough')
unwind.activate_session(loaded)
check_jumps()
api.nvim_buf_set_lines(0, 1, 2, false, { '-- changed source' })
vim.cmd('UnwindWalkthroughOpen ' .. snap.snapshot)
local selected, opened = unwind.jump_to_frame(2)
assert(selected and opened and state.current().frames[2].location_status.stale)
vim.cmd('UnwindWalkthroughClose ' .. snap.snapshot)
assert(vim.fn.isdirectory(directory) == 0 and vim.fn.isdirectory(second) == 1)
local unavailable = rpc(package, directory, { call(1, 'read_investigation', empty) })[1]
assert(unavailable.result.isError and not unavailable.result.content[1].text:find(directory, 1, true))
vim.ui.select = function(items, _, choose)
  assert(#items == 1 and items[1].id == other.snapshot)
  choose(items[1])
end
vim.cmd('UnwindWalkthroughClose')
assert(vim.fn.isdirectory(second) == 0)
vim.notify = original_notify

local imported = assert(unwind.ingest('payments.rb:2'))
assert(imported.origin == 'imported')
assert(sessions.save_working(imported, 'Imported test', sessions.load(imported.root), imported.root))
local reopened
for _, saved in ipairs(sessions.load(imported.root)) do
  if saved.id == imported.id then
    reopened = saved
  end
end
assert(reopened and reopened.origin == 'imported')
unwind.activate_session(reopened)
assert(vim.iter(api.nvim_list_wins()):any(function(window)
  return vim.wo[window].winbar:find('Imported stack trace', 1, true)
end))

-- An inspection from a normal window is a split. It can become the only window.
vim.cmd.UnwindWalkthrough()
press('q')
vim.cmd('UnwindExport mcp')
local inspection = api.nvim_get_current_buf()
assert(vim.bo[inspection].filetype == 'json')
vim.cmd.only()
press('q')
assert(not api.nvim_buf_is_valid(inspection) and #api.nvim_tabpage_list_wins(0) == 1)

print('--> A walkthrough retains runtime verification after saving and reopening')
local function git(...)
  local args = {
    'git',
    '-C',
    root,
    '-c',
    'commit.gpgsign=false',
    '-c',
    'user.name=Unwind Test',
    '-c',
    'user.email=unwind@example.invalid',
  }
  vim.list_extend(args, { ... })
  local result = vim.system(args, { text = true }):wait()
  assert(result.code == 0, result.stderr)
  return vim.trim(result.stdout)
end

git('init', '--quiet')
assert(vim.fn.writefile({ 'return 1' }, root .. '/runtime_check.lua') == 0)
git('add', 'runtime_check.lua')
git('commit', '-m', 'Runtime source')
local runtime = git('rev-parse', 'HEAD')
assert(vim.fn.writefile({ 'return 2' }, root .. '/runtime_check.lua') == 0)
git('commit', '-am', 'Local source')
local runtime_trace = assert(unwind.ingest('Runtime revision: ' .. runtime .. '\nruntime_check.lua:1'))
local runtime_frame = runtime_trace.raw_frames[1]
assert(runtime_frame.location_status.stale and not runtime_frame.source_anchor)
assert(sessions.add_frame(runtime_trace, { file = 'runtime_check.lua', line = 1, origin = 'manual' }))

vim.notify = function(message)
  messages[#messages + 1] = message
end
local runtime_exchange, runtime_attachment = start(false)
local submitted = rpc(package, runtime_exchange, {
  call(1, 'propose_walkthrough', propose(runtime_attachment.snapshot, {
    { id = 'frame-1', note = 'Inspect the runtime frame' },
    { id = 'frame-2', note = 'Inspect the local step' },
  })),
})[1]
assert(not submitted.result.isError)
vim.cmd.UnwindWalkthroughOpen(runtime_attachment.snapshot)
local runtime_draft = assert(state.current())
assert(runtime_draft ~= runtime_trace and runtime_draft.runtime_sha == runtime)
local function check_runtime_draft(draft)
  assert(draft.origin == 'walkthrough')
  assert(draft.raw_frames[1].origin == 'manual' and draft.raw_frames[2].origin == 'manual')
  assert(draft.raw_frames[1].location_status.stale, 'walkthrough lost the runtime mismatch')
  assert(not draft.raw_frames[2].location_status.stale, 'a local step was compared to the runtime revision')
  local selected_runtime, opened_runtime = unwind.jump_to_frame(1)
  assert(selected_runtime and opened_runtime)
  assert(messages[#messages]:find('Opened the recorded line in changed source', 1, true))
end
check_runtime_draft(runtime_draft)
local saved_runtime = sessions.load(root)
assert(sessions.save_working(runtime_draft, 'Runtime walkthrough', saved_runtime, root))
local reloaded_runtime = vim.iter(sessions.load(root)):find(function(saved)
  return saved.id == runtime_draft.id
end)
unwind.activate_session(assert(reloaded_runtime))
check_runtime_draft(reloaded_runtime)
vim.cmd.UnwindWalkthroughClose(runtime_attachment.snapshot)
vim.notify = original_notify
