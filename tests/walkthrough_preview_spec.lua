-- Drive chat mappings through Neovim; simulate Codex at the process boundary.
local api = vim.api
local state = require('unwind.state')
local unwind = require('unwind')
local sidebar = require('unwind.sidebar')
vim.opt.runtimepath:prepend(vim.fn.getcwd())
vim.cmd('runtime plugin/unwind.lua')
local root = vim.fn.tempname()
vim.fn.mkdir(root .. '/vendor/bundle', 'p')
vim.cmd.cd(vim.fn.fnameescape(root))
vim.fn.writefile({ 'def process', '  settle', 'end' }, root .. '/payments.rb')
vim.fn.writefile({ 'def helper', 'end' }, root .. '/vendor/bundle/helper.rb')
local first = assert(unwind.ingest('payments.rb:2:4\nvendor/bundle/helper.rb:1\npayments.rb:2:4'))
state.set_current(first)
if not first.filter_enabled then
  unwind.toggle_filter()
end
assert(#first.raw_frames == 3 and #first.frames == 2)
sidebar.open(first)
local staged = api.nvim_win_get_buf(sidebar.get_sidebar_win())
local original_rows = api.nvim_buf_get_lines(staged, 0, -1, false)
api.nvim_buf_set_lines(staged, 0, -1, false, { 'staged.rb:99 only in the sidebar' })

local original_system = vim.system
local runs = {}
vim.system = function(argv, opts, cb)
  if argv[1] ~= 'codex' then
    return original_system(argv, opts, cb)
  end
  local run = { args = argv, cwd = opts.cwd, input = opts.stdin, complete = cb }
  runs[#runs + 1] = run
  assert(argv[#argv] == '-' and vim.tbl_contains(argv, '--json'))
  return {
    kill = function()
      run.cancelled = true
    end,
  }
end
local function press(key, mode)
  local map = vim.fn.maparg(key, mode or 'n', false, true)
  assert(map.buffer == 1, key)
  map.callback()
end
local function buffer_text(buf)
  return table.concat(api.nvim_buf_get_lines(buf or 0, 0, -1, false), '\n')
end
local function set_request(request)
  api.nvim_buf_set_lines(0, -2, -1, false, { request })
end
local function snapshot()
  press('i')
  local wire = vim.json.decode(buffer_text())
  press('q')
  return wire
end
local function stage(run, attachment, id, note)
  vim.fn.writefile(
    { vim.json.encode({ snapshot = attachment.snapshot, steps = { { id = id, note = note } } }) },
    run.cwd .. '/draft.json'
  )
end
local function response(reply, usage)
  return {
    code = 0,
    stdout = table.concat(
      vim.tbl_map(vim.json.encode, {
        { type = 'turn.started' },
        { type = 'item.completed', item = { type = 'mcp_tool_call' } },
        { type = 'item.completed', item = { type = 'agent_message', text = reply } },
        { type = 'turn.completed', usage = usage },
      }),
      '\n'
    ),
  }
end
local function finish(run, result, buf)
  run.complete(result)
  assert(vim.wait(2000, function()
    return vim.bo[buf].modifiable
  end))
  assert(vim.fn.isdirectory(run.cwd) == 0, 'Per-turn staging survives completion')
end
local function row(id)
  for i, line in ipairs(api.nvim_buf_get_lines(0, 0, -1, false)) do
    if line:match('^%[.%] ' .. id:gsub('%-', '%%-') .. ' ') then
      return i
    end
  end
  error('Missing row ' .. id)
end

vim.cmd('UnwindWalkthrough')
local chat = api.nvim_get_current_buf()
assert(api.nvim_win_get_config(0).relative == 'editor')
assert(not buffer_text():find('staged.rb', 1, true))
local initial = snapshot()
assert(#initial.evidence == 2 and initial.evidence[2].id == 'frame-3')
assert(#runs == 0)
api.nvim_win_set_cursor(0, { row('frame-1'), 0 })
vim.cmd('normal! Vj')
press('<Space>', 'x')
assert(#snapshot().evidence == 1 and snapshot().evidence[1].id == 'frame-3')
api.nvim_win_set_cursor(0, { row('frame-2'), 0 })
press('<Space>')
local chosen = snapshot()
assert(chosen.evidence[1].id == 'frame-2' and chosen.evidence[2].id == 'frame-3')
press('R')
assert(#snapshot().evidence == 2 and snapshot().evidence[1].id == 'frame-1')
set_request('Explain the repeat and propose a step.')
local approved = snapshot()
press('p')
local inspected = buffer_text()
press('q')
press('y')
press('y')
assert(#runs == 1 and runs[1].input == inspected)
assert(vim.deep_equal(approved, vim.json.decode(table.concat(vim.fn.readfile(runs[1].cwd .. '/snapshot.json'), '\n'))))
stage(runs[1], approved, 'frame-3', 'Keep this unique draft note')
press('o')
assert(state.current() == first and api.nvim_get_current_buf() == chat)
press('a')
local revised = snapshot()
assert(revised.snapshot ~= approved.snapshot and #revised.evidence == 3)
finish(
  runs[1],
  response('The repeated frame-3 is relevant.', {
    input_tokens = 120,
    cached_input_tokens = 100,
    output_tokens = 24,
  }),
  chat
)
assert(state.current() == first)
assert(buffer_text():find(approved.snapshot .. '/frame-3', 1, true))
assert(buffer_text():find('Tokens · 120 input (100 cached) · 24 output · MCP calls: 1', 1, true))
assert(#api.nvim_buf_get_extmarks(chat, api.nvim_get_namespaces().UnwindChatReply, 0, -1, {}) == 1)

set_request('Explain frame-2 in the new attachment.')
press('y')
assert(runs[2].input:find(approved.snapshot .. '/frame-3', 1, true))
assert(runs[2].input:find('Current attachment: ' .. revised.snapshot, 1, true))
assert(not runs[2].input:find('Keep this unique draft note', 1, true))
assert(not runs[2].input:find('120 input', 1, true))
stage(runs[2], revised, 'frame-2', 'Do not promote this cancelled proposal')
press('<C-c>')
assert(runs[2].cancelled)
assert(vim.fn.isdirectory(runs[2].cwd) == 0)
finish(runs[2], response('Late success despite cancellation'), chat)
assert(not buffer_text():find('Late success', 1, true))
press('y')
stage(runs[3], revised, 'frame-2', 'Do not promote this failed proposal')
finish(runs[3], { code = 0, stdout = '{"type":"turn.failed","error":{"message":"fixture failure"}}' }, chat)
assert(not buffer_text():find('Do not promote', 1, true))
press('y')
local incomplete = runs[#runs]
stage(incomplete, revised, 'frame-2', 'No completed event')
finish(incomplete, { code = 0, stdout = '{"type":"turn.started"}' }, chat)
assert(not buffer_text():find('No completed event', 1, true))
press('y')
local invalid = runs[#runs]
stage(invalid, revised, 'frame-999', 'Invalid proposed reference')
finish(invalid, response('The reply is still readable.'), chat)
assert(buffer_text():find('The reply is still readable.', 1, true))
assert(not buffer_text():find('Invalid proposed reference', 1, true))

vim.ui.select = function(items, _, choose)
  choose(items[1])
end
press('d')
press('x')
set_request('Explain this earlier draft step without rereading the attachment.')
press('p')
local explicit = buffer_text()
press('q')
press('y')
local plain_followup = runs[#runs]
assert(plain_followup.input == explicit and explicit:find('Keep this unique draft note', 1, true))
assert(explicit:find(approved.snapshot .. '/frame-3', 1, true))
assert(not explicit:find('read_investigation', 1, true))
assert(vim.fn.filereadable(plain_followup.cwd .. '/snapshot.json') == 0)
press('q')
finish(plain_followup, response('A reply while hidden.'), chat)

-- Restore the staged text before changing sessions so ordinary session guards can run.
assert(vim.bo[staged].modified)
api.nvim_buf_set_lines(staged, 0, -1, false, original_rows)
vim.bo[staged].modified = false
vim.cmd('UnwindWalkthrough')
assert(api.nvim_get_current_buf() == chat and buffer_text():find('A reply while hidden.', 1, true))
press('o')
local draft = state.current()
assert(draft ~= first and draft.raw_frames[1].note == 'Keep this unique draft note')
assert(draft.raw_frames[1].line == first.raw_frames[3].line and draft.raw_frames[1].col == first.raw_frames[3].col)
vim.cmd('UnwindWalkthrough')
assert(api.nvim_get_current_buf() ~= chat)
press('q')
unwind.activate_session(first)
vim.cmd('UnwindWalkthrough')
assert(api.nvim_get_current_buf() == chat)
set_request('Keep this request while switching traces.')
press('q')
local second = assert(unwind.ingest('payments.rb:1'))
assert(second.root == first.root and second.id ~= first.id)
vim.cmd('UnwindWalkthrough')
assert(api.nvim_get_current_buf() ~= chat and #snapshot().evidence == 1)
press('q')
unwind.activate_session(first)
first.raw_frames[1].line = 3
vim.cmd('UnwindWalkthrough')
assert(api.nvim_get_current_buf() == chat)
assert(buffer_text():find('earlier capture', 1, true) and buffer_text():find('Keep this request', 1, true))
press('r')
assert(not buffer_text():find('earlier capture', 1, true) and snapshot().evidence[1].line == 3)

vim.cmd('UnwindWalkthroughNew')
assert(api.nvim_get_current_buf() ~= chat and not buffer_text():find('A reply while hidden.', 1, true))
assert(not api.nvim_buf_is_valid(chat), 'A fresh chat should wipe the superseded completed chat')
vim.cmd('UnwindWalkthrough!')
local plain = api.nvim_get_current_buf()
assert(#snapshot().evidence == 0)
set_request('What is a Ruby retry?')
press('y')
local plain_run = runs[#runs]
assert(not plain_run.input:find('read_investigation', 1, true))
finish(plain_run, response('Runs the block again.'), plain)
assert(state.current() == first)

for _, scenario in ipairs({
  { resume = 'UnwindWalkthrough', fresh = 'UnwindWalkthroughNew', hidden = true, attachment = true },
  { resume = 'UnwindWalkthrough!', fresh = 'UnwindWalkthroughNew!' },
}) do
  vim.cmd(scenario.resume)
  local superseded = api.nvim_get_current_buf()
  set_request('This turn will be superseded.')
  press('y')
  local running = runs[#runs]
  assert(vim.fn.isdirectory(running.cwd) == 1)
  if scenario.attachment then
    local wire = vim.json.decode(table.concat(vim.fn.readfile(running.cwd .. '/snapshot.json'), '\n'))
    stage(running, wire, wire.evidence[1].id, 'Draft written just before replacement')
  end
  if scenario.hidden then
    press('q')
  end

  vim.cmd(scenario.fresh)
  local replacement = api.nvim_get_current_buf()
  assert(replacement ~= superseded and not api.nvim_buf_is_valid(superseded), scenario.fresh)
  assert(
    running.cancelled and vim.fn.isdirectory(running.cwd) == 0,
    'Replacement must cancel and clean up the old turn'
  )
  assert(state.current() == first)
  local fresh_text = buffer_text()
  running.complete(response('Late success from the superseded turn.'))
  local drained = false
  vim.schedule(function()
    drained = true
  end)
  assert(vim.wait(2000, function()
    return drained
  end))
  vim.cmd(scenario.resume)
  assert(api.nvim_get_current_buf() == replacement and buffer_text() == fresh_text)
  press('o')
  assert(state.current() == first and api.nvim_get_current_buf() == replacement, 'Old draft leaked into the new chat')
  if scenario.attachment then
    vim.cmd('UnwindWalkthrough!')
    assert(
      api.nvim_get_current_buf() == plain and buffer_text():find('Runs the block again.', 1, true),
      'Replacing a trace chat should preserve its free-text chat'
    )
  end
end
vim.system = original_system
