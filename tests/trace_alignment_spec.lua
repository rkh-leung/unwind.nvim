local alignment = require('unwind.alignment')
local compare = require('unwind.compare')

local function verify(width, height, matches)
  local previous = { [0] = 0 }
  for j = 1, height do
    previous[j] = 0
  end
  for i = 1, width do
    local row = { [0] = 0 }
    for j = 1, height do
      row[j] = math.max(previous[j], row[j - 1], previous[j - 1] + (matches(i, j) and 1 or 0))
    end
    previous = row
  end
  local pairs = alignment.align(width, height, matches)
  assert(
    #pairs == previous[height],
    ('expected %d matches, got %d (%d × %d)'):format(previous[height], #pairs, width, height)
  )
  local i, j = 0, 0
  for _, pair in ipairs(pairs) do
    assert(pair[1] > i and pair[2] > j and matches(pair[1], pair[2]), 'ordered, valid pairs')
    i, j = pair[1], pair[2]
  end
end

print('--> Alignment agrees with a reference implementation for repeated and overlapping matches')
math.randomseed(73471)
for _ = 1, 700 do
  local width, height = math.random(0, 20), math.random(0, 20)
  local mask, left, right = {}, {}, {}
  for i = 1, width do
    left[i] = math.random(1, 4)
    mask[i] = {}
    for j = 1, height do
      mask[i][j] = math.random(1, 4) == 1
    end
  end
  for j = 1, height do
    right[j] = math.random(1, 4)
  end
  verify(width, height, function(i, j)
    return left[i] == right[j]
  end)
  verify(width, height, function(i, j)
    return mask[i][j]
  end)
end
local repeated = alignment.align(20000, 20001, function(_, j)
  return j ~= 5000
end)
assert(#repeated == 20000 and repeated[5000][2] == 5001)

local function frame(file, line, opts)
  return vim.tbl_extend('force', { file = file, line = line, uid = 1 }, opts or {})
end
local function compare_frames(left, right)
  local lines, stats = compare.build(
    { name = 'Base', root = '/project', raw_frames = left },
    { name = 'Follow-up', root = '/project', raw_frames = right }
  )
  return table.concat(lines, '\n'), stats
end
local function has(text, part)
  assert(text:find(part, 1, true), 'Missing ' .. part .. ' in ' .. text)
end

print('--> Identical and empty traces, method and column hints, and origin independence')
local a = frame('app/start.lua', 2, { method = 'start' })
local same = frame('/project/app/start.lua', 2, { uid = 42, col = 4 })
local text, stats = compare_frames({ a }, { same })
assert(stats.matched == 1 and stats.removed == 0 and stats.added == 0)
has(text, 'No differences in the saved paths.')
has((compare_frames({}, {})), 'No differences in the saved paths.')
local _, methods = compare_frames({ a }, { frame(a.file, 2, { method = 'other' }) })
assert(methods.matched == 0)
local _, columns = compare_frames({ same }, { frame(a.file, 2, { col = 6 }) })
assert(columns.matched == 0)

print('--> Insertions, removals, repeated occurrences, and later differences')
local middle = frame('app/step.lua', 11)
local removed = frame('app/removed.lua', 14)
local added = frame('app/added.lua', 15)
local tail = frame('app/finish.lua', 20)
local later = frame('app/later.lua', 21)
text, stats = compare_frames({ a, middle, middle, removed, tail }, { a, middle, added, tail, later })
assert(stats.matched == 3 and stats.removed == 2 and stats.added == 2)
has(text, 'First difference')
has(text, 'B#3  [trace] app/step.lua:11  (occurrence 2/2)')
has(text, 'Remaining differences')
has(text, 'C#5  [trace] app/later.lua:21')
local old = assert(text:find('B#4  [trace] app/removed.lua:14', 1, true))
local new = assert(text:find('C#3  [trace] app/added.lua:15', 1, true))
assert(old < new)
has(text, 'First imported sequence difference  B#3 / C#3')
local _, insertion = compare_frames({ a, tail }, { a, middle, tail })
assert(insertion.matched == 2 and insertion.added == 1 and insertion.removed == 0)
local _, deletion = compare_frames({ a, middle, tail }, { a, tail })
assert(deletion.matched == 2 and deletion.removed == 1 and deletion.added == 0)

print('--> Swapped repeated runs align the largest ordered set of frames')
local _, weighted = compare_frames(
  { a, a, a, middle, middle, middle, middle },
  { middle, middle, middle, middle, a, a }
)
assert(weighted.matched == 4 and weighted.removed == 3 and weighted.added == 2)
local _, mixed_hints = compare_frames({ a, frame(a.file, 2, { method = 'other' }) }, { a, a })
assert(mixed_hints.matched == 1, 'runs with distinct matching hints fall back to frame-level alignment')

print('--> Manual differences use the full trace while the imported summary skips them')
local manual = frame(a.file, 2, { origin = 'manual', method = 'start' })
text, stats = compare_frames({ a, tail }, { manual, a, tail })
assert(stats.matched == 2 and stats.added == 1)
has(text, 'First imported sequence difference  none')
has(text, '+ C#1  [manual] app/start.lua:2')
text = compare_frames({ manual, a, tail }, { a, middle, tail })
has(text, 'First imported sequence difference  B#3 / C#2')

print('--> Source identity uses the whole path, including sibling repository identity')
text, stats = compare_frames({ frame('../service-a/shared.lua', 8) }, { frame('../service-b/shared.lua', 8) })
assert(stats.matched == 0 and stats.removed == 1 and stats.added == 1)
has(text, '../service-a/shared.lua:8')
has(text, '../service-b/shared.lua:8')
