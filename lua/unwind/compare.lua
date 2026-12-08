---@module "unwind.compare"
--- Read-only comparison of two persisted session snapshots.

local alignment = require('unwind.alignment')
local background = require('unwind.background')
local git = require('unwind.git')
local path_util = require('unwind.path')
local revisions = require('unwind.revisions')

local M = {}

local function location_key(file, line, origin)
  return table.concat({ path_util.comparison_key(file), line, origin }, '\0')
end

local function describe_frames(session, checkpoint)
  local frames, occurrences = {}, {}
  for index, frame in ipairs(session.raw_frames or {}) do
    if checkpoint and index % 128 == 0 then
      checkpoint()
    end
    local capture = frame.checkout
    local file = capture and capture.repo and (capture.repo .. '/' .. capture.path)
      or (frame.file and frame.file ~= '' and frame.file or frame.path)
    if not path_util.is_absolute(file) then
      file = session.root .. '/' .. (file or '')
    end
    file = path_util.canonicalize(file)
    local method = frame.method
    if method == '' or method == 'file' then
      method = nil
    end
    local col = frame.col or frame.column
    if col == 1 then
      col = nil
    end
    local origin = frame.origin == 'manual' and 'manual' or 'trace'
    local key = location_key(file, frame.line or 1, origin)
    local occurrence_key = table.concat({ key, method or '', col or '' }, '\0')
    local counter = occurrences[occurrence_key] or { total = 0 }
    counter.total = counter.total + 1
    occurrences[occurrence_key] = counter
    local revision = revisions.recorded(session, capture)
    frames[index] = {
      index = index,
      file = file,
      line = frame.line or 1,
      method = method,
      col = col,
      origin = origin,
      key = key,
      capture = capture,
      revision = revision,
      source_anchor = frame.source_anchor,
      occurrence = counter.total,
      counter = counter,
      original = frame.original_location,
    }
  end
  return frames
end

local function matcher(baseline, comparison)
  local right_keys = {}
  for _, frame in ipairs(comparison) do
    right_keys[frame.key] = true
  end
  local left_candidates, right_candidates = {}, {}
  for _, frame in ipairs(baseline) do
    if right_keys[frame.key] then
      left_candidates[frame] = true
      right_candidates[frame.key] = true
    end
  end

  local function matches(left, right)
    if left.key ~= right.key then
      return false
    end
    if left.method and right.method and left.method ~= right.method then
      return false
    end
    if left.col and right.col and left.col ~= right.col then
      return false
    end
    local left_repo = left.capture and left.capture.repo
    local right_repo = right.capture and right.capture.repo
    if left_repo and right_repo and left_repo ~= right_repo then
      return false
    end
    return true
  end
  return matches, left_candidates, right_candidates
end

local function runs(frames, positions)
  local ordered, by_key = {}, {}
  local current
  for index, position in ipairs(positions) do
    local frame = frames[position]
    if not current or current.frame.key ~= frame.key then
      if by_key[frame.key] then
        return nil
      end
      current = { frame = frame, first = index, count = 0, index = #ordered + 1 }
      table.insert(ordered, current)
      by_key[frame.key] = current
    elseif
      current.frame.method ~= frame.method
      or current.frame.col ~= frame.col
      or (current.frame.capture or {}).repo ~= (frame.capture or {}).repo
    then
      return nil
    end
    current.count = current.count + 1
  end
  return ordered, by_key
end

local function align_runs(left, right, left_positions, right_positions, matches)
  local left_runs = runs(left, left_positions)
  if not left_runs then
    return nil
  end
  local right_runs, by_key = runs(right, right_positions)
  if not right_runs or not by_key then
    return nil
  end
  local candidates = {}
  for _, run in ipairs(left_runs) do
    local target = by_key[run.frame.key]
    if target and matches(run.frame, target.frame) then
      table.insert(candidates, {
        left_start = run.first,
        right_start = target.first,
        right = target.index,
        weight = math.min(run.count, target.count),
      })
    end
  end
  local pairs = {}
  for _, match in ipairs(alignment.weighted_increasing(candidates, #right_runs)) do
    for offset = 0, match.weight - 1 do
      table.insert(pairs, { left_positions[match.left_start + offset], right_positions[match.right_start + offset] })
    end
  end
  return pairs
end

local function align(left, right, matches, left_candidates, right_candidates, checkpoint)
  -- Skip frames with no possible match while keeping their positions for the report.
  local left_positions, right_positions, right_by_key = {}, {}, {}
  local unique = true
  for index, frame in ipairs(left) do
    if left_candidates[frame] then
      table.insert(left_positions, index)
    end
  end
  for index, frame in ipairs(right) do
    if right_candidates[frame.key] then
      table.insert(right_positions, index)
      if right_by_key[frame.key] then
        unique = false
      end
      right_by_key[frame.key] = index
    end
  end
  if unique then
    local candidates = {}
    for _, index in ipairs(left_positions) do
      local frame = left[index]
      local target = right_by_key[frame.key]
      if target and not matches(frame, right[target]) then
        target = nil
      end
      if target then
        table.insert(candidates, { index, target })
      end
    end
    if unique then
      return alignment.increasing(candidates)
    end
  end
  local grouped = align_runs(left, right, left_positions, right_positions, matches)
  if grouped then
    return grouped
  end
  local pairs = alignment.align(#left_positions, #right_positions, function(a, b)
    return matches(left[left_positions[a]], right[right_positions[b]])
  end, checkpoint)
  for _, pair in ipairs(pairs) do
    pair[1], pair[2] = left_positions[pair[1]], right_positions[pair[2]]
  end
  return pairs
end

local function checkout_changed(a, b)
  return (a.revision or b.revision) and not git.same_revision(a.revision, b.revision)
end

local function collect_rows(left, right, pairs)
  local rows = {}
  local stats = { added = 0, removed = 0, source = 0, checkout = 0, matched = #pairs }
  local left_index, right_index = 1, 1
  local function gap(left_end, right_end)
    for i = left_index, left_end - 1 do
      table.insert(rows, { kind = 'removed', left = left[i] })
      stats.removed = stats.removed + 1
    end
    for i = right_index, right_end - 1 do
      table.insert(rows, { kind = 'added', right = right[i] })
      stats.added = stats.added + 1
    end
  end
  for _, pair in ipairs(pairs) do
    gap(pair[1], pair[2])
    local a, b = left[pair[1]], right[pair[2]]
    local kind = 'matched'
    if a.source_anchor and b.source_anchor and a.source_anchor ~= b.source_anchor then
      kind = 'source'
    elseif checkout_changed(a, b) then
      kind = 'checkout'
    end
    if kind ~= 'matched' then
      stats[kind] = stats[kind] + 1
    end
    table.insert(rows, { kind = kind, left = a, right = b })
    left_index, right_index = pair[1] + 1, pair[2] + 1
  end
  gap(#left + 1, #right + 1)
  return rows, stats
end

local function imported_divergence(left, right, pairs, make_alignment)
  local imported_left, imported_right = {}, {}
  for _, frame in ipairs(left) do
    if frame.origin == 'trace' then
      table.insert(imported_left, frame)
    end
  end
  for _, frame in ipairs(right) do
    if frame.origin == 'trace' then
      table.insert(imported_right, frame)
    end
  end
  if #imported_left ~= #left or #imported_right ~= #right then
    pairs = make_alignment(imported_left, imported_right)
  end

  local next_index = 1
  for _, pair in ipairs(pairs) do
    if pair[1] ~= next_index or pair[2] ~= next_index then
      break
    end
    next_index = next_index + 1
  end
  if next_index > #imported_left and next_index > #imported_right then
    return nil
  end
  return { left = imported_left[next_index], right = imported_right[next_index] }
end

local function display_path(path, root)
  local inside, relative = path_util.is_in_root(path, root)
  if inside then
    return relative
  end
  local parent = vim.fs.dirname(root)
  inside, relative = path_util.is_in_root(path, parent)
  return inside and ('../' .. relative) or path
end

local function render_row(lines, row, root)
  local symbols = { matched = '=', removed = '-', added = '+', source = '~', checkout = '~' }
  local function append(frame, side, symbol)
    if not frame then
      return
    end
    local location = display_path(frame.file, root) .. ':' .. frame.line
    if frame.col then
      location = location .. ':' .. frame.col
    end
    local text =
      string.format('  %s %s#%d  [%s] %s', symbol, side, frame.index, frame.origin, vim.fn.strtrans(location))
    if frame.method then
      text = text .. '  ' .. vim.fn.strtrans(frame.method)
    end
    if frame.counter.total > 1 then
      text = text .. string.format('  (occurrence %d/%d)', frame.occurrence, frame.counter.total)
    end
    table.insert(lines, text)
    if row.kind ~= 'matched' then
      table.insert(lines, '         Checkout  ' .. vim.fn.strtrans(revisions.describe(frame.revision)))
      if frame.original then
        table.insert(
          lines,
          string.format('         Original  %s:%d', vim.fn.strtrans(frame.original.path), frame.original.line)
        )
      end
    end
  end
  if row.kind == 'source' then
    table.insert(lines, '  Source text changed')
  end
  if row.kind == 'checkout' then
    table.insert(lines, '  Checkout changed')
  end
  append(row.left, 'B', symbols[row.kind])
  append(row.right, 'C', row.left and ' ' or symbols[row.kind])
end

function M.build(baseline, comparison, checkpoint)
  local left, right = describe_frames(baseline, checkpoint), describe_frames(comparison, checkpoint)
  if checkpoint then
    checkpoint()
  end
  local matches, left_candidates, right_candidates = matcher(left, right)
  local function make_alignment(a, b)
    return align(a, b, matches, left_candidates, right_candidates, checkpoint)
  end
  local pairs = make_alignment(left, right)
  if checkpoint then
    checkpoint()
  end
  local rows, stats = collect_rows(left, right, pairs)
  local imported = imported_divergence(left, right, pairs, make_alignment)
  if checkpoint then
    checkpoint()
  end
  local lines = {
    'Saved trace comparison',
    '',
    string.format('Baseline (B)    %s  (%d frames)', vim.fn.strtrans(baseline.name), #left),
    string.format('Comparison (C)  %s  (%d frames)', vim.fn.strtrans(comparison.name), #right),
    '',
    string.format(
      'Aligned %d  ·  Removed %d  ·  Added %d  ·  Source changed %d  ·  Checkout only %d',
      stats.matched,
      stats.removed,
      stats.added,
      stats.source,
      stats.checkout
    ),
  }
  local function provenance(session)
    local checkout = (session.checkout_revisions or {})[session.primary_repo]
    return vim.fn.strtrans(revisions.describe(checkout)), session.runtime_sha or 'unknown'
  end
  local baseline_checkout, baseline_runtime = provenance(baseline)
  local comparison_checkout, comparison_runtime = provenance(comparison)
  vim.list_extend(lines, {
    '',
    'Recorded primary checkout (B / C)  ' .. baseline_checkout .. ' / ' .. comparison_checkout,
    'Recorded runtime revision (B / C)  ' .. baseline_runtime .. ' / ' .. comparison_runtime,
  })
  if baseline_checkout ~= comparison_checkout or baseline_runtime ~= comparison_runtime then
    table.insert(lines, 'Recorded session provenance differs.')
  end
  local imported_label = 'none'
  if imported then
    imported_label = string.format(
      '%s / %s',
      imported.left and ('B#' .. imported.left.index) or 'end of baseline',
      imported.right and ('C#' .. imported.right.index) or 'end of comparison'
    )
  end
  vim.list_extend(lines, { 'First imported sequence difference  ' .. imported_label, '' })

  local first
  for index, row in ipairs(rows) do
    if row.kind ~= 'matched' then
      first = index
      break
    end
  end
  if not first then
    table.insert(lines, 'No differences in the saved paths.')
    return lines, stats
  end

  table.insert(lines, 'First difference')
  local context_end = math.min(first + 2, #rows)
  for index = math.max(1, first - 2), context_end do
    render_row(lines, rows[index], baseline.root)
  end

  local has_remaining, last = false, context_end
  for index = context_end + 1, #rows do
    if checkpoint and index % 128 == 0 then
      checkpoint()
    end
    if rows[index].kind ~= 'matched' then
      if not has_remaining then
        vim.list_extend(lines, { '', 'Remaining differences' })
        has_remaining = true
      elseif index > last + 1 then
        table.insert(lines, '')
      end
      render_row(lines, rows[index], baseline.root)
      last = index
    end
  end
  return lines, stats
end

function M.open(baseline, comparison)
  baseline, comparison = vim.deepcopy(baseline), vim.deepcopy(comparison)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = 'wipe'
  vim.bo[buf].buftype = 'nofile'
  vim.bo[buf].filetype = 'unwindcompare'
  vim.api.nvim_buf_set_name(buf, 'unwind://compare/' .. buf)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'Comparing saved traces…' })
  vim.bo[buf].modifiable = false
  vim.bo[buf].readonly = true
  vim.keymap.set('n', 'q', '<Cmd>close<CR>', { buffer = buf, desc = 'Close trace comparison' })
  local ok, win = pcall(vim.api.nvim_open_win, buf, true, { split = 'below', win = -1 })
  if not ok then
    vim.api.nvim_buf_delete(buf, { force = true })
    vim.notify('Unwind: Could not open the comparison split.', vim.log.levels.WARN)
    return
  end
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  vim.wo[win].winbar = ' Unwind comparison %= q close '

  local function render(lines)
    vim.bo[buf].readonly = false
    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modified = false
    vim.bo[buf].modifiable = false
    vim.bo[buf].readonly = true

    local ns = vim.api.nvim_create_namespace('unwind_compare')
    local marks = { ['+'] = 'DiffAdd', ['-'] = 'DiffDelete', ['~'] = 'DiffChange' }
    for index, line in ipairs(lines) do
      local group = marks[line:match('^  ([+~-])')]
      if index == 1 or line == 'First difference' or line == 'Remaining differences' then
        group = 'Title'
      end
      if group then
        vim.api.nvim_buf_set_extmark(buf, ns, index - 1, 0, { end_row = index, hl_group = group })
      end
    end
  end
  local tick = vim.api.nvim_buf_get_changedtick(buf)
  local task = background.new({
    is_current = function()
      return vim.api.nvim_win_is_valid(win)
        and vim.api.nvim_win_get_buf(win) == buf
        and vim.api.nvim_buf_get_changedtick(buf) == tick
    end,
    finished = function(reason, err)
      if reason == 'error' and vim.api.nvim_buf_is_valid(buf) then
        render({ 'Could not compare saved traces.' })
        vim.notify('Unwind: Could not compare saved traces: ' .. tostring(err), vim.log.levels.ERROR)
      end
    end,
  })
  local autocmd = vim.api.nvim_create_autocmd('BufWipeout', {
    buffer = buf,
    once = true,
    callback = function()
      task:cancel()
    end,
  })
  task:on_cleanup(function()
    pcall(vim.api.nvim_del_autocmd, autocmd)
  end)
  task:run(function(work)
    return M.build(baseline, comparison, work.checkpoint)
  end, render, { immediate = true })
  return buf
end

return M
