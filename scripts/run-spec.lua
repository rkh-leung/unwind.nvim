-- Run in a fresh headless Neovim process. Expected notifications may include
-- errors, so preserve the editor's previous error message when displaying them.
local notify = vim.notify
vim.notify = function(...)
  local previous = vim.v.errmsg
  notify(...)
  vim.v.errmsg = previous
end

dofile(assert(arg[1], 'Expected the path to a test suite'))

-- Give already queued callbacks a turn. Specs must wait for their own timers,
-- jobs, and other asynchronous work before returning.
local drained = false
vim.schedule(function()
  drained = true
end)
assert(vim.wait(1000, function()
  return drained
end), 'Could not drain scheduled callbacks')
assert(vim.v.errmsg == '', vim.v.errmsg)
