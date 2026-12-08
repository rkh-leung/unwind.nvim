---@module "unwind.source"
--- Resolve and review the local source behind a committed frame.
local git = require('unwind.git')
local parser = require('unwind.parser')
local path_util = require('unwind.path')
local revisions = require('unwind.revisions')
local api = vim.api

local M = {}

local function absolute(path, root)
  if not path_util.is_absolute(path) then
    path = root .. '/' .. path
  end
  return vim.fs.normalize(path)
end

local function loaded_source_buffer(path)
  local canonical = path_util.real_path(path)
  local alias
  for _, buf in ipairs(api.nvim_list_bufs()) do
    if api.nvim_buf_is_loaded(buf) and vim.bo[buf].buftype == '' then
      local name = api.nvim_buf_get_name(buf)
      if name == path then
        return buf
      end
      if not alias and name ~= '' and path_util.real_path(name) == canonical then
        alias = buf
      end
    end
  end
  return alias
end

function M.check_file_availability(path, root, mappings, ctx)
  if parser.is_non_navigable_path(path) then
    return false, path
  end
  ctx = ctx or parser.resolution_context(root, mappings)
  local _, resolved = parser.resolve_and_normalize_path(path, ctx)
  local target = absolute(resolved, root)
  return path_util.is_file(target, ctx.stat_cache, ctx.track_path), target
end

function M.file_group(session, frame)
  return frame.file_index and (session.files or {})[frame.file_index]
end

function M.path_for(session, frame, status)
  local group = M.file_group(session, frame)
  local path = (status and status.source_path)
    or (group and group.canonical_resolved)
    or frame.resolved_path
    or frame.path
    or frame.file
  if not parser.is_non_navigable_path(path) then
    return absolute(path, session.root or vim.fn.getcwd())
  end
end

--- Resolve a target using fresh source evidence when given an operation context.
--- Callers decide how to present a pending line update or an unavailable target.
function M.review(session, frame, ctx)
  local status = frame.location_status
  if ctx and revisions.can_check(frame) then
    status = revisions.check(session, frame, ctx)
  end
  local path = M.path_for(session, frame, status)
  if path and ctx then
    path = git.cached_path(path, ctx)
  end
  local buffer
  if path then
    if ctx then
      buffer = ctx.buffers[path]
    else
      buffer = loaded_source_buffer(path)
    end
  end
  if buffer and (buffer < 1 or not vim.api.nvim_buf_is_loaded(buffer)) then
    buffer = nil
  end
  if buffer and ctx and ctx.track_buffer then
    ctx.track_buffer(buffer)
  end
  local on_disk
  if path then
    if ctx then
      local stat = git.source_stat(path, ctx)
      on_disk = stat and stat.type == 'file'
    else
      on_disk = path_util.is_file(path)
    end
  end

  local reason
  local available = on_disk or (buffer and vim.bo[buffer].modified) or false
  if revisions.needs_review(status) then
    reason = 'stale'
  elseif not available then
    reason = 'missing'
  end
  return {
    path = path,
    buffer = buffer,
    available = available,
    status = status,
    reason = reason,
    recorded_line = frame.line or 1,
    line = (status and status.line) or frame.line or 1,
    col = frame.col or frame.column or 1,
  }
end

--- A clean loaded buffer can be older than the on-disk source used for review.
function M.buffer_outdated(path, ctx, reload_attempted)
  if not git.outdated(path, ctx) then
    return false
  end
  local buf = ctx.buffers[path]
  if reload_attempted and not reload_attempted[path] and vim.api.nvim_get_option_value('autoread', { buf = buf }) then
    reload_attempted[path] = true
    pcall(vim.cmd.checktime, { range = { buf } })
    ctx.stale_buffers[path] = nil
    if not vim.api.nvim_buf_is_loaded(buf) then
      ctx.buffers[path] = nil
    end
    return git.outdated(path, ctx)
  end
  return true
end

function M.read_lines(target, ctx)
  if target.reason then
    return
  end
  if target.buffer and not M.buffer_outdated(target.path, ctx) then
    return vim.api.nvim_buf_get_lines(target.buffer, 0, -1, false)
  end
  return git.disk_lines(target.path, ctx)
end

--- Check a reviewed source whose buffer is current (or has unsaved edits).
function M.has_line(target, ctx)
  if target.line < 1 then
    return false
  end
  if target.buffer and api.nvim_buf_is_loaded(target.buffer) then
    return target.line <= api.nvim_buf_line_count(target.buffer)
  end
  local lines = git.disk_lines(target.path, ctx)
  return lines ~= nil and target.line <= math.max(1, #lines)
end

function M.matches_verified_line(target, frame, text)
  local status = target.status
  local anchor = status and status.source_path
    and (status.verified_anchor or (frame.method_anchor and frame.source_anchor))
  return not anchor or git.hash_line(text) == anchor
end

return M
