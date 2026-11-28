local api = vim.api
local test_env = require('tests.helpers.environment')
local isolated = test_env.setup_isolated_env()
local workspace = test_env.create_temp_dir('trace_compare_')
local root = workspace .. '/app'
local sibling_a = workspace .. '/service-a'
local sibling_b = workspace .. '/service-b'
local old_dir = vim.fn.getcwd()
local unwind = require('unwind')
local state = require('unwind.state')
local sessions = require('unwind.sessions')
local sidebar = require('unwind.sidebar')
local ui = require('unwind.ui')

local function git(repo, ...)
  local command = {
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
  vim.list_extend(command, { ... })
  local result = vim.system(command, { text = true }):wait()
  assert(result.code == 0, result.stderr)
  return vim.trim(result.stdout)
end

local function write(repo, path, lines)
  assert(vim.fn.writefile(lines, repo .. '/' .. path) == 0)
end

local function commit(repo, message)
  git(repo, 'add', '-A')
  git(repo, 'commit', '-m', message)
  return git(repo, 'rev-parse', 'HEAD')
end

local function has(text, part)
  assert(text:find(part, 1, true), 'Missing ' .. part .. ' in ' .. text)
end

for _, repo in ipairs({ root, sibling_a, sibling_b }) do
  vim.fn.mkdir(repo .. '/vendor/bundle', 'p')
  git(repo, 'init', '--initial-branch=main')
end
write(root, 'loop.lua', { '-- first line', '-- stable trace text', '-- old source at this coordinate' })
write(root, 'old.lua', { '-- exact rename' })
write(root, 'manual.lua', { '-- same investigation step' })
write(root, 'vendor/bundle/shared.lua', { '-- hidden from project view' })
local base_sha = commit(root, 'Baseline sources')
write(sibling_a, 'shared.lua', { '-- repository A' })
write(sibling_b, 'shared.lua', { '-- repository B' })
local first_sibling_sha = commit(sibling_a, 'Sibling A')
local second_sibling_sha = commit(sibling_b, 'Sibling B')

vim.opt.runtimepath:prepend(old_dir)
vim.cmd.runtime('plugin/unwind.lua')
vim.cmd.cd(vim.fn.fnameescape(root))
root = vim.fs.normalize(vim.fn.getcwd())
local saved = state.ensure_sessions_loaded(root)

local function frame(file, line, origin, method)
  return { file = file, line = line, origin = origin, method = method }
end

local function save(name, frames, filtered)
  local session = sessions.create({ root = root, filter_enabled = filtered, frames = frames })
  assert(sessions.save_working(session, name, saved, root))
  return session
end

local baseline = save('Baseline session', {
  frame('loop.lua', 2, nil, 'loop'),
  frame('loop.lua', 2, nil, 'loop'),
  frame('old.lua', 1, nil, 'renamed'),
  frame('manual.lua', 1, 'manual', 'investigate'),
  frame('vendor/bundle/shared.lua', 1),
  frame('../service-a/shared.lua', 1),
}, true)
local original_select, select_calls = vim.ui.select, 0
local original_notify, notification = vim.notify, nil
vim.notify = function(message)
  notification = message
end
vim.ui.select = function()
  select_calls = select_calls + 1
end
vim.cmd.UnwindCompare()
assert(select_calls == 0)
has(notification, 'Save two traces')
vim.notify = original_notify

git(root, 'switch', '-c', 'follow-up')
write(root, 'loop.lua', { '-- first line', '-- inserted before the trace', '-- stable trace text', '-- changed later' })
git(root, 'mv', 'old.lua', 'new.lua')
local follow_sha = commit(root, 'Shift one line and rename one source')
local comparison = save('Follow-up session', {
  frame('manual.lua', 1, 'manual', 'new manual step'),
  frame('loop.lua', 3, nil, 'loop'),
  frame('loop.lua', 3, nil, 'loop'),
  frame('new.lua', 1, nil, 'renamed'),
  frame('manual.lua', 1, 'manual', 'investigate'),
  frame('../service-b/shared.lua', 1),
}, false)
local other_project = sessions.create({ root = sibling_b, frames = { frame('shared.lua', 1) } })
assert(sessions.save_working(other_project, 'Other project', {}, sibling_b))

print('--> Comparison uses disk snapshots without changing the active session or staged rows')
unwind.activate_session(baseline)
local sidebar_buf = api.nvim_win_get_buf(assert(sidebar.get_sidebar_win()))
assert(#baseline.frames < #baseline.raw_frames, 'filter hides a committed frame in the view')
api.nvim_set_current_win(assert(sidebar.get_sidebar_win()))
api.nvim_buf_set_lines(sidebar_buf, -1, -1, false, { 'loop.lua:99' })
local staged = api.nvim_buf_get_lines(sidebar_buf, 0, -1, false)
local active_before = vim.deepcopy(baseline)
local disk_path = sessions.storage_path(root)
local disk_before = vim.fn.readfile(disk_path, 'b')
local original_windows = #api.nvim_tabpage_list_wins(0)

local prompts = {}
vim.ui.select = function(items, opts, callback)
  table.insert(prompts, opts.prompt)
  if #prompts == 1 then
    assert(#items == 2 and opts.format_item(items[1]) == 'Baseline session')
    assert(items[1] ~= baseline and items[2] ~= comparison, 'picker receives disk snapshots')
    callback(items[1])
  else
    assert(#items == 1 and opts.format_item(items[1]) == 'Follow-up session')
    callback(items[1])
  end
end

unwind.menu()
local menu_buf = api.nvim_get_current_buf()
for i, line in ipairs(api.nvim_buf_get_lines(menu_buf, 0, -1, false)) do
  if vim.trim(line) == 'Compare saved traces...' then
    api.nvim_win_set_cursor(0, { i, 0 })
    vim.cmd([[execute "normal \<CR>"]])
    break
  end
end
assert(#prompts == 2 and prompts[1] == 'Select baseline trace' and prompts[2] == 'Compare with Baseline session')
local report_buf = api.nvim_get_current_buf()
assert(report_buf ~= sidebar_buf and not api.nvim_buf_is_valid(menu_buf))
assert(not vim.bo[report_buf].modifiable and vim.bo[report_buf].readonly and not vim.bo[report_buf].buflisted)
assert(#api.nvim_tabpage_list_wins(0) == original_windows + 1)
assert(vim.wait(5000, function()
  return api.nvim_buf_get_lines(report_buf, 0, 1, false)[1] == 'Saved trace comparison'
end))
local text = table.concat(api.nvim_buf_get_lines(report_buf, 0, -1, false), '\n')
has(text, 'Baseline (B)    Baseline session  (6 frames)')
has(text, 'Comparison (C)  Follow-up session  (6 frames)')
has(text, 'Aligned 1  ·  Removed 5  ·  Added 5  ·  Source changed 0  ·  Checkout only 1')
has(text, 'First imported sequence difference  B#1 / C#2')
has(text, '+ C#1  [manual] manual.lua:1')
has(text, 'B#2  [trace] loop.lua:2  loop  (occurrence 2/2)')
has(text, 'C#3  [trace] loop.lua:3  loop  (occurrence 2/2)')
has(text, 'B#3  [trace] old.lua:1  renamed')
has(text, 'C#4  [trace] new.lua:1  renamed')
has(text, 'B#4  [manual] manual.lua:1  investigate')
has(text, 'C#5  [manual] manual.lua:1  investigate')
has(text, base_sha .. ' (main)')
has(text, follow_sha .. ' (follow-up)')
has(text, '- B#5  [trace] vendor/bundle/shared.lua:1')
has(text, '- B#6  [trace] ../service-a/shared.lua:1')
has(text, '+ C#6  [trace] ../service-b/shared.lua:1')
has(text, first_sibling_sha)
has(text, second_sibling_sha)
assert(not text:find('loop.lua:99', 1, true))
assert(state.current() == baseline and vim.deep_equal(active_before, baseline))
assert(vim.bo[sidebar_buf].modified and vim.deep_equal(staged, api.nvim_buf_get_lines(sidebar_buf, 0, -1, false)))
assert(vim.deep_equal(disk_before, vim.fn.readfile(disk_path, 'b')))
local report_win = api.nvim_get_current_win()
sidebar.ensure_source_window()
assert(api.nvim_get_current_win() ~= report_win, 'source actions leave the comparison split intact')
api.nvim_set_current_win(report_win)
vim.cmd('normal q')
assert(not api.nvim_buf_is_valid(report_buf) and #api.nvim_tabpage_list_wins(0) == original_windows)

print('--> Cancellation at either command prompt opens no report')
for cancel_at = 1, 2 do
  select_calls = 0
  vim.ui.select = function(items, _, callback)
    select_calls = select_calls + 1
    callback(select_calls < cancel_at and items[1] or nil)
  end
  vim.cmd.UnwindCompare()
  assert(select_calls == cancel_at and #api.nvim_tabpage_list_wins(0) == original_windows)
end
vim.ui.select = original_select
local compare = require('unwind.compare')
local disk = sessions.load(root)
local old_frame = disk[1].raw_frames[1]
local inserted = vim.tbl_extend('force', {}, disk[2].raw_frames[2], {
  line = 2,
  source_anchor = vim.fn.sha256('-- inserted before the trace'),
})
local old_only = vim.tbl_extend('force', {}, disk[1], { raw_frames = { old_frame } })
local inserted_only = vim.tbl_extend('force', {}, disk[2], { raw_frames = { inserted } })
local _, forward = compare.build(old_only, inserted_only)
local _, reverse = compare.build(inserted_only, old_only)
assert(
  forward.matched == 1 and reverse.matched == 1 and forward.source == 1 and reverse.source == 1,
  'an aligned coordinate whose captured text differs gets source telemetry'
)

local real_system = vim.system
vim.system = function()
  error('comparison should use persisted snapshots only')
end
local _, snapshot = compare.build(disk[1], disk[2])
vim.system = real_system
assert(snapshot.matched == 1 and snapshot.checkout == 1 and snapshot.added == 5 and snapshot.removed == 5)
print('--> Comparison shows recorded session provenance even if all frame locations match')
local left = {
  name = 'Left',
  root = root,
  primary_repo = root,
  checkout_revisions = { [root] = { sha = base_sha } },
  runtime_sha = string.rep('a', 40),
  raw_frames = { { file = 'missing.lua', line = 1 } },
}
local right = vim.deepcopy(left)
right.name = 'Right'
right.checkout_revisions[root].sha = follow_sha
right.runtime_sha = string.rep('b', 40)
local lines, stats = compare.build(left, right)
assert(stats.matched == 1 and stats.checkout == 0)
local provenance = table.concat(lines, '\n')
has(
  provenance,
  'Recorded primary checkout (B / C)  ' .. base_sha .. ' (detached HEAD) / ' .. follow_sha .. ' (detached HEAD)'
)
has(provenance, 'Recorded runtime revision (B / C)  ' .. left.runtime_sha .. ' / ' .. right.runtime_sha)

print('--> Interleaved comparison yields to the event loop and closes while still working')
local paths = { 'a.lua', 'b.lua', 'c.lua', 'd.lua' }
for index = 1, 4000 do
  local path = paths[index % 2 + (index <= 2000 and 1 or 3)]
  left.raw_frames[index] = { file = path, line = 1 }
  right.raw_frames[(index + 1999) % 4000 + 1] = { file = path, line = 1 }
end
local pending = compare.open(left, right)
assert(api.nvim_buf_get_lines(pending, 0, 1, false)[1] == 'Comparing saved traces…')
local timer_fired = false
vim.defer_fn(function()
  timer_fired = true
  assert(api.nvim_buf_get_lines(pending, 0, 1, false)[1] == 'Comparing saved traces…')
  vim.cmd('normal q')
end, 5)
assert(vim.wait(5000, function()
  return timer_fired and not api.nvim_buf_is_valid(pending)
end))
assert(vim.wait(5000, function()
  return api.nvim_get_current_buf() ~= pending
end))

vim.bo[sidebar_buf].modified = false
ui.close()
unwind.clear()
vim.cmd.cd(vim.fn.fnameescape(old_dir))
isolated.cleanup()
test_env.cleanup_all()
