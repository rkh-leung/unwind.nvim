---@module "unwind.async.parser"
--- Non-blocking background parser job spawning parser_worker.lua with cancellation support.
--- Exposes M.parse_async(text, cb) and M.cancel(handle?) to abort pending parses.

local M = {}

local uv = vim.uv or vim.loop

local worker_path = vim.api.nvim_get_runtime_file('lua/unwind/parser_worker.lua', false)[1]
if not worker_path or worker_path == '' then
  -- Fallback to relative resolution if runtime lookup didn't find it
  local candidate = 'lua/unwind/parser_worker.lua'
  if uv.fs_stat(candidate) then
    worker_path = vim.fs.normalize(vim.fn.fnamemodify(candidate, ':p'))
  else
    error('Unable to locate parser_worker.lua – async parser cannot start')
  end
end

local last_job

--- Cancel any in-flight async parse job.
---@param handle? userdata Optional specific job handle to cancel. If omitted, cancels the last in-flight job.
---@return boolean true if a job was killed, false otherwise
function M.cancel(handle)
  local job = last_job
  if not job or (handle and handle ~= job.handle) then
    return false
  end
  job.cancelled = true
  last_job = nil
  if not job.handle:is_closing() then
    pcall(job.handle.kill, job.handle, 'sigterm')
  end
  return true
end

local function fallback(text, cb, worker_error)
  local ok, frames = pcall(require('unwind.parser').parse, text)
  if ok then
    cb(frames)
  else
    cb(nil, worker_error or tostring(frames))
  end
end

--- Parse raw stacktrace text asynchronously using background job
---@param text string Raw stacktrace text
---@param cb fun(frames: table[]?, err: string?) Completion callback
---@return userdata? handle Process handle for cancellation
function M.parse_async(text, cb)
  if not text or text == '' then
    vim.schedule(function()
      cb({})
    end)
    return nil
  end

  M.cancel()

  local rtp_entry = vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(worker_path)))

  local stdout_chunks = {}
  local stderr_chunks = {}

  local stdout = uv.new_pipe(false)
  local stderr = uv.new_pipe(false)
  local stdin = uv.new_pipe(false)

  local job = {}
  local open_outputs = 2
  local exit_code, exit_signal, read_error
  local function complete()
    if open_outputs ~= 0 or exit_code == nil then
      return
    end
    vim.schedule(function()
      if last_job == job then
        last_job = nil
      end
      if job.cancelled or exit_signal == 15 or exit_signal == 9 then
        return
      end
      if exit_code ~= 0 or read_error then
        local err = table.concat(stderr_chunks)
        fallback(text, cb, read_error or (err ~= '' and err or ('Worker exited with code ' .. exit_code)))
        return
      end
      local ok, frames = pcall(vim.json.decode, table.concat(stdout_chunks))
      if ok and type(frames) == 'table' then
        cb(frames)
      else
        fallback(text, cb, 'Failed to decode parser output: ' .. tostring(frames))
      end
    end)
  end

  local function drain(pipe, chunks)
    pipe:read_start(function(err, data)
      if data then
        chunks[#chunks + 1] = data
      else
        read_error = read_error or err
        pipe:close()
        open_outputs = open_outputs - 1
        complete()
      end
    end)
  end

  job.handle = uv.spawn(vim.v.progpath, {
    args = {
      '--headless',
      '-u',
      'NONE',
      '-i',
      'NONE',
      '--cmd',
      'set runtimepath^=' .. vim.fn.escape(vim.fn.fnameescape(rtp_entry), ','),
      '-l',
      worker_path,
    },
    stdio = { stdin, stdout, stderr },
  }, function(code, signal)
    job.handle:close()
    exit_code, exit_signal = code, signal
    complete()
  end)

  if not job.handle then
    stdout:close()
    stderr:close()
    stdin:close()
    vim.schedule(function()
      fallback(text, cb)
    end)
    return nil
  end

  last_job = job
  drain(stdout, stdout_chunks)
  drain(stderr, stderr_chunks)

  local wrote = stdin:write(text, function()
    stdin:close()
  end)
  if not wrote then
    stdin:close()
  end

  return job.handle
end

return M
