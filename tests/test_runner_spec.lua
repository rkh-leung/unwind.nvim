local fixtures = require('tests.helpers.environment')
local checkout = vim.fn.getcwd()
local root = fixtures.create_temp_dir('test_runner_')
vim.fn.mkdir(root .. '/scripts', 'p')
vim.fn.mkdir(root .. '/tests', 'p')
for _, path in ipairs(vim.fn.glob('scripts/*', false, true)) do
  assert(vim.uv.fs_copyfile(path, root .. '/' .. path))
end

local function execute(argv, env)
  return vim.system(argv, { cwd = root, env = env, text = true, timeout = 15000 }):wait()
end

local git = execute({ 'git', 'init', '--quiet' })
assert(git.code == 0, git.stderr)

local function run()
  local argv = { 'bash', 'scripts/test.sh' }
  if vim.fn.has('win32') == 1 then
    local powershell = vim.fn.executable('pwsh') == 1 and 'pwsh' or 'powershell'
    argv = { powershell, '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', 'scripts/test.ps1' }
  end
  local result = execute(argv, { UNWIND_COMMAND_CASE = 'keymaps' })
  return result.code, result.stdout .. result.stderr
end

local code, output = run()
assert(code ~= 0 and output:find('0/0', 1, true), output)

local function spec(name, body)
  assert(vim.fn.writefile(vim.split(body, '\n', { plain = true }), root .. '/tests/' .. name .. '_spec.lua') == 0)
end

spec('scheduled', [[
vim.schedule(function()
  error('intentional scheduled test failure')
end)
vim.wait(25, function() return false end)
vim.notify('expected error notification after callback', vim.log.levels.ERROR)
]])
spec('pending', [[
vim.schedule(function()
  error('intentional pending test failure')
end)
]])
spec('direct', "error('intentional direct test failure')")
spec('expected notification', [[
assert(not vim.env.UNWIND_COMMAND_CASE, 'full suite inherited a command case filter')
vim.notify('expected error notification', vim.log.levels.ERROR)
]])
code, output = run()
assert(code ~= 0, output)
for _, name in ipairs({ 'scheduled', 'pending', 'direct' }) do
  assert(output:find('FAIL: tests/' .. name .. '_spec.lua', 1, true), output)
  assert(output:find('intentional ' .. name .. ' test failure', 1, true), output)
end
assert(output:find('PASS: tests/expected notification_spec.lua', 1, true), output)
assert(output:find('1/4 suites passed (3 failed)', 1, true), output)
assert(vim.fn.getcwd() == checkout)
fixtures.cleanup_all()
