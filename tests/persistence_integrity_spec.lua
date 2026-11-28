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
assert(uv.fs_mkdir(lock, 448))
assert(not sessions.save_working(candidate, 'Parent', current, shared))
assert(uv.fs_rmdir(lock))
assert(not candidate.saved and #current == 1)
assert(sessions.save_working(candidate, 'Parent', current, shared))
assert(#sessions.load(shared) == 2)

local stale_copy = sessions.load(shared)[1]
assert(sessions.set_note(current[1], 'Latest note', current))
assert(not sessions.set_runtime_revision(stale_copy, string.rep('a', 40), current))
assert(sessions.load(shared)[1].note == 'Latest note')

unwind.clear()
state.reset()
isolated.cleanup()
environment.cleanup_all()
