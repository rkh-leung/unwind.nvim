-- The wire contract is metadata-only. Local entries belong to this capture.
local M = {}
local path = require('unwind.path')
local persistence = require('unwind.persistence')
local frames = require('unwind.frames')
local serial = 0
local nonce = vim.fn.sha256(vim.fn.tempname() .. tostring(vim.uv.hrtime()))

function M.id()
  serial = serial + 1
  return vim.fn.sha256(nonce .. serial):sub(1, 32)
end

local function revision(session)
  local saved = persistence.serialize_session(session or {})
  for index, frame in ipairs(session and session.raw_frames or {}) do
    saved.frames[index].uid = frame.uid
    saved.frames[index].resolved_path = frame.resolved_path
  end
  return {
    frames = saved.frames,
    checkout_revisions = saved.checkout_revisions,
    primary_repo = saved.primary_repo,
    runtime_sha = saved.runtime_sha,
  }
end

local function replace_selection(capture, selected)
  if capture.selected and vim.deep_equal(capture.selected, selected) then
    return
  end
  local evidence, entries = {}, {}
  for index, row in ipairs(capture.rows) do
    if selected[index] then
      evidence[#evidence + 1] = row
      entries[row.id] = capture.frames[index]
    end
  end
  capture.selected = selected
  capture.attachment = {
    wire = { version = 1, snapshot = M.id(), evidence = evidence },
    entries = entries,
    capture = capture,
  }
end

local function visible_rows(session)
  local indexes = frames.positions(session and session.raw_frames)
  local visible = {}
  for _, frame in ipairs(session and session.frames or {}) do
    local index = indexes[frames.key(frame)]
    if index then
      visible[index] = true
    end
  end
  return visible
end

function M.capture(session)
  local root = session and session.root or vim.fn.getcwd()
  local capture = {
    root = root,
    owner = session and session.id,
    name = session and session.name or (session and 'Untitled trace' or 'No trace'),
    runtime_sha = session and session.runtime_sha,
    checkout_revisions = vim.deepcopy(session and session.checkout_revisions),
    primary_repo = session and session.primary_repo,
    revision = vim.deepcopy(revision(session)),
    frames = vim.deepcopy(session and session.raw_frames or {}),
    rows = {},
    visible = visible_rows(session),
  }
  local reserved, external = {}, {}
  for index, frame in ipairs(capture.frames) do
    local target = frame.resolved_path or frame.path or frame.file or ''
    local displayed
    if path.is_absolute(target) then
      local _, relative = path.is_in_root(target, root)
      displayed = relative
    elseif target ~= '' and not target:match('^[%a][%w+.-]*://') then
      local relative = path.canonicalize(target)
      if relative ~= '.' and relative ~= '..' and not relative:match('^%.%./') and not relative:match('^[%a]:') then
        displayed = relative
      end
    end
    if displayed and displayed ~= '' then
      reserved[displayed] = true
    else
      displayed = nil
      external[index] = target
    end
    capture.rows[index] = {
      id = 'frame-' .. index,
      file = displayed,
      line = frame.line or 1,
      column = frame.col or frame.column or 1,
      method = frame.method ~= '' and frame.method or nil,
      origin = frame.origin == 'manual' and 'manual' or 'stacktrace',
    }
  end
  local labels, next_label = {}, 0
  for index, row in ipairs(capture.rows) do
    local target = external[index]
    if target then
      if not labels[target] then
        local basename = target ~= '' and vim.fs.basename(target:gsub('\\', '/')) or 'unknown'
        repeat
          next_label = next_label + 1
          labels[target] = ('…/external-%d/%s'):format(next_label, basename)
        until not reserved[labels[target]]
      end
      row.file = labels[target]
    end
  end
  replace_selection(capture, vim.deepcopy(capture.visible))
  return capture
end

function M.freshness(capture, session)
  if
    capture.owner ~= (session and session.id)
    or (session and capture.root ~= session.root)
    or not vim.deep_equal(capture.revision, revision(session))
  then
    return 'evidence'
  end
  if not vim.deep_equal(capture.visible, visible_rows(session)) then
    return 'visibility'
  end
  return 'current'
end

function M.is_current(capture, session)
  return M.freshness(capture, session) == 'current'
end

function M.select(capture, action, first, last)
  local selected = vim.deepcopy(capture.selected)
  if action == 'visible' then
    selected = vim.deepcopy(capture.visible)
  elseif action == 'clear' then
    selected = {}
  else
    first, last = math.max(1, first or 1), math.min(#capture.rows, last or #capture.rows)
    local include = action == 'all' or not selected[first]
    for index = first, last do
      selected[index] = include or nil
    end
  end
  replace_selection(capture, selected)
end

function M.lines(selected)
  local wire = selected.wire
  local lines = {
    '{',
    '  "version": ' .. wire.version .. ',',
    '  "snapshot": ' .. vim.json.encode(wire.snapshot) .. ',',
    '  "evidence": [',
  }
  for index, row in ipairs(wire.evidence) do
    lines[#lines + 1] = '    ' .. vim.json.encode(row) .. (index < #wire.evidence and ',' or '')
  end
  vim.list_extend(lines, { '  ]', '}' })
  return lines
end

local function has_only_keys(value, expected)
  if type(value) ~= 'table' then
    return false
  end
  for key in pairs(value) do
    if not expected[key] then
      return false
    end
  end
  return true
end

-- Reject Unicode line separators, ASCII and C1 controls, and surrogate encodings.
local function valid_note(note)
  if
    type(note) ~= 'string'
    or vim.fn.strchars(note) > 1000
    or note:find('[%z\1-\31\127]')
    or note:find('\194[\128-\159]')
    or note:find('\226\128[\168\169]')
    or note:find('\237[\160-\191]')
  then
    return false
  end
  local text = note
    :gsub(' ', '')
    :gsub(' ', '')
    :gsub(' ', '')
    :gsub('\226\128[\128-\138\175]', '')
    :gsub(' ', '')
    :gsub('　', '')
  return text ~= ''
end

-- Keep these rules in sync with validate_proposal in the stdio server.
function M.validate(selected, draft)
  assert(
    has_only_keys(draft, { snapshot = true, steps = true }) and draft.snapshot == selected.wire.snapshot,
    'Invalid walkthrough proposal or snapshot'
  )
  assert(vim.islist(draft.steps) and #draft.steps >= 1 and #draft.steps <= 64, 'Expected 1 to 64 steps')
  local seen = {}
  for _, step in ipairs(draft.steps) do
    assert(
      has_only_keys(step, { id = true, note = true })
        and type(step.id) == 'string'
        and selected.entries[step.id]
        and not seen[step.id],
      'Expected a distinct attached frame ID'
    )
    seen[step.id] = true
    assert(valid_note(step.note), 'Expected a single-line note of up to 1000 characters')
  end
  return draft
end

return M
