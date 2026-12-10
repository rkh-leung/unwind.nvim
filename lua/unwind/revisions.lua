---@module "unwind.revisions"
--- Checkout provenance and recorded-source checks for session frames.

local git = require('unwind.git')
local path_util = require('unwind.path')
local method_anchor = require('unwind.method_anchor')
local M = {}

function M.trace_runtime_sha(text)
  local sha
  for line in text:gmatch('[^\r\n]+') do
    local candidate = git.sha(line:match('^%s*[Rr]untime revision:%s*(%x+)%s*$'))
    if candidate then
      if sha and sha ~= candidate then
        return nil
      end
      sha = candidate
    end
  end
  return sha
end

function M.prefetch(session, complete, capturing)
  local directories, seen = {}, {}
  local function add(path)
    if path and not seen[path] then
      seen[path] = true
      directories[#directories + 1] = path
    end
  end
  add(capturing and session.root or session.primary_repo)
  for _, frame in ipairs(session.raw_frames or {}) do
    if capturing then
      local file = frame.resolved_path
      if file and frame.navigable then
        add(vim.fs.dirname(file))
      end
    elseif frame.checkout then
      add(frame.checkout.repo)
    end
  end
  return git.prefetch(directories, complete)
end

function M.capture_primary(session, ctx)
  local root = git.root(session.root, ctx)
  local repo = root and git.repository(root, ctx)
  if repo and repo.revision then
    session.primary_repo = root
    session.checkout_revisions = { [root] = repo.revision }
  end
end

-- Walkthrough steps can retain runtime coordinates while displaying as manual.
function M.from_runtime(frame)
  return (frame.origin == 'stacktrace' or frame.runtime_source == true) and not frame.original_location
end

local function runtime_anchor(session, frame, checkout, ctx)
  if session.runtime_sha and M.from_runtime(frame) and checkout and checkout.repo then
    local text, available = git.runtime_line(checkout.repo, session.runtime_sha, checkout.path, frame.line or 1, ctx)
    return git.hash_line(text), available
  end
end

local function runtime_shift(session, frame, checkout, path, historical, ctx, from_buffer)
  local line = frame.line or 1
  local old_before = git.runtime_line(checkout.repo, session.runtime_sha, checkout.path, line - 1, ctx)
  local old_after = git.runtime_line(checkout.repo, session.runtime_sha, checkout.path, line + 1, ctx)
  local before, after = git.hash_line(old_before), git.hash_line(old_after)
  if not before or not after then
    return
  end
  -- Require both neighbors and a unique match close to the recorded location.
  local match
  for candidate = math.max(2, line - 12), line + 12 do
    if git.anchor(path, candidate, ctx, from_buffer) == historical
      and git.anchor(path, candidate - 1, ctx, from_buffer) == before
      and git.anchor(path, candidate + 1, ctx, from_buffer) == after
    then
      if match then
        return
      end
      match = candidate
    end
  end
  return match
end

function M.relocation_anchor(session, frame, ctx)
  local historical, available = runtime_anchor(session, frame, frame.checkout, ctx)
  if available then
    return historical
  end
  return frame.source_anchor
end

function M.prefetch_runtime(session, ctx, checkpoint)
  if not (session.runtime_sha and ctx.available) then
    return
  end
  local repos, seen = {}, {}
  for _, frame in ipairs(session.raw_frames) do
    if M.from_runtime(frame) then
      local checkout = frame.checkout
      local repo, relative = checkout and checkout.repo, checkout and checkout.path
      if not repo and frame.navigable and frame.resolved_path then
        local path = frame.resolved_path
        if not path_util.is_absolute(path) then
          path = session.root .. '/' .. path
        end
        path = git.cached_path(path, ctx)
        repo = git.root(vim.fs.dirname(path), ctx)
        if repo then
          local inside
          inside, relative = path_util.is_in_root(path, repo)
          if not inside then
            relative = nil
          end
        end
      end
      if repo and relative then
        local key = repo .. '\0' .. relative
        if not seen[key] then
          seen[key] = true
          repos[repo] = repos[repo] or {}
          repos[repo][#repos[repo] + 1] = relative
        end
      end
    end
  end
  for repo, paths in pairs(repos) do
    if checkpoint then
      checkpoint()
    end
    git.prefetch_runtime(repo, session.runtime_sha, paths, ctx)
  end
end

local function capture_anchors(session, frame, checkout, path, ctx, from_buffer)
  local historical, available = runtime_anchor(session, frame, checkout, ctx)
  local anchor = git.anchor(path, frame.line or 1, ctx, from_buffer)
  if available then
    if not historical or anchor ~= historical then
      return
    end
  elseif method_anchor.trace_mismatch(path, frame, ctx, from_buffer) then
    return
  end
  return anchor, anchor and method_anchor.capture(path, frame, ctx, from_buffer)
end

-- Returns checkout facts for a newly captured location. Pending locations can
-- be captured once, when their source first becomes available.
function M.capture(session, frame, ctx)
  local file = frame.resolved_path or frame.path or frame.file
  if not file or file == '' then
    return
  end
  if frame.navigable == false and next(ctx.modified) == nil then
    return nil, true
  end
  if not path_util.is_absolute(file) then
    file = session.root .. '/' .. file
  end
  local path = git.cached_path(file, ctx)
  if ctx.track_buffer then
    ctx.track_buffer(ctx.buffers[path])
  end
  local unsaved = ctx.modified[path] == true
  local stat = git.source_stat(path, ctx)
  if (frame.navigable == false or not stat or stat.type ~= 'file') and not unsaved then
    return nil, true
  end

  local from_buffer = unsaved or frame.origin == 'manual'
  local outdated = git.outdated(path, ctx) or nil
  local root = git.root(vim.fs.dirname(path), ctx)
  local repo = root and git.repository(root, ctx)
  if not root or not repo or not repo.revision then
    local checkout = (unsaved or outdated) and { unsaved = unsaved or nil, outdated = outdated } or nil
    return checkout, nil, capture_anchors(session, frame, checkout, path, ctx, from_buffer)
  end
  local inside, relative = path_util.is_in_root(path, root)
  if not inside then
    return nil, nil, capture_anchors(session, frame, nil, path, ctx, from_buffer)
  end
  local revisions = session.checkout_revisions
  local baseline = revisions and revisions[root]
  if not baseline then
    -- Copy on write so a failed session mutation can restore the former map.
    session.checkout_revisions = vim.tbl_extend('force', revisions or {}, { [root] = repo.revision })
    baseline = repo.revision
  end
  local checkout = {
    repo = root,
    path = relative,
    unsaved = unsaved or nil,
    outdated = outdated,
  }
  if not git.same_revision(baseline, repo.revision) then
    checkout.override = repo.revision
  end
  return checkout, nil, capture_anchors(session, frame, checkout, path, ctx, from_buffer)
end

function M.recorded(session, checkout)
  return checkout and (checkout.override or (session.checkout_revisions or {})[checkout.repo])
end

local function recorded_source(frame)
  local capture = frame.checkout
  return (capture and capture.repo and (capture.repo .. '/' .. capture.path))
    or (frame.method_anchor and frame.method_anchor.path)
end

local function source_path(session, frame, ctx)
  local target = frame.resolved_path or recorded_source(frame) or frame.path or frame.file
  if not target or target == '' then
    return
  end
  if not path_util.is_absolute(target) then
    target = session.root .. '/' .. target
  end
  return git.cached_path(target, ctx)
end

function M.can_check(frame)
  return frame.checkout ~= nil or frame.source_anchor ~= nil or (frame.navigable == true and not frame.checkout_pending)
end

local function source_line_count(path, ctx, from_buffer)
  local buf = from_buffer and ctx.buffers[path]
  if buf then
    return vim.api.nvim_buf_line_count(buf)
  end
  local lines = git.disk_lines(path, ctx)
  return lines and math.max(1, #lines)
end

function M.check(session, frame, ctx)
  local capture = frame.checkout
  local recorded = M.recorded(session, capture)
  local status = { recorded = recorded }
  if recorded and not ctx.source_only then
    local repo = git.repository(capture.repo, ctx)
    status.current = repo and repo.revision
    status.changed = status.current and not git.same_revision(recorded, status.current)
  elseif ctx.source_only and frame.location_status then
    status.current = frame.location_status.current
    status.changed = frame.location_status.changed
  end

  local target = source_path(session, frame, ctx)
  if not target then
    return status
  end
  local captured_path = recorded_source(frame)
  if captured_path
    and path_util.comparison_key(target) ~= path_util.comparison_key(git.cached_path(captured_path, ctx))
  then
    status.stale = true
    status.path_changed = true
    status.reason = 'Resolved source differs from the recorded source path. Review and replace the frame.'
    return status
  end
  if ctx.track_buffer then
    ctx.track_buffer(ctx.buffers[target])
  end
  local from_buffer = not ctx.disk_only and ctx.modified[target]
  local stat = git.source_stat(target, ctx)
  if not (from_buffer or (stat and stat.type == 'file')) then
    status.reason = 'Recorded source is unavailable.'
    status.stale = frame.source_anchor ~= nil or (capture and capture.repo ~= nil)
    return status
  end

  local historical, available = runtime_anchor(session, frame, capture, ctx)
  -- A method fingerprint can still verify a shift if it was captured from the
  -- same recorded line as the runtime commit.
  local check_method = historical and frame.source_anchor == historical and frame.method_anchor
  if available and not check_method then
    local local_anchor = git.anchor(target, frame.line or 1, ctx, from_buffer)
    if not historical then
      status.stale, status.reason = true, 'Recorded line is outside the source at the runtime revision.'
    elseif historical ~= local_anchor then
      local shifted = not frame.method_anchor
        and capture and runtime_shift(session, frame, capture, target, historical, ctx, from_buffer)
      if shifted then
        status.line, status.source_path, status.verified_anchor = shifted, target, historical
      else
        status.stale, status.reason = true, 'Source text at the recorded line differs from the runtime revision.'
      end
    else
      status.source_path = target
    end
  elseif not available and method_anchor.trace_mismatch(target, frame, ctx, from_buffer) then
    status.stale = true
    status.reason = 'Recorded line is outside the local declaration of ' .. frame.method .. '.'
  elseif frame.source_anchor then
    if frame.method_anchor then
      local line, reason = method_anchor.find(target, frame, ctx, from_buffer)
      if not line and not reason and git.anchor(target, frame.line, ctx, from_buffer) == frame.source_anchor then
        line = frame.line
      end
      status.stale, status.reason = line == nil, reason
      if line then
        status.source_path = target
        if line ~= frame.line then
          status.line = line
        end
      elseif available and git.anchor(target, frame.line or 1, ctx, from_buffer) ~= historical then
        status.reason = 'Source text at the recorded line differs from the runtime revision.'
      elseif not status.reason then
        status.reason = 'The recorded method could not be verified.'
      end
    else
      local anchor = git.anchor(target, frame.line or 1, ctx, from_buffer)
      if anchor ~= frame.source_anchor then
        status.stale = true
        status.reason = anchor and 'Source text at the recorded line changed.'
          or 'Recorded line is outside the current source.'
      else
        status.source_path = target
      end
    end
  else
    local count = source_line_count(target, ctx, from_buffer)
    if count and (frame.line or 1) > count then
      status.stale, status.out_of_range = true, true
      status.reason = string.format(
        'Recorded line %d is outside the current source (%d %s).',
        frame.line,
        count,
        count == 1 and 'line' or 'lines'
      )
    elseif status.current and recorded and recorded.sha ~= status.current.sha then
      status.reason = 'Recorded source anchor is unavailable.'
    end
  end
  return status
end

function M.refresh_source(session, path)
  path = git.path(path)
  local ctx, changed
  local function source_context()
    if not ctx then
      ctx = git.context()
      ctx.source_only = true
    end
    return ctx
  end

  for _, frame in ipairs(session.raw_frames or {}) do
    if M.can_check(frame) then
      local recorded_path = recorded_source(frame)
      local resolved = frame.resolved_path or recorded_path
      if resolved == path or ((not resolved or resolved ~= recorded_path)
          and source_path(session, frame, source_context()) == path)
      then
        frame.location_status = M.check(session, frame, source_context())
        changed = true
      end
    end
  end
  if changed then
    M.count_stale(session)
  end
  return changed == true
end

function M.sync_shift(session, frame, preview, ctx)
  local status = M.check(session, frame, ctx)
  if status.line ~= preview.line or status.source_path ~= preview.source_path
    or status.verified_anchor ~= preview.verified_anchor or ctx.modified[status.source_path]
  then
    return nil, 'Source changed after the line was verified. Refresh the trace before syncing.'
  end
  local updated = vim.tbl_extend('force', {}, frame, { line = status.line })
  updated.source_anchor = status.verified_anchor or frame.source_anchor
  updated.original_location = frame.original_location
    or {
      path = frame.path or frame.file,
      line = frame.line,
      col = frame.col,
      checkout = frame.checkout,
    }
  local checkout = frame.checkout
  if checkout and checkout.repo then
    local baseline = (session.checkout_revisions or {})[checkout.repo]
    updated.checkout = status.current
        and {
          repo = checkout.repo,
          path = checkout.path,
          override = not git.same_revision(baseline, status.current) and status.current or nil,
        }
      or nil
  else
    updated.checkout = nil
  end
  updated.location_status = { recorded = status.current, current = status.current, source_path = status.source_path }
  return updated
end

function M.needs_review(status)
  return status and status.stale
end

function M.count_stale(session)
  session.stale_locations = 0
  for _, frame in ipairs(session.raw_frames or {}) do
    if M.needs_review(frame.location_status) then
      session.stale_locations = session.stale_locations + 1
    end
  end
end

function M.update_status(session, frame, status)
  local old = frame.location_status or {}
  frame.location_status = status
  local stale_changed = (old.stale == true) ~= (status.stale == true)
  if stale_changed then
    M.count_stale(session)
  end
  return old.line ~= status.line or stale_changed
end

function M.primary_status(session, ctx)
  local recorded = (session.checkout_revisions or {})[session.primary_repo]
  local repo = recorded and git.repository(session.primary_repo, ctx)
  local current = repo and repo.revision
  return recorded, current, current and not git.same_revision(recorded, current)
end

function M.refresh(session, ctx, checkpoint)
  ctx = ctx or git.context()
  M.prefetch_runtime(session, ctx, checkpoint)
  local _, _, primary_changed = M.primary_status(session, ctx)
  session.checkout_changed = primary_changed or false
  session.stale_locations = 0
  for _, frame in ipairs(session.raw_frames or {}) do
    if checkpoint then
      checkpoint()
    end
    frame.location_status = M.can_check(frame) and M.check(session, frame, ctx) or nil
    if frame.location_status and frame.location_status.changed then
      session.checkout_changed = true
    end
    if M.needs_review(frame.location_status) then
      session.stale_locations = session.stale_locations + 1
    end
  end
end

function M.describe(revision)
  if not revision then
    return 'unknown'
  end
  return revision.sha .. (revision.branch and (' (' .. revision.branch .. ')') or ' (detached HEAD)')
end

function M.location_details(session, frame, status, omit_reason)
  local details = {}
  local capture = frame.checkout
  local recorded = M.recorded(session, capture)
  if recorded or session.checkout_revisions or capture then
    table.insert(details, 'Recorded checkout: ' .. M.describe(recorded))
  end
  if capture and capture.dirty then
    table.insert(details, 'Captured with working-tree changes.')
  end
  if capture and capture.unsaved then
    table.insert(details, 'Captured from an unsaved buffer.')
  end
  if capture and capture.outdated then
    table.insert(details, 'Captured from an out-of-date buffer.')
  end
  if status and status.changed then
    table.insert(details, 'Checkout changed to ' .. M.describe(status.current) .. '.')
  end
  if status and recorded and not status.current then
    table.insert(details, 'Current checkout: unknown')
  end
  if status and status.reason and not omit_reason then
    table.insert(details, status.reason)
  end
  if status and status.line then
    table.insert(
      details,
      ('Current line: %d (%s). Sync the trace to save the new line.'):format(
        status.line, status.verified_anchor and 'matching runtime source' or 'unchanged method'
      )
    )
  end
  if frame.original_location then
    local original = frame.original_location
    table.insert(
      details,
      string.format(
        'Original location: %s:%d:%d (%s)',
        original.path,
        original.line,
        original.col or 1,
        M.describe(M.recorded(session, original.checkout))
      )
    )
  end
  return details
end

return M
