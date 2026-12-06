local env = require('tests.helpers.environment')
local checkout = vim.fn.getcwd()
local root = env.create_temp_dir('suite_guards_')
local isolated = { XDG_STATE_HOME = root .. '/state', NVIM_LOG_FILE = root .. '/nvim.log' }
local failures = {}

local function check(name, run)
  local ok, err = xpcall(run, debug.traceback)
  if not ok then
    failures[#failures + 1] = name .. '\n' .. err
  end
end

local function spec(name, cwd, variables, before)
  local configure = ('vim.opt.runtimepath:prepend(%q); package.path = %q .. package.path'):format(
    checkout,
    checkout .. '/?.lua;'
  )
  return vim.system({
    vim.v.progpath,
    '--headless',
    '-u',
    'NONE',
    '-i',
    'NONE',
    '-n',
    '--cmd',
    'lua ' .. configure,
    '--cmd',
    'lua ' .. (before or '-- no setup'),
    '-l',
    checkout .. '/scripts/run-spec.lua',
    checkout .. '/tests/' .. name .. '_spec.lua',
  }, {
    cwd = cwd,
    env = vim.tbl_extend('force', isolated, variables or {}),
    text = true,
    timeout = 15000,
  }):wait()
end

local function rejects(result, diagnostic)
  local output = result.stdout .. result.stderr
  assert(result.code ~= 0 and output:find(diagnostic, 1, true), output)
end

check('golden parser requires fixture coverage', function()
  local project = root .. '/golden'
  vim.fn.mkdir(project, 'p')
  local fixture = project .. '/tests/fixtures'
  local missing = spec('parser_equivalence', project)
  vim.fn.mkdir(fixture .. '/parser_golden', 'p')
  local empty = spec('parser_equivalence', project)
  assert(vim.fn.writefile({ 'dummy.lua:1' }, fixture .. '/example.txt') == 0)
  assert(vim.fn.writefile({ '{}' }, fixture .. '/parser_golden/orphan.txt.golden') == 0)
  local mismatched = spec('parser_equivalence', project)
  assert(vim.uv.fs_unlink(fixture .. '/parser_golden/orphan.txt.golden'))
  local missing_golden = spec('parser_equivalence', project)
  rejects(missing, 'Could not list fixtures')
  rejects(empty, 'No parser fixtures found')
  rejects(mismatched, 'Golden file has no parser fixture: orphan.txt.golden')
  rejects(missing_golden, 'Parser fixture has no golden file: example.txt')
end)

check('a mistyped command workflow case must fail', function()
  rejects(
    spec('command_workflow', checkout, { UNWIND_COMMAND_CASE = 'mistyped' }),
    'Unknown UNWIND_COMMAND_CASE: mistyped'
  )
end)

check('persistence isolation must exercise a successful write', function()
  local fail_save = "require('unwind.persistence').save = function() return false, 'intentional fixture failure' end"
  rejects(spec('isolation', checkout, nil, fail_save), 'could not save the isolated test session')
end)

check('parser workflows preserve files already in the fixture directory', function()
  local project = root .. '/parser'
  local fixture = project .. '/tests/fixtures'
  vim.fn.mkdir(fixture, 'p')
  local files = vim.fn.glob('tests/fixtures/*', false, true)
  vim.list_extend(files, vim.fn.glob('lua/**/*.lua', false, true))
  files[#files + 1] = 'plugin/unwind.lua'
  for _, path in ipairs(files) do
    if vim.fn.filereadable(path) == 1 then
      vim.fn.mkdir(vim.fs.dirname(project .. '/' .. path), 'p')
      assert(vim.uv.fs_copyfile(path, project .. '/' .. path))
    end
  end
  local names = { 'session_dummy.py', 'dummy_loaded_buf.py', 'multiline_dummy.txt', 'reappear.py' }
  local contents = { 'this file predates the parser spec' }
  for _, name in ipairs(names) do
    assert(vim.fn.writefile(contents, fixture .. '/' .. name) == 0)
  end
  local result = spec('parser', project)
  assert(result.code == 0, result.stdout .. result.stderr)
  for _, name in ipairs(names) do
    local path = fixture .. '/' .. name
    assert(vim.fn.filereadable(path) == 1, 'Parser spec removed existing fixture ' .. name)
    assert(vim.deep_equal(vim.fn.readfile(path), contents), 'Parser spec overwrote existing fixture ' .. name)
  end
end)

env.cleanup_all()
assert(#failures == 0, table.concat(failures, '\n\n'))
