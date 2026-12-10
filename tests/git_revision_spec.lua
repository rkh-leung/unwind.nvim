local env = require('tests.helpers.environment')
local isolated = env.setup_isolated_env()
local uv = vim.uv or vim.loop
local workspace = env.create_temp_dir('unwind_git_spec_')
workspace = uv.fs_realpath(workspace) or workspace
local root, sibling = workspace .. '/project', workspace .. '/sibling'
local original_dir = vim.fn.getcwd()
local unwind = require('unwind')
local state = require('unwind.state')
local sessions = require('unwind.sessions')
local revisions = require('unwind.revisions')
local persistence = require('unwind.persistence')
local sidebar = require('unwind.sidebar')
local api = vim.api
local annotation = require('tests.helpers.annotation')

local function git(repo, ...)
  local args = {
    'git',
    '-C',
    repo,
    '-c',
    'core.autocrlf=false',
    '-c',
    'commit.gpgsign=false',
    '-c',
    'user.name=Unwind Test',
    '-c',
    'user.email=unwind@example.invalid',
  }
  vim.list_extend(args, { ... })
  local result = vim.system(args, { text = true }):wait()
  assert(result.code == 0, vim.inspect(args) .. '\n' .. result.stderr)
  return vim.trim(result.stdout)
end

local function write(repo, name, lines)
  assert(vim.fn.writefile(lines, repo .. '/' .. name) == 0)
end

local function commit(repo, message)
  git(repo, 'add', '-A')
  git(repo, 'commit', '-m', message)
  return git(repo, 'rev-parse', 'HEAD')
end

local function report(mode)
  vim.cmd.UnwindExport(mode)
  return table.concat(api.nvim_buf_get_lines(0, 0, -1, false), '\n')
end

local function has(text, part)
  assert(text and text:find(part, 1, true), 'Expected ' .. part .. ' in ' .. tostring(text))
end

vim.cmd.runtime('plugin/unwind.lua')
vim.opt.runtimepath:prepend(original_dir)
unwind.setup({ confirm_sync = false })
for _, repo in ipairs({ root, sibling }) do
  vim.fn.mkdir(repo, 'p')
  git(repo, 'init', '--initial-branch=main')
end
write(root, 'source.lua', { '-- first', '-- anchor', '-- deleted', '-- duplicate', '-- duplicate', '-- changed' })
write(root, 'old.lua', { '-- this file will be renamed exactly', '-- unique content' })
write(root, 'ambiguous.lua', { '-- copied to both destinations' })
write(root, 'dirty.lua', { '-- worktree changes go here' })
local base = commit(root, 'Base trace')
write(sibling, 'sibling.lua', { '-- in another repository' })
local sibling_base = commit(sibling, 'Sibling trace')
git(root, 'branch', 'same-sha')
vim.cmd.cd(vim.fn.fnameescape(root))
vim.cmd.edit('source.lua')
local trace_file = workspace .. '/trace.txt'
local runtime = string.rep('a', 40)
write(workspace, 'trace.txt', {
  'Runtime revision: ' .. runtime,
  '  File "source.lua", line 2, in anchor',
  '  File "source.lua", line 3, in deleted',
  '  File "source.lua", line 4, in repeated',
  '  File "source.lua", line 6, in changed',
  '  File "old.lua", line 2, in rename',
  '  File "ambiguous.lua", line 1, in ambiguous',
  '  File "../sibling/sibling.lua", line 1, in other_repo',
  '  File "../sibling/later.lua", line 1, in later',
})
vim.cmd.Unwind(trace_file)
local session = assert(state.current())
local captured = session.raw_frames
local function sync()
  local buffer = require('unwind.buffer')
  assert(buffer.synchronize(buffer.get(), session))
  captured = session.raw_frames
end

print('--> Imports record separate primary, sibling, and runtime revisions')
assert(session.primary_repo == root and session.checkout_revisions[root].sha == base)
assert(session.checkout_revisions[root].branch == 'main')
assert(session.runtime_sha == runtime and session.runtime_sha ~= base)
assert(captured[1].checkout.path == 'source.lua' and not captured[1].checkout.override)
assert(captured[7].checkout.repo == sibling)
assert(revisions.recorded(session, captured[7].checkout).sha == sibling_base)
assert(captured[8].checkout_pending and not captured[8].checkout)
local saved_sessions = state.ensure_sessions_loaded(root)
assert(sessions.save_working(session, 'Revision trace', saved_sessions, root))

print('--> A same-SHA branch switch is reported and new manual steps use that branch')
git(root, 'switch', '--detach')
vim.cmd.UnwindRefresh()
assert(captured[1].location_status.current.sha == base and not captured[1].location_status.current.branch)
git(root, 'switch', 'same-sha')
vim.cmd.UnwindRefresh()
assert(session.checkout_changed and captured[1].location_status.changed)
assert(captured[1].location_status.current.sha == base and not captured[1].location_status.stale)
vim.cmd('UnwindAdd 9')
assert(#captured == 8)
sync()
local branch_step = captured[9].checkout
assert(
  captured[9].origin == 'manual' and branch_step.override.sha == base and branch_step.override.branch == 'same-sha'
)

write(
  root,
  'source.lua',
  { '-- first', '-- locally edited anchor', '-- deleted', '-- duplicate', '-- duplicate', '-- changed' }
)
vim.cmd.UnwindRefresh()
assert(
  captured[1].location_status.stale and captured[1].location_status.current.sha == base,
  'local text can change without a commit'
)
git(root, 'restore', 'source.lua')

print('--> Capture distinguishes modified disk source and unsaved buffers')
vim.cmd.edit('dirty.lua')
write(root, 'dirty.lua', { '-- changed on disk' })
vim.cmd('UnwindAdd 10')
sync()
assert(captured[10].checkout.outdated and not captured[10].checkout.unsaved)
assert(captured[10].source_anchor == vim.fn.sha256('-- worktree changes go here'))
git(root, 'restore', 'dirty.lua')
api.nvim_buf_set_lines(0, 0, -1, false, { '-- unsaved change' })
vim.cmd('UnwindAdd 11')
sync()
assert(captured[11].checkout.unsaved and captured[11].source_anchor == vim.fn.sha256('-- unsaved change'))
vim.cmd('edit!')

print('--> Reopening detects local source discrepancies and leaves coordinates intact')
git(root, 'switch', '-c', 'topic')
write(
  root,
  'source.lua',
  { '-- inserted first', '-- first', '-- anchor', '-- duplicate', '-- duplicate', '-- replacement' }
)
git(root, 'mv', 'old.lua', 'new name.lua')
assert(vim.fn.delete(root .. '/ambiguous.lua') == 0)
write(root, 'first-copy.lua', { '-- copied to both destinations' })
write(root, 'second-copy.lua', { '-- copied to both destinations' })
local topic = commit(root, 'Move, change, and rename')
write(sibling, 'later.lua', { '-- newly resolved sibling source' })
local sibling_later = commit(sibling, 'Add a location previously unavailable')

unwind.activate_session(session)
assert(
  captured[8].checkout and captured[8].checkout.override.sha == sibling_later,
  'reopening a cached session re-resolves a previously missing source'
)
unwind.clear()
state.reset()
state.set_root(root)
session = state.ensure_sessions_loaded(root)[1]
unwind.activate_session(session)
captured = session.raw_frames
assert(captured[8].checkout.repo == sibling and captured[8].checkout.override.sha == sibling_later)
assert(sessions.load(root)[1].raw_frames[8].checkout.override.sha == sibling_later)
assert(captured[1].line == 2 and captured[1].location_status.stale)
assert(captured[1].source_anchor == vim.fn.sha256('-- anchor'))
local selected, opened = unwind.jump_to_frame(1)
assert(selected and opened and api.nvim_win_get_cursor(0)[1] == 2, 'navigation opens the recorded stale line')
vim.cmd.UnwindQuickfix()
local quickfix = vim.fn.getqflist()
assert(quickfix[1].valid == 1 and quickfix[1].text:find('[STALE]', 1, true))
assert(quickfix[7].valid == 1, 'a verified location is still valid in quickfix')
vim.cmd.cclose()
has(captured[2].location_status.reason, 'Source text at the recorded line changed.')
assert(not captured[3].location_status.stale, 'unchanged text at the coordinate stays usable')
has(captured[4].location_status.reason, 'Source text at the recorded line changed.')
assert(captured[5].path == 'old.lua')
has(captured[5].location_status.reason, 'Recorded source is unavailable.')
assert(captured[9].checkout.override.branch == 'same-sha')

-- Review and export may query the live checkout once per repository.
local real_system, calls = vim.system, {}
vim.system = function(args, ...)
  if args[1] == 'git' and args[8] == 'rev-parse' then
    table.insert(calls, args)
  end
  return real_system(args, ...)
end
vim.cmd.UnwindRefresh()
assert(#calls == 2)
for _, args in ipairs(calls) do
  assert(args[8] == 'rev-parse' and args[9] == '--show-toplevel' and args[10] == 'HEAD')
end
for _, mode in ipairs({ 'full', 'compact' }) do
  calls = {}
  local markdown = report(mode)
  assert(#calls == 2 and calls[1][8] == 'rev-parse' and calls[2][8] == 'rev-parse')
  has(markdown, 'Runtime revision: ' .. runtime)
  has(markdown, 'Recorded checkout: ' .. base .. ' (main)')
  has(markdown, 'Source text at the recorded line changed.')
  has(markdown, 'Captured from an unsaved buffer.')
end
vim.system = real_system
assert(sessions.load(root)[1].raw_frames[1].line == 2)

print("--> After a rebase, replacement follows the user's cursor and preserves original evidence")
git(root, 'switch', 'main')
write(root, 'main-only.lua', { '-- unrelated upstream work' })
commit(root, 'Advance main')
git(root, 'switch', 'topic')
git(root, 'rebase', 'main')
local rebased = git(root, 'rev-parse', 'HEAD')
assert(rebased ~= topic)
unwind.refresh_availability()
local details = table.concat(revisions.location_details(session, captured[1], captured[1].location_status), '\n')
has(details, 'Checkout changed to ' .. rebased)
assert(captured[1].location_status.current.sha == rebased and captured[1].line == 2)
vim.cmd.edit('source.lua')
vim.cmd('edit!')
api.nvim_win_set_cursor(0, { 3, 1 })

local save = persistence.save
persistence.save = function()
  return false
end
vim.cmd.UnwindReplace('1')
local buffer = require('unwind.buffer')
assert(not buffer.synchronize(buffer.get(), session))
persistence.save = save
assert(captured[1].line == 2 and not captured[1].original_location, 'failed replacement rolls back')
sync()
assert(captured[1].line == 3 and captured[1].col == 2 and captured[1].original_location.line == 2)
assert(captured[1].checkout.override.sha == rebased)

vim.cmd.edit('new name.lua')
api.nvim_win_set_cursor(0, { 2, 0 })
vim.cmd.UnwindReplace('5')
sync()
local persisted = sessions.load(root)[1]
assert(persisted.raw_frames[5].file == 'new name.lua')
assert(persisted.raw_frames[5].original_location.path == 'old.lua')
assert(persisted.raw_frames[5].source_anchor == vim.fn.sha256('-- unique content'))
assert(persisted.raw_frames[2].line == 3, 'unreviewed coordinates are preserved on disk')
has(report('full'), 'Original location: old.lua:2:1')

print('--> Replacing a manual frame records the new checkout and retains its annotation')
unwind.annotate(9)
annotation.submit('keep this annotation')
sync()
vim.cmd.edit('source.lua')
vim.cmd('edit!')
api.nvim_win_set_cursor(0, { 3, 0 })
api.nvim_set_current_win(assert(sidebar.get_sidebar_win()))
api.nvim_win_set_cursor(0, { 9, 0 })
vim.cmd('normal e')
sync()
local branch_frame = captured[9]
assert(branch_frame.origin == 'manual' and branch_frame.note == 'keep this annotation')
assert(branch_frame.checkout.override.sha == rebased)
assert(sessions.load(root)[1].raw_frames[9].checkout.override.branch == 'topic')

print('--> Synchronizing a typed trace row captures its source checkout')
local trace_buf = api.nvim_win_get_buf(assert(sidebar.get_sidebar_win()))
api.nvim_buf_set_lines(trace_buf, -1, -1, false, { 'source.lua:3' })
assert(require('unwind.buffer').synchronize(trace_buf, session))
captured = session.raw_frames
local staged = captured[#captured]
assert(staged.origin == 'manual' and staged.checkout.override.sha == rebased)
assert(sessions.load(root)[1].raw_frames[#captured].checkout.override.sha == rebased)

print('--> Git failures leave sessions with a recorded runtime revision usable')
assert(sessions.load(root)[1].runtime_sha == runtime)

local old_path = vim.env.PATH
vim.env.PATH = workspace
vim.cmd.UnwindRefresh()
assert(not captured[1].location_status.current and not captured[1].location_status.stale)
has(report('full'), 'Current primary checkout: unknown')
write(root, 'new name.lua', { '-- this file will be renamed exactly', '-- edited without Git' })
vim.cmd.UnwindRefresh()
assert(captured[5].location_status.stale and not captured[5].location_status.current)
write(root, 'new name.lua', { '-- this file will be renamed exactly', '-- unique content' })
vim.env.PATH = old_path

assert(vim.fn.rename(sibling .. '/.git', sibling .. '/.saved-git') == 0)
vim.cmd.UnwindRefresh()
assert(not captured[7].location_status.current)
assert(vim.fn.rename(sibling .. '/.saved-git', sibling .. '/.git') == 0)

local recorded_capture = captured[1].checkout
captured[1].checkout = vim.tbl_extend('force', {}, recorded_capture, { override = { sha = string.rep('f', #base) } })
vim.cmd.UnwindRefresh()
assert(
  captured[1].location_status.changed and not captured[1].location_status.stale,
  'checkout telemetry does not require the recorded commit object'
)
captured[1].checkout = recorded_capture

print('--> A legacy session with a resolvable source retains unknown provenance')
local legacy = {
  name = 'Legacy trace',
  id = 'legacy',
  root = root,
  saved = true,
  raw_frames = { { path = 'source.lua', file = 'source.lua', line = 2 } },
}
assert(sessions.save(root, { legacy }))
unwind.clear()
state.reset()
state.set_root(root)
legacy = state.ensure_sessions_loaded(root)[1]
unwind.activate_session(legacy)
vim.cmd.UnwindRefresh()
assert(not legacy.checkout_revisions and not legacy.raw_frames[1].checkout)
has(report('full'), 'Primary checkout at capture: unknown')

print('--> Raygun frames compare local source with the runtime commit without a language parser')
unwind.clear()
local deployed = workspace .. '/raygun'
local relative = 'src/Controllers/CheckoutController.cs'
local service = 'src/Services/PaymentService.cs'
vim.fn.mkdir(vim.fs.dirname(deployed .. '/' .. relative), 'p')
vim.fn.mkdir(vim.fs.dirname(deployed .. '/' .. service), 'p')
git(deployed, 'init', '--initial-branch=main')
local lines = { 'class CheckoutController {' }
for i = 2, 103 do
  lines[i] = '// padding'
end
lines[104], lines[105], lines[106] = 'void ProcessPayment(OrderRequest request) {', '}', '}'
write(deployed, relative, lines)
local service_lines = {}
for i = 1, 42 do
  service_lines[i] = '// unchanged service source'
end
write(deployed, service, service_lines)
local runtime_commit = commit(deployed, 'Deployed checkout handler')
lines[104] = 'void ProcessPayment(OrderRequest request) { CheckPayment(request);'
write(deployed, relative, lines)
commit(deployed, 'Change the handler before trace import')
vim.cmd.cd(deployed)

local fixture = vim.fn.readfile(original_dir .. '/tests/fixtures/raygun_sample.txt')
local input = table.concat({ fixture[2], (fixture[2]:gsub('line 104$', 'line 105')), fixture[3] }, '\n')
local old_parser = vim.treesitter.get_string_parser
vim.treesitter.get_string_parser = function()
  error('No language parser installed')
end
calls = {}
vim.system = function(args, ...)
  if args[5] == 'cat-file' then
    calls[#calls + 1] = args
  end
  return real_system(args, ...)
end
local with_runtime = assert(unwind.ingest('Runtime revision: ' .. runtime_commit .. '\n' .. input))
local changed, unchanged = unpack(with_runtime.frames)
assert(changed.line == 104 and changed.location_status.stale and not changed.source_anchor)
has(changed.location_status.reason, 'differs from the runtime revision')
assert(unchanged.line == 105 and not unchanged.location_status.stale)
assert(not with_runtime.frames[3].location_status.stale)
assert(with_runtime.stale_locations == 1 and #calls == 2, 'batch commit metadata and both files')
assert(calls[1][6] == '--batch-check' and calls[2][6] == '--batch')
local raygun_selected, jumped = unwind.jump_to_frame(1)
assert(raygun_selected and jumped and api.nvim_win_get_cursor(0)[1] == 104)
assert(select(2, unwind.jump_to_frame(2)))
sidebar.open(with_runtime)
local row = api.nvim_buf_get_lines(require('unwind.buffer').get(), 0, 1, false)[1]
assert(row:match('^%^%d+ Stale '), row)
assert(sessions.save_working(with_runtime, 'Raygun trace', state.ensure_sessions_loaded(deployed), deployed))

calls = {}
local unavailable_runtime = assert(unwind.ingest('Runtime revision: ' .. runtime .. '\n' .. input))
assert(unavailable_runtime.raw_frames[1].source_anchor and unavailable_runtime.stale_locations == 0)
assert(#calls > 0 and vim.iter(calls):all(function(args)
  return args[6] == '--batch-check' or args[6] == '-t'
end), 'a missing runtime commit never requests blob contents')

calls = {}
local without_runtime = assert(unwind.ingest(input))
vim.system = real_system
assert(#calls == 0, 'inputs without a runtime SHA make no historical Git requests')
assert(not without_runtime.runtime_sha and not without_runtime.frames[1].location_status.stale)
local reopened = assert(sessions.load(deployed)[1])
unwind.activate_session(reopened)
assert(reopened.runtime_sha == runtime_commit and reopened.frames[1].location_status.stale)

print('--> An unchanged Raygun source block shifts without opening a repair editor')
lines[104] = 'void ProcessPayment(OrderRequest request) {'
table.insert(lines, 100, '// inserted above the runtime frame')
write(deployed, relative, lines)
vim.cmd('edit!')
local shifted = assert(unwind.ingest('Runtime revision: ' .. runtime_commit .. '\n' .. input))
local status = shifted.frames[1].location_status
assert(status.line == 105 and not status.stale and shifted.raw_frames[1].line == 104)
assert(sessions.save_working(shifted, 'Shifted Raygun trace', state.ensure_sessions_loaded(deployed), deployed))
local function saved_shift()
  for _, saved in ipairs(sessions.load(deployed)) do
    if saved.id == shifted.id then
      return saved.raw_frames[1]
    end
  end
  error('Saved shifted trace missing')
end
assert(saved_shift().line == 104)
assert(select(2, unwind.jump_to_frame(1)) and api.nvim_win_get_cursor(0)[1] == 105)
assert(require('unwind.buffer').synchronize(require('unwind.buffer').get(), shifted))
assert(shifted.raw_frames[1].line == 105 and shifted.raw_frames[1].original_location.line == 104)
assert(saved_shift().line == 105 and saved_shift().original_location.line == 104)
unwind.refresh_availability()
assert(not shifted.frames[1].location_status.stale)

vim.list_extend(lines, { lines[104], lines[105], lines[106] })
write(deployed, relative, lines)
vim.cmd('edit!')
local ambiguous = assert(unwind.ingest('Runtime revision: ' .. runtime_commit .. '\n' .. input))
assert(ambiguous.frames[1].location_status.stale and not ambiguous.frames[1].location_status.line)
vim.treesitter.get_string_parser = old_parser

print('--> Changing a mapping keeps recorded checkout evidence and opens the new source for review')
write(deployed, 'mapping-old.lua', { 'return 1' })
write(deployed, 'mapping-new.lua', { 'return 2' })
local prefix = '/unwind-deployed/entry.lua'
unwind.setup({ path_mappings = { [prefix] = 'mapping-old.lua' } })
local mapped = assert(unwind.ingest(prefix .. ':1'))
local recorded = vim.deepcopy(mapped.raw_frames[1].checkout)
assert(recorded.path == 'mapping-old.lua' and not mapped.raw_frames[1].location_status.stale)
assert(sessions.save_working(mapped, 'Mapped trace', state.ensure_sessions_loaded(deployed), deployed))
unwind.setup({ path_mappings = { [prefix] = 'mapping-new.lua' } })
unwind.refresh_availability()
local remapped = mapped.raw_frames[1]
assert(remapped.resolved_path == deployed .. '/mapping-new.lua')
assert(remapped.location_status.stale and remapped.location_status.path_changed)
assert(vim.deep_equal(remapped.checkout, recorded))
assert(select(2, unwind.jump_to_frame(1)))
assert(api.nvim_buf_get_name(0) == deployed .. '/mapping-new.lua')
unwind.quickfix()
local mapped_items = vim.fn.getqflist()
assert(#mapped_items == 1 and api.nvim_buf_get_name(mapped_items[1].bufnr) == deployed .. '/mapping-new.lua')
has(mapped_items[1].text, '[STALE]')
vim.cmd.cclose()
local saved_mapped = vim.iter(sessions.load(deployed)):find(function(saved)
  return saved.id == mapped.id
end)
unwind.activate_session(assert(saved_mapped))
assert(saved_mapped.raw_frames[1].location_status.path_changed, 'reopening must not verify the old mapping')
assert(select(2, unwind.jump_to_frame(1)))
assert(api.nvim_buf_get_name(0) == deployed .. '/mapping-new.lua')

print('--> Large repair reviews read historical Git objects without blocking the editor')
write(deployed, 'repair-runtime.lua', { '-- before', 'return 12', '-- after' })
local repair_runtime = commit(deployed, 'Record repair source')
local repair_trace = assert(unwind.ingest(table.concat(vim.fn['repeat']({ 'repair-runtime.lua:2' }, 40), '\n')))
-- Attach the revision after capture so the first bulk review must fetch its history.
repair_trace.runtime_sha = repair_runtime
write(deployed, 'repair-runtime.lua', { 'return 34', '-- changed before', 'return 12', '-- changed after' })
sidebar.open(repair_trace)
api.nvim_set_current_win(assert(sidebar.get_sidebar_win()))
local system, historical_calls = vim.system, 0
vim.system = function(args, opts, callback)
  if args[5] == 'cat-file' then
    historical_calls = historical_calls + 1
    assert(type(callback) == 'function', 'repair must not wait synchronously for Git history')
  end
  return system(args, opts, callback)
end
local reviewed, review_error = pcall(function()
  vim.cmd('normal R')
  assert(vim.wait(3000, function()
    return api.nvim_buf_get_name(0):find('unwind://repair/', 1, true) ~= nil
  end))
  assert(historical_calls >= 2)
  has(api.nvim_buf_get_lines(0, 0, 1, false)[1], '# 40 proposed repairs')
  vim.cmd('normal q')
end)
vim.system = system
assert(reviewed, review_error)

unwind.clear()
vim.cmd.cd(vim.fn.fnameescape(original_dir))
isolated.cleanup()
env.cleanup_all()
