local attachment = require('unwind.attachment')
local root = vim.fn.tempname()
local raw = {
  { file = root .. '/a.lua', line = 4, col = 7, method = '', note = 'local annotation' },
  { file = root .. '/a.lua', line = 4, col = 7, origin = 'manual' },
  { file = root .. '-one/hidden/shared.lua', line = 9, method = 'outside' },
  { file = root .. '-two/hidden/shared.lua', line = 1 },
  { file = '…/external-1/shared.lua', line = 2 },
  { file = root .. '-one/hidden/shared.lua', line = 10, raw_line = 'local telemetry' },
}
local session = {
  root = root,
  id = 'trace-A',
  name = 'Local name',
  note = 'local session note',
  raw_frames = raw,
  frames = { raw[2], raw[5] },
}
local capture = attachment.capture(session)
assert(attachment.is_current(capture, session))
assert(not attachment.is_current(capture, vim.tbl_extend('force', session, { id = 'trace-B' })))
local initial = capture.attachment
assert(initial.wire.evidence[1].id == 'frame-2' and initial.wire.evidence[2].id == 'frame-5')
assert(initial.wire.evidence[1].method == nil and initial.wire.evidence[1].origin == 'manual')
assert(initial.wire.evidence[1].column == 7)
assert(initial.entries['frame-1'] == nil)
attachment.select(capture, 'visible')
assert(capture.attachment == initial)
attachment.select(capture, 'toggle', 1, 4)
local range = capture.attachment
assert(range ~= initial and #range.wire.evidence == 5)
assert(range.wire.evidence[1].id == 'frame-1' and range.wire.evidence[2].id == 'frame-2')
attachment.select(capture, 'all')
local all = capture.attachment
assert(#all.wire.evidence == 6 and #range.wire.evidence == 5 and #initial.wire.evidence == 2)
assert(all.wire.evidence[3].file == all.wire.evidence[6].file)
assert(all.wire.evidence[3].file ~= all.wire.evidence[4].file)
assert(all.wire.evidence[3].file ~= all.wire.evidence[5].file)
local payload = table.concat(attachment.lines(all), '\n')
assert(not payload:find(root, 1, true) and not payload:find('local ', 1, true))
assert(vim.deep_equal(vim.json.decode(payload), all.wire))
assert(attachment.validate(all, {
  snapshot = all.wire.snapshot,
  steps = { { id = 'frame-2', note = 'μ position' }, { id = 'frame-1', note = 'repeat' } },
}))
for _, note in ipairs({ '', '   ', ' 　', 'a\tb', 'a\0b', 'a\nb', 'a b', string.rep('é', 1001), {} }) do
  assert(
    not pcall(attachment.validate, all, { snapshot = all.wire.snapshot, steps = { { id = 'frame-1', note = note } } })
  )
end
assert(not pcall(attachment.validate, all, {
  snapshot = all.wire.snapshot,
  unexpected = true,
  steps = { { id = 'frame-1', note = 'valid' } },
}))
attachment.select(capture, 'clear')
assert(#capture.attachment.wire.evidence == 0 and next(capture.attachment.entries) == nil)
assert(table.concat(attachment.lines(capture.attachment), '\n'):find('"evidence": %[%s*%]'))
raw[1].line = 12
assert(all.entries['frame-1'].line == 4 and not attachment.is_current(capture, session))

local many = {}
for index = 1, 65 do
  many[index] = { file = 'repeat.lua', line = 8, col = 2 }
end
local large = attachment.capture({ root = root, id = 'large', raw_frames = many, frames = many }).attachment
local steps = {}
for index = 1, 64 do
  steps[index] = { id = 'frame-' .. (66 - index), note = 'Same coordinates, distinct ID' }
end
assert(attachment.validate(large, { snapshot = large.wire.snapshot, steps = steps }))
steps[65] = { id = 'frame-1', note = 'Too many steps' }
assert(not pcall(attachment.validate, large, { snapshot = large.wire.snapshot, steps = steps }))

local repeated = {
  { uid = 1, file = 'repeat.lua', line = 8 },
  { uid = 2, file = 'repeat.lua', line = 8 },
}
local repeat_session = { id = 'repeats', raw_frames = repeated, frames = repeated }
local original_order = attachment.capture(repeat_session)
repeated[1], repeated[2] = repeated[2], repeated[1]
assert(not attachment.is_current(original_order, repeat_session))
