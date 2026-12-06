-- tests/parser_equivalence_spec.lua
-- Verify that the current parser output matches the baseline "golden" fixtures.

package.path = './lua/?.lua;./lua/?/init.lua;' .. package.path
local parser = require('unwind.parser')
local uv = vim.uv or vim.loop

local fixtures_dir = 'tests/fixtures'
local golden_dir = fixtures_dir .. '/parser_golden'
local golden_root = '/__unwind_golden_root__'

local function read_file(path)
  local fd = uv.fs_open(path, 'r', 438) -- 0666
  if not fd then
    error('cannot open ' .. path)
  end
  local stat = uv.fs_fstat(fd)
  local data = uv.fs_read(fd, stat.size, 0)
  uv.fs_close(fd)
  return data
end

local function load_golden(path)
  local raw = read_file(path)
  -- golden files contain the inspected Lua table representation.
  local fn, err = loadstring('return ' .. raw)
  if not fn then
    error('failed to load golden ' .. path .. ': ' .. err)
  end
  return fn()
end

local function list_files(dir)
  local files = {}
  local fd, err = uv.fs_scandir(dir)
  assert(fd, 'Could not list fixtures in ' .. dir .. ': ' .. tostring(err))
  while true do
    local name = uv.fs_scandir_next(fd)
    if not name then
      break
    end
    if vim.fn.filereadable(dir .. '/' .. name) == 1 then
      table.insert(files, name)
    end
  end
  table.sort(files)
  return files
end

local fixtures = list_files(fixtures_dir)
assert(#fixtures > 0, 'No parser fixtures found in ' .. fixtures_dir)
local fixture_names = {}
for _, name in ipairs(fixtures) do
  fixture_names[name .. '.golden'] = true
end
for _, name in ipairs(list_files(golden_dir)) do
  assert(fixture_names[name], 'Golden file has no parser fixture: ' .. name)
end
for _, name in ipairs(fixtures) do
  local golden_path = golden_dir .. '/' .. name .. '.golden'
  assert(vim.fn.filereadable(golden_path) == 1, 'Parser fixture has no golden file: ' .. name)
  local actual = parser.parse(read_file(fixtures_dir .. '/' .. name), { root = golden_root })
  local expected = load_golden(golden_path)
  assert(vim.deep_equal(actual, expected), string.format('Parser output for %s does not match golden file', name))
end

print('All parser equivalence golden tests passed')
