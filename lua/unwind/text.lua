-- lua/unwind/text.lua
-- String display and UTF-8 manipulation utilities for Neovim

local M = {}

--- Truncates text so its display width (via nvim_strwidth) does not exceed max_width.
--- Printable ASCII needs no character conversion. For other text, search over whole characters.
---@param text string
---@param max_width number
---@return string
function M.truncate_display(text, max_width)
  if not text or text == '' or max_width <= 0 then
    return ''
  end

  local strwidth = vim.api.nvim_strwidth(text)
  if strwidth <= max_width then
    return text
  end

  if not text:find('[^ -~]') then
    return text:sub(1, max_width)
  end

  local low = 0
  local high = vim.fn.strchars(text)

  while low < high do
    local mid = math.floor((low + high + 1) / 2)
    local candidate = vim.fn.strcharpart(text, 0, mid)

    if vim.api.nvim_strwidth(candidate) <= max_width then
      low = mid
    else
      high = mid - 1
    end
  end

  return vim.fn.strcharpart(text, 0, low)
end

--- Formats byte size into human-readable binary units (B, KiB, MiB, GiB).
--- Uses 1024-based binary units with readable precision.
---@param bytes number
---@return string
function M.format_bytes(bytes)
  if not bytes or bytes <= 0 then
    return '0 B'
  elseif bytes < 1024 then
    return string.format('%d B', bytes)
  elseif bytes < 1024 * 1024 then
    return string.format('%.1f KiB', bytes / 1024)
  elseif bytes < 1024 * 1024 * 1024 then
    return string.format('%.2f MiB', bytes / (1024 * 1024))
  else
    return string.format('%.2f GiB', bytes / (1024 * 1024 * 1024))
  end
end

return M
