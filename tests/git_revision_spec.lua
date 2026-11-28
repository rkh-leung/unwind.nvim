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
vim.cmd.UnwindFile(trace_file)
local session = assert(state.current())
local captured = session.raw_frames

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
assert(captured[10].checkout.outdated and not captured[10].checkout.unsaved)
assert(captured[10].source_anchor == vim.fn.sha256('-- worktree changes go here'))
git(root, 'restore', 'dirty.lua')
api.nvim_buf_set_lines(0, 0, -1, false, { '-- unsaved change' })
vim.cmd('UnwindAdd 11')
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
assert(selected and not opened, 'navigation does not jump to a known stale line')
vim.cmd.UnwindQuickfix()
local quickfix = vim.fn.getqflist()
assert(quickfix[1].valid == 0 and quickfix[1].text:find('[STALE]', 1, true))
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
  if args[1] == 'git' then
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
vim.cmd.UnwindLocation('1')
assert(captured[1].location_status.current.sha == rebased and captured[1].line == 2)
vim.cmd.edit('source.lua')
vim.cmd('edit!')
api.nvim_win_set_cursor(0, { 3, 1 })

local save = persistence.save
persistence.save = function()
  return false
end
pcall(vim.cmd.UnwindReplace, '1')
persistence.save = save
assert(captured[1].line == 2 and not captured[1].original_location, 'failed replacement rolls back')
vim.cmd.UnwindReplace('1')
assert(captured[1].line == 3 and captured[1].col == 2 and captured[1].original_location.line == 2)
assert(captured[1].checkout.override.sha == rebased)

vim.cmd.edit('new name.lua')
api.nvim_win_set_cursor(0, { 2, 0 })
vim.cmd.UnwindReplace('5')
local persisted = sessions.load(root)[1]
assert(persisted.raw_frames[5].file == 'new name.lua')
assert(persisted.raw_frames[5].original_location.path == 'old.lua')
assert(persisted.raw_frames[5].source_anchor == vim.fn.sha256('-- unique content'))
assert(persisted.raw_frames[2].line == 3, 'unreviewed coordinates are preserved on disk')
has(report('full'), 'Original location: old.lua:2:1')

print('--> Replacing a manual frame records the new checkout and retains its annotation')
local branch_frame = captured[9]
assert(sessions.set_frame_note(session, 9, 'keep this annotation', state.ensure_sessions_loaded(root)))
vim.cmd.edit('source.lua')
vim.cmd('edit!')
api.nvim_win_set_cursor(0, { 3, 0 })
api.nvim_set_current_win(assert(sidebar.get_sidebar_win()))
api.nvim_win_set_cursor(0, { 9, 0 })
vim.cmd('normal e')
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

print('--> Revisions may be supplied by the user, and Git failures leave sessions usable')
local supplied = string.rep('d', 40)
vim.cmd.UnwindRuntimeRevision(supplied)
assert(sessions.load(root)[1].runtime_sha == supplied)
vim.cmd.UnwindRuntimeRevision('bad123')
assert(sessions.load(root)[1].runtime_sha == supplied)
vim.cmd.UnwindRuntimeRevision()
assert(not sessions.load(root)[1].runtime_sha)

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

unwind.clear()
vim.cmd.cd(vim.fn.fnameescape(original_dir))
isolated.cleanup()
env.cleanup_all()
