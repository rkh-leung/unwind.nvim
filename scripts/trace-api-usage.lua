-- Local call counts from a scripted session or one test suite. No trace data is logged.
local checkout = vim.fn.getcwd()
vim.opt.runtimepath:prepend(checkout)
local sandbox = assert((vim.uv or vim.loop).fs_mkdtemp(vim.fn.tempname() .. '-usage-XXXXXX'))
vim.env.XDG_STATE_HOME = sandbox .. '/state'
vim.env.XDG_DATA_HOME = sandbox .. '/data'
vim.env.XDG_CACHE_HOME = sandbox .. '/cache'
vim.env.XDG_CONFIG_HOME = sandbox .. '/config'
local unwind = require('unwind')
local calls = { commands = {}, api = {} }

local function count(group, name)
  group[name] = (group[name] or 0) + 1
end

for name, fn in pairs(unwind) do
  if type(fn) == 'function' then
    calls.api[name] = 0
    unwind[name] = function(...)
      count(calls.api, name)
      return fn(...)
    end
  end
end

local create = vim.api.nvim_create_user_command
vim.api.nvim_create_user_command = function(name, callback, opts)
  calls.commands[name] = 0
  create(name, function(...)
    count(calls.commands, name)
    return callback(...)
  end, opts)
end
vim.cmd.runtime('plugin/unwind.lua')
vim.api.nvim_create_user_command = create

local ok, err = xpcall(function()
  if arg[1] then
    dofile(arg[1])
  else
    local annotation = require('tests.helpers.annotation')
    local project = sandbox .. '/project'
    vim.fn.mkdir(project)
    vim.cmd.cd(vim.fn.fnameescape(project))
    assert(vim.fn.writefile({ 'return 1', 'return 2' }, 'example.lua') == 0)
    assert(vim.fn.writefile({ 'example.lua:1', 'example.lua:2' }, 'trace.txt') == 0)
    unwind.setup({ keymaps = false, confirm_sync = false, picker = 'select' })
    vim.cmd.Unwind('trace.txt')
    vim.cmd.UnwindNext()
    vim.cmd.UnwindAnnotate()
    annotation.submit('Example note')
    vim.cmd.UnwindAdd()
    vim.cmd.UnwindBuffer()
    vim.cmd.write()
    vim.cmd.UnwindQuickfix()
    vim.cmd.UnwindExport('compact')
    vim.cmd.UnwindClear()
  end
end, debug.traceback)
vim.cmd.cd(vim.fn.fnameescape(checkout))
vim.fn.delete(sandbox, 'rf')
assert(ok, err)

io.stdout:write(vim.json.encode(calls), '\n')
