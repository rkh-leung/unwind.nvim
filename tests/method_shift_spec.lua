local env = require('tests.helpers.environment')
local isolated = env.setup_isolated_env()
local root = (vim.uv or vim.loop).fs_realpath(env.create_temp_dir('unwind_method_shift_'))
local file = root .. '/billing.lua'
local original_dir = vim.fn.getcwd()
vim.opt.runtimepath:prepend(original_dir)
local api = vim.api
local unwind = require('unwind')
local state = require('unwind.state')
local sessions = require('unwind.sessions')
local trace = require('unwind.buffer')
local sidebar = require('unwind.sidebar')
local export = require('unwind.export')
local persistence = require('unwind.persistence')

local method = { 'local function process_data(value)', '  local total = value + 1', '  return total', 'end' }
local shifted = vim.list_extend({ '-- added above the method', '' }, method)
local function write(lines)
  assert(vim.fn.writefile(lines, file) == 0)
end
local function has(text, pattern)
  assert(text:find(pattern, 1, true), pattern .. ' missing from ' .. text)
end
local function git(...)
  local args = {
    'git',
    '-C',
    root,
    '-c',
    'user.name=Unwind Test',
    '-c',
    'user.email=test@example.invalid',
    '-c',
    'commit.gpgsign=false',
  }
  vim.list_extend(args, { ... })
  local result = vim.system(args, { text = true }):wait()
  assert(result.code == 0, result.stderr)
  return vim.trim(result.stdout)
end
local function commit(message)
  git('add', 'billing.lua')
  git('commit', '-m', message)
  return git('rev-parse', 'HEAD')
end
local function lines(buf)
  return table.concat(api.nvim_buf_get_lines(buf, 0, -1, false), '\n')
end
local function disk_frame()
  return sessions.load(root)[1].raw_frames[1]
end

vim.cmd.runtime('plugin/unwind.lua')
unwind.setup({ confirm_sync = false })
vim.cmd.cd(vim.fn.fnameescape(root))
state.set_root(root)
vim.o.autoread = true
write(method)
vim.cmd.edit(file)
local source = api.nvim_get_current_buf()
local captured_text = 'billing.lua:2:3 in process_data'
local session = sessions.create({
  root = root,
  frames = {
    { file = 'billing.lua', line = 2, col = 3, method = 'process_data', note = 'Keep me', raw_line = captured_text },
  },
})
assert(sessions.save_working(session, 'Process data', state.ensure_sessions_loaded(root), root))
unwind.activate_session(session)
local original = session.raw_frames[1]
assert(original.method_anchor.offset == 1 and #original.method_anchor.digest == 64)
assert(vim.deep_equal(original.method_anchor, disk_frame().method_anchor))
local trace_buf = api.nvim_win_get_buf(assert(sidebar.get_sidebar_win()))

print('--> Legacy frames and unavailable parsers fall back to the recorded line')
local revisions = require('unwind.revisions')
local git_context = require('unwind.git').context
local legacy = vim.tbl_extend('force', {}, original)
legacy.method_anchor = nil
assert(not revisions.check(session, legacy, git_context()).stale)
local get_parser = vim.treesitter.get_string_parser
vim.treesitter.get_string_parser = function()
  error('parser unavailable')
end
assert(not revisions.check(session, original, git_context()).stale)
write(shifted)
local unverifiable = revisions.check(session, original, git_context())
vim.treesitter.get_string_parser = get_parser
assert(unverifiable.stale and not unverifiable.line)
assert(revisions.check(session, legacy, git_context()).stale)
write(method)
vim.cmd('edit!')

print('--> Saving source updates the sidebar and navigation without updating persisted coordinates')
local system = vim.system
local git_calls = 0
vim.system = function(args, ...)
  if args[1] == 'git' then
    git_calls = git_calls + 1
  end
  return system(args, ...)
end
local source_win = api.nvim_get_current_win()
api.nvim_buf_set_lines(source, 0, 0, false, { shifted[1], shifted[2] })
vim.cmd.write()
vim.system = system
assert(git_calls == 0 and api.nvim_get_current_win() == source_win)
has(lines(trace_buf), ':4~')
assert(not vim.bo[trace_buf].modified and not session.raw_frames[1].location_status.stale)
assert(disk_frame().line == 2 and original.line == 2)
local selected, opened = unwind.jump_to_frame(1)
assert(selected and opened and vim.deep_equal(api.nvim_win_get_cursor(0), { 4, 2 }))
require('unwind.navigation').quickfix(session)
local item = vim.fn.getqflist()[1]
assert(item.valid == 1 and item.lnum == 4)
vim.cmd.cclose()
-- Closing quickfix can return to the trace sidebar on Neovim 0.10.
api.nvim_set_current_win(source_win)
local report = export.build(session)
has(table.concat(report.lines, '\n'), 'Current line: 4 (unchanged method)')
assert(report.manifest.unavailable_sources == 1)

print('--> Native quickfix jumps use the source that was checked')
for _, scenario in ipairs({
  { name = 'autoread reloads a clean buffer', autoread = true, valid = 1, line = 5 },
  { name = 'a clean buffer with noautoread is left alone', autoread = false, valid = 0 },
  { name = 'an edited buffer keeps its unsaved source', autoread = true, edited = true, valid = 1, line = 5 },
}) do
  api.nvim_set_current_win(source_win)
  write(shifted)
  vim.cmd('edit!')
  vim.bo[source].autoread = scenario.autoread
  local before = vim.uv.fs_stat(file).mtime.sec
  local moved = vim.list_extend({ '-- another insertion' }, shifted)
  if scenario.edited then
    api.nvim_buf_set_lines(source, 0, -1, false, moved)
  else
    write(moved)
    assert(vim.uv.fs_utime(file, before + 2, before + 2))
    assert(api.nvim_buf_get_lines(source, 3, 4, false)[1] == method[2], scenario.name)
  end

  vim.cmd.UnwindQuickfix()
  local entry = vim.fn.getqflist()[1]
  assert(entry.valid == scenario.valid, scenario.name .. ': incorrect quickfix validity')
  if scenario.line then
    assert(entry.lnum == scenario.line, scenario.name .. ': incorrect quickfix coordinate')
    vim.cmd.cfirst()
    assert(
      api.nvim_get_current_buf() == source and api.nvim_get_current_line() == method[2],
      scenario.name .. ': native quickfix jump landed on different text'
    )
  else
    assert(entry.bufnr == 0 and entry.text:find('[STALE]', 1, true), scenario.name)
    assert(api.nvim_buf_get_lines(source, 3, 4, false)[1] == method[2], scenario.name)
    api.nvim_set_current_win(source_win)
    local cursor = api.nvim_win_get_cursor(source_win)
    pcall(vim.cmd.cfirst)
    assert(
      api.nvim_get_current_buf() == source and vim.deep_equal(api.nvim_win_get_cursor(source_win), cursor),
      scenario.name .. ': the invalid entry should have no jump target'
    )
  end
  assert(vim.bo[source].modified == (scenario.edited == true), scenario.name)
  assert(disk_frame().line == 2, 'Quickfix must leave committed coordinates alone')
  vim.cmd.cclose()
end
api.nvim_set_current_win(source_win)
write(shifted)
vim.cmd('edit!')
vim.bo[source].autoread = true

print('--> A stale preview and an unsaved source edit each prevent syncing')
api.nvim_buf_set_lines(source, 4, 5, false, { '  return total + 1' })
assert(not trace.synchronize(trace_buf, session) and disk_frame().line == 2)
vim.cmd('edit!')
local changed = vim.deepcopy(shifted)
changed[5] = '  return total + 1'
write(changed)
assert(not trace.synchronize(trace_buf, session) and disk_frame().line == 2)
write(shifted)
vim.cmd('edit!')
vim.cmd.UnwindRefresh()

print('--> Sync persists verified coordinates and staged edits in one transaction')
api.nvim_buf_set_lines(trace_buf, -1, -1, false, { 'billing.lua:5' })
local save = persistence.save
persistence.save = function()
  return false
end
assert(not trace.synchronize(trace_buf, session))
persistence.save = save
assert(session.raw_frames[1] == original and disk_frame().line == 2 and vim.bo[trace_buf].modified)
api.nvim_set_current_win(assert(sidebar.get_sidebar_win()))
vim.cmd('normal =')
assert(#session.raw_frames == 2)
local synced = disk_frame()
assert(synced.line == 4 and synced.original_location.line == 2 and synced.col == 3)
assert(synced.note == 'Keep me' and synced.raw_line == captured_text and synced.origin == original.origin)
assert(session.raw_frames[1].uid == original.uid and not vim.bo[trace_buf].modified)
assert(not lines(trace_buf):find(':4~', 1, true))

print('--> External edits and reopen use the verified disk source')
unwind.clear()
state.reset()
state.set_root(root)
session = state.ensure_sessions_loaded(root)[1]
local twice_shifted = vim.list_extend({ '-- another insertion' }, shifted)
write(twice_shifted)
unwind.activate_session(session)
has(lines(trace_buf), ':5~')
assert(disk_frame().line == 4 and session.raw_frames[1].location_status.line == 5)
assert(api.nvim_get_current_buf() == source and api.nvim_win_get_cursor(0)[1] == 5)
api.nvim_buf_set_lines(source, 0, -1, false, { '-- outdated buffer' })
vim.bo[source].modified = false
write(shifted)
report = export.build(session)
has(table.concat(report.lines, '\n'), 'return total')
assert(report.manifest.unavailable_sources == 0, 'verified export without Git uses disk when the buffer is outdated')
vim.cmd('edit!')

print('--> Changed, ambiguous and missing methods require review')
write(changed)
vim.cmd.UnwindRefresh()
local status = session.raw_frames[1].location_status
assert(status.stale and not status.line)
has(status.reason, 'recorded method changed')
has(lines(trace_buf), 'Stale ')
api.nvim_set_current_win(assert(sidebar.get_sidebar_win()))
vim.cmd('normal R')
local repair = api.nvim_get_current_buf()
assert(api.nvim_buf_get_name(repair):find('unwind://repair/', 1, true))
has(lines(repair), '# 1\tbilling.lua:4:3')
vim.cmd.write()
assert(vim.wait(1000, function() return not api.nvim_buf_is_valid(repair) end))
assert(not vim.bo[trace_buf].modified and session.raw_frames[1].location_status.stale)
assert(disk_frame().line == 4)
local duplicate = vim.list_extend(vim.deepcopy(changed), method)
write(duplicate)
vim.cmd.UnwindRefresh()
status = session.raw_frames[1].location_status
assert(status.stale and not status.line)
has(status.reason, 'Several methods')
assert(vim.fn.rename(file, root .. '/renamed.lua') == 0)
vim.cmd.UnwindRefresh()
assert(session.raw_frames[1].location_status.stale and not session.raw_frames[1].location_status.line)
assert(vim.fn.writefile(shifted, root .. '/renamed.lua') == 0)
session.raw_frames[1].resolved_path = root .. '/renamed.lua'
local remapped = revisions.check(session, session.raw_frames[1], git_context())
assert(remapped.stale and not remapped.line, 'matching content in a newly resolved path needs explicit replacement')
assert(disk_frame().line == 4)

print('--> A real branch switch and rebase preserve checkout provenance on verified sync')
unwind.clear()
state.reset()
state.set_root(root)
git('init', '--initial-branch=main')
write(method)
local base = commit('Initial billing')
vim.cmd.edit(file)
vim.cmd('edit!')
session = sessions.create({ root = root, frames = { { file = 'billing.lua', line = 2 } } })
assert(sessions.save_working(session, 'Checkout trace', state.ensure_sessions_loaded(root), root))
git('switch', '-c', 'topic')
write(shifted)
local topic = commit('Insert above method')
git('switch', 'main')
git('commit', '--allow-empty', '-m', 'Advance main')
git('switch', 'topic')
git('rebase', 'main')
local rebased = git('rev-parse', 'HEAD')
assert(topic ~= rebased)
unwind.activate_session(session)
local frame = session.raw_frames[1]
assert(frame.location_status.line == 4 and frame.location_status.changed)
assert(frame.location_status.recorded.sha == base and frame.location_status.current.sha == rebased)
trace_buf = api.nvim_win_get_buf(assert(sidebar.get_sidebar_win()))
assert(trace.synchronize(trace_buf, session))
local reloaded = sessions.load(root)[2]
assert(reloaded.raw_frames[1].line == 4)
assert(reloaded.raw_frames[1].checkout.override.sha == rebased)
assert(reloaded.raw_frames[1].original_location.line == 2)
assert(reloaded.checkout_revisions[root].sha == base)

unwind.clear()
vim.cmd.cd(vim.fn.fnameescape(original_dir))
isolated.cleanup()
env.cleanup_all()
