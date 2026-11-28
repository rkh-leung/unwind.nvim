-- plugin/unwind.lua
-- Auto-loaded entrypoint; commands and default keybindings

if vim.g.loaded_unwind == 1 then
  return
end
vim.g.loaded_unwind = 1

-- User Commands (using inline require("unwind") calls to preserve lazy loading)
vim.api.nvim_create_user_command('UnwindClipboard', function()
  require('unwind').ingest_clipboard(true)
end, { desc = 'Ingest stacktrace from clipboard' })

vim.api.nvim_create_user_command('UnwindSelection', function(opts)
  if opts.range and opts.range > 0 then
    require('unwind').ingest_range(opts.line1, opts.line2, true)
  else
    require('unwind').ingest_selection(true)
  end
end, { range = true, desc = 'Ingest stacktrace from visual selection' })

vim.api.nvim_create_user_command('UnwindFile', function(opts)
  require('unwind').ingest_file(opts.args, true)
end, { nargs = 1, complete = 'file', desc = 'Ingest stacktrace from file' })

vim.api.nvim_create_user_command('UnwindInput', function()
  require('unwind').open_input()
end, { desc = 'Open interactive input buffer to paste/type stacktrace' })

vim.api.nvim_create_user_command('Unwind', function(opts)
  require('unwind').unwind(opts.args, true)
end, { nargs = '?', complete = 'file', desc = 'Ingest stacktrace from file or open interactive input window' })

vim.api.nvim_create_user_command('UnwindMenu', function()
  vim.schedule(function()
    require('unwind').menu()
  end)
end, { desc = 'Toggle persistent session manager' })

vim.api.nvim_create_user_command('UnwindCompare', function()
  require('unwind').compare_saved_traces()
end, { desc = 'Compare two saved traces in the current project' })

vim.api.nvim_create_user_command('UnwindAdd', function(opts)
  local arg = opts.args and vim.trim(opts.args) or ''
  local num = tonumber(arg)
  if num then
    require('unwind').add_current_location({ index = num })
  else
    require('unwind').add_current_location()
  end
end, { nargs = '?', desc = 'Add current source location to active debugging session' })

vim.api.nvim_create_user_command('UnwindAddBefore', function()
  require('unwind').add_current_location({ position = 'before_active' })
end, { desc = 'Add current source location before active frame' })

vim.api.nvim_create_user_command('UnwindAddAfter', function()
  require('unwind').add_current_location({ position = 'after_active' })
end, { desc = 'Add current source location after active frame' })

vim.api.nvim_create_user_command('UnwindSidebar', function()
  require('unwind').toggle_sidebar()
end, { desc = 'Toggle persistent call-trace sidebar' })

vim.api.nvim_create_user_command('UnwindBuffer', function()
  require('unwind').open_buffer()
end, { desc = 'Open unwind buffer in current window' })

vim.api.nvim_create_user_command('UnwindRefresh', function()
  require('unwind').refresh_availability(true)
end, { desc = 'Refresh source availability and Git checkout information' })

local function frame_index(args, action)
  if args == '' then
    action()
  elseif args:match('^%d+$') then
    action(tonumber(args))
  else
    vim.notify('Unwind: Enter a frame number from the visible trace.', vim.log.levels.WARN)
  end
end

vim.api.nvim_create_user_command('UnwindLocation', function(opts)
  frame_index(opts.args, require('unwind').show_location)
end, { nargs = '?', desc = 'Show frame checkout and source discrepancies' })

vim.api.nvim_create_user_command('UnwindReplace', function(opts)
  frame_index(opts.args, require('unwind').replace_location)
end, { nargs = '?', desc = 'Replace a frame with the current source location' })

vim.api.nvim_create_user_command('UnwindRuntimeRevision', function(opts)
  require('unwind').set_runtime_revision(opts.args)
end, { nargs = '?', desc = 'Set or clear the trace runtime commit SHA' })

vim.api.nvim_create_user_command('UnwindSearch', function(opts)
  require('unwind').search()
end, { desc = 'Fuzzy search call trace frames' })

vim.api.nvim_create_user_command('UnwindFind', function(opts)
  require('unwind').search()
end, { desc = 'Fuzzy search call trace frames (alias for UnwindSearch)' })

vim.api.nvim_create_user_command('UnwindAnnotate', function()
  require('unwind').annotate()
end, { desc = 'Annotate the active debugging frame' })

vim.api.nvim_create_user_command('UnwindNext', function()
  require('unwind').next()
end, { desc = 'Jump to next stack frame' })

vim.api.nvim_create_user_command('UnwindPrev', function()
  require('unwind').prev()
end, { desc = 'Jump to previous stack frame' })

vim.api.nvim_create_user_command('UnwindNextFile', function()
  require('unwind').next_file()
end, { desc = 'Jump to next stacktrace file' })

vim.api.nvim_create_user_command('UnwindPrevFile', function()
  require('unwind').prev_file()
end, { desc = 'Jump to previous stacktrace file' })

vim.api.nvim_create_user_command('UnwindToggleFilter', function()
  require('unwind').toggle_filter()
end, { desc = 'Toggle filtering out vendor and external library files' })

vim.api.nvim_create_user_command('UnwindQuickfix', function()
  require('unwind').quickfix()
end, { desc = "Export active stacktrace frames to Neovim's quickfix list" })

local export_modes = { 'full', 'compact' }
vim.api.nvim_create_user_command('UnwindExport', function(opts)
  local mode = opts.args
  if mode ~= '' and not vim.tbl_contains(export_modes, mode) then
    vim.notify('Unwind: Export mode must be full or compact.', vim.log.levels.ERROR)
    return
  end
  require('unwind').export(nil, mode ~= '' and { mode = mode } or nil, true)
end, {
  nargs = '?',
  complete = function(arg)
    return vim.tbl_filter(function(mode)
      return vim.startswith(mode, arg)
    end, export_modes)
  end,
  desc = 'Export the active session as Markdown with full source or method signatures',
})

vim.api.nvim_create_user_command('UnwindClear', function()
  require('unwind').clear()
end, { desc = 'Clear active decorations and state' })

vim.api.nvim_create_user_command('UnwindRubyInfo', function()
  require('unwind').ruby_info()
end, { desc = 'Display Unwind Ruby environment diagnostics' })

-- Keymaps are managed by require("unwind").setup()
