-- lua/unwind/keymaps.lua
--- Keymap installation, tracking, and teardown for unwind.nvim
local M = {}

--- Track keymaps installed by Unwind so subsequent setup() calls clean up old ones
M.installed_keymaps = {}
local installed_callbacks = {}

--- Centralized keymap installer with ownership tracking
---@param keymaps table|boolean|nil Keymap table or false to disable
---@param force? boolean If true, overrides existing non-Unwind keymaps
---@param callbacks? table Map of action names to callback functions
function M.install_keymaps(keymaps, force, callbacks)
  callbacks = callbacks or {}

  for _, map in ipairs(vim.api.nvim_get_keymap('n')) do
    if installed_callbacks[map.callback] then
      pcall(vim.keymap.del, 'n', map.lhs)
    end
  end
  M.installed_keymaps = {}
  installed_callbacks = {}

  if not keymaps or keymaps == false then
    return
  end

  local occupied = {}
  for _, map in ipairs(vim.api.nvim_get_keymap('n')) do
    occupied[map.lhsraw or vim.keycode(map.lhs)] = true
    if map.lhsrawalt then
      occupied[map.lhsrawalt] = true
    end
  end

  local function register_key(lhs, fn, desc)
    if type(lhs) == 'string' and lhs ~= '' and fn then
      local key = vim.keycode(lhs)
      if not occupied[key] or force then
        vim.keymap.set('n', lhs, fn, { desc = desc, silent = true })
        table.insert(M.installed_keymaps, lhs)
        installed_callbacks[fn] = true
        occupied[key] = true
      end
    end
  end

  register_key(keymaps.menu, callbacks.menu, 'Unwind: Open session manager')
  register_key(keymaps.clipboard, callbacks.clipboard, 'Unwind: Ingest stacktrace from clipboard')
  register_key(keymaps.next, callbacks.next, 'Unwind: Next stack frame')
  register_key(keymaps.prev, callbacks.prev, 'Unwind: Previous stack frame')
  register_key(keymaps.next_file, callbacks.next_file, 'Unwind: Next stacktrace file')
  register_key(keymaps.prev_file, callbacks.prev_file, 'Unwind: Previous stacktrace file')
end

return M
