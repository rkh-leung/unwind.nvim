---@module "unwind.source_work"
--- Record the files and buffers a background operation used.
local uv = vim.uv or vim.loop
local api = vim.api
local path_util = require('unwind.path')
local M = {}

local function same_file(before, after)
  if not before or not after then
    return not before and not after
  end
  return before.type == after.type
    and before.dev == after.dev
    and before.ino == after.ino
    and before.size == after.size
    and before.mtime.sec == after.mtime.sec
    and before.mtime.nsec == after.mtime.nsec
    and before.ctime.sec == after.ctime.sec
    and before.ctime.nsec == after.ctime.nsec
end

function M.observe()
  local buffers, used_buffers, paths = {}, {}, {}
  local work = {}

  function work.observe_buffer(buf, name)
    if not buffers[buf] then
      buffers[buf] = { tick = api.nvim_buf_get_changedtick(buf), modified = vim.bo[buf].modified, name = name }
    end
  end

  function work.track_buffer(buf)
    if buf and api.nvim_buf_is_loaded(buf) then
      work.observe_buffer(buf, api.nvim_buf_get_name(buf))
      used_buffers[buf] = buffers[buf]
    end
  end

  function work.track_path(path, stat)
    if paths[path] == nil then
      paths[path] = stat or false
    end
  end

  local function buffer_changed(buf, snapshot)
    return not snapshot
      or not api.nvim_buf_is_loaded(buf)
      or api.nvim_buf_get_changedtick(buf) ~= snapshot.tick
      or vim.bo[buf].modified ~= snapshot.modified
      or api.nvim_buf_get_name(buf) ~= snapshot.name
  end

  -- There is no yield between the final validation and publication. Otherwise an
  -- earlier path could change while a later path was still being validated.
  function work.validate()
    for path, stat in pairs(paths) do
      if not same_file(stat, uv.fs_stat(path)) then
        return false
      end
    end
    for buf, snapshot in pairs(used_buffers) do
      if buffer_changed(buf, snapshot) then
        return false
      end
    end
    for _, buf in ipairs(api.nvim_list_bufs()) do
      if api.nvim_buf_is_loaded(buf) and vim.bo[buf].buftype == '' and vim.bo[buf].modified then
        local name = api.nvim_buf_get_name(buf)
        if name ~= '' and (paths[name] ~= nil or paths[path_util.real_path(name)] ~= nil) then
          if buffer_changed(buf, buffers[buf]) then
            return false
          end
        end
      end
    end
    return true
  end

  return work
end

return M
