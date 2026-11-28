---@module "unwind.source_work"
--- Prepare source reviews cooperatively before publishing them to a session.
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

function M.run(is_current, prepare, publish, abort)
  local deadline, stopped
  local buffers, used_buffers, paths = {}, {}, {}
  local work = {}

  function work.checkpoint()
    if uv.hrtime() >= deadline then
      coroutine.yield()
    end
  end

  function work.observe_buffer(buf, name)
    buffers[buf] = { tick = api.nvim_buf_get_changedtick(buf), modified = vim.bo[buf].modified, name = name }
  end

  function work.track_buffer(buf)
    if buf and buffers[buf] then
      used_buffers[buf] = buffers[buf]
    end
  end

  function work.track_path(path, stat)
    paths[path] = stat or false
  end

  local task = coroutine.create(function()
    local result, context = prepare(work)
    for path, stat in pairs(paths) do
      work.checkpoint()
      if not same_file(stat, uv.fs_stat(path)) then
        return false
      end
    end
    return true, result, context
  end)

  local function advance()
    if stopped then
      return
    end
    if not is_current() then
      stopped = true
      abort()
      return
    end
    deadline = uv.hrtime() + 6 * 1000 * 1000
    local ok, valid, result, context = coroutine.resume(task)
    if ok and coroutine.status(task) ~= 'dead' then
      vim.defer_fn(advance, 1)
      return
    end

    stopped = true
    if not ok then
      abort(valid)
      return
    end
    if valid then
      for buf, snapshot in pairs(used_buffers) do
        if
          not api.nvim_buf_is_loaded(buf)
          or api.nvim_buf_get_changedtick(buf) ~= snapshot.tick
          or vim.bo[buf].modified ~= snapshot.modified
          or api.nvim_buf_get_name(buf) ~= snapshot.name
        then
          valid = false
          break
        end
      end
    end
    if valid then
      -- A modified buffer opened during review can supersede a disk source.
      for _, buf in ipairs(api.nvim_list_bufs()) do
        if api.nvim_buf_is_loaded(buf) and vim.bo[buf].buftype == '' and vim.bo[buf].modified then
          local name = api.nvim_buf_get_name(buf)
          if
            name ~= ''
            and (not buffers[buf] or buffers[buf].name ~= name)
            and paths[path_util.real_path(name)] ~= nil
          then
            valid = false
            break
          end
        end
      end
    end
    if valid and is_current() then
      publish(result, context)
    else
      abort()
    end
  end

  vim.schedule(advance)
  return function()
    stopped = true
  end
end

return M
