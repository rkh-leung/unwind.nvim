vim.cmd.runtime('plugin/unwind.lua')
local unwind = require('unwind')

local function read(path)
  return table.concat(vim.fn.readfile(path), '\n')
end

local function same_keys(actual, expected, label)
  local actual_names, expected_names = vim.tbl_keys(actual), vim.tbl_keys(expected)
  table.sort(actual_names)
  table.sort(expected_names)
  assert(vim.deep_equal(actual_names, expected_names), label .. ': ' .. vim.inspect({
    documented = actual_names,
    registered = expected_names,
  }))
end

local registered = {}
for name, command in pairs(vim.api.nvim_get_commands({ builtin = false })) do
  if name:match('^Unwind') then
    registered[name] = command
  end
end
assert(next(registered), 'Unwind commands did not load')

local readme = read('README.md')
local reference = assert(readme:match('\n## Command reference\n(.-)\n## Configuration\n'))
local readme_commands = {}
for example in reference:gmatch('`(:[^`]+)`') do
  local name = assert(example:gsub('^:%[range%]', ':'):match('^:(Unwind%w*)'))
  local command = assert(registered[name], 'README documents an unregistered command: ' .. name)
  assert(not example:find('[!]', 1, true) or command.bang, name .. ' is documented with an unsupported bang')
  readme_commands[name] = true
end
same_keys(readme_commands, registered, 'README command reference')

local help = read('doc/unwind.txt')
local help_commands = {}
for name in help:gmatch('%*:(Unwind%w*)%*') do
  assert(not help_commands[name], 'Duplicate help tag for :' .. name)
  help_commands[name] = true
end
same_keys(help_commands, registered, 'Vim help command tags')

local setup_example = assert(help:match('>lua\n(.-)\n<'))
local documented_defaults
local read_example = assert(loadstring(setup_example, '@doc/unwind.txt'))
setfenv(read_example, {
  require = function(module)
    assert(module == 'unwind')
    return {
      setup = function(options)
        documented_defaults = options
      end,
    }
  end,
})()
local defaults = vim.tbl_extend('keep', unwind.config, { force_keymaps = false })
assert(vim.deep_equal(documented_defaults, defaults), 'Vim help setup example disagrees with runtime defaults')

local configuration = assert(readme:match('\n## Configuration\n(.-)\n## Lua integrations\n'))
local readme_options = {}
for option in configuration:gmatch('\n| `([%w_.]+)` |') do
  readme_options[assert(option:match('^[^.]+'))] = true
end
same_keys(readme_options, defaults, 'README configuration options')
print('README and Vim help match the registered commands and setup options')
