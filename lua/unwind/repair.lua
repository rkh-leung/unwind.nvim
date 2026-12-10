---@module "unwind.repair"
--- Propose and review frame repairs in an editable buffer.

local frames = require('unwind.frames')
local background = require('unwind.background')
local git = require('unwind.git')
local method_anchor = require('unwind.method_anchor')
local path_util = require('unwind.path')
local revisions = require('unwind.revisions')
local sessions = require('unwind.sessions')
local source = require('unwind.source')
local source_work = require('unwind.source_work')
local state = require('unwind.state')
local ui = require('unwind.ui')

local M = {}
local source_limit = 256 * 1024
local background_min_frames = 32
local requests = {}

local function repair_work()
  local work = source_work.observe()
  local process, registered
  function work.wait_for_process(start)
    if not registered then
      work.on_cleanup(function()
        if process then
          pcall(process.kill, process, 15)
        end
      end)
      registered = true
    end
    local result
    process = start(function(value)
      result = value
    end)
    while process and not result do
      coroutine.yield()
    end
    process = nil
    return result
  end
  return work
end

local function local_path(root, path)
  local inside, relative = path_util.is_in_root(path, root)
  return inside and relative or path
end

local function unique_recorded_line(path, frame, anchor, declaration, ctx)
  if not anchor then
    return
  end
  local buf = ctx.modified[path] and ctx.buffers[path]
  local stat = not buf and git.source_stat(path, ctx)
  local size = buf and vim.api.nvim_buf_get_offset(buf, vim.api.nvim_buf_line_count(buf)) or (stat and stat.size)
  if not size or size < 0 or size > source_limit then
    return
  end
  ctx.repair_lines = ctx.repair_lines or {}
  local locations = ctx.repair_lines[path]
  if not locations then
    locations = {}
    ctx.repair_lines[path] = locations
    local lines = buf and vim.api.nvim_buf_get_lines(buf, 0, -1, false) or git.disk_lines(path, ctx)
    for index, line in ipairs(lines or {}) do
      if ctx.checkpoint and index % 128 == 0 then
        ctx.checkpoint()
      end
      if line:find('[%w_]') then
        local hash = git.hash_line(line)
        locations[hash] = locations[hash] or {}
        table.insert(locations[hash], index)
      end
    end
  end
  local found
  for _, line in ipairs(locations[anchor] or {}) do
    if not declaration or (line >= declaration.line and line <= declaration.end_line) then
      if found then
        return
      end
      found = line
    end
  end
  if found and found ~= frame.line then
    return found
  end
end

--- A declaration match is a proposal. A matching line fingerprint can
--- retain the exact source line and column within a moved function.
function M.suggest(session, frame, path, ctx)
  -- A captured method that failed verification needs an explicit destination.
  -- Verified line-only shifts are already handled by the revision check.
  if frame.method_anchor then
    return
  end
  local declaration = method_anchor.suggest_location(path, frame, ctx, ctx.modified[path])
  local anchor = revisions.relocation_anchor(session, frame, ctx)
  local line = unique_recorded_line(path, frame, anchor, declaration, ctx)
  if line then
    return { line = line, col = frame.col or 1, anchor = anchor, reason = 'matching source line' }
  end
  if declaration and not session.runtime_sha then
    return {
      line = declaration.line,
      col = declaration.col,
      anchor = git.anchor(path, declaration.line, ctx, ctx.modified[path]),
      reason = 'matching declaration',
    }
  end
end

local function destination(path, line, col)
  return ('%s:%d:%d'):format(path, line, col)
end

function M.replacement(session, original, path, line, col, anchor)
  local display = local_path(session.root, path)
  return {
    file = display,
    path = path,
    resolved_path = path,
    line = line,
    col = col,
    method = original.method,
    origin = 'manual',
    expected_source_anchor = anchor,
    raw_line = destination(display, line, col),
  }
end

local function repair_entry(session, frame, edit, ctx)
  if edit and edit.action == 'Replace' then
    local staged = edit.frame
    local old_path = frame.path or frame.file or '[unknown]'
    return {
      frame = frame,
      old = destination(local_path(session.root, old_path), frame.line or 1, frame.col or frame.column or 1),
      coordinate = destination(local_path(session.root, staged.path), staged.line, staged.col),
      reason = 'staged repair',
      staged = true,
    }
  end

  local target = source.review(session, frame, ctx)
  if not target.reason then
    return
  end
  local path = target.path
  local display = path and local_path(session.root, path) or frame.path or frame.file or '[unknown]'
  local candidate = target.available and path and not (target.status and target.status.path_changed)
    and M.suggest(session, frame, path, ctx)
  return {
    frame = frame,
    path = path,
    old = destination(display, target.recorded_line, target.col),
    candidate = candidate or nil,
    coordinate = candidate and destination(display, candidate.line, candidate.col) or nil,
    reason = candidate and candidate.reason or (target.status and target.status.reason or 'source unavailable'),
  }
end

local function scan(session, draft, work)
  local ctx = git.context(nil, work)
  ctx.checkpoint = work and work.checkpoint
  ctx.source_only = true
  revisions.prefetch_runtime(session, ctx, ctx.checkpoint)
  local rows, entries, proposed = {}, {}, 0
  for index, frame in ipairs(session.raw_frames) do
    if ctx.checkpoint then
      ctx.checkpoint()
    end
    local location = draft.locations[frame.uid]
    local edit = location and location.edit
    if (location or not draft.visible[frame.uid]) and not (edit and edit.action == 'Delete') then
      local entry = repair_entry(session, frame, edit, ctx)
      if entry then
        entries[index] = entry
        if entry.coordinate then
          rows[#rows + 1] = ('%d\t%s\t# %s · %s'):format(index, entry.coordinate, entry.old, entry.reason)
          proposed = proposed + 1
        else
          rows[#rows + 1] = ('# %d\t%s\t# %s'):format(index, entry.old, entry.reason)
        end
      end
    end
  end
  return { rows = rows, entries = entries, proposed = proposed }
end

local function read_repairs(session, entries, text, work)
  local ctx = git.context(nil, work)
  ctx.checkpoint = work and work.checkpoint
  revisions.prefetch_runtime(session, ctx, ctx.checkpoint)
  local seen, replacements = {}, {}
  local live = frames.positions(session.raw_frames)
  for row, text_line in ipairs(vim.split(text, '\n', { plain = true })) do
    if ctx.checkpoint then
      ctx.checkpoint()
    end
    local line = vim.trim(text_line)
    if line ~= '' and not line:match('^#') then
      local number, coordinate = line:match('^(%d+)%s+(.+)$')
      local index = tonumber(number)
      local entry = index and entries[index]
      if not (index and entry and coordinate) or seen[index] then
        return nil, ('Row %d needs a unique frame number and a local file:line:column.'):format(row)
      end
      -- Inline comments start after a full coordinate. A hash can be part of the path.
      coordinate = coordinate:match('^(.-:%d+:%d+)%s+#') or coordinate
      seen[index] = true
      if entry.staged and coordinate == entry.coordinate then
        goto continue
      end
      local original = session.raw_frames[live[entry.frame.uid]]
      if not original then
        return nil, 'The trace changed. Reopen the repair buffer.'
      end
      local path, line_number, column = coordinate:match('^(.+):(%d+):(%d+)$')
      local line_index, col = tonumber(line_number), tonumber(column)
      if not (
        path and line_index and line_index >= 1 and line_index < math.huge and col and col >= 1 and col < math.huge
      ) then
        return nil, ('Row %d needs a local file:line:column with positive coordinates.'):format(row)
      end
      if not path_util.is_absolute(path) then
        path = session.root .. '/' .. path
      end
      path = git.cached_path(path, ctx)
      if work then
        work.track_buffer(ctx.buffers[path])
        git.source_stat(path, ctx)
      end
      local anchor = git.anchor(path, line_index, ctx, ctx.modified[path])
      if not anchor then
        return nil, ('Source line is unavailable for frame %d: %s'):format(index, coordinate)
      end
      if entry.candidate and coordinate == entry.coordinate then
        local fresh = M.suggest(session, original, path, ctx)
        if path ~= entry.path or not vim.deep_equal(fresh, entry.candidate) then
          return nil, ('The proposed location for frame %d changed. Review or edit its destination.'):format(index)
        end
      end
      replacements[#replacements + 1] = {
        original = original,
        frame = M.replacement(session, original, path, line_index, col, anchor),
      }
    end
    ::continue::
  end
  return replacements
end

local function review_changed()
  vim.notify('Unwind: The trace changed. Reopen the repair buffer.', vim.log.levels.WARN)
end

local function open_review(session, draft, result, unchanged)
  local buffer = require('unwind.buffer')
  local rows, entries, proposed = result.rows, result.entries, result.proposed
  if #rows == 0 then
    vim.notify('Unwind: No stale or missing frames to repair.', vim.log.levels.INFO)
    return
  end
  local lines = {
    ('# %d proposed repairs · %d need a destination'):format(proposed, #rows - proposed),
    '# The destination has added-line highlighting. The recorded location has removed-line highlighting.',
    '# Edit a destination, delete a row to skip it, or uncomment a row to enter a destination.',
    '# Format: frame-number local-file:line:column. Frame numbers use the full trace order.',
    '# :w stages updates. Press R in the trace to revise them or = to sync. q closes this buffer.',
    '',
  }
  vim.list_extend(lines, rows)
  local buf
  buf = ui.open_input(function(text, complete)
    if not unchanged() then
      review_changed()
      return false
    end
    local function prepare(work)
      local replacements, err = read_repairs(session, entries, text, work)
      if not replacements then
        return nil, err
      elseif #replacements == 0 then
        return 0
      end
      local prepared = buffer.prepare_replacements(draft, replacements, work and work.checkpoint)
      return #replacements, prepared
    end
    local function publish(count, prepared)
      if not count then
        vim.notify('Unwind: ' .. prepared, vim.log.levels.WARN)
        return false
      end
      if count == 0 then
        return true
      end
      if not unchanged() or not buffer.stage_replacements(draft, prepared) then
        review_changed()
        return false
      end
      vim.notify(('Unwind: Staged %d repair(s). Press = in the trace to sync.'):format(count), vim.log.levels.INFO)
      return true
    end
    if #session.raw_frames < background_min_frames and vim.api.nvim_buf_line_count(buf) < background_min_frames then
      return publish(prepare())
    end

    local tick = vim.api.nvim_buf_get_changedtick(buf)
    local task = background.new({
      is_current = function()
        return unchanged() and vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_buf_get_changedtick(buf) == tick
      end,
      finished = function(reason, err)
        if reason == 'stale' and vim.api.nvim_buf_is_valid(buf) then
          vim.notify(
            'Unwind: Repair validation skipped because the trace, source, or repair text changed.',
            vim.log.levels.WARN
          )
        elseif reason == 'error' then
          vim.notify('Unwind: Could not validate repairs: ' .. tostring(err), vim.log.levels.ERROR)
        end
        if reason ~= 'published' then
          complete(false)
        end
      end,
    })
    task:run(prepare, function(count, prepared)
      complete(publish(count, prepared))
    end, { work = repair_work() })
    return 'pending'
  end, {
    name = 'repair',
    title = ' Repair trace · :w stage · q close ',
    text = table.concat(lines, '\n'),
    retry_on_failure = true,
  })
  if buf then
    vim.api.nvim_buf_call(buf, function()
      vim.cmd([[syntax match DiffAdd /^\s*\d\+\s\+\zs.\{-}:\d\+:\d\+\ze\%(\s\+#\|\s*$\)/]])
      vim.cmd([[syntax match DiffDelete /\%(:\d\+:\d\+\)\@80<=\s\+# \zs.\{-}:\d\+:\d\+\ze · /]])
      vim.cmd([[syntax match DiffDelete /^\s*# \d\+\s\+\zs.\{-}:\d\+:\d\+\ze\t#/]])
    end)
  end
end

function M.open(session)
  background.cancel(requests, 'scan')
  local draft = require('unwind.buffer').trace_draft(session)
  if not draft then
    return
  end
  local revision = sessions.revision(session)
  local files, config = session.files, require('unwind').config
  local function unchanged()
    return state.current() == session
      and sessions.revision(session) == revision
      and session.files == files
      and require('unwind').config == config
      and vim.api.nvim_buf_is_valid(draft.buf)
      and vim.api.nvim_buf_get_changedtick(draft.buf) == draft.tick
  end
  if #session.raw_frames < background_min_frames then
    local result = scan(session, draft)
    if unchanged() then
      open_review(session, draft, result, unchanged)
    end
    return
  end
  local win, buf = vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf()
  local task = background.replace(requests, 'scan', {
    is_current = function()
      return unchanged() and vim.api.nvim_get_current_win() == win and vim.api.nvim_get_current_buf() == buf
    end,
    finished = function(reason, err)
      if reason == 'stale' then
        vim.notify('Unwind: Repair review skipped because the view, trace, or source changed.', vim.log.levels.INFO)
      elseif reason == 'error' then
        vim.notify('Unwind: Could not review repairs: ' .. tostring(err), vim.log.levels.ERROR)
      end
    end,
  })
  vim.notify('Unwind: Reviewing stale frame locations…', vim.log.levels.INFO)
  task:run(function(work)
    return scan(session, draft, work)
  end, function(result)
    open_review(session, draft, result, unchanged)
  end, { work = repair_work() })
end

return M
