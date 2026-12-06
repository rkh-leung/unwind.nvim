---@module "unwind.background"
--- Own a request from its asynchronous probes through cooperative preparation and publication.
local uv = vim.uv or vim.loop
local M = {}
local Task = {}
Task.__index = Task

function M.new(opts)
  return setmetatable({ opts = opts, cleanup = {} }, Task)
end

function M.cancel(requests, key)
  local task = requests[key]
  if task then
    task:cancel()
  end
end

function M.replace(requests, key, opts)
  M.cancel(requests, key)
  local task = M.new(opts)
  requests[key] = task
  task:on_cleanup(function()
    if requests[key] == task then
      requests[key] = nil
    end
  end)
  return task
end

function Task:on_cleanup(cleanup)
  self.cleanup[#self.cleanup + 1] = cleanup
end

local function finalize(self, reason, err)
  local stop = self.stop
  self.stop = nil
  if stop then
    pcall(stop)
  end
  for index = #self.cleanup, 1, -1 do
    pcall(self.cleanup[index])
  end
  self.cleanup = {}
  if self.opts.finished then
    self.opts.finished(reason, err)
  end
end

function Task:finish(reason, err)
  if self.done then
    return
  end
  self.done = true
  if self.running then
    -- An autocmd can cancel during preparation. Let the current slice return
    -- before releasing resources it may still be using or registering.
    self.pending_finish = { reason, err }
  else
    finalize(self, reason, err)
  end
end

function Task:cancel()
  self:finish('cancelled')
end

function Task:check()
  if self.done then
    return false
  end
  if self.opts.is_current then
    local ok, current = pcall(self.opts.is_current)
    if not ok or not current then
      self:finish(ok and 'stale' or 'error', current)
      return false
    end
  end
  return true
end

local function invoke(task, callback, ...)
  local ok, result = pcall(callback, ...)
  if not ok then
    task:finish('error', result)
  end
  return ok, result
end

--- Start a probe or prompt. It may complete synchronously or return a cancellation function.
function Task:stage(start, resume)
  if not self:check() then
    return
  end
  local waiting = true
  local ok, stop = invoke(self, start, function(...)
    if not waiting then
      return
    end
    waiting = false
    self.stop = nil
    if self:check() then
      invoke(self, resume, ...)
    end
  end)
  if ok and waiting and stop then
    if self.done then
      pcall(stop)
    else
      self.stop = stop
    end
  end
end

function Task:publish(publish, ...)
  if self:check() and invoke(self, publish, ...) then
    self:finish('published')
  end
end

--- Prepare without editor effects. Validate in the same editor turn as publication.
function Task:run(prepare, publish, opts)
  opts = opts or {}
  local work = opts.work or {}
  local budget = (opts.budget_ms or 8) * 1000000
  local deadline
  work.checkpoint = function()
    if uv.hrtime() >= deadline then
      coroutine.yield()
    end
  end
  work.on_cleanup = function(cleanup)
    self:on_cleanup(cleanup)
  end
  local worker = coroutine.create(prepare)
  local function advance()
    self.stop = nil
    if not self:check() then
      return
    end
    deadline = uv.hrtime() + budget
    self.running = true
    local ok, result, details = coroutine.resume(worker, work)
    self.running = false
    if self.pending_finish then
      local reason, err = unpack(self.pending_finish)
      self.pending_finish = nil
      finalize(self, reason, err)
    elseif not ok then
      self:finish('error', result)
    elseif coroutine.status(worker) ~= 'dead' then
      local timer = vim.defer_fn(advance, 1)
      self.stop = function()
        if timer and not timer:is_closing() then
          timer:stop()
          timer:close()
        end
      end
    elseif self:check() then
      if work.validate then
        local valid, current = invoke(self, work.validate)
        if not valid or not current then
          self:finish('stale')
          return
        end
      end
      self:publish(publish, result, details)
    end
  end
  if opts.immediate then
    advance()
  else
    vim.schedule(advance)
  end
end

return M
