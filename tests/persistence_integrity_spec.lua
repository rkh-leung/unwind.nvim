local environment = require('tests.helpers.environment')
local isolated = environment.setup_isolated_env()
local uv = vim.uv or vim.loop
local unwind = require('unwind')
local state = require('unwind.state')
local sessions = require('unwind.sessions')
local persistence = require('unwind.persistence')
local ui = require('unwind.ui')

local function project(name)
  return assert(uv.fs_realpath(environment.create_temp_dir(name)))
end

local cwd = vim.fn.getcwd()
vim.opt.runtimepath:prepend(cwd)
local root = project('saved_integrity_')
vim.cmd.cd(vim.fn.fnameescape(root))
vim.cmd.runtime('plugin/unwind.lua')
local active = unwind.ingest('good.lua:1')
vim.cmd.UnwindBuffer()
local save_mapping
for _, mapping in ipairs(vim.api.nvim_buf_get_keymap(0, 'n')) do
  if mapping.lhs == 's' then
    save_mapping = mapping.callback
  end
end
assert(save_mapping)
local old_prompt = ui.prompt_input
ui.prompt_input = function(_, _, submit)
  submit('Good')
end
save_mapping()
ui.prompt_input = function()
  error('saving a named session should not prompt again')
end
save_mapping()
ui.prompt_input = old_prompt
assert(active.saved and active.name == 'Good')
assert(#sessions.load(root) == 1)

local original = vim.fn.readfile(persistence.storage_path(root), 'b')
assert(unwind.ingest('missing.lua:0:1') == nil and state.current() == active)
assert(unwind.ingest('missing.lua:2:0') == nil and state.current() == active)
local list = state.ensure_sessions_loaded(root)
local invalid = sessions.create({ root = root, frames = { { file = 'missing.lua', line = 0 } } })
assert(not sessions.save_working(invalid, 'Invalid', list, root))
assert(not invalid.saved and #list == 1)
assert(vim.deep_equal(original, vim.fn.readfile(persistence.storage_path(root), 'b')))
assert(not persistence.save(root, { active, active }))
assert(#sessions.load(root) == 1)

local mkdir_fn = vim.fn.mkdir
vim.fn.mkdir = function()
  error('simulated state directory failure')
end
local new = sessions.create({ root = root })
local returned, persisted, failure = pcall(sessions.save_working, new, 'Retryable', list, root)
vim.fn.mkdir = mkdir_fn
assert(returned and not persisted and failure:find('session directory', 1, true))
assert(not new.saved and #list == 1)
assert(vim.deep_equal(original, vim.fn.readfile(persistence.storage_path(root), 'b')))

print('--> Reload and recover legacy sessions with zero coordinates and duplicate identities')
local legacy = project('legacy_integrity_')
local path, dir = persistence.storage_path(legacy)
vim.fn.mkdir(dir, 'p')
local legacy_entry = { id = 'duplicate', name = 'Older trace', frames = { { file = 'old.lua', line = 0, col = 0 } } }
assert(vim.fn.writefile(
  { vim.json.encode({
    schema_version = 1,
    root = legacy,
    sessions = { legacy_entry, legacy_entry },
  }) },
  path
) == 0)
local recovered = sessions.load(legacy)
assert(#recovered == 2 and recovered[1].raw_frames[1].line == 1 and recovered[2].raw_frames[1].col == 1)
assert(recovered[1].name ~= recovered[2].name and recovered[1].id ~= recovered[2].id)
assert(sessions.save(legacy, recovered))
assert(#sessions.load(legacy) == 2)

print('--> A stale process cannot overwrite a newer save, even after an independent comparison read')
vim.cmd.cd(vim.fn.fnameescape(cwd))
local shared = project('shared_integrity_')
local stale = state.ensure_sessions_loaded(shared)
local script = shared .. '/child.lua'
assert(vim.fn.writefile({
  'vim.opt.runtimepath:prepend(vim.fn.getcwd())',
  "local sessions = require('unwind.sessions')",
  'local root = assert(vim.env.UNWIND_TEST_SESSION_ROOT)',
  'local saved = sessions.load(root)',
  "assert(sessions.save_working(sessions.create({root = root}), 'Child', saved, root))",
}, script) == 0)
local child = vim
  .system({ vim.v.progpath, '--headless', '-u', 'NONE', '-i', 'NONE', '-l', script }, {
    env = { UNWIND_TEST_SESSION_ROOT = shared },
    text = true,
    timeout = 10000,
  })
  :wait()
assert(child.code == 0, child.stderr)
assert(sessions.load(shared)[1].name == 'Child')
local candidate = sessions.create({ root = shared })
assert(not sessions.save_working(candidate, 'Parent', stale, shared))
assert(not candidate.saved and #stale == 0)
local current = sessions.load(shared)
assert(#current == 1 and current[1].name == 'Child')

local lock = persistence.storage_path(shared) .. '.lock'
-- Interleave the legacy writer's exclusive mkdir with the new writer's acquisition.
local mkdir = uv.fs_mkdir
local legacy_acquired = false
uv.fs_mkdir = function(lock_path, mode)
  if not legacy_acquired and (lock_path == lock or vim.startswith(lock_path, lock .. '.')) then
    assert(mkdir(lock, 448))
    legacy_acquired = true
  end
  return mkdir(lock_path, mode)
end
local ok, saved = pcall(sessions.save_working, candidate, 'Parent', current, shared)
uv.fs_mkdir = mkdir
assert(ok, saved)
assert(legacy_acquired and not saved, 'new writer replaced an empty legacy lock')
assert(uv.fs_rmdir(lock), 'new writer removed or populated the legacy lock')
assert(not candidate.saved and #current == 1)
assert(sessions.save_working(candidate, 'Parent', current, shared))
assert(#sessions.load(shared) == 2)

local stale_copy = sessions.load(shared)[1]
assert(sessions.set_note(current[1], 'Latest note', current))
assert(not sessions.set_runtime_revision(stale_copy, string.rep('a', 40), current))
assert(sessions.load(shared)[1].note == 'Latest note')

print('--> A live writer holds the lock and a later save recovers it after the writer exits abruptly')
local latest = sessions.load(shared)
local filepath = persistence.storage_path(shared)
local ready = shared .. '/lock-ready'
local exit_now = shared .. '/lock-exit'
assert(vim.fn.writefile({
  'vim.opt.runtimepath:prepend(vim.fn.getcwd())',
  "local sessions = require('unwind.sessions')",
  'local root = assert(vim.env.UNWIND_TEST_SESSION_ROOT)',
  'local filepath = sessions.storage_path(root)',
  'local rename = vim.uv.fs_rename',
  'vim.uv.fs_rename = function(from, to)',
  '  if to == filepath then',
  "    assert(vim.fn.writefile({}, root .. '/lock-ready') == 0)",
  "    assert(vim.wait(5000, function() return vim.fn.filereadable(root .. '/lock-exit') == 1 end))",
  '    os.exit(71)',
  '  end',
  '  return rename(from, to)',
  'end',
  "sessions.save_working(sessions.create({root = root}), 'Interrupted', sessions.load(root), root)",
  "error('Expected to exit while holding the lock')",
}, script) == 0)
local interrupted = vim.system({ vim.v.progpath, '--headless', '-u', 'NONE', '-i', 'NONE', '-l', script }, {
  env = { UNWIND_TEST_SESSION_ROOT = shared },
  text = true,
  timeout = 10000,
})
assert(vim.wait(5000, function()
  return vim.fn.filereadable(ready) == 1
end))
local retry = sessions.create({ root = shared })
assert(not sessions.save_working(retry, 'Recovered', latest, shared))
assert(not retry.saved and #latest == 2)
assert(vim.fn.writefile({}, exit_now) == 0)
local result = interrupted:wait()
assert(result.code == 71, result.stderr)
assert(vim.fn.isdirectory(filepath .. '.lock') == 1)
assert(sessions.save_working(retry, 'Recovered', latest, shared))
local after_recovery = sessions.load(shared)
assert(#after_recovery == 3 and after_recovery[3].name == 'Recovered')
assert(vim.fn.isdirectory(filepath .. '.lock') == 0)

unwind.clear()
state.reset()
isolated.cleanup()
environment.cleanup_all()
