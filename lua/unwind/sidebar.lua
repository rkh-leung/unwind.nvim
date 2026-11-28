---@module "unwind.sidebar"
--- Window-layout controller for the persistent right-hand vertical split call-trace sidebar.
--- Delegates buffer creation, rendering, and synchronization to unwind.buffer.

local buffer_mod = require('unwind.buffer')
local ui = require('unwind.ui')

local M = {}

--- Check whether a window displays the trace, including :UnwindBuffer views.
---@param win? number
---@return boolean
function M.is_sidebar_window(win)
  win = win or vim.api.nvim_get_current_win()
  if vim.api.nvim_win_is_valid(win) then
    local buf = vim.api.nvim_win_get_buf(win)
    if vim.api.nvim_buf_is_valid(buf) and vim.bo[buf].filetype == 'unwind' then
      return true
    end
  end
  return false
end

--- Returns whether the current tab has a sidebar.
---@return boolean
function M.is_open()
  return M.get_sidebar_win() ~= nil
end

--- Returns the dedicated sidebar split for this tab.
---@param tab? integer
---@return integer? win
function M.get_sidebar_win(tab)
  tab = tab or vim.api.nvim_get_current_tabpage()
  local win = vim.t[tab].unwind_sidebar_win
  if
    win
    and vim.api.nvim_win_is_valid(win)
    and vim.api.nvim_win_get_tabpage(win) == tab
    and vim.api.nvim_win_get_buf(win) == buffer_mod.get()
  then
    return win
  end
  return nil
end

local function is_comparison_window(win)
  return vim.bo[vim.api.nvim_win_get_buf(win)].filetype == 'unwindcompare'
end

local function is_source_window(win)
  return vim.api.nvim_win_is_valid(win)
    and not M.is_sidebar_window(win)
    and not is_comparison_window(win)
    and not ui.is_floating(win)
end

--- Get a source window in the current tab
---@return number? win
function M.get_source_window()
  local tab = vim.api.nvim_get_current_tabpage()
  local remembered_source_win = vim.t[tab].unwind_source_win
  if
    remembered_source_win
    and is_source_window(remembered_source_win)
    and vim.api.nvim_win_get_tabpage(remembered_source_win) == tab
  then
    return remembered_source_win
  end

  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    if is_source_window(win) then
      return win
    end
  end
end

--- Ensures execution is targeting a source window, switching away from sidebar if needed.
--- If no other normal window exists, opens a normal split window rather than operating in the sidebar.
function M.ensure_source_window()
  local cur_win = vim.api.nvim_get_current_win()
  if M.is_sidebar_window(cur_win) or is_comparison_window(cur_win) then
    local src_win = M.get_source_window()
    if src_win then
      pcall(vim.api.nvim_set_current_win, src_win)
      return
    end

    -- If sidebar is the only normal window, create a new split
    vim.cmd('leftabove vnew')
    local new_win = vim.api.nvim_get_current_win()
    if new_win and new_win ~= cur_win then
      vim.t.unwind_source_win = new_win
    end
  end
end

--- Close a trace view without closing its tab.
function M.close_view(win)
  local tab = vim.api.nvim_win_get_tabpage(win)
  for _, other in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    if other ~= win and not ui.is_floating(other) then
      vim.api.nvim_win_close(win, false)
      return
    end
  end

  -- A full-window trace may be the tab's last split.
  local alternate = vim.api.nvim_win_call(win, function()
    return vim.fn.bufnr('#')
  end)
  if alternate <= 0 or alternate == buffer_mod.get() or not vim.api.nvim_buf_is_valid(alternate) then
    alternate = vim.api.nvim_create_buf(true, false)
  end
  vim.api.nvim_win_set_buf(win, alternate)
end

--- Hide the dedicated sidebar for one tab, preserving the shared trace buffer.
function M.hide(tab)
  tab = tab or vim.api.nvim_get_current_tabpage()
  local win = M.get_sidebar_win(tab)
  if win then
    M.close_view(win)
  end
  vim.t[tab].unwind_sidebar_win = nil
end

function M.hide_all()
  for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
    M.hide(tab)
  end
end

local function trace_window(buf)
  local win = vim.fn.bufwinid(buf)
  if win ~= -1 then
    return win
  end
  return vim.fn.win_findbuf(buf)[1]
end

--- Render active session frames into the sidebar buffer.
--- Delegates to buffer_mod.render() whenever the canonical unwind://sidebar buffer
--- is valid and visible in any window (not only when sidebar_win is open), so that
--- :UnwindBuffer windows also stay synchronized.
---@param session table
function M.render(session)
  if not session then
    return
  end
  local buf = buffer_mod.get()
  if not buf then
    return
  end
  if buffer_mod.defer_refresh_if_editing(session) then
    buffer_mod.update_view_chrome(session, buf)
    return
  end
  local win = trace_window(buf)
  if win then
    buffer_mod.render(session, buf, win)
  end
end

--- Update active row highlight and cursor without re-rendering all lines.
--- Delegates to buffer_mod.set_active() whenever the canonical unwind://sidebar
--- buffer is valid and visible in any window.
---@param session table
---@param index number
function M.set_active(session, index)
  if not session then
    return
  end
  local buf = buffer_mod.get()
  if not buf then
    return
  end
  local win = trace_window(buf)
  if win then
    buffer_mod.set_active(session, index, buf, win)
  end
end

--- Open or reuse the right sidebar split
---@param session table
---@param opts? table
function M.open(session, opts)
  opts = opts or {}

  local cur_win = vim.api.nvim_get_current_win()
  if is_source_window(cur_win) then
    vim.t.unwind_source_win = cur_win
  end

  local buf = buffer_mod.get_or_create()

  -- Only reuse sidebar_win; never adopt an arbitrary window that happens to show
  -- the unwind buffer (e.g. a main editor window opened via :UnwindBuffer).
  local sidebar_win = M.get_sidebar_win()
  if not sidebar_win then
    -- Create vertical right split
    local width = 36
    vim.cmd(string.format('botright vertical %d split', width))
    sidebar_win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(sidebar_win, buf)
    vim.t.unwind_sidebar_win = sidebar_win
  end

  buffer_mod.configure_window(sidebar_win)
  vim.wo[sidebar_win][0].winfixwidth = true

  M.render(session)

  local source_win = is_source_window(cur_win) and cur_win or M.get_source_window()
  if source_win then
    pcall(vim.api.nvim_set_current_win, source_win)
  end
end

return M
