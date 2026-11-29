-- lua/unwind/resolvers/ruby/managers/system.lua
-- System Ruby fallback adapter

local M = {}

--- Detect system ruby
---@param _ string Project root
---@return boolean
function M.detect(_)
  return vim.fn.executable('ruby') == 1
end

--- Find system ruby executable
---@param _? string Requested Ruby version
---@return string? ruby_bin
function M.find_ruby(_)
  local bin = vim.fn.exepath('ruby')
  if bin and bin ~= '' then
    return bin
  end
  return nil
end

return M
