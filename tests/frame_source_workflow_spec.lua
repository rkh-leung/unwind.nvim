local environment = require('tests.helpers.environment')
local isolated = environment.setup_isolated_env()
local api = vim.api
local state = require('unwind.state')
local trace = require('unwind.buffer')
local ui = require('unwind.ui')
local unwind = require('unwind')
local annotation = require('tests.helpers.annotation')
local cwd = vim.fn.getcwd()
vim.opt.runtimepath:prepend(cwd)
vim.cmd.runtime('plugin/unwind.lua')
unwind.setup({ keymaps = false, confirm_sync = false })
local failures = {}

local function workflow(name, run)
  local root = assert(vim.uv.fs_realpath(environment.create_temp_dir('frame_source_')))
  vim.cmd.cd(vim.fn.fnameescape(root))
  local ok, err = xpcall(function()
    assert(vim.fn.writefile({ '-- original comment', 'return 1', 'return 2' }, root .. '/source.lua') == 0)
    run(root)
  end, debug.traceback)
  if not ok then
    failures[#failures + 1] = name .. '\n' .. err
  end
  vim.cmd.cclose()
  if trace.get() then
    vim.bo[trace.get()].modified = false
  end
  unwind.clear()
  state.reset()
end

local function pending_annotation(frame, session)
  local prompt = ui.prompt_input
  local submit
  ui.prompt_input = function(_, _, callback)
    submit = callback
  end
  local ok, err
  if session then
    ok, err = pcall(unwind.annotate, frame, session)
  else
    ok, err = pcall(vim.cmd, 'UnwindAnnotate')
  end
  ui.prompt_input = prompt
  assert(ok, err)
  return assert(submit)
end

workflow('the bundled call trace flags declarations that moved before import', function(root)
  local sidebar = require('unwind.sidebar')
  local fixture = cwd .. '/doc/unwind_call_trace.txt'
  local rows = vim.fn.readfile(fixture)
  local coordinates = {}
  for _, row in ipairs(rows) do
    local name, line = row:match('^%s+at ([%w_]+) %(lua/unwind/init%.lua:(%d+):1%)$')
    if name and not coordinates[name] then
      coordinates[name] = tonumber(line)
    end
  end

  -- Reproduce the drift independently of further edits to the plugin itself.
  local path = root .. '/lua/unwind/init.lua'
  vim.fn.mkdir(vim.fs.dirname(path), 'p')
  local lines = {}
  local function write_source(shift)
    local last = math.max(coordinates.ingest_clipboard, coordinates.prepare_import) + shift + 2
    for i = 1, last do
      lines[i] = '-- padding'
    end
    lines[coordinates.ingest_clipboard + shift] = 'local function ingest_clipboard() end'
    lines[coordinates.prepare_import + shift] = 'local function prepare_import() end'
    assert(vim.fn.writefile(lines, path) == 0)
  end
  write_source(4)

  vim.cmd.Unwind(fixture)
  assert(vim.wait(5000, function()
    return state.current() and sidebar.is_open()
  end), 'the bundled trace should open')
  local session = state.current()
  local buf = trace.get()
  local win = assert(sidebar.get_sidebar_win())
  local ns = assert(api.nvim_get_namespaces().unwind_sidebar)
  local footer = api.nvim_eval_statusline(vim.wo[win].statusline, { winid = win, maxwidth = 36 }).str
  assert(footer:find('R repair', 1, true), 'the stale trace advertises bulk repair')
  local function has_error_label(index, row)
    local _, start_col = row:find('^%^%d+ ')
    local marks = api.nvim_buf_get_extmarks(buf, ns, { index - 1, 0 }, { index - 1, -1 }, { details = true })
    return vim.iter(marks):any(function(mark)
      return mark[3] == start_col and mark[4].end_col == start_col + #'Stale' and mark[4].hl_group == 'DiagnosticError'
    end)
  end
  local function check_frame(index, name, stale)
    local frame = session.frames[index]
    assert(frame.method == name and frame.line == coordinates[name])
    local selected, jumped = unwind.jump_to_frame(index)
    assert(selected and session.active_index == index and jumped)
    assert(api.nvim_win_get_cursor(0)[1] == frame.line, 'navigation keeps the recorded coordinate')
    local row = api.nvim_buf_get_lines(buf, index - 1, index, false)[1]
    assert(row:match(':' .. frame.line .. '$'), row)
    assert((row:match('^%^%d+ Stale ') ~= nil) == stale, row)
    assert(has_error_label(index, row) == stale, 'the row must highlight exactly the stale label')
  end
  check_frame(2, 'ingest_clipboard', true)
  check_frame(3, 'prepare_import', true)
  assert(not session.frames[2].source_anchor, 'the unrelated line should not become the recorded source')

  api.nvim_win_set_width(win, 18)
  api.nvim_exec_autocmds('WinResized', {})
  assert(api.nvim_win_get_width(win) == 18)
  check_frame(2, 'ingest_clipboard', true)
  check_frame(3, 'prepare_import', true)

  api.nvim_set_current_win(win)
  vim.cmd('normal R')
  assert(vim.wait(3000, function()
    return api.nvim_buf_get_name(0):find('unwind://repair/', 1, true) ~= nil
  end))
  local repair = api.nvim_get_current_buf()
  local proposal
  for _, line in ipairs(api.nvim_buf_get_lines(repair, 0, -1, false)) do
    if line:match('^2\t') then
      proposal = line
      break
    end
  end
  assert(proposal and proposal:find(('init.lua:%d:1'):format(coordinates.ingest_clipboard + 4), 1, true))
  api.nvim_buf_set_lines(repair, 0, -1, false, { proposal })
  vim.cmd.write()
  assert(vim.wait(1000, function() return not api.nvim_buf_is_valid(repair) end))
  assert(session.frames[2].line == coordinates.ingest_clipboard and vim.bo[buf].modified)
  local count = #session.frames
  local draft = api.nvim_buf_get_lines(buf, 1, 2, false)[1]
  assert(draft:match(':' .. (coordinates.ingest_clipboard + 4) .. '$'), draft)
  assert(trace.synchronize(buf, session))
  assert(#session.frames == count, 'repair replaces the occurrence in place')
  assert(session.frames[2].line == coordinates.ingest_clipboard + 4)
  assert(session.frames[2].original_location.line == coordinates.ingest_clipboard)
  assert(not (session.frames[2].location_status or {}).stale)

  assert(select(2, unwind.jump_to_frame(3)))
  write_source(0)
  vim.cmd('edit!')
  unwind.refresh_availability()
  check_frame(3, 'prepare_import', false)
end)

workflow('bulk repair preserves a hash in a destination with and without a comment', function(root)
  local sidebar = require('unwind.sidebar')
  local path = root .. '/next # revision.lua'
  assert(vim.fn.writefile({ 'return 3', 'return 4' }, path) == 0)
  local session = assert(unwind.ingest('source.lua:99\nsource.lua:100\nsource.lua:101'))
  sidebar.open(session)
  api.nvim_set_current_win(assert(sidebar.get_sidebar_win()))
  vim.cmd('normal R')
  local repair = api.nvim_get_current_buf()
  api.nvim_buf_set_lines(repair, 0, -1, false, {
    '1 next # revision.lua:1:1 # source.lua:99:1 · manual destination',
    '2 next # revision.lua:2:1',
    '3 next # revision.lua:2:1\t# source.lua:101:1 · manual destination',
  })
  vim.cmd.write()
  assert(vim.wait(1000, function()
    return not api.nvim_buf_is_valid(repair)
  end), 'repairs containing a hash should stage')
  assert(trace.synchronize(trace.get(), session))
  for index, frame in ipairs(session.raw_frames) do
    assert(frame.path == path and frame.line == math.min(index, 2) and frame.original_location.line == 98 + index)
  end
end)

workflow('large repair scans and validates across editor turns and rejects stale input', function()
  local sidebar = require('unwind.sidebar')
  local source = require('unwind.source')
  local git = require('unwind.git')
  local count = 40
  local session = assert(unwind.ingest(table.concat(vim.fn['repeat']({ 'source.lua:99' }, count), '\n')))
  sidebar.open(session)
  local trace_win = assert(sidebar.get_sidebar_win())
  local trace_buf = assert(trace.get())
  api.nvim_set_current_win(trace_win)

  local real_time, review, anchor = vim.uv.hrtime, source.review, git.anchor
  local clock, reviewed, reviewed_at_tick = real_time(), 0, nil
  local validated, validated_at_tick = 0, nil
  local ok, err = xpcall(function()
    vim.uv.hrtime = function()
      clock = clock + 2 * 1000000
      return clock
    end
    source.review = function(...)
      reviewed = reviewed + 1
      if reviewed == 1 then
        vim.schedule(function()
          reviewed_at_tick = reviewed
        end)
      end
      return review(...)
    end
    vim.cmd('normal R')
    assert(api.nvim_get_current_buf() == trace_buf and reviewed == 0, 'large review should return to the editor')
    assert(vim.wait(3000, function()
      return api.nvim_buf_get_name(0):find('unwind://repair/', 1, true) ~= nil
    end))
    assert(reviewed == count and reviewed_at_tick and reviewed_at_tick < count, 'scan did not yield mid-batch')
    source.review = review

    local repair = api.nvim_get_current_buf()
    local rows = {}
    for index = 1, count do
      rows[index] = index .. ' source.lua:2:1'
    end
    api.nvim_buf_set_lines(repair, 0, -1, false, rows)
    git.anchor = function(...)
      validated = validated + 1
      if validated == 1 then
        vim.schedule(function()
          validated_at_tick = validated
          api.nvim_buf_set_lines(repair, 0, 1, false, { '1 source.lua:3:1' })
        end)
      end
      return anchor(...)
    end
    local notify, stale = vim.notify, false
    vim.notify = function(message, ...)
      stale = stale or message:find('Repair validation skipped', 1, true) ~= nil
      notify(message, ...)
    end
    local wrote, failure = pcall(function()
      vim.cmd.write()
      assert(validated == 0 and not vim.bo[trace_buf].modified, 'large validation must be deferred')
      assert(vim.wait(3000, function()
        return stale
      end))
    end)
    vim.notify = notify
    assert(wrote, failure)
    assert(validated_at_tick and validated_at_tick < count and not vim.bo[trace_buf].modified)
    assert(vim.bo[repair].modified and api.nvim_buf_get_lines(repair, 0, 1, false)[1] == '1 source.lua:3:1')

    validated, validated_at_tick = 0, nil
    git.anchor = function(...)
      validated = validated + 1
      if validated == 1 then
        vim.schedule(function()
          validated_at_tick = validated
        end)
      end
      return anchor(...)
    end
    vim.cmd.write()
    assert(vim.wait(3000, function()
      return not api.nvim_buf_is_valid(repair)
    end))
    assert(validated == count and validated_at_tick and validated_at_tick < count, 'validation did not yield mid-batch')
    assert(vim.bo[trace_buf].modified and session.raw_frames[1].line == 99)
    assert(trace.synchronize(trace_buf, session))
    assert(session.raw_frames[1].line == 3 and session.raw_frames[count].line == 2)
  end, debug.traceback)
  vim.uv.hrtime, source.review, git.anchor = real_time, review, anchor
  assert(ok, err)
end)

workflow('bulk repair stages selected and manual destinations in one undoable change', function(root)
  local sidebar = require('unwind.sidebar')
  local sessions = require('unwind.sessions')
  local method_file = root .. '/moved.lua'
  local text_file = root .. '/plain.txt'
  local ambiguous_file = root .. '/ambiguous.txt'
  local methods = {
    '-- unrelated first line',
    '-- unrelated second line',
    'local function primary() end',
    'local function secondary() end',
  }
  assert(vim.fn.writefile(methods, method_file) == 0)
  assert(vim.fn.writefile({ 'unique recorded line', 'another line' }, text_file) == 0)
  assert(vim.fn.writefile({ 'repeated text' }, ambiguous_file) == 0)
  local session = assert(unwind.ingest(table.concat({
    'at primary (moved.lua:1:1)',
    'at secondary (moved.lua:2:1)',
    'plain.txt:1',
    'vendor/bundle/missing.lua:8',
    'ambiguous.txt:1',
  }, '\n')))
  unwind.annotate(1)
  annotation.submit('Preserve this note')
  assert(trace.synchronize(trace.get(), session))
  assert(sessions.set_filter(session, true))
  assert(#session.frames == 4, 'the fourth frame is hidden by the filter')
  assert(sessions.save_working(session, 'Bulk repairs', state.ensure_sessions_loaded(root), root))
  assert(vim.fn.writefile({ 'inserted line', 'unique recorded line', 'another line' }, text_file) == 0)
  assert(vim.fn.writefile({ 'different text', 'repeated text', 'repeated text' }, ambiguous_file) == 0)
  sidebar.open(session)
  local trace_win = assert(sidebar.get_sidebar_win())
  local clean_rows = api.nvim_buf_get_lines(trace.get(), 0, -1, false)
  api.nvim_set_current_win(trace_win)
  vim.cmd('normal R')
  local repair_buf = api.nvim_get_current_buf()
  assert(api.nvim_buf_get_name(repair_buf):find('unwind://repair/', 1, true))
  local repair_commands = api.nvim_buf_get_commands(repair_buf, {})
  assert(not repair_commands.W and not repair_commands.Write)
  local rows = api.nvim_buf_get_lines(repair_buf, 0, -1, false)
  local proposals = {}
  local first_proposal_row
  for row_index, row in ipairs(rows) do
    local id = tonumber(row:match('^#?%s*(%d+)\t'))
    if id then
      proposals[id] = row
      if id == 1 then
        first_proposal_row = row_index
      end
    end
  end
  assert(proposals[1]:find('moved.lua:3:1', 1, true))
  assert(proposals[2]:find('moved.lua:4:1', 1, true))
  assert(proposals[3]:find('plain.txt:2:1', 1, true) and proposals[3]:find('matching source line', 1, true))
  assert(proposals[4]:match('^# '), 'missing source requires an explicit destination')
  assert(proposals[5]:match('^# '), 'repeated text must not select a destination automatically')
  local function highlight(row, column)
    return vim.fn.synIDattr(vim.fn.synID(row, column, 1), 'name')
  end
  assert(highlight(first_proposal_row, proposals[1]:find('moved.lua:3:1', 1, true)) == 'DiffAdd',
    'new coordinates use the added-line highlight')
  assert(highlight(first_proposal_row, proposals[1]:find('moved.lua:1:1', 1, true)) == 'DiffDelete',
    'recorded coordinates use the removed-line highlight')
  assert(highlight(first_proposal_row, proposals[1]:find('matching declaration', 1, true)) ~= 'DiffDelete')
  local edited = proposals[1]:gsub('moved.lua:3:1', 'new path.lua:4:1', 1)
  api.nvim_buf_set_lines(repair_buf, first_proposal_row - 1, first_proposal_row, false, { edited })
  assert(highlight(first_proposal_row, edited:find('new path.lua:4:1', 1, true)) == 'DiffAdd')
  assert(highlight(first_proposal_row, edited:find('moved.lua:1:1', 1, true)) == 'DiffDelete')

  api.nvim_buf_set_lines(repair_buf, 0, -1, false, { proposals[1], proposals[1] })
  vim.cmd.write()
  assert(api.nvim_get_current_buf() == repair_buf and not vim.bo[trace.get()].modified)
  assert(vim.fn.writefile(vim.list_extend({ '-- moved again' }, methods), method_file) == 0)
  api.nvim_buf_set_lines(repair_buf, 0, -1, false, { proposals[1] })
  vim.cmd.write()
  assert(api.nvim_get_current_buf() == repair_buf and not vim.bo[trace.get()].modified)
  assert(vim.fn.writefile(methods, method_file) == 0)
  api.nvim_buf_set_lines(repair_buf, 0, -1, false, { proposals[1], proposals[3], '4 source.lua:2:1' })
  vim.cmd.write()
  assert(vim.wait(1000, function()
    return not api.nvim_buf_is_valid(repair_buf)
  end), 'valid repairs were not staged')
  assert(vim.bo[trace.get()].modified)
  local before = sessions.load(root)[1].raw_frames
  assert(before[1].line == 1 and before[3].line == 1 and before[4].path == 'vendor/bundle/missing.lua')
  api.nvim_set_current_win(trace_win)
  vim.cmd.undo()
  assert(vim.deep_equal(api.nvim_buf_get_lines(trace.get(), 0, -1, false), clean_rows))
  local repainted = false
  vim.schedule(function()
    repainted = true
  end)
  assert(vim.wait(1000, function()
    return repainted
  end))
  vim.cmd.redo()
  assert(vim.bo[trace.get()].modified, 'redo restores the repair batch')

  vim.cmd('normal! Gosource.lua:3' .. string.char(27))
  local first_draft = api.nvim_buf_get_lines(trace.get(), 0, -1, false)
  vim.cmd('normal R')
  local canceled_repair = api.nvim_get_current_buf()
  api.nvim_buf_set_lines(canceled_repair, 0, -1, false, { '1 moved.lua:4:1' })
  vim.cmd('normal q')
  assert(not api.nvim_buf_is_valid(canceled_repair))
  assert(vim.deep_equal(api.nvim_buf_get_lines(trace.get(), 0, -1, false), first_draft))
  vim.cmd('normal R')
  local second_repair = api.nvim_get_current_buf()
  assert(api.nvim_buf_get_name(second_repair):find('unwind://repair/', 1, true), 'R reopens before sync')
  local next_proposals = {}
  for _, row in ipairs(api.nvim_buf_get_lines(second_repair, 0, -1, false)) do
    local id = tonumber(row:match('^(%d+)\t'))
    if id then
      next_proposals[id] = row
    end
  end
  assert(next_proposals[1]:find('moved.lua:3:1\t# moved.lua:1:1', 1, true))
  assert(next_proposals[4]:find('source.lua:2:1\t# vendor/bundle/missing.lua:8:1', 1, true))
  api.nvim_buf_set_lines(second_repair, 0, -1, false, {
    (next_proposals[1]:gsub('moved.lua:3:1', 'moved.lua:4:1', 1)),
    next_proposals[2],
    next_proposals[4],
  })
  vim.cmd.write()
  assert(vim.wait(1000, function()
    return not api.nvim_buf_is_valid(second_repair)
  end), 'the revised batch stages before sync')
  local still_saved = sessions.load(root)[1].raw_frames
  assert(still_saved[1].line == 1 and still_saved[2].line == 2 and still_saved[3].line == 1,
    'the revised batch stays off disk')
  vim.cmd.undo()
  assert(vim.deep_equal(api.nvim_buf_get_lines(trace.get(), 0, -1, false), first_draft))
  vim.cmd.redo()

  assert(trace.synchronize(trace.get(), session))
  local after = sessions.load(root)[1].raw_frames
  assert(#after == #before + 1 and after[1].line == 4 and after[1].original_location.line == 1)
  assert(after[1].note == 'Preserve this note')
  assert(after[2].line == 4 and after[2].original_location.line == 2, 'a skipped proposal can be staged later')
  assert(after[3].line == 2 and after[3].original_location.line == 1, 'omitting a staged row keeps its repair')
  assert(after[4].file == 'source.lua' and after[4].line == 2)
  assert(after[4].original_location.path == 'vendor/bundle/missing.lua')
  assert(after[5].line == 1 and not after[5].original_location)
  assert(after[6].file == 'source.lua' and after[6].line == 3, 'reopening repairs preserves manually typed rows')
end)

workflow('Raygun coordinates and fingerprints work without a language parser', function(root)
  local checkout = root .. '/src/Controllers/CheckoutController.cs'
  local payment = root .. '/src/Services/PaymentService.cs'
  vim.fn.mkdir(vim.fs.dirname(checkout), 'p')
  vim.fn.mkdir(vim.fs.dirname(payment), 'p')
  local lines = { 'class CheckoutController {' }
  for i = 2, 103 do
    lines[i] = '// padding'
  end
  lines[104] = 'void ProcessPayment(OrderRequest request) {}'
  lines[105] = '}'
  assert(vim.fn.writefile(lines, checkout) == 0)
  assert(vim.fn.writefile({ 'class PaymentService {}' }, payment) == 0)

  local get_parser = vim.treesitter.get_string_parser
  vim.treesitter.get_string_parser = function()
    error('No language parser installed')
  end
  local ok, session = pcall(unwind.ingest_file, cwd .. '/tests/fixtures/raygun_sample.txt')
  vim.treesitter.get_string_parser = get_parser
  assert(ok and session)
  local frames = session.frames
  assert(frames[1].line == 104 and frames[1].source_anchor and not frames[1].method_anchor)
  assert(frames[2].line == 42 and frames[2].location_status.stale)
  assert(select(2, unwind.jump_to_frame(1)))

  lines[104] = 'void ProcessPayment(OrderRequest request) { throw new Exception(); }'
  assert(vim.fn.writefile(lines, checkout) == 0)
  vim.cmd('edit!')
  local selected, opened = unwind.jump_to_frame(1)
  assert(selected and opened and frames[1].location_status.stale)
  local row = api.nvim_buf_get_lines(trace.get(), 0, 1, false)[1]
  assert(row:match('^%^%d+ Stale '), row)
end)

workflow('qualified method signatures can reveal a stale imported coordinate', function(root)
  local lines = { 'local function other() end', 'local function process() end' }
  assert(vim.fn.writefile(lines, root .. '/source.lua') == 0)
  local session = assert(unwind.ingest('at Service.process(Request request) in source.lua:line 1'))
  assert(session.frames[1].location_status.stale)
  assert(not session.frames[1].source_anchor)
end)

workflow('a delayed annotation follows the same occurrence through staged sync', function()
  local session = assert(unwind.ingest('source.lua:2\nsource.lua:2\nsource.lua:3'))
  unwind.jump_to_frame(2)
  local occurrence = session.frames[2].uid
  local submit = pending_annotation()
  vim.cmd.UnwindBuffer()
  local buf = trace.get()
  local rows = api.nvim_buf_get_lines(buf, 0, -1, false)
  api.nvim_buf_set_lines(buf, 0, -1, false, { rows[2], rows[3], rows[1] })
  assert(trace.synchronize(buf, session))
  assert(session.frames[session.active_index].uid == occurrence)
  submit('Second occurrence only')
  assert(session.raw_frames[1].note == nil)
  assert(trace.synchronize(buf, session))
  assert(session.raw_frames[1].note == 'Second occurrence only')
  assert(session.raw_frames[3].note == nil)
end)

workflow('a delayed annotation for an explicitly replaced location expires', function()
  local session = assert(unwind.ingest('source.lua:2\nsource.lua:2'))
  local submit = pending_annotation()
  api.nvim_win_set_cursor(0, { 3, 0 })
  vim.cmd('UnwindReplace 1')
  assert(trace.synchronize(trace.get(), session))
  assert(session.raw_frames[1].line == 3)
  submit('This text was for the old location')
  assert(session.raw_frames[1].note == nil and session.raw_frames[2].note == nil)
  assert(not trace.has_staged_edits(session), 'an expired annotation does not create a draft')
end)

workflow('Lua edits require an active trace and write only on sync', function(root)
  local saved = assert(unwind.ingest('source.lua:2'))
  local sessions = require('unwind.sessions')
  assert(sessions.save_working(saved, 'Inactive trace', state.ensure_sessions_loaded(root), root))
  local active = assert(unwind.ingest('source.lua:3'))
  local prompted, prompt = false, ui.prompt_input
  ui.prompt_input = function()
    prompted = true
  end
  unwind.annotate(saved.frames[1], saved)
  ui.prompt_input = prompt
  assert(not prompted and not unwind.delete_frame_from_session(saved, 1))
  assert(state.current() == active and sessions.load(root)[1].raw_frames[1].note == nil)

  unwind.activate_session(saved)
  local submit = pending_annotation(saved.frames[1], saved)
  api.nvim_win_set_cursor(0, { 3, 0 })
  vim.cmd('UnwindReplace 1')
  submit('Note on the repaired frame')
  assert(saved.raw_frames[1].line == 2 and saved.raw_frames[1].note == nil)
  assert(sessions.load(root)[1].raw_frames[1].note == nil)
  assert(trace.synchronize(trace.get(), saved))
  assert(saved.raw_frames[1].line == 3 and saved.raw_frames[1].note == 'Note on the repaired frame')
  assert(sessions.load(root)[1].raw_frames[1].note == 'Note on the repaired frame')
end)

workflow('invalid Lua navigation indices preserve the selection', function()
  local session = assert(unwind.ingest('source.lua:2\nsource.lua:3'))
  local selected, opened = unwind.jump_to_frame(1.5)
  assert(not selected and not opened)
  assert(not unwind.jump_to_file('1'))
  assert(session.active_index == 1 and api.nvim_get_current_line() == 'return 1')
end)

workflow('explicit invalid annotation indices leave the active frame untouched', function()
  local session = assert(unwind.ingest('source.lua:2\nsource.lua:3'))
  local prompt, opened = ui.prompt_input, 0
  ui.prompt_input = function()
    opened = opened + 1
  end
  local ok, err = pcall(function()
    for _, index in ipairs({ 0, -1, 3, 1.5, '1', false, math.huge, 0 / 0 }) do
      unwind.annotate(index)
    end
  end)
  ui.prompt_input = prompt
  assert(ok, err)
  assert(opened == 0 and not trace.has_staged_edits(session))
  assert(not session.raw_frames[1].note and not session.raw_frames[2].note)

  pending_annotation()('Annotate the active frame')
  assert(trace.synchronize(trace.get(), session))
  assert(session.raw_frames[1].note == 'Annotate the active frame' and not session.raw_frames[2].note)
end)

workflow('a redirected source jump preserves frame selection without moving the other buffer cursor', function(root)
  local session = assert(unwind.ingest('source.lua:2\nother.lua:2'))
  local other = root .. '/other.lua'
  assert(vim.fn.writefile({ 'return 3', 'return 4' }, other) == 0)
  local redirected = api.nvim_get_current_buf()
  api.nvim_win_set_cursor(0, { 1, 0 })
  api.nvim_create_autocmd('BufEnter', {
    pattern = other,
    once = true,
    callback = function()
      api.nvim_set_current_buf(redirected)
    end,
  })
  local selected, opened = unwind.jump_to_frame(2)
  assert(selected and not opened and session.active_index == 2)
  assert(api.nvim_get_current_buf() == redirected and api.nvim_win_get_cursor(0)[1] == 1)
end)

workflow('a source buffer callback can replace an incoming trace during its initial jump', function(root)
  local replacement
  api.nvim_create_autocmd('BufEnter', {
    pattern = root .. '/source.lua',
    once = true,
    callback = function()
      replacement = unwind.ingest('replacement.lua:1')
    end,
  })
  assert(unwind.ingest('source.lua:2') == nil)
  assert(replacement and state.current() == replacement)
end)

workflow('picker preview reads the same live source as a verified jump', function()
  local session = assert(unwind.ingest('source.lua:2'))
  local source = api.nvim_get_current_buf()
  api.nvim_buf_set_lines(source, 0, 1, false, { '-- unsaved preview marker' })
  local output
  local cached = package.loaded['fzf-lua']
  package.loaded['fzf-lua'] = {
    fzf_exec = function(entries, options)
      output = table.concat(options.preview({ entries[1] }), '\n')
      options.actions.default({ entries[1] })
    end,
  }
  local ok, err = pcall(unwind.search, { picker = 'fzf-lua' })
  package.loaded['fzf-lua'] = cached
  vim.bo[source].modified = false
  assert(ok, err)
  assert(state.current() == session and api.nvim_get_current_line() == 'return 1')
  assert(output:find('unsaved preview marker', 1, true), output)
end)

workflow('a newly available source can be jumped to, exported, and put in quickfix', function(root)
  local session = assert(unwind.ingest('future.lua:2'))
  assert(vim.fn.writefile({ '-- appeared after import', 'return 4' }, root .. '/future.lua') == 0)
  local report = require('unwind.export').build(session)
  assert(report.manifest.unavailable_sources == 0, vim.inspect(report.warnings))
  vim.cmd.UnwindQuickfix()
  local item = vim.fn.getqflist()[1]
  assert(item.valid == 1 and item.lnum == 2 and api.nvim_buf_get_name(item.bufnr) == root .. '/future.lua')
  vim.cmd.cclose()
  local _, opened = unwind.jump_to_frame(1)
  assert(opened and api.nvim_get_current_line() == 'return 4')
end)

workflow('quickfix keeps the original jump target for changed source', function(root)
  assert(unwind.ingest('source.lua:2'))
  assert(vim.fn.writefile({ '-- original comment', 'return 9', 'return 2' }, root .. '/source.lua') == 0)
  vim.cmd('edit!')
  vim.cmd.UnwindQuickfix()
  local item = vim.fn.getqflist()[1]
  assert(item.valid == 1 and item.text:find('[STALE]', 1, true))
  vim.cmd.cfirst()
  assert(api.nvim_win_get_cursor(0)[1] == 2 and api.nvim_get_current_line() == 'return 9')
end)

workflow('direct jumps and quickfix reject outdated buffers for frames without source fingerprints', function(root)
  local path = root .. '/later.txt'
  local session = assert(unwind.ingest('later.txt:1'))
  assert(not session.raw_frames[1].source_anchor)
  assert(vim.fn.writefile({ 'original text' }, path) == 0)
  vim.cmd.edit(vim.fn.fnameescape(path))
  local buf = api.nvim_get_current_buf()
  vim.bo[buf].autoread = false
  assert(vim.fn.writefile({ 'updated text' }, path) == 0)
  local selected, opened = unwind.jump_to_frame(1)
  vim.cmd.UnwindQuickfix()
  local item = vim.fn.getqflist()[1]
  assert(item.valid == 0 and item.text:find('[STALE]', 1, true))
  assert(selected and not opened and session.active_index == 1)
  assert(api.nvim_buf_get_lines(buf, 0, 1, false)[1] == 'original text')
end)

workflow('a loaded target honors the same nohidden failure contract as an unloaded target', function(root)
  local target = root .. '/other.lua'
  assert(vim.fn.writefile({ 'return 3' }, target) == 0)
  local loaded = vim.fn.bufadd(target)
  vim.fn.bufload(loaded)
  local session = assert(unwind.ingest('source.lua:2\nother.lua:1'))
  local old = api.nvim_get_current_buf()
  local hidden = vim.o.hidden
  vim.o.hidden = false
  api.nvim_buf_set_lines(old, 0, 1, false, { '-- unsaved change' })
  local ok, selected, opened = pcall(unwind.jump_to_frame, 2)
  vim.o.hidden = hidden
  assert(vim.bo[old].modified and api.nvim_get_current_buf() == old)
  vim.bo[old].modified = false
  assert(ok, selected)
  assert(selected and not opened and session.active_index == 2)
end)

workflow('a recorded line beyond EOF has no jump or quickfix destination', function(root)
  assert(vim.fn.writefile({ 'return 3' }, root .. '/other.lua') == 0)
  local session = assert(unwind.ingest('source.lua:2\nsource.lua:99\nother.lua:99'))
  local position = api.nvim_win_get_cursor(0)
  local selected, opened = unwind.jump_to_frame(2)
  assert(selected and not opened and session.active_index == 2)
  assert(vim.deep_equal(api.nvim_win_get_cursor(0), position))
  vim.cmd.UnwindQuickfix()
  local items = vim.fn.getqflist()
  assert(items[1].valid == 1 and items[1].lnum == 2)
  for index = 2, 3 do
    assert(items[index].valid == 0 and items[index].bufnr == 0)
    assert(items[index].text:find('outside the source file', 1, true))
  end
end)

workflow('file cycling groups a symlink and its target without collapsing their frames', function(root)
  local linked, err = vim.uv.fs_symlink(root .. '/source.lua', root .. '/alias.lua')
  if not linked and vim.fn.has('win32') == 1 then
    print('Skipping source symlink test: ' .. tostring(err))
    return
  end
  assert(linked, err)
  assert(vim.fn.writefile({ 'return 3' }, root .. '/other.lua') == 0)
  local session = assert(unwind.ingest('source.lua:2\nalias.lua:3\nother.lua:1'))
  assert(#session.frames == 3 and #session.files == 2)
  assert(session.frames[1].uid ~= session.frames[2].uid)
  assert(session.frames[1].file_index == session.frames[2].file_index)
  vim.cmd.UnwindNextFile()
  assert(session.active_index == 3 and vim.fn.expand('%:t') == 'other.lua')
  vim.cmd.UnwindPrevFile()
  assert(session.active_index == 1 and vim.fn.expand('%:t') == 'source.lua')
end)

workflow('source review matches the literal buffer name', function(root)
  local literal = root .. '/source[1].lua'
  local decoy = root .. '/source1.lua'
  assert(vim.fn.writefile({ 'return 1' }, literal) == 0)
  assert(vim.fn.writefile({ 'return 2' }, decoy) == 0)
  vim.fn.bufload(vim.fn.bufadd(decoy))
  local buf = vim.fn.bufadd(literal)
  vim.fn.bufload(buf)
  local source = require('unwind.source')
  local session = { root = root }
  local frame = { file = 'source[1].lua', line = 1 }
  assert(source.review(session, frame).buffer == buf)
  api.nvim_buf_delete(buf, { force = true })
  assert(source.review(session, frame).buffer == nil)
end)

vim.cmd.cd(vim.fn.fnameescape(cwd))
isolated.cleanup()
environment.cleanup_all()
assert(#failures == 0, table.concat(failures, '\n\n'))
