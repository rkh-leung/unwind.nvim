-- tests/config_validator_spec.lua
-- Unit tests for configuration schema validation and setup/keymap behavior.

package.path = './lua/?.lua;./lua/?/init.lua;' .. package.path

local validator = require('unwind.config.validator')
local unwind = require('unwind')

local function assert_eq(actual, expected, msg)
  if actual ~= expected then
    error(
      string.format('%s: expected %s, got %s', msg or 'assertion failed', vim.inspect(expected), vim.inspect(actual))
    )
  end
end

local function assert_true(val, msg)
  if not val then
    error(msg or 'expected truthy value')
  end
end

local function assert_invalid(opts, fragment, msg)
  local ok, err = validator.validate(opts)
  assert_true(not ok, (msg or 'expected validation failure') .. ' (got ok=true)')
  if fragment then
    assert_true(
      type(err) == 'string' and err:find(fragment, 1, true) ~= nil,
      string.format('%s: expected error containing %q, got %q', msg or 'error check', fragment, tostring(err))
    )
  end
end

print('--> [Config Validator] Valid defaults and boundary values...')
do
  assert_true(validator.validate(nil), 'nil opts is valid')
  assert_true(validator.validate({}), 'empty opts is valid')
  assert_true(
    validator.validate({
      filter_out_of_project = true,
      path_mappings = { ['/app/'] = './' },
      ignore_patterns = { 'node_modules/', '^/usr/' },
      max_input_bytes = 1,
      max_frames = 20000,
      add_position = 'before_active',
      confirm_sync = false,
      picker = 'select',
      picker_opts = { prompt = 'Frames' },
      export = { fallback_context_lines = 0 },
      keymaps = { menu = '<leader>m', next = false, prev = true },
      force_keymaps = true,
    }),
    'full valid configuration passes'
  )
  assert_true(validator.validate({ add_position = 'after_active' }))
  assert_true(validator.validate({ add_position = 'end' }))
  assert_true(validator.validate({ picker = function() end }))
  assert_true(validator.validate({ keymaps = false }))
  assert_true(validator.validate({ keymaps = true }))
end

print('--> [Config Validator] Rejects invalid types and out-of-range values...')
do
  assert_invalid('not-a-table', 'opts must be a table')
  assert_invalid(42, 'opts must be a table')
  assert_invalid({ filter_out_of_project = 'yes' }, 'filter_out_of_project')
  assert_invalid({ confirm_sync = 1 }, 'confirm_sync')
  assert_invalid({ force_keymaps = 'true' }, 'force_keymaps')
  assert_invalid({ add_position = 'top' }, 'add_position')
  assert_invalid({ picker = '' }, 'empty string')
  assert_invalid({ picker = 123 }, 'picker')
  assert_invalid({ picker_opts = 'bad' }, 'picker_opts')
  assert_invalid({ ignore_patterns = 'node_modules' }, 'ignore_patterns')
  assert_invalid({ path_mappings = { [1] = './' } }, 'strings')
  assert_invalid({ path_mappings = { ['/app/'] = 123 } }, 'strings')

  assert_invalid({ max_input_bytes = 0 }, 'max_input_bytes')
  assert_invalid({ max_input_bytes = -5 }, 'max_input_bytes')
  assert_invalid({ max_input_bytes = math.huge }, 'max_input_bytes')
  assert_invalid({ max_input_bytes = 0 / 0 }, 'max_input_bytes')

  assert_invalid({ max_frames = 0 }, 'max_frames')
  assert_invalid({ max_frames = -1 }, 'max_frames')
  assert_invalid({ max_frames = 20001 }, '20000')
  assert_invalid({ max_frames = math.huge }, 'max_frames')
  assert_invalid({ max_frames = 0 / 0 }, 'max_frames')

  assert_invalid({ export = 'bad' }, 'export')
  assert_invalid({ export = { fallback_context_lines = -1 } }, 'fallback_context_lines')
  assert_invalid({ export = { fallback_context_lines = math.huge } }, 'fallback_context_lines')
  assert_invalid({ export = { fallback_context_lines = 0 / 0 } }, 'fallback_context_lines')

  assert_invalid({ keymaps = 'bad' }, 'keymaps')
  assert_invalid({ keymaps = { next = 123 } }, 'next')
  assert_invalid({ keymaps = { menu = {} } }, 'menu')
end

print('--> [Setup] force_keymaps overrides existing user mappings only when true...')
do
  local test_key = '<F9>'
  vim.keymap.set('n', test_key, '<Nop>', { desc = 'User custom mapping' })

  unwind.setup({ keymaps = { next = test_key }, force_keymaps = false })
  local current = vim.fn.maparg(test_key, 'n', false, true)
  assert_eq(current.desc, 'User custom mapping', 'without force_keymaps, existing mapping is preserved')

  unwind.setup({ keymaps = { next = test_key }, force_keymaps = true })
  local overridden = vim.fn.maparg(test_key, 'n', false, true)
  assert_eq(overridden.desc, 'Unwind: Next stack frame', 'with force_keymaps=true, existing mapping is overridden')

  unwind.setup({ keymaps = false })
  assert_eq(vim.fn.maparg(test_key, 'n'), '', 'teardown removes overridden Unwind mapping')
end

print('--> [Setup] Invalid ignore_patterns entries are discarded with warning...')
do
  local warned = false
  local orig_notify = vim.notify
  vim.notify = function(msg, lvl)
    if lvl == vim.log.levels.WARN and tostring(msg):find('Invalid ignore pattern', 1, true) then
      warned = true
    end
  end
  unwind.setup({ ignore_patterns = { 'vendor/', '[unclosed', 123 }, keymaps = false })
  vim.notify = orig_notify
  assert_true(warned, 'invalid Lua pattern in ignore_patterns emits a warning')
  assert_eq(#unwind.config.ignore_patterns, 1, 'only valid string pattern retained')
  assert_eq(unwind.config.ignore_patterns[1], 'vendor/')
end

print('All config validator spec tests PASSED successfully!')
